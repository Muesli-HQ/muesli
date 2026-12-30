import AppKit
import ApplicationServices
import Foundation
import MuesliCore

/// Owns streaming cursor-context capture, session/task lifecycle, opening-case
/// deferral for multi-word vocabulary phrases, and History capitalization parity
/// for unbuffered Nemotron live dictation.
@MainActor
final class StreamingCursorContextCoordinator {
    private var activeSessionID: UUID?
    private var capturedContext: CursorSurroundingText?
    private var lockedOpeningAdjustment: DictationCursorFormatter.OpeningAdjustment?
    private var captureTask: Task<Void, Never>?

    var hasCapturedContext: Bool {
        capturedContext != nil
    }

    #if DEBUG
    var currentCapturedContextForTesting: CursorSurroundingText? {
        capturedContext
    }
    #endif

    func reset() {
        captureTask?.cancel()
        captureTask = nil
        activeSessionID = nil
        capturedContext = nil
        lockedOpeningAdjustment = nil
    }

    #if DEBUG
    func setForTesting(sessionID: UUID, surrounding: CursorSurroundingText?) {
        reset()
        activeSessionID = sessionID
        capturedContext = surrounding
    }
    #endif

    func beginCapture(
        sessionID: UUID,
        enabled: Bool,
        isStillActiveAndEmpty: @escaping @MainActor () -> Bool,
        overrideSurrounding: (() -> CursorSurroundingText?)? = nil,
        externalProbe: (@Sendable (pid_t?, String?, pid_t) -> PasteTargetProbe.ExternalSurroundingTextResult)? = nil,
        currentFrontmostPid: @escaping @MainActor () -> pid_t? = {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        },
        currentFrontmostBundleID: @escaping @MainActor () -> String? = {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        },
        hasOwnKeyWindow: @escaping @MainActor () -> Bool = {
            NSApp.keyWindow != nil
        },
        readOwnTextView: @escaping @MainActor () -> CursorSurroundingText? = {
            (NSApp.keyWindow?.firstResponder as? NSTextView)
                .flatMap { DictationCursorContextReader.readFromOwnTextView($0) }
        }
    ) {
        reset()
        activeSessionID = sessionID
        guard enabled else { return }

        if let overrideSurrounding {
            capturedContext = overrideSurrounding()
            return
        }

        let ownPid = ProcessInfo.processInfo.processIdentifier
        let frontmostPid = currentFrontmostPid()
        let frontmostBundleID = currentFrontmostBundleID()
        if frontmostPid == ownPid && hasOwnKeyWindow() {
            capturedContext = readOwnTextView()
            return
        }

        if externalProbe == nil {
            guard AXIsProcessTrusted() else { return }
        }
        let probe = externalProbe ?? { pid, bundleID, selfPid in
            PasteTargetProbe.probeExternalSurroundingText(
                frontmostPid: pid,
                frontmostBundleID: bundleID,
                ownPid: selfPid
            )
        }

        captureTask = Task.detached(priority: .userInitiated) { [weak self] in
            let result = probe(frontmostPid, frontmostBundleID, ownPid)
            await MainActor.run { [weak self] in
                guard let self,
                      !Task.isCancelled,
                      self.activeSessionID == sessionID,
                      self.lockedOpeningAdjustment == nil,
                      isStillActiveAndEmpty() else {
                    return
                }
                switch result {
                case .text(let surrounding, _, let fromOtherApp):
                    guard currentFrontmostPid() == frontmostPid else { break }
                    if fromOtherApp && frontmostPid == ownPid && hasOwnKeyWindow() {
                        break
                    }
                    self.capturedContext = surrounding
                case .ownAppFocused:
                    self.capturedContext = readOwnTextView()
                case .none:
                    break
                }
                self.captureTask = nil
            }
        }
    }

    /// Returns `nil` when opening casing should wait for the next word/final
    /// partial because `visible` is a proper prefix of an enabled vocabulary phrase.
    func adjustStreamingVisibleText(
        _ visible: String,
        sessionID: UUID,
        isFinal: Bool,
        customWords: [CustomWord]
    ) -> String? {
        guard activeSessionID == sessionID, let surrounding = capturedContext else {
            return visible
        }
        if lockedOpeningAdjustment == nil, !visible.isEmpty {
            if !isFinal && DictationCursorFormatter.hasPendingVocabularyPhrasePrefix(
                for: visible,
                in: customWords
            ) {
                return nil
            }
            lockedOpeningAdjustment = DictationCursorFormatter.openingAdjustment(
                for: visible,
                surrounding: surrounding,
                customWords: customWords
            )
        }
        if let adjustment = lockedOpeningAdjustment {
            return DictationCursorFormatter.applyOpeningAdjustment(adjustment, to: visible)
        }
        return visible
    }

    func adjustHistoryText(
        _ cleaned: String,
        recognized: String,
        customWords: [CustomWord]
    ) -> String {
        guard !cleaned.isEmpty else { return cleaned }
        let trimmedRecognized = recognized.trimmingCharacters(in: .whitespacesAndNewlines)
        if DictationCursorFormatter.leadingWord(in: trimmedRecognized)
            .caseInsensitiveCompare(DictationCursorFormatter.leadingWord(in: cleaned)) == .orderedSame {
            if let caseAction = lockedOpeningAdjustment?.caseAction {
                return DictationCursorFormatter.applyCaseAction(caseAction, to: cleaned)
            }
        } else if let surrounding = capturedContext {
            let caseAction = DictationCursorFormatter.openingAdjustment(
                for: cleaned,
                surrounding: surrounding,
                customWords: customWords
            ).caseAction
            return DictationCursorFormatter.applyCaseAction(caseAction, to: cleaned)
        }
        return cleaned
    }
}
