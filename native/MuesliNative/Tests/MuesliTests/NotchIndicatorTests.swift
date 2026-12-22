import Foundation
import Testing
import SwiftUI
import MuesliCore
@testable import MuesliNativeApp

@Suite("Notch indicator geometry")
struct NotchIndicatorTests {
    @Test("repeated meeting notices each retain their dismissal deadline")
    @MainActor
    func repeatedMeetingNotice() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var dismissals: [DispatchWorkItem] = []
        let indicator = FloatingIndicatorController(
            configStore: ConfigStore(supportDirectory: directory),
            scheduleMeetingFeedbackDismissal: { _, item in dismissals.append(item) }
        )
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        indicator.presentsWindows = false
        indicator.setMeetingRecording(true, config: AppConfig())
        indicator.showWarning("Model preparation failed. Try again.")
        indicator.showWarning("Model preparation failed. Try again.")
        #expect(dismissals.count == 2)
        guard dismissals.count == 2 else { return }
        dismissals[0].perform()
        #expect(indicator.meetingFeedbackMessage == "Model preparation failed. Try again.")
        dismissals[1].perform()
        #expect(indicator.meetingFeedbackMessage == nil)
    }

    @MainActor
    private func makeNotch(pointerLocation: @escaping () -> NSPoint = { NSEvent.mouseLocation }) -> NotchIndicatorController {
        NotchIndicatorController(resolveGeometry: { screen in
            NotchIndicatorGeometry(cutout: CGRect(x: screen.frame.midX - 90,
                y: screen.frame.maxY - 32, width: 180, height: 32), wingWidth: 110)
        }, pointerLocation: pointerLocation)
    }

    @Test("overlap state retains the surviving activity and routes Finish and Cancel to dictation")
    @MainActor
    func dictationOverlap() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ConfigStore(supportDirectory: directory), notch = makeNotch()
        let indicator = FloatingIndicatorController(configStore: store, notchIndicator: notch)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        let config = AppConfig()
        indicator.presentsWindows = false
        var cancelled = 0, finished = 0, stoppedMeeting = 0
        var meetingPauses = 0, meetingDiscards = 0
        indicator.onCancelDictation = { cancelled += 1 }
        indicator.onStopToggleDictation = { finished += 1 }
        indicator.onStopMeeting = { stoppedMeeting += 1 }
        indicator.onToggleMeetingPause = { meetingPauses += 1 }
        indicator.onDiscardMeeting = { meetingDiscards += 1 }
        indicator.setMeetingRecording(true, config: config)
        indicator.showLoading("Owned warmup")
        #expect(indicator.meetingFeedbackMessage == "Owned warmup" && indicator.isShowingLoading)
        #expect(indicator.overlapMeetingStatus == "Meeting recording")
        indicator.cancelNotchActivity()
        #expect(meetingDiscards == 1 && cancelled == 0)
        indicator.hideLoading()
        #expect(indicator.meetingFeedbackMessage == nil && !indicator.isShowingLoading)
        #expect(indicator.state == .recording && indicator.overlapMeetingStatus == nil)
        indicator.toggleNotchMeetingPause()
        indicator.stopNotchMeeting()
        #expect(meetingPauses == 1 && stoppedMeeting == 1)
        for ending in ["end", "hide", "pause", "resume", "dictation", "meeting", "notice"] {
            indicator.setMeetingRecordingPaused(ending == "resume", config: config)
            indicator.pointerInteractionBegan()
            indicator.showLoading("First progress")
            indicator.showLoading("Latest progress")
            #expect(indicator.meetingFeedbackMessage == nil && !indicator.isShowingLoading,
                "Loading must remain deferred throughout a drag")
            switch ending {
            case "hide": indicator.hideLoading()
            case "pause": indicator.setMeetingRecordingPaused(true, config: config)
            case "resume": indicator.setMeetingRecordingPaused(false, config: config)
            case "dictation":
                indicator.setDictationState(.preparing, config: config)
                indicator.setDictationState(.idle, config: config)
            case "meeting":
                indicator.setMeetingRecording(false, config: config)
                indicator.setMeetingRecording(true, config: config)
            case "notice": indicator.showWarning("Newer notice")
            default: break
            }
            indicator.pointerInteractionEnded()
            #expect(indicator.meetingFeedbackMessage == (ending == "end" ? "Latest progress" : (ending == "notice" ? "Newer notice" : nil)))
            #expect(indicator.isShowingLoading == (ending == "end"))
            indicator.hideLoading()
        }
        indicator.setMeetingRecordingPaused(false, config: config)
        // No panel is created: exercise the production redraw decision with an
        // existing floating panel as input, separately from loading ownership.
        for loading in [false, true] {
            for paused in [true, false] {
                #expect(!indicator.shouldRefreshMeetingPausePresentation(paused: paused, hasPanel: true, config: config))
                if loading { indicator.showLoading("Preparing dictation") }
                else { indicator.showWarning("Try dictation again") }
                #expect(indicator.isShowingLoading == loading)
                #expect(!indicator.shouldRefreshMeetingPausePresentation(paused: !paused, hasPanel: true, config: config))
                #expect(indicator.shouldRefreshMeetingPausePresentation(paused: paused, hasPanel: true, config: config),
                    "A pause transition must redraw retired feedback on an existing floating panel")
                indicator.setMeetingRecordingPaused(paused, config: config)
                #expect(indicator.meetingFeedbackMessage == nil)
                #expect(!indicator.isShowingLoading, "Retired loading must not keep meeting hover controls disabled")
                #expect(!indicator.shouldRefreshMeetingPausePresentation(paused: paused, hasPanel: true, config: config))
            }
        }
        for takeover in [false, true] {
            indicator.showLoading("Preparing dictation")
            #expect(indicator.meetingFeedbackMessage != nil && indicator.isShowingLoading)
            if takeover { indicator.setDictationState(.preparing, config: config) }
            else { indicator.setMeetingRecording(false, config: config) }
            #expect(indicator.state == (takeover ? .preparing : .idle))
            #expect(indicator.meetingFeedbackMessage == nil && !indicator.isShowingLoading)
            indicator.setDictationState(.idle, config: config)
            indicator.setMeetingRecording(true, config: config)
        }
        indicator.setMeetingRecording(false, config: config)
        indicator.showLoading("Unrelated background loading")
        indicator.setDictationState(.idle, config: config)
        indicator.setMeetingRecording(false, config: config)
        #expect(indicator.meetingFeedbackMessage == nil && indicator.isShowingLoading)
        indicator.hideLoading()
        indicator.setMeetingRecording(true, config: config)
        for target: DictationState in [.idle, .recording] {
            indicator.setDictationState(.preparing, config: config)
            indicator.setPreparingWaveformWaiting(config: config)
            #expect(indicator.recordingWaveformMode == .waiting)
            indicator.setDictationState(.preparing, config: config)
            #expect(indicator.recordingWaveformMode == .waiting, "Same-state refresh preserves intentional waiting")
            for state: DictationState in [.preparing, .recording, .transcribing] {
                for paused in [false, true] {
                    for reason: BufferedDictationInsertionStopReason? in [nil, .cursorOwnershipLost, .transcriptionFailed] {
                        let text = FloatingIndicatorController.dictationOverlapText(state: state, insertionStopReason: reason)
                        let size = FloatingIndicatorController.dictationOverlapSize(for: text)
                        #expect(size.height == 28)
                        #expect(ceil(text.size().width) + 8 <= size.width - 116)
                        let label = MeetingOverlapTitleView(frame: NSRect(x: 8, y: 0, width: size.width - 116, height: size.height))
                        label.attributedText = text
                        let status = NSRect(x: size.width - 107, y: (size.height - 14) / 2, width: 14, height: 14)
                        #expect(label.frame.maxX <= status.minX, "Text must not overlap the meeting indicator")
                        #expect(label.frame.minY >= 0 && label.frame.maxY <= size.height, "Text must fit within the pill")
                        let bars = (0..<5).map { IndicatorWaveformDynamics.standingBarFrame(index: $0, amplitude: 1, bounds: CGRect(origin: .zero, size: size), overlapsMeeting: true) }
                        #expect(bars.allSatisfy { $0.minX >= status.maxX && $0.maxX <= size.width - 58 }, "Waveform must stay between the meeting status and finish control")
                        if state == .recording && reason == nil {
                            #expect(text.string.hasPrefix("Dictating"))
                            #expect(size.width * size.height < 220 * 40, "The overlap pill should remain compact")
                        }
                    }
                }
            }
            indicator.setDictationState(target, config: config)
            #expect(indicator.state == .recording && indicator.recordingWaveformMode == .level)
            indicator.setDictationState(.idle, config: config)
        }
        indicator.setMeetingRecordingPaused(true, config: config)
        for state: DictationState in [.preparing, .recording, .transcribing] {
            indicator.setDictationState(state, config: config)
            #expect(indicator.overlapMeetingStatus == "Meeting paused")
            notch.onCancel?()
            if state == .recording { notch.onStopRecording?() }
            indicator.stopNotchMeeting()
        }
        #expect(cancelled == 3 && finished == 1 && stoppedMeeting == 1)
        indicator.setDictationState(.idle, config: config)
        #expect(indicator.overlapMeetingStatus == nil)
        indicator.stopNotchMeeting()
        #expect(stoppedMeeting == 2)
        indicator.setDictationState(.recording, config: config)
        #expect(indicator.overlapMeetingStatus == "Meeting paused")
        indicator.setRecordingWaveformWaiting(config: config)
        indicator.setMeetingRecording(false, config: config)
        #expect(indicator.state == .recording && indicator.recordingWaveformMode == .level)
        #expect(indicator.overlapMeetingStatus == nil)
        let ordinary = CGRect(x: 0, y: 0, width: 76, height: 22)
        #expect(indicator.standingWaveformFrame(index: 0, amplitude: 0, bounds: ordinary) ==
            IndicatorWaveformDynamics.standingBarFrame(index: 0, amplitude: 0, bounds: ordinary))
        indicator.cancelNotchActivity()
        #expect(cancelled == 4)

        var transcriptVisible = true, geometry = "expanded"
        var effects: [String] = []
        var compactWrites: [() -> Void] = [], completions: [() -> Void] = []
        let applyGeometry: (Bool, @escaping () -> Void) -> Void = { animated, completion in
            let compact = { geometry = "compact"; effects.append("compact") }
            if animated { compactWrites.append(compact) } else { compact() }
            effects.append("layout")
            completions.append { effects.append("completion"); completion() }
        }
        let restore = { transcriptVisible = true; geometry = "expanded"; effects.append("restore") }
        for _ in 0..<2 {
            let restores = transcriptVisible
            transcriptVisible = false // The renderer normalizes expanded content before compact layout.
            effects.removeAll()
            FloatingIndicatorController.applyTransitionGeometry(restoresTranscript: restores, geometry: applyGeometry, restore: restore)
            #expect(transcriptVisible && geometry == "expanded", "Each refresh must restore before returning")
            #expect(effects == ["compact", "layout", "restore"])
            #expect(compactWrites.isEmpty, "Restoring refreshes cannot leave a deferred compact frame")
        }
        transcriptVisible = false
        geometry = "compact" // Collapse before ordinary animation completions are delivered.
        compactWrites.forEach { $0() }
        completions.forEach { $0() }
        #expect(!transcriptVisible && geometry == "compact", "A stale completion cannot reopen a collapsed transcript")
        compactWrites.removeAll()
        completions.removeAll()
        effects.removeAll()
        FloatingIndicatorController.applyTransitionGeometry(restoresTranscript: false, geometry: applyGeometry, restore: restore)
        #expect(effects == ["layout"] && compactWrites.count == 1 && completions.count == 1)
        compactWrites.forEach { $0() }
        completions.forEach { $0() }
        #expect(!transcriptVisible && geometry == "compact" && effects == ["layout", "compact", "completion"])
        compactWrites.removeAll()
        completions.removeAll()
        var reconciledGeometry: String?
        FloatingIndicatorController.applyTransitionGeometry(restoresTranscript: false, geometry: applyGeometry,
            restore: restore, onCompletion: { reconciledGeometry = geometry })
        #expect(reconciledGeometry == nil, "Reconciliation must wait for geometry completion")
        compactWrites.forEach { $0() }
        completions.forEach { $0() }
        #expect(reconciledGeometry == "compact")
    }

    @Test("meeting status draws an unclipped recording dot")
    @MainActor
    func meetingStatusDotRendering() throws {
        let view = MeetingOverlapStatusView(frame: NSRect(x: 0, y: 0, width: 14, height: 14))
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 14, pixelsHigh: 14,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
        #expect((bitmap.colorAt(x: 4, y: 7)?.alphaComponent ?? 0) > 0.5)
        #expect((bitmap.colorAt(x: 9, y: 7)?.alphaComponent ?? 0) > 0.5)
        #expect((bitmap.colorAt(x: 0, y: 7)?.alphaComponent ?? 1) == 0)
        #expect((bitmap.colorAt(x: 13, y: 7)?.alphaComponent ?? 1) == 0)
    }

    @Test("overlap text and recording dot render on the same center line")
    @MainActor
    func overlapTextAndDotAlignment() throws {
        for state: DictationState in [.recording, .transcribing] {
            let text = FloatingIndicatorController.dictationOverlapText(state: state, insertionStopReason: nil)
            let size = FloatingIndicatorController.dictationOverlapSize(for: text)
            let label = MeetingOverlapTitleView(frame: NSRect(x: 8, y: 0, width: size.width - 116, height: size.height))
            label.attributedText = text
            let status = MeetingOverlapStatusView(frame: NSRect(x: size.width - 107, y: 7, width: 14, height: 14))
            let scale: CGFloat = 2
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            context.cgContext.clear(CGRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh))
            context.cgContext.scaleBy(x: scale, y: scale)
            context.cgContext.saveGState()
            context.cgContext.translateBy(x: label.frame.minX, y: label.frame.minY)
            label.draw(label.bounds)
            context.cgContext.restoreGState()
            context.cgContext.saveGState()
            context.cgContext.translateBy(x: status.frame.minX, y: status.frame.minY)
            status.draw(status.bounds)
            context.cgContext.restoreGState()
            NSGraphicsContext.restoreGraphicsState()
            var textRows: [Int] = [], dotRows: [Int] = []
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    guard let color = bitmap.colorAt(x: x, y: y), color.alphaComponent > 0.5 else { continue }
                    if CGFloat(x) / scale < label.frame.maxX { textRows.append(y) }
                    if CGFloat(x) / scale >= status.frame.minX && CGFloat(x) / scale < status.frame.maxX { dotRows.append(y) }
                }
            }
            let textMin = try #require(textRows.min()), textMax = try #require(textRows.max())
            let dotMin = try #require(dotRows.min()), dotMax = try #require(dotRows.max())
            #expect(abs(CGFloat(textMin + textMax - dotMin - dotMax) / 2) <= 2 * scale,
                "Text and recording dot should share a visual center line")
        }
    }

    @Test("overlap control symbols move closer without shrinking their targets")
    @MainActor
    func overlapControlSymbolOffsets() throws {
        _ = NSApplication.shared
        let cell = FloatingIndicatorButtonCell()
        cell.image = try #require(NSImage(systemSymbolName: "stop.fill", accessibilityDescription: nil))
        cell.imagePosition = .imageOnly
        let bounds = NSRect(x: 0, y: 0, width: 28, height: 28)
        let original = cell.imageRect(forBounds: bounds)
        cell.imageHorizontalOffset = 3
        #expect(cell.imageRect(forBounds: bounds).midX == original.midX + 3)
        cell.imageHorizontalOffset = -3
        #expect(cell.imageRect(forBounds: bounds).midX == original.midX - 3)

        func renderedCenter(offset: CGFloat) throws -> CGFloat {
            let button = NSButton(frame: bounds)
            let renderedCell = FloatingIndicatorButtonCell()
            renderedCell.imageHorizontalOffset = offset
            button.cell = renderedCell
            button.title = ""
            button.imagePosition = .imageOnly
            button.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: nil)
            button.isBordered = false
            button.contentTintColor = .white
            let bitmap = try #require(button.bitmapImageRepForCachingDisplay(in: bounds))
            button.cacheDisplay(in: bounds, to: bitmap)
            var columns: [Int] = []
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 {
                    columns.append(x)
                }
            }
            let minimum = try #require(columns.min()), maximum = try #require(columns.max())
            return CGFloat(minimum + maximum) / 2
        }
        let left = try renderedCenter(offset: -3)
        let right = try renderedCenter(offset: 3)
        #expect(right > left, "The rendered icon should move inside the unchanged button target")
    }

    @Test("Quill processing labels the assistant, not the foreground app")
    @MainActor
    func quillHeaderDoesNotImpersonateProvider() throws {
        _ = NSApplication.shared
        _ = try #require(NSScreen.main)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let notch = makeNotch()
        let indicator = FloatingIndicatorController(configStore: makeTestConfigStore(supportDirectory: directory), notchIndicator: notch)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var config = AppConfig()
        config.indicatorAnchor = .custom
        indicator.updateInstructionApp(name: "ChatGPT", bundleID: "com.apple.finder")
        indicator.instructionMode = .quill
        indicator.isToggleDictation = true
        var stops = 0
        indicator.onStopToggleDictation = { stops += 1 }
        indicator.setState(.recording, config: config)
        #expect(indicator.notchInstruction == nil)
        notch.onStopRecording?()
        #expect(stops == 1)
        indicator.showQuilInstruction("A question", config: config)
        #expect(indicator.notchInstruction == "A question")
        #expect(notch.appName == "Quill")
        #expect(notch.appIcon == nil)
        indicator.updateInstructionApp(name: "Another app", bundleID: "com.apple.TextEdit")
        #expect(notch.appName == "Quill")
        #expect(notch.appIcon == nil)
    }

    @Test("Quill answers persist across idle callbacks and collapse, then yield to recording")
    @MainActor
    func quillResponseLifecycle() throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.main)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        let notch = makeNotch()
        let indicator = FloatingIndicatorController(configStore: store, notchIndicator: notch)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var config = AppConfig()
        config.indicatorAnchor = .custom
        indicator.showQuilInstruction("A question", config: config)
        let processingFrame = try #require(notch.screenFrame)
        #expect(notch.expandedPanelFrame != nil)
        // Complete directly from processing, before the controller's idle callback.
        indicator.showQuillAnswer("An answer", question: "A question", config: config, onDismiss: {}, onFollowUp: {})
        #expect(notch.screenFrame == processingFrame)
        indicator.setState(.idle, config: config)
        #expect(notch.quillAnswer == "An answer")
        #expect(notch.quillQuestion == "A question")
        #expect(try #require(notch.expandedPanelFrame).height < 180)
        #expect(notch.expandedPanelFrame != nil)
        #expect(notch.expandedPanelFrame?.width == notch.screenFrame?.width)
        #expect(notch.expandedPanelFrame?.minX == notch.screenFrame?.minX)
        notch.toggleInstructionExpansion()
        #expect(notch.expandedPanelFrame == nil)
        indicator.setState(.idle, config: config)
        indicator.showLoading("Late model preparation")
        indicator.hideLoading()
        #expect(notch.quillAnswer == "An answer")
        #expect(notch.refreshOutcomePlacement(on: screen))
        #expect(notch.expandedPanelFrame == nil)
        notch.toggleInstructionExpansion()
        #expect(notch.expandedPanelFrame != nil)
        indicator.instructionMode = .quill
        indicator.setState(.recording, config: config)
        #expect(notch.quillAnswer == nil)
        #expect(notch.isVisible)
    }

    @Test("Short Quill answers fit their content and long answers have a bounded viewport")
    @MainActor
    func answerSizing() {
        let short = QuillAssistantLayout.contentHeight(answer: "The capital of Azerbaijan is Baku.", question: nil, width: 420)
        let long = QuillAssistantLayout.contentHeight(answer: String(repeating: "A longer explanation with multiple paragraphs.\n\n", count: 40), question: nil, width: 420)
        if let path = ProcessInfo.processInfo.environment["MUESLI_QUILL_SNAPSHOT"] {
            let height = QuillAssistantLayout.height(contentHeight: short, maximumHeight: 420)
            let view = NSHostingView(rootView: QuillAssistantView(
                answer: "The capital of Azerbaijan is Baku.", question: nil,
                contentHeight: height - QuillAssistantLayout.chromeHeight, onFollowUp: {}, onDismiss: {}))
            view.frame = CGRect(x: 0, y: 0, width: 420, height: height)
            view.layoutSubtreeIfNeeded()
            if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
        }
        #expect(short > 0)
        #expect(QuillAssistantLayout.height(contentHeight: short, maximumHeight: 420) < 150)
        #expect(long > 420)
        #expect(QuillAssistantLayout.height(contentHeight: long, maximumHeight: 420) == 420)
    }

    @Test("Insertion-stop notice persists during recording and resets before the next session", arguments: [false, true], [false, true])
    @MainActor
    func cursorStopNoticeLifecycle(useNotch: Bool, decoderFailed: Bool) throws {
        _ = NSApplication.shared
        _ = try #require(NSScreen.main)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        let notch = makeNotch()
        let indicator = FloatingIndicatorController(configStore: store, notchIndicator: notch)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var config = AppConfig()
        if useNotch { config.indicatorAnchor = .notch }
        store.save(config)
        indicator.setToggleDictation(true, config: config)
        indicator.setCursorInsertionStopped(true, config: config)
        if decoderFailed {
            indicator.setLiveTranscriptionFailed(config: config)
            // Late cursor loss cannot hide the failure or promise a full result.
            indicator.setCursorInsertionStopped(true, config: config)
            #expect(indicator.insertionStopReason == .transcriptionFailed)
            #expect(indicator.insertionStoppedDetail.contains("available transcript"))
            #expect(indicator.insertionStoppedDetail.contains("recovery when you stop"))
            #expect(!indicator.insertionStoppedDetail.contains("final dictation"))
        } else {
            #expect(indicator.insertionStopReason == .cursorOwnershipLost)
        }
        indicator.setState(.recording, config: config)
        #expect(indicator.cursorInsertionStopped)
        #expect(notch.insertionStopReason == (useNotch ? indicator.insertionStopReason : nil))
        if useNotch {
            let bar = try #require(notch.screenFrame)
            let warning = try #require(notch.expandedPanelFrame)
            #expect(warning.minX == bar.minX && warning.width == bar.width)
            #expect(warning.maxY == bar.minY && warning.height > 0)
        }
        var stops = 0
        indicator.onStopToggleDictation = { stops += 1 }
        // The warning must not take ownership away from recording controls.
        indicator.handleClick()
        #expect(stops == 1)
        indicator.setState(.transcribing, config: config)
        #expect(!indicator.cursorInsertionStopped)
        #expect(notch.insertionStopReason == nil)
        #expect(notch.expandedPanelFrame == nil)
        indicator.setState(.idle, config: config)
        indicator.setToggleDictation(true, config: config)
        #expect(!indicator.cursorInsertionStopped)
    }

    @Test("Notch keeps its waveform from preparing through processing, like the pill")
    @MainActor
    func waveformPersistsAcrossDictation() async throws {
        _ = try #require(NSScreen.main)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        let notch = makeNotch()
        let indicator = FloatingIndicatorController(configStore: store, notchIndicator: notch)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var config = AppConfig()
        config.indicatorAnchor = .notch
        store.save(config)
        indicator.setDictationState(.preparing, config: config)
        #expect(notch.waveformActivity == .waiting)
        indicator.setDictationState(.recording, config: config)
        #expect(notch.waveformActivity == nil, "Recording draws live levels")
        indicator.setDictationState(.transcribing, config: config)
        #expect(notch.waveformActivity == .processing)
        indicator.setTranscribingTitle("Parsing command", config: config)
        #expect(notch.waveformActivity == nil, "Custom statuses keep the spinner")
        indicator.setDictationState(.idle, config: config)
        #expect(notch.waveformActivity == nil)
        // Dismissal dissolves, then releases the panel.
        for _ in 0..<100 where notch.isVisible { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!notch.isVisible)
        indicator.setDictationState(.recording, config: config)
        #expect(notch.isVisible, "A new activity is not hidden by the previous dissolve")
    }

    @Test("Idle feedback uses the selected notch and retains its message",
          arguments: [NotchStatus.loading, .warning, .success, .cursor, .copied, .hint, .nothingHeard])
    @MainActor
    func statusRouting(kind: NotchStatus) throws {
        _ = try #require(NSScreen.main)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        let notch = makeNotch()
        let indicator = FloatingIndicatorController(configStore: store, notchIndicator: notch)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var config = AppConfig()
        config.indicatorAnchor = .notch
        store.save(config)
        var message = "Preparing the selected model"
        switch kind {
        case .loading: indicator.showLoading(message)
        case .warning: indicator.showWarning(message)
        case .success: indicator.showSuccess(message)
        case .cursor: indicator.showComputerUseCursor(at: .zero, label: message)
        case .copied: indicator.showCopiedCard(text: message + "\nSecond line", recent: [(text: message, age: "Just now")])
        case .hint:
            indicator.showHoldHint(keyLabel: "Right ⌥")
            message = "Hold Right ⌥ while you speak"
        case .nothingHeard:
            indicator.setDictationState(.recording, config: config)
            indicator.showNothingHeard()
            // The controller's idle update keeps the words, as on the pill.
            indicator.setDictationState(.idle, config: config)
            message = "Didn't catch that"
        }
        #expect(notch.isVisible)
        #expect(notch.status == kind)
        #expect(notch.statusMessage == message)
        #expect(notch.expandedPanelFrame != nil)
        indicator.setState(.recording, config: config)
        #expect(notch.status == nil)
        indicator.hideLoading()
        indicator.hideComputerUseCursor()
        #expect(notch.isVisible)
    }

    @Test("Quill warmup and ready feedback stay in the notch with a floating dictation preference")
    @MainActor
    func quillPreparationFeedbackUsesNotch() throws {
        _ = try #require(NSScreen.main)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        let notch = makeNotch()
        let indicator = FloatingIndicatorController(configStore: store, notchIndicator: notch)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var config = AppConfig()
        config.indicatorAnchor = .custom
        store.save(config)
        indicator.showLoading("Preparing models… Mic off", preferNotch: true)
        #expect(notch.status == .loading)
        #expect(notch.isVisible)
        indicator.hideLoading(restoreIdlePresentation: false)
        #expect(!indicator.isShowingLoading)
        indicator.showSuccess("Ready to record", preferNotch: true)
        #expect(notch.status == .success)
        #expect(notch.isVisible)
        indicator.showWarning("Model preparation failed", preferNotch: true)
        #expect(notch.status == .warning)
        indicator.instructionMode = .quill
        indicator.setState(.preparing, config: config)
        #expect(notch.status == nil)
        #expect(notch.isVisible)
        indicator.setState(.recording, config: config)
        indicator.hideLoading(restoreIdlePresentation: false)
        #expect(notch.isVisible)
        #expect(store.load().indicatorAnchor == .custom)
    }

    @Test("Changing progress preserves collapsed disclosure", arguments: [NotchStatus.loading, .cursor])
    @MainActor
    func progressPreservesDisclosure(kind: NotchStatus) throws {
        let screen = try #require(NSScreen.main)
        let notch = makeNotch()
        defer { notch.hide() }
        #expect(notch.showStatus(on: screen, kind: kind, message: "10%"))
        notch.toggleInstructionExpansion()
        #expect(notch.expandedPanelFrame == nil)
        #expect(notch.showStatus(on: screen, kind: kind, message: "20%"))
        #expect(notch.expandedPanelFrame == nil)
        #expect(notch.statusMessage == "20%")
        #expect(notch.showStatus(on: screen, kind: .success, message: "Done", duration: 1))
        #expect(notch.expandedPanelFrame != nil)
    }

    @Test("Existing statuses transfer to the pill when notch geometry disappears",
          arguments: [NotchStatus.loading, .cursor, .warning, .success, .copied, .hint])
    @MainActor
    func statusDisplayFallback(kind: NotchStatus) throws {
        _ = try #require(NSScreen.main)
        var supported = true
        let notch = NotchIndicatorController(resolveGeometry: { screen in
            supported ? NotchIndicatorGeometry(cutout: CGRect(x: screen.frame.midX - 90,
                y: screen.frame.maxY - 32, width: 180, height: 32), wingWidth: 110) : nil
        })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        let indicator = FloatingIndicatorController(configStore: store, notchIndicator: notch)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var config = AppConfig()
        config.indicatorAnchor = .notch
        store.save(config)
        switch kind {
        case .loading: indicator.showLoading("Preparing")
        case .cursor: indicator.showComputerUseCursor(at: .zero, label: "Click")
        case .warning: indicator.showWarning("Notice")
        case .success: indicator.showSuccess("Done")
        case .copied: indicator.showCopiedCard(text: "Copied words", recent: [])
        case .hint: indicator.showHoldHint(keyLabel: "Right ⌥")
        case .nothingHeard: Issue.record("Covered by nothingHeardInNotch")
        }
        #expect(notch.isVisible)
        supported = false
        #expect(indicator.refreshNotchFeedbackPlacement())
        #expect(!notch.isVisible)
        if kind == .copied {
            // The pill's place belongs to the Copied card instead.
            #expect(indicator.isShowingCopiedCard)
        } else if kind == .hint {
            #expect(indicator.isShowingHoldHint)
        } else {
            #expect(indicator.currentFrame != nil)
        }
    }

    @Test("Didn't catch that holds in the notch for 1.5 s, then ends like any dictation")
    @MainActor
    func nothingHeardInNotch() async throws {
        _ = try #require(NSScreen.main)
        var supported = true
        let notch = NotchIndicatorController(resolveGeometry: { screen in
            supported ? NotchIndicatorGeometry(cutout: CGRect(x: screen.frame.midX - 90,
                y: screen.frame.maxY - 32, width: 180, height: 32), wingWidth: 110) : nil
        })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        let indicator = FloatingIndicatorController(configStore: store, notchIndicator: notch)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var config = AppConfig()
        config.indicatorAnchor = .notch
        store.save(config)
        indicator.setDictationState(.recording, config: config)
        indicator.showNothingHeard()
        indicator.setDictationState(.idle, config: config)
        #expect(notch.status == .nothingHeard)
        #expect(notch.statusMessage == FloatingIndicatorController.nothingHeardTitle)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(4))
        while indicator.isShowingNothingHeard, clock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(!indicator.isShowingNothingHeard)
        #expect(notch.status == nil)
        // Losing the notch mid-message ends the message instead of replaying it.
        indicator.setDictationState(.recording, config: config)
        indicator.showNothingHeard()
        supported = false
        #expect(indicator.refreshNotchFeedbackPlacement())
        #expect(!notch.isVisible)
        #expect(!indicator.isShowingNothingHeard)
    }

    @Test("A new dictation retires the Copied card at once and the pill returns after it")
    @MainActor
    func copiedCardYieldsToNewDictation() throws {
        _ = try #require(NSScreen.main)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        let notch = makeNotch()
        let indicator = FloatingIndicatorController(configStore: store, notchIndicator: notch)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var config = AppConfig()
        config.indicatorAnchor = .notch
        store.save(config)
        indicator.showCopiedCard(text: "Copied words", recent: [])
        #expect(notch.status == .copied)
        #expect(notch.statusMessage == "Copied words")
        indicator.setDictationState(.preparing, config: config)
        #expect(notch.status == nil)

        config.indicatorAnchor = .bottomCenter
        store.save(config)
        indicator.setDictationState(.idle, config: config)
        indicator.showCopiedCard(text: "Copied words", recent: [(text: "Copied words", age: "Just now")])
        #expect(indicator.isShowingCopiedCard)
        #expect(!notch.isVisible)
        indicator.setDictationState(.preparing, config: config)
        #expect(!indicator.isShowingCopiedCard)
    }

    @Test("Identical loading update rejects unsupported notch geometry")
    @MainActor
    func repeatedProgressFallback() throws {
        let screen = try #require(NSScreen.main)
        var supported = true
        let notch = NotchIndicatorController(resolveGeometry: { screen in
            supported ? NotchIndicatorGeometry(cutout: CGRect(x: screen.frame.midX - 90,
                y: screen.frame.maxY - 32, width: 180, height: 32), wingWidth: 110) : nil
        })
        defer { notch.hide() }
        #expect(notch.showStatus(on: screen, kind: .loading, message: "Preparing"))
        supported = false
        #expect(!notch.showStatus(on: screen, kind: .loading, message: "Preparing"))
        #expect(!notch.isVisible)
    }

    @Test("Progress reuses config and follows settings changes while idle UI is hidden")
    @MainActor
    func progressConfigurationCache() throws {
        _ = try #require(NSScreen.main)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .notch
        config.showFloatingIndicator = false
        var loads = 0
        let notch = makeNotch()
        let indicator = FloatingIndicatorController(configStore: store, notchIndicator: notch,
            loadFeedbackConfiguration: { loads += 1; return config })
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        indicator.showLoading("Preparing")
        for _ in 0..<10 { indicator.showLoading("Preparing") }
        indicator.showLoading("Downloading 50%")
        #expect(loads == 1)
        #expect(notch.isVisible)
        config.indicatorAnchor = .bottomCenter
        // This is the settings refresh entry point even when showFloatingIndicator is off.
        indicator.refreshMeetingTranscriptPreference(config: config)
        indicator.showLoading("Downloading 50%")
        #expect(!notch.isVisible)
        for _ in 0..<10 { indicator.showLoading("Downloading 50%") }
        #expect(loads == 1)
        config.indicatorAnchor = .notch
        indicator.refreshMeetingTranscriptPreference(config: config)
        indicator.showLoading("Downloading 50%")
        #expect(notch.isVisible)
        #expect(loads == 1)
    }

    @Test("Notices release loading ownership before external-display fallback", arguments: [true, false])
    @MainActor
    func noticeReleasesLoading(success: Bool) throws {
        _ = try #require(NSScreen.main)
        var supported = true
        let notch = NotchIndicatorController(resolveGeometry: { screen in
            supported ? NotchIndicatorGeometry(cutout: CGRect(x: screen.frame.midX - 90,
                y: screen.frame.maxY - 32, width: 180, height: 32), wingWidth: 110) : nil
        })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        let indicator = FloatingIndicatorController(configStore: store, notchIndicator: notch)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var config = AppConfig()
        config.indicatorAnchor = .notch
        store.save(config)
        indicator.showLoading("Preparing")
        #expect(indicator.isShowingLoading)
        if success { indicator.showSuccess("Done") } else { indicator.showWarning("Failed") }
        #expect(!indicator.isShowingLoading)
        supported = false
        #expect(indicator.refreshNotchFeedbackPlacement())
        let frame = indicator.currentFrame
        indicator.hideLoading()
        #expect(!indicator.isShowingLoading)
        #expect(indicator.currentFrame == frame)
        #expect(!notch.isVisible)
    }

    @Test("Late loading completion cannot hide a success notice")
    @MainActor
    func loadingCompletionPreservesNotice() throws {
        _ = try #require(NSScreen.main)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        let notch = makeNotch()
        let indicator = FloatingIndicatorController(configStore: store, notchIndicator: notch)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var config = AppConfig()
        config.indicatorAnchor = .notch
        store.save(config)
        indicator.showLoading("Preparing")
        indicator.showSuccess("Ready")
        indicator.hideLoading()
        indicator.refreshIcon()
        #expect(notch.status == .success)
        #expect(notch.statusMessage == "Ready")
    }

    @Test("Feedback falls back to the pill on displays without a notch")
    @MainActor
    func statusFallback() throws {
        _ = try #require(NSScreen.main)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        let notch = NotchIndicatorController(resolveGeometry: { _ in nil })
        let indicator = FloatingIndicatorController(configStore: store, notchIndicator: notch)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var config = AppConfig()
        config.indicatorAnchor = .notch
        store.save(config)
        indicator.showLoading("Preparing")
        #expect(!notch.isVisible)
        #expect(indicator.currentFrame != nil)
        indicator.hideLoading()
        indicator.showSuccess("Done")
        #expect(!notch.isVisible)
        #expect(indicator.currentFrame != nil)
    }

    @Test("Notice dismissal cannot hide a newer recording")
    @MainActor
    func statusDeadline() async throws {
        let screen = try #require(NSScreen.main)
        let notch = makeNotch()
        defer { notch.hide() }
        #expect(notch.showStatus(on: screen, kind: .warning, message: "Notice", duration: 0.05))
        #expect(notch.show(on: screen, title: "Recording", detail: "", recording: true,
            paused: false, meeting: false, handsFree: false, active: true, icon: NSImage(), accent: .red))
        try await Task.sleep(for: .milliseconds(150))
        #expect(notch.isVisible)
        #expect(notch.status == nil)
    }

    @Test("Dismissing transcript restores instructions and preference changes allow reopening")
    @MainActor
    func transcriptRestoresInstruction() throws {
        let screen = try #require(NSScreen.main)
        let notch = makeNotch()
        defer { notch.hide() }
        notch.meetingTranscriptEnabled = true
        _ = notch.show(on: screen, title: "Meeting", detail: "", recording: true,
            paused: false, meeting: true, handsFree: true, active: true, icon: NSImage(),
            accent: .red, instruction: "Review the current action")
        let instructionFrame = try #require(notch.expandedPanelFrame)
        notch.setMeetingTranscriptHovered(true)
        #expect(notch.meetingTranscriptFrame != nil)
        notch.dismissMeetingTranscript()
        #expect(notch.meetingTranscriptFrame == nil)
        #expect(notch.expandedPanelFrame == instructionFrame)
        notch.setMeetingTranscriptHovered(true)
        #expect(notch.meetingTranscriptFrame == nil)
        notch.meetingTranscriptEnabled = false
        notch.meetingTranscriptEnabled = true
        notch.setMeetingTranscriptHovered(true)
        #expect(notch.meetingTranscriptFrame != nil)
        notch.hide()
        #expect(notch.expandedPanelFrame == nil)
    }

    @Test("Moving into the transcript retains it; leaving both surfaces collapses it")
    @MainActor
    func meetingTranscriptPointerTransition() async throws {
        let screen = try #require(NSScreen.main)
        var pointer = NSPoint(x: -10000, y: -10000)
        let notch = makeNotch(pointerLocation: { pointer })
        defer { notch.hide() }
        notch.meetingTranscriptEnabled = true
        _ = notch.show(on: screen, title: "Meeting", detail: "", recording: true,
            paused: false, meeting: true, handsFree: true, active: true, icon: NSImage(), accent: .red)
        notch.setMeetingTranscriptHovered(true)
        let frame = try #require(notch.meetingTranscriptFrame)
        pointer = NSPoint(x: frame.midX, y: frame.midY)
        notch.setMeetingTranscriptHovered(false)
        try await Task.sleep(for: .milliseconds(300))
        #expect(notch.meetingTranscriptFrame == frame)
        pointer = NSPoint(x: -10000, y: -10000)
        notch.setMeetingTranscriptHovered(false)
        try await Task.sleep(for: .milliseconds(300))
        #expect(notch.meetingTranscriptFrame == nil)
        notch.setMeetingTranscriptHovered(true)
        #expect(notch.meetingTranscriptFrame != nil)
    }

    @Test("Meeting transcript expands beneath the notch and survives pause", arguments: [false, true])
    @MainActor
    func meetingTranscriptExpansion(paused: Bool) throws {
        let screen = try #require(NSScreen.main)
        let notch = makeNotch()
        defer { notch.hide() }
        notch.meetingTranscriptEnabled = true
        notch.updateMeetingTranscript(transcript: "You: A meeting row", partialYou: "Next", partialOthers: "")
        func show(_ paused: Bool) {
            _ = notch.show(on: screen, title: "Meeting", detail: "Meeting", recording: true,
                paused: paused, meeting: true, handsFree: true, active: true,
                icon: NSImage(), accent: .red)
        }
        show(paused)
        #expect(notch.meetingTranscriptFrame == nil)
        notch.setMeetingTranscriptHovered(true)
        let frame = try #require(notch.meetingTranscriptFrame)
        #expect(frame.size == FloatingMeetingTranscriptPlacement.panelSize)
        #expect(frame.maxY == screen.frame.maxY - 32)
        show(!paused)
        #expect(notch.meetingTranscriptFrame == frame)
        notch.meetingTranscriptEnabled = false
        #expect(notch.meetingTranscriptFrame == nil)
        notch.setMeetingTranscriptHovered(true)
        #expect(notch.meetingTranscriptFrame == nil)
        notch.meetingTranscriptEnabled = true
        notch.setMeetingTranscriptHovered(true)
        #expect(notch.meetingTranscriptFrame != nil)
        notch.hide()
        #expect(notch.meetingTranscriptFrame == nil)
    }

    @Test("Cursor feedback must not hide the active computer-use notch")
    @MainActor
    func cursorPreservesNotch() throws {
        _ = try #require(NSScreen.main)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let notch = makeNotch()
        let indicator = FloatingIndicatorController(configStore: makeTestConfigStore(supportDirectory: directory), notchIndicator: notch)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var config = AppConfig()
        config.indicatorAnchor = .notch
        indicator.setComputerUseCancellationAvailable(true)
        indicator.showComputerUseTranscript("Open Calendar", config: config)
        let frame = try #require(notch.screenFrame)
        indicator.showComputerUseCursor(at: CGPoint(x: 100, y: 100), label: "Calendar")
        #expect(notch.isVisible)
        #expect(notch.screenFrame == frame)
        indicator.hideComputerUseCursor()
        #expect(notch.isVisible)
    }

    @Test("Loading callbacks cannot retire an active notch", arguments: [DictationState.preparing, .recording, .transcribing])
    @MainActor
    func loadingPreservesNotch(state: DictationState) throws {
        _ = try #require(NSScreen.main)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        let notch = makeNotch()
        let indicator = FloatingIndicatorController(configStore: store, notchIndicator: notch)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var config = AppConfig()
        config.indicatorAnchor = .notch
        store.save(config)
        indicator.showLoading("Warming up")
        indicator.setState(state, config: config)
        #expect(notch.isVisible)
        indicator.hideLoading() // Completion from the loading task that preceded this session.
        #expect(notch.isVisible)
        var cancellations = 0
        indicator.onCancelDictation = { cancellations += 1 }
        indicator.cancelNotchActivity()
        #expect(cancellations == 1) // Preparing must not have been reset to idle.
        indicator.showLoading("Late loading progress")
        #expect(notch.isVisible)
        indicator.hideLoading()
        #expect(notch.isVisible)
        indicator.showComputerUseCursor(at: CGPoint(x: 100, y: 100), label: "Late cursor feedback")
        #expect(notch.isVisible)
        indicator.hideComputerUseCursor()
        #expect(notch.isVisible)
    }

    @Test("Hands-free recording recovers an off-screen notch or shows the floating controls")
    @MainActor
    func handsFreePresentationRecovery() async throws {
        _ = try #require(NSScreen.main)
        for recovers in [true, false] {
            var checks = 0
            var missingPanel: NSPanel?
            let notch = NotchIndicatorController(resolveGeometry: { screen in
                NotchIndicatorGeometry(cutout: CGRect(x: screen.frame.midX - 90,
                    y: screen.frame.maxY - 32, width: 180, height: 32), wingWidth: 78)
            }, isPanelOnScreen: { panel in
                #expect(panel.isVisible)
                defer { checks += 1 }
                if let missingPanel {
                    #expect(panel !== missingPanel)
                    #expect(!missingPanel.isVisible)
                    #expect(panel.frame == missingPanel.frame)
                    let onScreen = await NotchIndicatorController.windowServerShows(panel)
                    return recovers && panel !== missingPanel && onScreen
                }
                missingPanel = panel
                return false
            })
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            var fallback: InteractiveFloatingPanel?
            let indicator = FloatingIndicatorController(
                configStore: ConfigStore(supportDirectory: directory), notchIndicator: notch,
                makePanel: { frame in
                    let panel = InteractiveFloatingPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
                    fallback = panel
                    return panel
                })
            defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
            var config = AppConfig()
            config.indicatorAnchor = .notch
            config.showFloatingIndicator = false
            indicator.setToggleDictation(true, config: config)
            for _ in 0..<100 where checks < 2 || (!recovers && notch.isVisible) {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(checks == 2)
            #expect(notch.isVisible == recovers)
            #expect((fallback?.isVisible == true) == !recovers)
            #expect(indicator.state == .recording)
        }
    }

    @Test("Changing Spaces while a visibility query is pending checks the new desktop")
    @MainActor
    func recoveryAfterSpaceChange() async throws {
        _ = try #require(NSScreen.main)
        var previousQuery: CheckedContinuation<Bool, Never>?
        var queries = 0
        let notch = NotchIndicatorController(resolveGeometry: { screen in
            NotchIndicatorGeometry(cutout: CGRect(x: screen.frame.midX - 90,
                y: screen.frame.maxY - 32, width: 180, height: 32), wingWidth: 78)
        }, isPanelOnScreen: { _ in
            queries += 1
            if queries == 1 { return await withCheckedContinuation { previousQuery = $0 } }
            return false
        })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let indicator = FloatingIndicatorController(configStore: ConfigStore(supportDirectory: directory), notchIndicator: notch)
        defer {
            previousQuery?.resume(returning: true)
            indicator.close()
            try? FileManager.default.removeItem(at: directory)
        }
        var config = AppConfig()
        config.indicatorAnchor = .notch
        indicator.setToggleDictation(true, config: config)
        for _ in 0..<100 where previousQuery == nil { try await Task.sleep(for: .milliseconds(20)) }
        let stale = try #require(previousQuery)
        indicator.activeSpaceChanged()
        previousQuery = nil
        stale.resume(returning: true)
        for _ in 0..<100 where notch.isVisible { try await Task.sleep(for: .milliseconds(20)) }
        #expect(queries == 3)
        #expect(!notch.isVisible)
        #expect(indicator.state == .recording)
    }

    @Test("WindowServer lists the hands-free notch on the current desktop")
    @MainActor
    func handsFreeWindowServerVisibility() async throws {
        let screen = try #require(NSScreen.main)
        var observedOnScreen = false
        let notch = NotchIndicatorController(isPanelOnScreen: { panel in
            let visible = await NotchIndicatorController.windowServerShows(panel)
            observedOnScreen = visible
            return visible
        })
        defer { notch.hide() }
        #expect(notch.show(on: screen, title: "Listening", detail: "", recording: true,
            paused: false, meeting: false, handsFree: true, active: true, icon: NSImage(), accent: .systemBlue))
        for _ in 0..<100 where !observedOnScreen { try await Task.sleep(for: .milliseconds(20)) }
        #expect(observedOnScreen)
    }

    @Test("Crowded notch paints the muesli mark during silent dictation", arguments: [false, true])
    @MainActor
    func compactRecordingCue(handsFree: Bool) async throws {
        let screen = try #require(NSScreen.main)
        var recordingPanel: NSPanel?
        var powerReads = 0
        let notch = NotchIndicatorController(resolveGeometry: { screen in
            let cutout = CGRect(x: screen.frame.midX - 92, y: screen.frame.maxY - 32, width: 185, height: 32)
            let mic = CGRect(x: cutout.maxX + 34, y: cutout.minY, width: 56, height: 32)
            return NotchIndicatorGeometry(cutout: cutout, wingWidth: 78).clearingMenuBar([mic])
        }, isPanelOnScreen: { panel in recordingPanel = panel; return true })
        notch.powerProvider = { powerReads += 1; return -160 }
        defer { notch.hide() }
        #expect(notch.show(on: screen, title: "Listening", detail: "", recording: true,
            paused: false, meeting: false, handsFree: handsFree, active: true, icon: NSImage(), accent: .systemBlue))
        for _ in 0..<100 where recordingPanel == nil { try await Task.sleep(for: .milliseconds(20)) }
        for _ in 0..<100 where powerReads < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(powerReads >= 2)
        let view = try #require(recordingPanel?.contentView)
        view.layoutSubtreeIfNeeded()
        let wing = CGRect(x: 0, y: 0, width: 34, height: view.bounds.height)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: wing))
        view.cacheDisplay(in: wing, to: bitmap)
        var markPixels = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let rgb = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if rgb.redComponent > 0.65 && rgb.greenComponent > 0.65 && rgb.blueComponent > 0.65 {
                    markPixels += 1
                }
            }
        }
        #expect(markPixels > 50)

        #expect(notch.show(on: screen, title: "Listening", detail: "", recording: true,
            paused: false, meeting: false, handsFree: handsFree, active: true, icon: NSImage(),
            accent: .systemBlue, insertionStopReason: .transcriptionFailed))
        let bar = try #require(notch.screenFrame)
        let warning = try #require(notch.expandedPanelFrame)
        #expect(warning.minX == bar.minX && warning.maxX == bar.maxX)
        #expect(warning.maxY == bar.minY)
        notch.hide()
        #expect(notch.expandedPanelFrame == nil)
    }

    @Test("Stopping dictation retires a pending notch recovery")
    @MainActor
    func handsFreeRecoveryAfterStop() async throws {
        let screen = try #require(NSScreen.main)
        var verified = false
        var fellBack = false
        let notch = NotchIndicatorController(isPanelOnScreen: { _ in verified = true; return false })
        notch.onRecordingPanelUnavailable = { fellBack = true }
        defer { notch.hide() }
        #expect(notch.show(on: screen, title: "Listening", detail: "", recording: true,
            paused: false, meeting: false, handsFree: true, active: true, icon: NSImage(), accent: .systemBlue))
        notch.hide()
        try await Task.sleep(for: .milliseconds(400))
        #expect(!verified)
        #expect(!fellBack)
        #expect(!notch.isVisible)
    }

    @Test("Notch can recreate its content across repeated sessions")
    @MainActor
    func repeatedPresentation() throws {
        let screen = try #require(NSScreen.main)
        let notch = makeNotch()
        defer { notch.hide() }
        for _ in 0..<10 {
            #expect(notch.show(on: screen, title: "Listening", detail: "", recording: true,
                paused: false, meeting: false, handsFree: false, active: true, icon: NSImage(), accent: .systemBlue))
            #expect(notch.isVisible)
            #expect(notch.screenFrame?.height == 32)
            notch.hide()
            #expect(!notch.isVisible)
        }
    }

    @MainActor
    @Test("Placement refresh does not extend success dismissal")
    func outcomeDeadline() throws {
        let screen = try #require(NSScreen.main)
        var scheduled: [(TimeInterval, DispatchWorkItem)] = []
        let controller = NotchIndicatorController(resolveGeometry: { screen in
            NotchIndicatorGeometry(cutout: CGRect(x: screen.frame.midX - 90,
                y: screen.frame.maxY - 32, width: 180, height: 32), wingWidth: 110)
        }, scheduleOutcomeDismissal: { duration, work in scheduled.append((duration, work)) })
        defer { controller.hide() }
        #expect(controller.showOutcome(on: screen, outcome: .success,
            instruction: nil, message: "Done", icon: NSImage()))
        #expect(scheduled.count == 1)
        let original = try #require(scheduled.first)
        #expect(original.0 == NotchOutcome.success.duration)
        #expect(controller.refreshOutcomePlacement(on: screen))
        #expect(scheduled.count == 1)
        #expect(!original.1.isCancelled)
        #expect(controller.outcome == .success)
        original.1.perform()
        #expect(controller.outcome == nil)
        #expect(!controller.isVisible)
    }

    @MainActor
    @Test("Display refresh retains pending outcome, including non-notch fallback")
    func outcomeRefresh() throws {
        let screen = try #require(NSScreen.main)
        var supported = true
        let controller = NotchIndicatorController(resolveGeometry: { screen in
            supported ? NotchIndicatorGeometry(cutout: CGRect(x: screen.frame.midX - 90,
                y: screen.frame.maxY - 32, width: 180, height: 32), wingWidth: 110) : nil
        })
        defer { controller.hide() }
        #expect(controller.showOutcome(on: screen, outcome: .needsInput,
            instruction: "Open Calendar", message: "Please review", icon: NSImage()))
        #expect(controller.refreshOutcomePlacement(on: screen))
        #expect(controller.outcome == .needsInput)
        supported = false
        #expect(controller.refreshOutcomePlacement(on: screen))
        #expect(controller.outcome == .needsInput)
        #expect(controller.isVisible)
        #expect(controller.screenFrame?.midX == screen.visibleFrame.midX)
        #expect(controller.refreshOutcomePlacement(on: nil))
        #expect(controller.outcome == .needsInput)
        controller.hide()
        #expect(!controller.refreshOutcomePlacement(on: screen))
    }

    @Test("Outcome colors distinguish completion, attention, and failure")
    func outcomes() {
        #expect(NotchOutcome.computerUse(.done) == .success)
        #expect(NotchOutcome.computerUse(.needsConfirmation) == .needsInput)
        #expect(NotchOutcome.computerUse(.failed) == .failure)
        #expect(NotchOutcome.computerUse(.timedOut) == .failure)
        #expect(NotchOutcome.computerUse(.cancelled) == nil)
        #expect(NotchOutcome.quillFailure(QuilTransformationError.selectionChanged) == .needsInput)
        #expect(NotchOutcome.quillFailure(QuilTransformationError.accessibilityPermissionRequired) == .needsInput)
        #expect(NotchOutcome.quillFailure(QuilTransformationError.emptyResponse) == .failure)
        #expect(NotchOutcome.success.color == .systemGreen)
        #expect(NotchOutcome.needsInput.color == .systemYellow)
        let failureColor = NotchOutcome.failure.color.usingColorSpace(.sRGB)!
        #expect(failureColor.redComponent > failureColor.greenComponent)
        #expect(failureColor.redComponent > failureColor.blueComponent)
        let failureHex = (Int((failureColor.redComponent * 255).rounded()) << 16)
            | (Int((failureColor.greenComponent * 255).rounded()) << 8)
            | Int((failureColor.blueComponent * 255).rounded())
        #expect(MuesliContrast.ratio(0xFFFFFF, failureHex) >= 4.5)
        #expect(NotchOutcome.success.duration == 2)
        #expect(NotchOutcome.needsInput.duration == nil)
        #expect(NotchOutcome.failure.duration == 5)
    }

    @Test("Expanded instruction panel aligns with the centered bar on offset screens")
    func instructionPanelGeometry() {
        let geometry = NotchIndicatorGeometry(cutout: CGRect(x: 1500, y: 900, width: 180, height: 32), wingWidth: 110)
        let frame = geometry.instructionFrame(in: CGRect(x: 1000, y: 0, width: 1200, height: 900))
        #expect(frame.midX == geometry.frame().midX)
        #expect(frame.midX == geometry.cutout.midX)
        #expect(frame.maxY == geometry.cutout.minY)
        #expect(frame.width == 440)
        #expect(frame.height == 100)
        let progress = geometry.instructionFrame(in: CGRect(x: 1000, y: 0, width: 1200, height: 900), resultCount: 99)
        #expect(progress.height == 202)
        #expect(progress.maxY == geometry.cutout.minY)
        let narrow = CGRect(x: 1500, y: 0, width: 300, height: 900)
        #expect(geometry.instructionFrame(in: narrow).minX == narrow.minX)
        #expect(geometry.instructionFrame(in: narrow).maxX == narrow.maxX)
        #expect(geometry.expandedOriginX(width: 500, in: CGRect(x: 1000, y: 0, width: 1200, height: 900)) + 250 == geometry.frame().midX)
        let review = geometry.instructionFrame(in: CGRect(x: 1000, y: 0, width: 1200, height: 900), requiresReview: true)
        #expect(review.height == 180)
        #expect(review.maxY == geometry.cutout.minY)
    }

    @MainActor
    @Test("Compact tool responses are bounded, deduplicated, and cleared between commands")
    func toolResultLifecycle() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let indicator = FloatingIndicatorController(configStore: makeTestConfigStore(supportDirectory: directory))
        defer { indicator.close() }
        var config = AppConfig()
        config.showFloatingIndicator = false
        indicator.showComputerUseTranscript("Open Calendar", config: config)
        let observation = ComputerUseTraceEvent(kind: "observation", title: "Observation", body: "Raw screen state")
        indicator.recordComputerUseToolResult(observation, config: config)
        #expect(indicator.notchToolResults.isEmpty)
        for step in 1...4 {
            let event = ComputerUseTraceEvent(kind: "tool_result", title: "Tool result", body: "Full tool response", compactSummary: "Opened\n app \(step)", status: "executed", step: step)
            indicator.recordComputerUseToolResult(event, config: config)
            indicator.recordComputerUseToolResult(event, config: config)
        }
        #expect(indicator.notchToolResults.map(\.message) == ["Opened app 2", "Opened app 3", "Opened app 4"])
        indicator.setTranscribingTitle("Reading screen", config: config)
        #expect(indicator.notchToolResults.count == 3)
        let long = try #require(NotchToolResult(ComputerUseTraceEvent(kind: "tool_result", title: "Tool result", body: "Full tool response", compactSummary: String(repeating: "x", count: 300), status: "failed")))
        #expect(long.message.count == 180)
        #expect(long.message.hasSuffix("…"))
        #expect(long.failed)
        indicator.showComputerUseTranscript("Open Calendar", config: config)
        #expect(indicator.notchToolResults.isEmpty)
        indicator.recordComputerUseToolResult(ComputerUseTraceEvent(kind: "tool_result", title: "Tool result", body: "Full tool response", compactSummary: "Opened Calendar"), config: config)
        indicator.setState(.idle, config: config)
        #expect(indicator.notchToolResults.isEmpty)
        indicator.recordComputerUseToolResult(ComputerUseTraceEvent(kind: "tool_result", title: "Tool result", body: "Full tool response", compactSummary: "Late result"), config: config)
        #expect(indicator.notchToolResults.isEmpty)
    }

    @MainActor
    @Test("Live instruction survives status updates and clears at session end")
    func instructionLifecycle() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let indicator = FloatingIndicatorController(configStore: makeTestConfigStore(supportDirectory: directory))
        defer { indicator.close() }
        var config = AppConfig()
        config.showFloatingIndicator = false
        indicator.showQuilInstruction("Rewrite this paragraph", config: config)
        #expect(indicator.instructionMode == .quill)
        indicator.setTranscribingTitle("Applying changes", config: config)
        #expect(indicator.notchInstruction == "Rewrite this paragraph")
        indicator.setState(.idle, config: config)
        #expect(indicator.instructionMode == nil)
        #expect(indicator.notchInstruction == nil)
        indicator.showComputerUseTranscript("Open Calendar", config: config)
        indicator.setTranscribingTitle("Reading screen", config: config)
        #expect(indicator.instructionMode == .computerUse)
        #expect(indicator.notchInstruction == "Open Calendar")
        indicator.setState(.idle, config: config)
        #expect(indicator.notchInstruction == nil)
    }

    @Test("Compositor sweep offsets its endpoints to preserve a visible segment")
    func compositorSweepTiming() throws {
        let start = NotchCompletionTiming.sweep(keyPath: "strokeStart")
        let end = NotchCompletionTiming.sweep(keyPath: "strokeEnd")
        #expect(start.duration == 0.65)
        #expect(end.duration == 0.65)
        #expect(start.calculationMode == .linear)
        let startTimes = try #require(start.keyTimes)
        let endTimes = try #require(end.keyTimes)
        #expect(abs(startTimes[1].doubleValue - 0.35 / 1.35) < 0.0001)
        #expect(abs(endTimes[1].doubleValue - 1 / 1.35) < 0.0001)
        #expect((start.values as? [Int]) == [0, 0, 1])
        #expect((end.values as? [Int]) == [0, 1, 1])
    }

    @Test("Completion sweep draws visible pixels throughout interpolated animation", arguments: [0.1, 0.25, 0.5, 0.75, 0.9])
    func completionSweep(fraction: Double) throws {
        var shape = NotchCompletionOutline(progress: 0)
        // Interpolate actual production animatableData, not the constructor's
        // progress expression: this catches the original zero-length trim bug.
        shape.animatableData += (NotchCompletionOutline(progress: 1.35).animatableData - shape.animatableData) * fraction
        let bounds = CGRect(x: 0, y: 0, width: 412, height: 32)
        let path = shape.path(in: bounds)
        #expect(!path.isEmpty)
        #expect(bounds.contains(path.boundingRect))
        let context = try #require(CGContext(data: nil, width: 824, height: 64,
            bitsPerComponent: 8, bytesPerRow: 824 * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: 2, y: 2)
        context.setStrokeColor(CGColor(red: 1, green: 0.5, blue: 0, alpha: 1))
        context.setLineWidth(2)
        context.addPath(path.cgPath)
        context.strokePath()
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        let visiblePixels = (0..<(824 * 64)).filter { pixels[$0 * 4 + 3] > 0 }.count
        #expect(visiblePixels > 100)
    }

    @Test("Reduced motion completion uses a stationary full outline")
    func reducedMotionCompletion() {
        let bounds = CGRect(x: 0, y: 0, width: 412, height: 32)
        let start = NotchCompletionOutline(progress: 0, reduceMotion: true).path(in: bounds)
        let end = NotchCompletionOutline(progress: 1.35, reduceMotion: true).path(in: bounds)
        #expect(!start.isEmpty)
        #expect(start == end)
        #expect(bounds.contains(start.boundingRect))
    }

    @Test("Standing waveform preserves the floating pill envelope and smoothing")
    func sharedWaveformDynamics() {
        let expected: [CGFloat] = [0.6, 0.85, 1, 0.85, 0.6]
        for index in expected.indices {
            #expect(abs(IndicatorWaveformDynamics.standingWeight(index: index, count: 5) - expected[index]) < 0.0001)
        }
        #expect(IndicatorWaveformDynamics.standingWeight(index: 7, count: 15) == 1)
        #expect(IndicatorWaveformDynamics.smooth(1, previous: 0) == 0.48)
        #expect(IndicatorWaveformDynamics.smooth(0, previous: 1) == 0.52)
        #expect(IndicatorWaveformDynamics.smooth(0, previous: 0) == 0)
    }

    @Test("Waveform gates silence and keeps background noise understated")
    func waveformNoiseFloor() {
        for db: Float in [-160, -70, -50, -.infinity, .infinity, .nan] {
            #expect(NotchWaveformLevel.amplitude(decibels: db) == 0)
        }
        #expect(NotchWaveformLevel.amplitude(decibels: -40) < 0.12)
        #expect(NotchWaveformLevel.amplitude(decibels: -30) > 0.4)
        #expect(NotchWaveformLevel.amplitude(decibels: -20) == 1)
        #expect(NotchWaveformLevel.amplitude(decibels: 0) == 1)
    }

    @Test("Standing bars retain capsule dimensions with five or seven bars", arguments: [5, 7])
    func standingBarGeometry(count: Int) {
        let bounds = CGRect(x: 0, y: 0, width: 58, height: 20)
        let first = IndicatorWaveformDynamics.standingBarFrame(index: 0, count: count, amplitude: 0, bounds: bounds)
        let last = IndicatorWaveformDynamics.standingBarFrame(index: count - 1, count: count, amplitude: 1, bounds: bounds)
        #expect(first.width == 3)
        #expect(first.height == 3)
        #expect(last.height == 14)
        #expect(last.maxX - first.minX == CGFloat(count * 6 - 3))
        #expect((first.minX + last.maxX) / 2 == bounds.midX)
        #expect(first.midY == bounds.midY)
        #expect(last.midY == bounds.midY)
    }

    @Test("Seven standing bars stay inside narrow meeting and reduced-motion containers",
          arguments: [CGFloat(0), 1, 16, 27, 39, 42, 58])
    func constrainedStandingBars(width: CGFloat) {
        let bounds = CGRect(x: 10, y: 4, width: width, height: 20)
        for index in 0..<7 {
            let frame = IndicatorWaveformDynamics.standingBarFrame(
                index: index, count: 7, amplitude: 1, bounds: bounds)
            #expect(frame.minX >= bounds.minX - 0.0001)
            #expect(frame.maxX <= bounds.maxX + 0.0001)
            #expect(frame.minY >= bounds.minY)
            #expect(frame.maxY <= bounds.maxY)
            #expect(frame.width <= 3)
        }
    }

    @MainActor
    @Test("Notch cancel routes recording and processing to cancellation, never finish")
    func cancellationRouting() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let indicator = FloatingIndicatorController(configStore: makeTestConfigStore(supportDirectory: directory))
        defer { indicator.close() }
        var config = AppConfig()
        config.showFloatingIndicator = false
        var cancellations = 0
        var finishes = 0
        var discards = 0
        indicator.onCancelDictation = { cancellations += 1 }
        indicator.onStopToggleDictation = { finishes += 1 }
        indicator.onDiscardMeeting = { discards += 1 }
        indicator.cancelNotchActivity()
        #expect(cancellations == 0)
        for state: DictationState in [.preparing, .recording, .transcribing] {
            indicator.setState(state, config: config)
            indicator.cancelNotchActivity()
        }
        #expect(cancellations == 3)
        #expect(finishes == 0)
        indicator.setMeetingRecording(true, config: config)
        indicator.setState(.recording, config: config)
        indicator.cancelNotchActivity()
        #expect(discards == 1)
        #expect(cancellations == 3)
        indicator.setMeetingRecordingPaused(true, config: config)
        indicator.cancelNotchActivity()
        #expect(discards == 2)
        #expect(cancellations == 3 && finishes == 0)
    }

    @Test("Meeting notch handoff preserves live power and routes pause/stop without discard")
    @MainActor
    func meetingControlsAndSharedPower() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let indicator = FloatingIndicatorController(configStore: makeTestConfigStore(supportDirectory: directory))
        defer { indicator.close() }
        var config = AppConfig()
        config.showFloatingIndicator = false
        var pauses = 0
        var stops = 0
        var discards = 0
        indicator.onToggleMeetingPause = { pauses += 1 }
        indicator.onStopMeeting = { stops += 1 }
        indicator.onDiscardMeeting = { discards += 1 }
        indicator.toggleNotchMeetingPause()
        indicator.stopNotchMeeting()
        #expect(pauses == 0 && stops == 0)

        var power: Float = -45
        indicator.powerProvider = { power }
        indicator.setMeetingRecording(true, config: config)
        // Exercise the production surface handoff even on CI's non-notched display.
        indicator.prepareForNotchPresentation()
        #expect(indicator.powerProvider?() == -45)
        power = -22
        #expect(indicator.powerProvider?() == -22)
        indicator.toggleNotchMeetingPause()
        indicator.setMeetingRecordingPaused(true, config: config)
        indicator.prepareForNotchPresentation()
        indicator.toggleNotchMeetingPause()
        indicator.setMeetingRecordingPaused(false, config: config)
        indicator.prepareForNotchPresentation()
        #expect(indicator.powerProvider?() == -22)
        indicator.stopNotchMeeting()
        #expect(pauses == 2 && stops == 1 && discards == 0)
        indicator.setMeetingRecording(false, config: config)
        #expect(indicator.powerProvider == nil)
        indicator.stopNotchMeeting()
        #expect(stops == 1)
    }

    @Test("Notch is hidden until activity and has no idle hold")
    func activityTimeout() {
        var visibility = NotchActivityVisibility()
        let start = Date(timeIntervalSince1970: 100)
        let initiallyVisible = visibility.update(active: false, now: start)
        #expect(!initiallyVisible)
        let activeVisible = visibility.update(active: true, now: start)
        #expect(activeVisible)
        let ongoingVisible = visibility.update(active: true, now: start.addingTimeInterval(30))
        #expect(ongoingVisible)
        let justFinishedVisible = visibility.update(active: false, now: start.addingTimeInterval(31))
        #expect(justFinishedVisible)
        #expect(visibility.dismissAt == start.addingTimeInterval(31))
        let atDeadlineVisible = visibility.update(active: false, now: start.addingTimeInterval(31))
        #expect(!atDeadlineVisible)
        let restartedVisible = visibility.update(active: true, now: start.addingTimeInterval(37))
        #expect(restartedVisible)
        #expect(visibility.dismissAt == nil)
    }

    @Test("New activity cancels a pending idle deadline")
    func retrigger() {
        var visibility = NotchActivityVisibility()
        let now = Date()
        _ = visibility.update(active: true, now: now)
        _ = visibility.update(active: false, now: now)
        visibility.complete(now: now)
        #expect(visibility.dismissAt == now.addingTimeInterval(NotchCompletionTiming.duration))
        let retriggeredVisible = visibility.update(active: true, now: now.addingTimeInterval(2))
        #expect(retriggeredVisible)
        #expect(visibility.dismissAt == nil)
        let finishedVisible = visibility.update(active: false, now: now.addingTimeInterval(6))
        #expect(finishedVisible)
        #expect(visibility.dismissAt == now.addingTimeInterval(6))
    }

    @Test("Successful completion stays visible only for the outline animation")
    func completionLifetime() {
        var visibility = NotchActivityVisibility()
        let now = Date(timeIntervalSince1970: 100)
        _ = visibility.update(active: true, now: now)
        visibility.complete(now: now)
        #expect(visibility.dismissAt == nil)
        _ = visibility.update(active: false, now: now)
        visibility.complete(now: now)
        let duringPulse = visibility.update(active: false, now: now.addingTimeInterval(0.4))
        #expect(duringPulse)
        let afterPulse = visibility.update(active: false, now: now.addingTimeInterval(NotchCompletionTiming.duration))
        #expect(!afterPulse)
    }

    @Test("Notch preference survives configuration round-trip")
    func preference() throws {
        var config = AppConfig()
        config.indicatorAnchor = .notch
        let decoded = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
        #expect(decoded.indicatorAnchor == .notch)
    }

    @Test("External presentation is centered without a camera gap", arguments: [CGPoint.zero, CGPoint(x: -1920, y: 450)], [0.0, 24.0, 32.0])
    func externalGeometry(origin: CGPoint, menuHeight: Double) {
        let screen = CGRect(origin: origin, size: CGSize(width: 1920, height: 1080))
        let visible = CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: screen.height - menuHeight)
        let geometry = NotchIndicatorGeometry.presentation(screen: screen, visibleFrame: visible,
            topInset: 0, left: nil, right: nil)
        #expect(geometry.cutout.width == 0)
        #expect(geometry.frame().midX == screen.midX)
        #expect(geometry.frame().maxY == screen.maxY)
        #expect(geometry.frame().width == 220)
        #expect(geometry.frame().height >= 28)
        #expect(screen.contains(geometry.frame()))
        #expect(geometry.instructionFrame(in: visible).maxY == geometry.frame().minY)
    }

    @Test("Loading follows built-in and external displays without another progress callback")
    @MainActor
    func externalLoadingRoundTrip() throws {
        let screen = try #require(NSScreen.main)
        var physical = true
        let notch = NotchIndicatorController(resolveGeometry: { target in
            physical ? NotchIndicatorGeometry(cutout: CGRect(x: target.frame.midX - 90,
                y: target.frame.maxY - 32, width: 180, height: 32), wingWidth: 110)
                : NotchIndicatorGeometry.presentation(screen: target.frame, visibleFrame: target.visibleFrame,
                    topInset: 0, left: nil, right: nil)
        })
        defer { notch.hide() }
        #expect(notch.showStatus(on: screen, kind: .loading, message: "Preparing"))
        notch.toggleInstructionExpansion()
        physical = false
        #expect(notch.refreshOutcomePlacement(on: screen))
        #expect(notch.screenFrame?.width == 220)
        #expect(notch.screenFrame?.maxY == screen.frame.maxY)
        #expect(notch.expandedPanelFrame == nil)
        physical = true
        #expect(notch.refreshOutcomePlacement(on: screen))
        #expect(notch.screenFrame?.width == 336)
        #expect(notch.status == .loading)
        #expect(notch.statusMessage == "Preparing")
        #expect(notch.expandedPanelFrame == nil)
    }

    @Test("No notch is inferred from processor or menu bar height")
    func unsupportedDisplay() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        #expect(NotchIndicatorGeometry.resolve(screen: screen, topInset: 0, left: nil, right: nil) == nil)
        #expect(NotchIndicatorGeometry.resolve(screen: screen, topInset: 32, left: nil, right: nil) == nil)
    }

    @Test("Camera stays aligned while the right edge leaves menu-bar clearance", arguments: [CGPoint.zero, CGPoint(x: -1800, y: 300)])
    func geometry(origin: CGPoint) throws {
        let screen = CGRect(origin: origin, size: CGSize(width: 1512, height: 982))
        let left = CGRect(x: screen.minX, y: screen.maxY - 32, width: 660, height: 32)
        let right = CGRect(x: screen.minX + 852, y: screen.maxY - 32, width: 660, height: 32)
        let geometry = try #require(NotchIndicatorGeometry.resolve(screen: screen, topInset: 32, left: left, right: right))
        #expect(geometry.cutout.width == 192)
        #expect(geometry.frame().maxY == screen.maxY)
        #expect(geometry.frame().height == 32)
        #expect(geometry.frame().minY == geometry.cutout.minY)
        #expect(screen.contains(geometry.frame()))
        #expect(geometry.frame().midX == geometry.cutout.midX)
        #expect(geometry.frame().minX + geometry.leftWingWidth == left.maxX)
        #expect(geometry.frame().maxX - geometry.rightWingWidth == right.minX)
        let mic = CGRect(x: right.minX + 34, y: screen.maxY - 33, width: 56, height: 33)
        let compact = geometry.clearingMenuBar([mic]).frame()
        #expect(compact.minX == geometry.frame().minX)
        #expect(compact.maxY == screen.maxY)
        #expect(compact.minY == geometry.cutout.minY)
        #expect(geometry.clearingMenuBar([mic]).hasRoomForRecordingControls)
        #expect(!geometry.clearingMenuBar([mic.offsetBy(dx: -33, dy: 0)]).hasRoomForRecordingControls)
        #expect(compact.maxX == mic.minX)
        #expect(!compact.intersects(mic))
        #expect(geometry.clearingMenuBar([mic]).cutout == geometry.cutout)
        #expect(geometry.clearingMenuBar([mic.offsetBy(dx: 100, dy: 0)]) == geometry)
        let previousRightEdge = geometry.cutout.maxX + 110
        #expect(previousRightEdge - geometry.frame().maxX >= 32)
    }

    @Test("Overlapping auxiliary areas cannot create a notch")
    func malformedGeometry() {
        #expect(NotchIndicatorGeometry.resolve(screen: CGRect(x: 0, y: 0, width: 1440, height: 900),
            topInset: 32, left: CGRect(x: 0, y: 868, width: 800, height: 32),
            right: CGRect(x: 700, y: 868, width: 740, height: 32)) == nil)
    }

    @Test("Notch dictation controls follow the trigger: none while held, cancel and finish hands-free")
    func notchControlsFollowTrigger() {
        #expect(NotchIndicatorView.dictationControls(handsFree: false, recording: true, meeting: false) == [])
        #expect(NotchIndicatorView.dictationControls(handsFree: true, recording: true, meeting: false) == [.cancel, .finish])
        #expect(NotchIndicatorView.dictationControls(handsFree: true, recording: false, meeting: false) == [])
        // Meetings keep their own pause and stop controls.
        #expect(NotchIndicatorView.dictationControls(handsFree: true, recording: true, meeting: true) == [])
    }

    @Test("Only plain dictation drops the notch's words, exactly while the pill draws its plain look")
    @MainActor
    func notchPlainDictationFollowsPill() throws {
        _ = NSApplication.shared
        _ = try #require(NSScreen.main)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        let notch = makeNotch()
        let indicator = FloatingIndicatorController(configStore: store, notchIndicator: notch)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var config = AppConfig()
        config.indicatorAnchor = .notch
        store.save(config)

        indicator.setDictationState(.preparing, config: config)
        #expect(notch.plainDictation)
        indicator.setDictationState(.recording, config: config)
        #expect(notch.plainDictation)
        indicator.setDictationState(.transcribing, config: config)
        #expect(notch.plainDictation, "Compact transcribing keeps the wordless dots")
        indicator.setTranscribingTitle("Parsing command", config: config)
        #expect(!notch.plainDictation, "A custom status keeps its label, like the pill")
        indicator.setDictationState(.idle, config: config)
        notch.hide()

        indicator.setDictationState(.recording, config: config)
        #expect(notch.plainDictation)
        indicator.setDictationState(.idle, config: config)
        #expect(notch.plainDictation, "A finished plain session dissolves as it looked")
        notch.hide()
        #expect(!notch.plainDictation)

        indicator.setToggleDictation(true, config: config)
        #expect(notch.plainDictation)
        indicator.setCursorInsertionStopped(true, config: config)
        #expect(!notch.plainDictation, "An insertion stop keeps today's labelled controls, like the pill")
        indicator.setToggleDictation(false, config: config)
        notch.hide()

        for mode in [FloatingIndicatorController.InstructionMode.quill, .computerUse] {
            indicator.instructionMode = mode
            indicator.setState(.recording, config: config)
            #expect(!notch.plainDictation)
            indicator.setState(.idle, config: config)
            notch.hide()
        }

        indicator.setMeetingRecording(true, config: config)
        indicator.setState(.recording, config: config)
        #expect(!notch.plainDictation)
        indicator.setDictationState(.recording, config: config)
        #expect(!notch.plainDictation, "Dictation over a meeting keeps its labels")
    }

    @Test("Plain dictation notch draws seven voice dots that turn blue only while it hears speech")
    @MainActor
    func notchVoiceDots() {
        var power: Float = -160
        let view = NotchWaveformView(frame: CGRect(x: 0, y: 0, width: 66, height: 20))
        func dots() -> [CALayer] { (view.layer?.sublayers ?? []).filter { !$0.isHidden } }
        func isVoiceBlue(_ layer: CALayer) -> Bool {
            guard let color = layer.backgroundColor.flatMap({ NSColor(cgColor: $0)?.usingColorSpace(.sRGB) }) else { return false }
            return abs(color.redComponent - 0x89 / 255.0) < 0.02 && abs(color.greenComponent - 0xb4 / 255.0) < 0.02
                && abs(color.blueComponent - 0xfa / 255.0) < 0.02
        }
        func isWhite(_ layer: CALayer) -> Bool {
            guard let color = layer.backgroundColor.flatMap({ NSColor(cgColor: $0)?.usingColorSpace(.sRGB) }) else { return false }
            return color.redComponent > 0.99 && color.greenComponent > 0.99 && color.blueComponent > 0.99
        }
        view.configure(power: { power }, scrolling: false, reduceMotion: false, accent: .systemRed, voiceDots: true)
        view.tick()
        var drawn = dots()
        #expect(drawn.count == 7)
        for dot in drawn {
            #expect(dot.frame.width == 2.5)
            #expect(dot.frame.height == 2.5)
            #expect(abs(Double(dot.opacity) - 0.35) < 0.001)
            #expect(isWhite(dot), "Silence stays grey, never the recording accent")
        }
        #expect(drawn[1].frame.minX - drawn[0].frame.maxX == 2.5)
        #expect((drawn[0].frame.minX + drawn[6].frame.maxX) / 2 == 33)

        // -50 dB is speech to the pill; the notch must agree on the same event.
        power = -50
        for _ in 0..<30 { view.tick() }
        drawn = dots()
        #expect(drawn.allSatisfy(isVoiceBlue))
        #expect(drawn.allSatisfy { $0.frame.height > 2.5 && $0.opacity > 0.95 })
        power = 0
        for _ in 0..<30 { view.tick() }
        #expect(dots()[3].frame.height > 13.5)
        power = -160
        for _ in 0..<40 { view.tick() }
        drawn = dots()
        #expect(drawn.allSatisfy { isWhite($0) && abs($0.frame.height - 2.5) < 0.01 })

        // The finish control's room is left clear: dots glide, and snap under Reduce Motion.
        view.configure(power: { power }, scrolling: false, reduceMotion: false, accent: .systemRed,
                       voiceDots: true, trailingInset: 24)
        view.tick()
        var centre = (dots()[0].frame.minX + dots()[6].frame.maxX) / 2
        #expect(centre < 33 && centre > 21)
        for _ in 0..<40 { view.tick() }
        centre = (dots()[0].frame.minX + dots()[6].frame.maxX) / 2
        #expect(abs(centre - 21) < 0.01)
        view.configure(power: { power }, scrolling: false, reduceMotion: true, accent: .systemRed,
                       voiceDots: true, trailingInset: 0)
        view.tick()
        #expect((dots()[0].frame.minX + dots()[6].frame.maxX) / 2 == 33)

        // Waiting never grows a dot; Reduce Motion holds the breath and the shimmer still.
        view.configure(power: { power }, scrolling: false, reduceMotion: false, accent: .systemRed,
                       activity: .waiting, voiceDots: true)
        for _ in 0..<20 { view.tick() }
        #expect(dots().allSatisfy { $0.frame.height == 2.5 && $0.opacity >= 0.2 && $0.opacity <= 0.5 && isWhite($0) })
        view.configure(power: { power }, scrolling: false, reduceMotion: true, accent: .systemRed,
                       activity: .processing, voiceDots: true)
        for _ in 0..<40 { view.tick() }
        let held = dots()
        #expect(held.count == 7)
        #expect(held.allSatisfy { abs($0.frame.height - held[0].frame.height) < 0.001 && isWhite($0) })
        #expect(held.allSatisfy { abs($0.opacity - held[0].opacity) < 0.001 })
    }

    @Test("Under Reduce Motion the notch's dots and bars land on their targets on the first tick")
    @MainActor
    func notchHonorsReduceMotion() {
        typealias D = IndicatorWaveformDynamics
        func shown(_ view: NotchWaveformView) -> [CALayer] { (view.layer?.sublayers ?? []).filter { !$0.isHidden } }

        // Voice dots: loud live dots, then processing holds the still shimmer at once.
        let dots = NotchWaveformView(frame: CGRect(x: 0, y: 0, width: 66, height: 20))
        dots.configure(power: { 0 }, scrolling: false, reduceMotion: true, accent: .systemRed, voiceDots: true)
        for _ in 0..<5 { dots.tick() }
        #expect(shown(dots).contains { $0.frame.height > 5 })
        dots.configure(power: { 0 }, scrolling: false, reduceMotion: true, accent: .systemRed,
                       activity: .processing, voiceDots: true)
        dots.tick()
        #expect(shown(dots).count == NotchWaveformView.voiceDotCount)
        for (index, dot) in shown(dots).enumerated() {
            let shimmer = D.shimmerDot(index: index, count: NotchWaveformView.voiceDotCount, elapsed: 0, reduceMotion: true)
            #expect(abs(dot.frame.height - shimmer.height) < 1e-6, "dot \(index) height \(dot.frame.height)")
            #expect(abs(CGFloat(dot.opacity) - shimmer.opacity) < 1e-4, "dot \(index) opacity \(dot.opacity)")
        }

        // Synthetic bars: waiting bars stand at their held height and opacity at once.
        let bars = NotchWaveformView(frame: CGRect(x: 0, y: 0, width: 58, height: 20))
        bars.configure(power: { -160 }, scrolling: false, reduceMotion: true, accent: .systemRed, activity: .waiting)
        bars.tick()
        let drawn = shown(bars)
        #expect(drawn.count == 7)
        for (index, bar) in drawn.enumerated() {
            let target = D.syntheticBar(.waiting, index: index, count: 7, elapsed: 0, reduceMotion: true)
            let frame = D.standingBarFrame(index: index, count: 7, amplitude: target.amplitude, bounds: bars.bounds)
            #expect(abs(bar.frame.height - frame.height) < 1e-6, "bar \(index) height \(bar.frame.height)")
            #expect(abs(CGFloat(bar.opacity) - target.opacity) < 1e-4, "bar \(index) opacity \(bar.opacity)")
        }
    }

    @Test("Narrow notch containers draw fewer dots instead of clipping them",
          arguments: [CGFloat(9), 21, 32.5, 48])
    @MainActor
    func notchVoiceDotsFitTheirContainer(width: CGFloat) {
        let view = NotchWaveformView(frame: CGRect(x: 0, y: 0, width: width, height: 18))
        view.configure(power: { 0 }, scrolling: true, reduceMotion: false, accent: .systemRed, voiceDots: true)
        for _ in 0..<10 { view.tick() }
        let drawn = (view.layer?.sublayers ?? []).filter { !$0.isHidden }
        #expect(drawn.count == min(7, Int((width + 2.5) / 5)))
        for dot in drawn {
            #expect(dot.frame.width == 2.5)
            #expect(dot.frame.minX >= 0 && dot.frame.maxX <= width + 0.0001)
        }
    }

    @Test("Plain notch shows the mark without words; hands-free adds cancel and finish")
    @MainActor
    func plainNotchLayout() async throws {
        let screen = try #require(NSScreen.main)
        var recordingPanel: NSPanel?
        let notch = NotchIndicatorController(resolveGeometry: { screen in
            NotchIndicatorGeometry(cutout: CGRect(x: screen.frame.midX - 92, y: screen.frame.maxY - 32,
                                                  width: 185, height: 32), wingWidth: 78)
        }, isPanelOnScreen: { panel in recordingPanel = panel; return true })
        notch.powerProvider = { -160 }
        defer { notch.hide() }

        // Bright pixels: text, glyphs and the finish disc. Silent dots (white at 0.35) and the edge stay below.
        func render(plain: Bool, handsFree: Bool) async throws -> (CGRect) -> Int {
            notch.hide()
            recordingPanel = nil
            #expect(notch.show(on: screen, title: "Listening", detail: "", recording: true, paused: false,
                meeting: false, handsFree: handsFree, active: true, icon: NSImage(), accent: .systemBlue,
                plainDictation: plain))
            for _ in 0..<100 where recordingPanel == nil { try await Task.sleep(for: .milliseconds(20)) }
            let view = try #require(recordingPanel?.contentView)
            view.layoutSubtreeIfNeeded()
            return { rect in
                guard let bitmap = view.bitmapImageRepForCachingDisplay(in: rect) else { return -1 }
                view.cacheDisplay(in: rect, to: bitmap)
                var count = 0
                for y in 0..<bitmap.pixelsHigh {
                    for x in 0..<bitmap.pixelsWide {
                        guard let rgb = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        if rgb.redComponent > 0.65 && rgb.greenComponent > 0.65 && rgb.blueComponent > 0.65 { count += 1 }
                    }
                }
                return count
            }
        }
        let height: CGFloat = 32
        let leftWing = CGRect(x: 0, y: 0, width: 78, height: height)
        let cancelSlot = CGRect(x: 0, y: 0, width: 32, height: height)
        let markSlot = CGRect(x: 32, y: 0, width: 46, height: height)
        let finishSlot = CGRect(x: 341 - 32, y: 0, width: 32, height: height)

        let today = try await render(plain: false, handsFree: false)
        #expect(today(leftWing) > 0, "Other activity keeps its title")
        let held = try await render(plain: true, handsFree: false)
        #expect(held(leftWing) == 0, "Plain dictation shows no words")
        #expect(held(finishSlot) == 0, "Held dictation has no controls")
        let handsFree = try await render(plain: true, handsFree: true)
        #expect(handsFree(cancelSlot) > 0)
        #expect(handsFree(markSlot) == 0)
        #expect(handsFree(finishSlot) > 20)
    }

    /// Clicks every point of a row across both wings of a plain dictation notch
    /// and records which control answers: "H" Home, "C" cancel, "F" finish.
    @MainActor
    private func plainNotchClickRows(handsFree: Bool, wing: CGFloat = 78,
                                     clicksLeftWing: Bool = true) async throws -> (rows: [[Character]], width: Int) {
        let screen = try #require(NSScreen.main)
        var recordingPanel: NSPanel?
        let notch = NotchIndicatorController(resolveGeometry: { screen in
            NotchIndicatorGeometry(cutout: CGRect(x: screen.frame.midX - 92, y: screen.frame.maxY - 32,
                                                  width: 185, height: 32), wingWidth: wing)
        }, isPanelOnScreen: { panel in recordingPanel = panel; return true })
        notch.powerProvider = { -160 }
        defer { notch.hide() }
        var answered: Character?
        notch.onOpenHome = { answered = "H" }
        notch.onCancel = { answered = "C" }
        notch.onStopRecording = { answered = "F" }
        #expect(notch.show(on: screen, title: "Listening", detail: "", recording: true, paused: false,
            meeting: false, handsFree: handsFree, active: true, icon: NSImage(), accent: .systemBlue,
            plainDictation: true))
        for _ in 0..<100 where recordingPanel == nil { try await Task.sleep(for: .milliseconds(20)) }
        let panel = try #require(recordingPanel)
        panel.contentView?.layoutSubtreeIfNeeded()
        let width = Int(panel.frame.width), height = panel.frame.height
        var rows: [[Character]] = []
        // Top edge, middle and bottom edge of the 32 pt notch.
        for y in [height - 0.5, height / 2, 0.5] {
            var row: [Character] = []
            for x in 0..<width {
                answered = nil
                // A crowded left wing is a menu: clicking it would start menu tracking.
                if (clicksLeftWing && x < Int(wing) + 2) || x >= width - Int(wing) - 2 {
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        panel.sendEvent(try #require(NSEvent.mouseEvent(
                            with: type, location: NSPoint(x: CGFloat(x) + 0.5, y: y), modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                            context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
                    }
                }
                row.append(answered ?? ".")
            }
            rows.append(row)
        }
        return (rows, width)
    }

    @Test("Plain notch targets: 28 pt controls, no overlap, the mark and finish check stay put",
          arguments: [(CGFloat(185), CGFloat(78), CGFloat(32)), (185, 78, 37), (185, 78, 28), (0, 110, 28)])
    func plainNotchTargetGeometry(cutoutWidth: CGFloat, wing: CGFloat, height: CGFloat) {
        let geometry = NotchIndicatorGeometry(cutout: CGRect(x: 400, y: 900, width: cutoutWidth, height: height),
                                              wingWidth: wing)
        let wingWidth = geometry.leftWingWidth
        let mark = CGRect(x: wingWidth / 2 - 8, y: 0, width: 16, height: height)
        let held = NotchIndicatorView.plainTargets(in: geometry, showsCancel: false)
        #expect(held.home == CGRect(x: 7, y: 0, width: wingWidth - 14, height: height), "Held Home is unchanged")
        let handsFree = NotchIndicatorView.plainTargets(in: geometry, showsCancel: true)
        for target in [handsFree.cancel, handsFree.finish] {
            #expect(target.width >= 28 && target.height >= 28 && target.height >= height)
            #expect(target.minX >= 0 && target.maxX <= wingWidth)
        }
        #expect(!handsFree.home.intersects(handsFree.cancel))
        #expect(handsFree.home.minX == handsFree.cancel.maxX, "No dead gap between cancel and Home")
        #expect(handsFree.home.width >= 28)
        for home in [held.home, handsFree.home] {
            #expect(home.contains(mark.insetBy(dx: 0, dy: 0.5)), "The mark sits inside Home's target")
        }
        // The finish check keeps its centre 16 pt from the outer edge; cancel now mirrors it.
        #expect(handsFree.finish.midX == geometry.rightWingWidth - 16)
        #expect(handsFree.cancel.midX == 16)
    }

    @Test("Hands-free cancel and finish answer in their own 28 pt targets, apart from Home")
    @MainActor
    func plainNotchControlTargets() async throws {
        func columns(_ rows: [[Character]], _ control: Character) -> [Set<Int>] {
            rows.map { row in Set(row.indices.filter { row[$0] == control }) }
        }
        func isRun(_ set: Set<Int>) -> Bool { set.isEmpty || set.max()! - set.min()! + 1 == set.count }

        let handsFree = try await plainNotchClickRows(handsFree: true)
        let cancel = columns(handsFree.rows, "C"), finish = columns(handsFree.rows, "F")
        let home = columns(handsFree.rows, "H")
        for row in 0..<3 {
            #expect(cancel[row].count >= 28 && isRun(cancel[row]), "row \(row): cancel answers \(cancel[row].sorted())")
            #expect(finish[row].count >= 28 && isRun(finish[row]), "row \(row): finish answers \(finish[row].sorted())")
            #expect(home[row].count >= 28 && isRun(home[row]), "row \(row): Home answers \(home[row].sorted())")
            #expect((cancel[row].max() ?? 0) < 78 && (finish[row].min() ?? .max) >= handsFree.width - 78)
        }
        // Every row agrees, so neither control sits on top of Home's target.
        #expect(Set(cancel).count == 1 && Set(finish).count == 1 && Set(home).count == 1)
        #expect(cancel[0].isDisjoint(with: home[0]))

        // A crowded notch gives finish the whole right wing it has to itself.
        let crowded = try await plainNotchClickRows(handsFree: true, wing: 60, clicksLeftWing: false)
        for row in crowded.rows {
            #expect(Set(row.indices.filter { row[$0] == "F" }) == Set((crowded.width - 60)..<crowded.width))
        }

        // Held dictation keeps Home where it was and draws no controls.
        let held = try await plainNotchClickRows(handsFree: false)
        for row in held.rows {
            #expect(!row.contains("C") && !row.contains("F"))
            #expect(Set(row.indices.filter { row[$0] == "H" }) == Set(7..<71))
        }
    }

    @Test("Finished plain dictation keeps frozen dots until hide completes without sampling power")
    @MainActor
    func plainNotchFreezesDotsOnExit() async throws {
        let screen = try #require(NSScreen.main)
        var powerReads = 0
        let notch = makeNotch()
        notch.powerProvider = { powerReads += 1; return -30 }
        defer { notch.hide() }
        #expect(notch.show(on: screen, title: "Listening", detail: "", recording: true,
            paused: false, meeting: false, handsFree: false, active: true, icon: NSImage(),
            accent: .systemBlue, plainDictation: true))
        try await Task.sleep(for: .milliseconds(80))
        let readsWhileRecording = powerReads
        #expect(readsWhileRecording > 0)

        var ended: [NotchStatus] = []
        notch.onStatusEnded = { ended.append($0) }
        #expect(notch.show(on: screen, title: "muesli", detail: "", recording: false,
            paused: false, meeting: false, handsFree: false, active: false, icon: NSImage(),
            accent: .systemBlue, plainDictation: true))
        #expect(notch.plainDictation)
        #expect(notch.freezesPlainWaveform)
        let readsAtExit = powerReads
        try await Task.sleep(for: .milliseconds(120))
        #expect(powerReads == readsAtExit, "Frozen exit dots must stop polling microphone power")

        notch.hide()
        #expect(!notch.plainDictation)
        #expect(!notch.freezesPlainWaveform)

        // Status end callback fires on hide().
        #expect(notch.showStatus(on: screen, kind: .copied, message: "hello", duration: 6))
        notch.hide()
        #expect(ended == [.copied])
    }
}
