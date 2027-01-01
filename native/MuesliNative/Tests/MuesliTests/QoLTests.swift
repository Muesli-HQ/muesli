import AppKit
import Testing
import Foundation
import MuesliCore
@testable import MuesliNativeApp

@Suite("Dictation backend readiness")
struct DictationBackendReadinessTests {
    @Test("preparing backend blocks dictation with existing warmup copy")
    func preparingBlocksDictation() {
        let readiness = DictationBackendReadiness.preparing

        #expect(!readiness.allowsDictation)
        #expect(readiness.blockingMessage(backendLabel: "Parakeet v3") == "Warming up Parakeet v3...")
    }

    @Test("ready backend allows dictation")
    func readyAllowsDictation() {
        let readiness = DictationBackendReadiness.ready

        #expect(readiness.allowsDictation)
        #expect(readiness.blockingMessage(backendLabel: "Parakeet v3") == nil)
    }

    @Test("failed backend remains blocked with actionable status")
    func failedBlocksDictation() {
        let readiness = DictationBackendReadiness.failed

        #expect(!readiness.allowsDictation)
        #expect(readiness.blockingMessage(backendLabel: "Parakeet v3") == "Parakeet v3 unavailable")
    }
}

// MARK: - ChatGPT File-based Token Storage

@Suite("ChatGPT Token Storage")
struct ChatGPTTokenStorageTests {

    @Test("isAuthenticated returns false for an empty synthetic vault")
    @MainActor
    func notAuthenticatedByDefault() {
        let auth = makeTestChatGPTAuthManager()
        #expect(!auth.isAuthenticated)
    }

    @Test("signOut does not crash even when not signed in")
    @MainActor
    func signOutSafe() throws {
        let auth = makeTestChatGPTAuthManager()
        try auth.signOut()
        #expect(!auth.isAuthenticated)
    }
}

// MARK: - Floating Indicator: showFloatingIndicator hides only idle state

@Suite("FloatingIndicator visibility")
struct FloatingIndicatorVisibilityTests {

    @Test("config default shows floating indicator")
    func defaultShowsIndicator() {
        let config = AppConfig()
        #expect(config.showFloatingIndicator == true)
    }

    @Test("showFloatingIndicator persists through JSON round-trip")
    func jsonRoundTrip() throws {
        var config = AppConfig()
        config.showFloatingIndicator = false
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        #expect(decoded.showFloatingIndicator == false)
    }

    @Test("showFloatingIndicator decodes from snake_case JSON")
    func snakeCaseDecode() throws {
        let json = #"{"show_floating_indicator": false}"#
        let config = try JSONDecoder().decode(AppConfig.self, from: json.data(using: .utf8)!)
        #expect(config.showFloatingIndicator == false)
    }

    @Test("floating hotkey defaults off while menu bar hotkey defaults on")
    func hotkeyVisibilityRoundTrip() throws {
        var config = AppConfig()
        #expect(!config.showHotkeyOnFloatingIndicator)
        #expect(config.showHotkeyInMenuBar)

        config.showHotkeyOnFloatingIndicator = true
        config.showHotkeyInMenuBar = false
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)

        #expect(decoded.showHotkeyOnFloatingIndicator)
        #expect(!decoded.showHotkeyInMenuBar)
    }

    @Test("missing hotkey visibility preferences use fresh-install defaults")
    func hotkeyVisibilityMissingKeysUseDefaults() throws {
        let config = try JSONDecoder().decode(AppConfig.self, from: Data("{}".utf8))

        #expect(!config.showHotkeyOnFloatingIndicator)
        #expect(config.showHotkeyInMenuBar)
    }

    @Test("hotkey visibility controls decode from snake_case JSON")
    func hotkeyVisibilitySnakeCaseDecode() throws {
        let json = #"{"show_hotkey_on_floating_indicator": false, "show_hotkey_in_menu_bar": false}"#
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

        #expect(!config.showHotkeyOnFloatingIndicator)
        #expect(!config.showHotkeyInMenuBar)
    }

    @Test("meeting transcript hover defaults on and persists")
    func meetingTranscriptHoverRoundTrip() throws {
        var config = AppConfig()
        #expect(config.showMeetingTranscriptOnIndicatorHover)
        config.showMeetingTranscriptOnIndicatorHover = false

        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)

        #expect(!decoded.showMeetingTranscriptOnIndicatorHover)
    }

    @Test("meeting transcript hover decodes from snake_case JSON")
    func meetingTranscriptHoverSnakeCaseDecode() throws {
        let json = #"{"show_meeting_transcript_on_indicator_hover": false}"#
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(!config.showMeetingTranscriptOnIndicatorHover)
    }

    @Test("post processor defaults to disabled")
    func postProcessorDisabledByDefault() {
        let config = AppConfig()
        #expect(config.enablePostProcessor == false)
    }

    @Test("post processor defaults to v3 model")
    func postProcessorDefaultModel() {
        let config = AppConfig()
        #expect(config.activePostProcessorId == PostProcessorOption.defaultOption.id)
    }

    @Test("post processor persists through JSON round-trip")
    func postProcessorRoundTrip() throws {
        var config = AppConfig()
        config.enablePostProcessor = true
        config.activePostProcessorId = PostProcessorOption.qwen35_0_8b.id
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        #expect(decoded.enablePostProcessor == true)
        #expect(decoded.activePostProcessorId == PostProcessorOption.qwen35_0_8b.id)
    }

    @Test("retired post processor migrates through JSON round-trip")
    func cachedLegacyPostProcessorRoundTrip() throws {
        let json = #"{"active_post_processor_id":"qwen3-postproc-v2"}"#
        let decoded = try JSONDecoder().decode(AppConfig.self, from: json.data(using: .utf8)!)
        #expect(decoded.activePostProcessorId == PostProcessorOption.finetunedV4.id)

        let data = try JSONEncoder().encode(decoded)
        let reloaded = try JSONDecoder().decode(AppConfig.self, from: data)
        #expect(reloaded.activePostProcessorId == PostProcessorOption.finetunedV4.id)
        #expect(PostProcessorOption.runtimeOption(
            id: reloaded.activePostProcessorId,
            downloadedIDs: [PostProcessorOption.legacyV2.id],
            hasDevOverride: false
        ) == nil)
    }

    @Test("post processor decodes from snake_case JSON")
    func postProcessorSnakeCaseDecode() throws {
        let json = #"{"enable_post_processor": true}"#
        let config = try JSONDecoder().decode(AppConfig.self, from: json.data(using: .utf8)!)
        #expect(config.enablePostProcessor == true)
    }
}

// MARK: - Unified indicator frame sizes

@Suite("Indicator frame sizes")
struct IndicatorFrameSizeTests {

    @Test("hold pill is 76x22 with no controls and widens after cursor insertion stops")
    @MainActor
    func holdPillHasNoControls() {
        let hold = FloatingIndicatorController.recordingPillSize(
            handsFree: false, insertionStopTitle: nil, cursorInsertionStopped: false)
        #expect(hold == NSSize(width: 76, height: 22))

        let stopped = FloatingIndicatorController.recordingPillSize(
            handsFree: false,
            insertionStopTitle: BufferedDictationInsertionStopReason.cursorOwnershipLost.title,
            cursorInsertionStopped: true
        )
        #expect(stopped.height == 22)
        #expect(stopped.width > hold.width)
    }

    @Test("hands-free pill shares the 76x22 capsule with room for cancel and finish")
    @MainActor
    func handsFreePillHasRoomForCancelAndFinish() {
        let handsFree = FloatingIndicatorController.recordingPillSize(
            handsFree: true, insertionStopTitle: nil, cursorInsertionStopped: false)
        #expect(handsFree == NSSize(width: 76, height: 22))
        // An insertion stop keeps today's size in either mode.
        let title = BufferedDictationInsertionStopReason.transcriptionFailed.title
        #expect(FloatingIndicatorController.recordingPillSize(
            handsFree: true, insertionStopTitle: title, cursorInsertionStopped: true)
            == FloatingIndicatorController.recordingPillSize(
            handsFree: false, insertionStopTitle: title, cursorInsertionStopped: true))
    }

    @Test("only a hands-free plain pill eases its width as recording starts")
    func handsFreeStartEasesWidth() {
        func duration(plain: Bool = true, handsFree: Bool, widthChanges: Bool) -> TimeInterval {
            FloatingIndicatorController.preparingToRecordingResizeDuration(
                plainDictation: plain, handsFree: handsFree, widthChanges: widthChanges)
        }
        #expect(duration(handsFree: true, widthChanges: true) == 0.14)
        #expect(duration(handsFree: false, widthChanges: false) == 0, "Hold keeps its size and snaps as before")
        #expect(duration(handsFree: true, widthChanges: false) == 0, "Already wide while preparing")
        #expect(duration(plain: false, handsFree: true, widthChanges: true) == 0, "Quill and Computer Use keep today's snap")
    }

    @Test("default indicator center is right-middle of the screen")
    @MainActor
    func defaultIndicatorCenterUsesScreenMidpoint() {
        let visibleFrame = NSRect(x: 100, y: 50, width: 1200, height: 800)
        let center = FloatingIndicatorController.defaultIndicatorCenter(in: visibleFrame)
        #expect(center.x == 1270)
        #expect(center.y == 450)
    }

    @Test("off-screen saved indicator center falls back to right-middle default")
    @MainActor
    func offscreenSavedIndicatorCenterFallsBack() {
        let visibleFrame = NSRect(x: 100, y: 50, width: 1200, height: 800)
        let size = NSSize(width: 76, height: 22)
        let offscreen = CGPoint(x: 1708, y: 1491)

        #expect(
            !FloatingIndicatorController.isUsableIndicatorCenter(
                offscreen,
                in: visibleFrame,
                size: size
            )
        )
        #expect(
            FloatingIndicatorController.defaultIndicatorCenter(in: visibleFrame) ==
            CGPoint(x: 1270, y: 450)
        )
    }

    @Test("anchor centers respect fixed screen insets")
    @MainActor
    func anchorCentersUseExpectedInsets() {
        let visibleFrame = NSRect(x: 100, y: 50, width: 1200, height: 800)
        let size = NSSize(width: 44, height: 28)

        #expect(
            FloatingIndicatorController.anchorCenter(.topLeading, in: visibleFrame, size: size) ==
            CGPoint(x: 130, y: 828)
        )
        #expect(
            FloatingIndicatorController.anchorCenter(.bottomCenter, in: visibleFrame, size: size) ==
            CGPoint(x: 700, y: 72)
        )
    }

    @Test("custom idle hover keeps the collapsed pill's left edge")
    @MainActor
    func customIdleHoverKeepsLeftEdge() {
        let visibleFrame = NSRect(x: 100, y: 50, width: 1200, height: 800)
        let positionCenter = CGPoint(x: 422, y: 450)
        let collapsed = FloatingIndicatorController.customIdleFrame(
            positionCenter: positionCenter,
            size: NSSize(width: 44, height: 28),
            in: visibleFrame
        )
        let expanded = FloatingIndicatorController.customIdleFrame(
            positionCenter: positionCenter,
            size: NSSize(width: 220, height: 36),
            in: visibleFrame
        )

        #expect(collapsed.minX == 400)
        #expect(expanded.minX == collapsed.minX)
        #expect(expanded.midY == collapsed.midY)
    }

    @Test("custom indicator uses the display containing its saved position")
    @MainActor
    func customIndicatorUsesSecondaryDisplay() {
        let primary = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let secondary = NSRect(x: -1920, y: -180, width: 1920, height: 1080)
        let savedPosition = CGPoint(x: -960, y: 360)

        let selectedFrame = FloatingIndicatorController.visibleFrameForCustomIndicator(
            customPositionCenter: nil,
            indicatorFrame: nil,
            savedPositionCenter: savedPosition,
            availableVisibleFrames: [primary, secondary],
            fallback: primary
        )
        let expanded = FloatingIndicatorController.customIdleFrame(
            positionCenter: savedPosition,
            size: NSSize(width: 220, height: 36),
            in: selectedFrame
        )

        #expect(selectedFrame == secondary)
        #expect(secondary.contains(expanded))
        #expect(expanded.minX == savedPosition.x - 22)
    }

    @Test("idle hover width leaves room for the complete hotkey instruction")
    @MainActor
    func idleHoverWidthFitsInstruction() {
        let font = AppFonts.font(size: 11, weight: .regular)
        let shortTextWidth = ceil(("Hold Fn to dictate" as NSString).size(withAttributes: [.font: font]).width)
        let standardTextWidth = ceil(("Hold Left Option to dictate" as NSString).size(withAttributes: [.font: font]).width)

        let short = FloatingIndicatorController.idleHoverPillSize(
            hotkeyLabel: "Fn",
            screenWidth: 1200
        )
        let standard = FloatingIndicatorController.idleHoverPillSize(
            hotkeyLabel: "Left Option",
            screenWidth: 1200
        )
        let combination = FloatingIndicatorController.idleHoverPillSize(
            hotkeyLabel: "Control Option Shift R",
            screenWidth: 1200
        )
        let toggle = FloatingIndicatorController.idleHoverPillSize(
            hotkeyLabel: "Control Option Shift R",
            screenWidth: 1200,
            isToggle: true
        )

        #expect(short.width >= 40 + shortTextWidth + 16)
        #expect(short.width <= 40 + shortTextWidth + 20)
        #expect(standard.width >= 40 + standardTextWidth + 16)
        #expect(standard.width <= 40 + standardTextWidth + 20)
        #expect(standard.width > short.width)
        #expect(combination.width > standard.width)
        #expect(combination.width <= 1168)
        #expect(standard.height == 36)
        #expect(toggle.width >= combination.width)
        #expect(toggle.height == standard.height)
    }

    @Test("expanded idle drag saves the equivalent collapsed center")
    @MainActor
    func expandedIdleDragSavesCollapsedCenter() {
        let expanded = NSRect(x: 515, y: 240, width: 220, height: 36)
        #expect(
            FloatingIndicatorController.positionCenter(
                for: expanded,
                preservesCollapsedLeftEdge: true
            ) ==
            CGPoint(x: 537, y: 258)
        )
    }

    @Test("centered loading and warning drags save their true midpoint")
    @MainActor
    func centeredTransientIdleDragsSaveMidpoint() {
        let loading = NSRect(x: 515, y: 240, width: 180, height: 36)
        let warning = NSRect(x: 280, y: 180, width: 312, height: 36)

        #expect(
            FloatingIndicatorController.positionCenter(
                for: loading,
                preservesCollapsedLeftEdge: false
            ) == CGPoint(x: 605, y: 258)
        )
        #expect(
            FloatingIndicatorController.positionCenter(
                for: warning,
                preservesCollapsedLeftEdge: false
            ) == CGPoint(x: 436, y: 198)
        )
    }

    @Test("transcribing pill widens for live CUA status labels")
    @MainActor
    func transcribingPillWidensForStatusText() {
        let short = FloatingIndicatorController.transcribingPillSizeForTesting(
            title: "Planning",
            screenWidth: 1200
        )
        let long = FloatingIndicatorController.transcribingPillSizeForTesting(
            title: "Navigating to YouTube search",
            screenWidth: 1200
        )

        #expect(short.width >= 190)
        #expect(long.width > short.width)
        #expect(long.width <= 360)
        #expect(long.height == 32)
    }

    @Test("transcribing pill caps to available screen width")
    @MainActor
    func transcribingPillCapsToScreenWidth() {
        let size = FloatingIndicatorController.transcribingPillSizeForTesting(
            title: "Executing an unusually long computer use action label",
            screenWidth: 180
        )

        #expect(size.width <= 148)
        #expect(size.height == 32)
    }

    @Test("only ordinary dictation keeps the recording pill while transcribing")
    func compactTranscribingEligibility() {
        let title = FloatingIndicatorController.defaultTranscribingTitle
        func compact(from previous: DictationState, wasCompact: Bool = false,
                     title: String = title, plain: Bool = true) -> Bool {
            FloatingIndicatorController.usesCompactTranscribing(
                previousState: previous, wasCompact: wasCompact,
                title: title, isPlainDictation: plain)
        }
        #expect(compact(from: .recording))
        #expect(compact(from: .transcribing, wasCompact: true), "Redundant refreshes keep the compact pill")
        #expect(!compact(from: .recording, title: "Parsing command"), "Custom statuses stay labeled")
        #expect(!compact(from: .recording, plain: false), "Instructions, questions and meetings stay labeled")
        #expect(!compact(from: .idle), "Background work that never recorded stays labeled")
        #expect(!compact(from: .transcribing), "A labeled pill never shrinks back")
    }

    @Test("synthetic bars hold still under Reduce Motion and move otherwise",
          arguments: [IndicatorWaveformDynamics.SyntheticActivity.waiting, .processing])
    func syntheticBars(activity: IndicatorWaveformDynamics.SyntheticActivity) {
        let period = IndicatorWaveformDynamics.processingSweepPeriod
        func bars(at elapsed: CGFloat, reduceMotion: Bool) -> [CGFloat] {
            (0..<5).map {
                IndicatorWaveformDynamics.syntheticBar(activity, index: $0, count: 5,
                    elapsed: elapsed, reduceMotion: reduceMotion).opacity
            }
        }
        #expect(bars(at: 0, reduceMotion: true) == bars(at: period / 2, reduceMotion: true))
        #expect(bars(at: 0, reduceMotion: false) != bars(at: period / 2, reduceMotion: false))
        for elapsed in stride(from: CGFloat(0), through: period * 2, by: period / 7) {
            for index in 0..<5 {
                let bar = IndicatorWaveformDynamics.syntheticBar(activity, index: index, count: 5,
                    elapsed: elapsed, reduceMotion: false)
                #expect((0...1).contains(bar.amplitude) && (0...1).contains(bar.opacity))
                if activity == .processing {
                    // Processing rests lower than any waiting pulse so the change reads.
                    #expect(bar.amplitude < 0.34)
                }
            }
        }
    }

    @Test("voice dots stay grey in silence and turn blue with speech")
    func voiceDotsStayGreyInSilence() {
        #expect(IndicatorWaveformDynamics.voiceDot(amplitude: 0) == (2.5, 0.35, false))
        #expect(IndicatorWaveformDynamics.voiceDot(amplitude: 0.06) == (2.5, 0.35, false))
        #expect(IndicatorWaveformDynamics.voiceDot(amplitude: 1) == (14, 1, true))
        #expect(IndicatorWaveformDynamics.voiceDot(amplitude: 0.07).voiced)
        #expect(IndicatorWaveformDynamics.voiceDot(amplitude: 0.5) == (8.25, 1, true))
        #expect(IndicatorWaveformDynamics.dotFrame(index: 0, count: 9, height: 2.5,
            bounds: CGRect(x: 0, y: 0, width: 64, height: 22)).minX == 10.75)
        #expect(IndicatorWaveformDynamics.dotFrame(index: 0, count: IndicatorWaveformDynamics.dotCount, height: 2.5,
            bounds: CGRect(x: 0, y: 0, width: 76, height: 22)).minX == 21.75)
    }

    @MainActor
    @Test("pill marks pick a readable colour for every accent; solid surfaces deepen for white ink")
    func surfacePaletteStaysReadable() {
        typealias D = IndicatorWaveformDynamics
        func rgb(_ color: NSColor) -> [CGFloat] {
            let c = color.usingColorSpace(.sRGB)!
            return [c.redComponent, c.greenComponent, c.blueComponent]
        }
        func close(_ a: NSColor, _ b: NSColor) -> Bool { zip(rgb(a), rgb(b)).allSatisfy { abs($0 - $1) < 0.002 } }
        func color(_ value: String) -> NSColor { .muesliHex(Int(value, radix: 16)!) }
        let defaultSurface = color("1e1e2e")
        let standard = D.palette(surface: defaultSurface)
        #expect(standard.foreground == NSColor.white, "Today's white marks, unchanged")
        #expect(standard.voice == D.voiceColor, "Today's blue speech, unchanged")
        let dark = NSColor.muesliHex(D.darkForegroundRGB)
        for hex in ["f59e0b", "10b981"] { // Raw Amber, Green still choose near-black ink
            let light = D.palette(surface: color(hex))
            #expect(close(light.foreground, dark), "\(hex): near-black marks")
            #expect(close(light.voice, dark), "\(hex): voiced dots differ by height and opacity")
        }
        for hex in ["ef4444", "8b5cf6"] { // Raw Red, Purple: pure black fallback meets 4.5:1
            let mid = D.palette(surface: color(hex))
            #expect(close(mid.foreground, .black), "\(hex): pure black meets 4.5:1")
            #expect(close(mid.voice, .black), "\(hex): voice matches foreground")
        }
        // Deepening leaves already-dark surfaces unchanged and darkens pure white to >= 4.5:1.
        #expect(close(D.deepenedForWhiteInk(defaultSurface), defaultSurface))
        #expect(close(D.deepenedForWhiteInk(color("2563eb")), color("2563eb")))
        let deepenedWhite = D.deepenedForWhiteInk(.white)
        #expect(D.contrastRatio(.white, deepenedWhite) >= 4.5)
        // Every preset's deepened solid pill surface keeps white ink >= 4.5:1.
        for (hex, _) in MuesliSettings.accentPresets {
            let rawSurface = color(hex)
            let rawPalette = D.palette(surface: rawSurface)
            #expect(D.contrastRatio(rawPalette.foreground, rawSurface) >= 4.5, "\(hex) raw foreground")
            #expect(D.contrastRatio(rawPalette.voice, rawSurface) >= 3 || rawPalette.voice == rawPalette.foreground, "\(hex) raw voice")

            let solid = FloatingIndicatorController.solidSurface(hex: hex)
            let colors = RecordingIndicatorColors.forHex(hex)
            #expect(close(colors.surface, solid), "\(hex) cached surface")
            #expect(colors.foreground == .white, "\(hex) solid foreground is white")
            #expect(D.contrastRatio(.white, solid) >= 4.5, "\(hex) solid white contrast")
            let expectedVoice: NSColor = hex == "1e1e2e" ? D.voiceColor : .white
            #expect(close(colors.voice, expectedVoice), "\(hex) solid voice")
            #expect(D.contrastRatio(D.composite(colors.foreground, opacity: colors.cancelMarkOpacity, over: solid), solid) >= 3, "\(hex) cancel")
            #expect(D.contrastRatio(D.composite(colors.foreground, opacity: colors.silentDotOpacity, over: solid), solid) >= 3, "\(hex) silent dot")
            for base: CGFloat in [0.75, 0.78, 0.92] {
                let op = D.readableOpacity(base, foreground: colors.foreground, surface: solid, minimumContrast: 4.5)
                #expect(D.contrastRatio(D.composite(colors.foreground, opacity: op, over: solid), solid) >= 4.5, "\(hex) text @ \(base)")
            }
        }
        // Default keeps today's exact opacities.
        #expect(D.cancelMarkOpacity(foreground: standard.foreground, surface: defaultSurface) == 0.45)
        #expect(D.silentDotOpacity(foreground: standard.foreground, surface: defaultSurface) == 0.35)
    }

    @Test("hands-free width changes ease, and snap under Reduce Motion")
    func handsFreeWidthSnapsUnderReduceMotion() {
        #expect(FloatingIndicatorController.handsFreeWidthDuration(reduceMotion: false) == 0.14)
        #expect(FloatingIndicatorController.handsFreeWidthDuration(reduceMotion: true) == 0)
    }

    @Test("shimmer dots hold still under Reduce Motion")
    func shimmerHoldsStillUnderReduceMotion() {
        let a = IndicatorWaveformDynamics.shimmerDot(index: 3, count: 9, elapsed: 0.2, reduceMotion: true)
        let b = IndicatorWaveformDynamics.shimmerDot(index: 3, count: 9, elapsed: 0.7, reduceMotion: true)
        #expect(a == b)
    }

    @Test("one voice-dot step serves both surfaces: waiting stays silent, live and processing ease to their targets")
    func voiceDotStepFollowsMode() {
        typealias D = IndicatorWaveformDynamics
        let start: (height: CGFloat, opacity: CGFloat) = (8, 0.9)
        for elapsed: CGFloat in [0, 0.13, 0.4, 0.77, 1.3] {
            // Rate 1 lands on the target, so the waiting clamp is visible directly.
            let waiting = D.voiceDotStep(mode: .waiting, index: 2, count: 9, elapsed: elapsed,
                                         reduceMotion: false, current: start, rate: 1)
            #expect(waiting.height == 2.5)
            #expect(waiting.opacity >= 0.2 && waiting.opacity <= 0.5)
            #expect(!waiting.voiced)
            let still = D.voiceDotStep(mode: .waiting, index: 2, count: 9, elapsed: elapsed,
                                       reduceMotion: true, current: start, rate: 1)
            #expect(still.height == 2.5 && abs(still.opacity - 0.35) < 1e-9)
        }
        let eased = D.voiceDotStep(mode: .waiting, index: 2, count: 9, elapsed: 0,
                                   reduceMotion: false, current: start)
        #expect(eased.height == 2.5)
        let breath = D.syntheticBar(.waiting, index: 2, count: 9, elapsed: 0, reduceMotion: false).opacity
        #expect(eased.opacity == D.approach(0.9, min(0.5, max(0.2, breath))))

        let target = D.voiceDot(amplitude: 0.8 * D.standingWeight(index: 1, count: 9))
        let live = D.voiceDotStep(mode: .live(0.8), index: 1, count: 9, elapsed: 0,
                                  reduceMotion: false, current: (2.5, 0.35))
        #expect(live.voiced && target.voiced)
        #expect(live.height == D.approach(2.5, target.height))
        #expect(live.opacity == D.approach(0.35, target.opacity))
        #expect(!D.voiceDotStep(mode: .live(0), index: 4, count: 9, elapsed: 0,
                                reduceMotion: false, current: start).voiced)

        let shimmer = D.shimmerDot(index: 4, count: 9, elapsed: 0.3, reduceMotion: false)
        let processing = D.voiceDotStep(mode: .processing, index: 4, count: 9, elapsed: 0.3,
                                        reduceMotion: false, current: start)
        #expect(processing.height == D.approach(8, shimmer.height))
        #expect(processing.opacity == D.approach(0.9, shimmer.opacity))
        #expect(!processing.voiced)

        let dimShimmer = D.shimmerDot(index: 0, count: 7, elapsed: 0.2, reduceMotion: true)
        let highFloor = max(dimShimmer.opacity, 0.72)
        let raisedProcessing = D.voiceDotStep(mode: .processing, index: 0, count: 7, elapsed: 0.2,
                                              reduceMotion: true, current: start, silentOpacity: 0.72)
        #expect(raisedProcessing.opacity == highFloor)
        let defaultProcessing = D.voiceDotStep(mode: .processing, index: 0, count: 7, elapsed: 0.2,
                                               reduceMotion: true, current: start)
        #expect(defaultProcessing.opacity == dimShimmer.opacity)
    }

    @Test("Reduce Motion puts every voice dot on its target in one step, in every mode")
    func voiceDotStepLandsUnderReduceMotion() {
        typealias D = IndicatorWaveformDynamics
        let start: (height: CGFloat, opacity: CGFloat) = (8, 0.9)
        for index in 0..<9 {
            let waiting = D.voiceDotStep(mode: .waiting, index: index, count: 9, elapsed: 0.3,
                                         reduceMotion: true, current: start)
            #expect(waiting.height == 2.5 && waiting.opacity == 0.35 && !waiting.voiced)
            for level: CGFloat in [0, 0.5, 1] {
                let target = D.voiceDot(amplitude: level * D.standingWeight(index: index, count: 9))
                let live = D.voiceDotStep(mode: .live(level), index: index, count: 9, elapsed: 0.3,
                                          reduceMotion: true, current: start)
                #expect(live == target, "live \(level), dot \(index)")
            }
            let shimmer = D.shimmerDot(index: index, count: 9, elapsed: 0.3, reduceMotion: true)
            let processing = D.voiceDotStep(mode: .processing, index: index, count: 9, elapsed: 0.3,
                                            reduceMotion: true, current: start)
            #expect(processing.height == shimmer.height && processing.opacity == shimmer.opacity)
            let sampleTarget = D.voiceDot(amplitude: 0.8)
            let sample = D.voiceDotStep(mode: .liveSample(0.8), index: index, count: 9, elapsed: 0.3,
                                        reduceMotion: true, current: start)
            #expect(sample == sampleTarget, "liveSample dot \(index)")
        }
    }

    @Test("voiceAmplitude separates quiet speech, normal speech, and loud peaks without clipping at -30 dB")
    func voiceAmplitudeHeadroom() {
        typealias D = IndicatorWaveformDynamics
        #expect(D.voiceAmplitude(decibels: -60) == 0)
        #expect(!D.voiceDot(amplitude: D.voiceAmplitude(decibels: -55)).voiced)
        #expect(D.voiceDot(amplitude: D.voiceAmplitude(decibels: -50)).voiced)
        let db40 = D.voiceAmplitude(decibels: -40)
        let db30 = D.voiceAmplitude(decibels: -30)
        let db25 = D.voiceAmplitude(decibels: -25)
        let db20 = D.voiceAmplitude(decibels: -20)
        #expect(db40 < db30)
        #expect(db30 < 0.65)
        #expect(db30 < db25)
        #expect(db25 < db20)
        #expect(db20 < 0.9)
        #expect(D.voiceAmplitude(decibels: -14) == 1)
    }

    @Test("voice dot history reacts immediately out of silence, averages 2-frame windows, and scrolls left")
    func voiceDotHistoryScrollsLeft() {
        typealias D = IndicatorWaveformDynamics
        var history = D.VoiceDotHistory(count: 5)
        // First voiced frame enters the rightmost dot immediately.
        history.record(0.4)
        #expect([0, 1, 2, 3, 4].map { history.level(at: $0, visibleCount: 5) } == [0, 0, 0, 0, 0.4])

        // Subsequent pairs of frames shift their mean on the second frame.
        history.record(0.2)
        #expect([0, 1, 2, 3, 4].map { history.level(at: $0, visibleCount: 5) } == [0, 0, 0, 0, 0.4])
        history.record(0.8)
        #expect([0, 1, 2, 3, 4].map { history.level(at: $0, visibleCount: 5) } == [0, 0, 0, 0.4, 0.5])

        // Narrow containers stay right-aligned to the newest samples.
        #expect([0, 1].map { history.level(at: $0, visibleCount: 2) } == [0.4, 0.5])

        // Reset clears all stored history, and sub-threshold noise does not trigger immediate shift.
        history.reset()
        #expect([0, 1, 2, 3, 4].map { history.level(at: $0, visibleCount: 5) } == [0, 0, 0, 0, 0])
        history.record(0.03)
        #expect([0, 1, 2, 3, 4].map { history.level(at: $0, visibleCount: 5) } == [0, 0, 0, 0, 0])

        // liveSample is unweighted (unlike .live which applies standingWeight).
        let target = D.voiceDot(amplitude: 0.8)
        let stepped = D.voiceDotStep(mode: .liveSample(0.8), index: 0, count: 9, elapsed: 0,
                                     reduceMotion: false, current: (2.5, 0.35), rate: D.scrollingApproachRate)
        #expect(stepped.voiced && target.voiced)
        #expect(stepped.height == D.approach(2.5, target.height, rate: D.scrollingApproachRate))
        #expect(stepped.opacity == D.approach(0.35, target.opacity, rate: D.scrollingApproachRate))
    }

    @MainActor
    @Test("floating pill voice dots scroll speech from right to left")
    func floatingPillVoiceDotsScroll() throws {
        typealias D = IndicatorWaveformDynamics
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.showFloatingIndicator = false
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store)
        FloatingIndicatorController.testingReducesMotion = false
        defer {
            FloatingIndicatorController.testingReducesMotion = nil
            indicator.close()
            try? FileManager.default.removeItem(at: directory)
        }
        func dots() throws -> [CALayer] {
            let pill = try #require(NSApp.windows.filter(\.isVisible).flatMap { $0.contentView?.subviews ?? [] }
                .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
            return pill.layer?.sublayers?.filter { $0.frame.width == 2.5 } ?? []
        }

        indicator.setDictationState(.preparing, config: config)
        indicator.setDictationState(.recording, config: config)
        // First loud frame enters at the rightmost dot (index 6).
        indicator.powerProvider = { 0 }
        indicator.tickWaveformForTesting()
        var current = try dots()
        #expect(current.count == D.dotCount)
        #expect(current[6].frame.height > current[0].frame.height)

        // Feed silence so the loud sample scrolls left past the rightmost dot.
        indicator.powerProvider = { -160 }
        for _ in 0..<4 { indicator.tickWaveformForTesting() }
        current = try dots()
        #expect(current[4].frame.height > current[6].frame.height)
    }

    @MainActor
    @Test("hands-free voice dots shift optically left between cancel and finish, then return to center")
    func handsFreeVoiceDotsShiftOpticallyLeft() throws {
        typealias D = IndicatorWaveformDynamics
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.showFloatingIndicator = false
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store)
        FloatingIndicatorController.testingReducesMotion = true
        defer {
            FloatingIndicatorController.testingReducesMotion = nil
            indicator.close()
            try? FileManager.default.removeItem(at: directory)
        }
        func dots() throws -> [CALayer] {
            let pill = try #require(NSApp.windows.filter(\.isVisible).flatMap { $0.contentView?.subviews ?? [] }
                .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
            return pill.layer?.sublayers?.filter { $0.frame.width == 2.5 } ?? []
        }

        // Hold recording stays geometrically centred at 38.0 (minX 21.75).
        indicator.setDictationState(.preparing, config: config)
        indicator.setDictationState(.recording, config: config)
        indicator.tickWaveformForTesting()
        var current = try dots()
        #expect(current.count == D.dotCount)
        #expect((current[0].frame.minX + current[6].frame.maxX) / 2 == 38.0)
        #expect(current[0].frame.minX == 21.75)

        // Hands-free shifts left by one dot width (-2.5 pt → midpoint 35.5, minX 19.25).
        indicator.isToggleDictation = true
        indicator.setDictationState(.recording, config: config)
        indicator.tickWaveformForTesting()
        current = try dots()
        #expect((current[0].frame.minX + current[6].frame.maxX) / 2 == 38.0 + FloatingIndicatorController.handsFreeDotHorizontalOffset)
        #expect(current[0].frame.minX == 19.25)

        // Stopping returns the dots to geometric center while controls fade out.
        indicator.isToggleDictation = false
        indicator.setDictationState(.transcribing, config: config)
        indicator.tickWaveformForTesting()
        current = try dots()
        #expect((current[0].frame.minX + current[6].frame.maxX) / 2 == 38.0)
    }

    @Test("synthetic bars ease toward their target, and stand on it under Reduce Motion",
          arguments: [IndicatorWaveformDynamics.SyntheticActivity.waiting, .processing])
    func syntheticBarStepHonorsReduceMotion(activity: IndicatorWaveformDynamics.SyntheticActivity) {
        typealias D = IndicatorWaveformDynamics
        let start: (amplitude: CGFloat, opacity: CGFloat) = (0.9, 0.1)
        for index in 0..<5 {
            let held = D.syntheticBar(activity, index: index, count: 5, elapsed: 0.3, reduceMotion: true)
            #expect(D.syntheticBarStep(activity, index: index, count: 5, elapsed: 0.3,
                                       reduceMotion: true, current: start) == held)
            let moving = D.syntheticBar(activity, index: index, count: 5, elapsed: 0.3, reduceMotion: false)
            let eased = D.syntheticBarStep(activity, index: index, count: 5, elapsed: 0.3,
                                           reduceMotion: false, current: start)
            #expect(eased == (D.approach(0.9, moving.amplitude), D.approach(0.1, moving.opacity)))
        }
    }

    @Test("dotsThatFit counts whole 2.5 pt dots with 2.5 pt gaps")
    func dotsThatFitWidth() {
        let cases: [(CGFloat, Int)] = [(-10, 0), (0, 0), (2.4, 0), (2.5, 1), (7.4, 1), (7.5, 2),
                                       (32.4, 6), (32.5, 7), (42.5, 9), (.infinity, 0), (.nan, 0)]
        for (width, expected) in cases {
            #expect(IndicatorWaveformDynamics.dotsThatFit(width: width) == expected, "width \(width)")
        }
    }

    @Test("shake settles to rest")
    func shakeSettles() {
        #expect(IndicatorWaveformDynamics.shakeOffset(elapsed: 0.1, reduceMotion: true) == 0)
        #expect(IndicatorWaveformDynamics.shakeOffset(elapsed: 0.36, reduceMotion: false) == 0)
        #expect(abs(IndicatorWaveformDynamics.shakeOffset(elapsed: 0.06, reduceMotion: false)) > 1)
    }

    @Test("the hold hint shows at most once a minute")
    func holdHintThrottles() {
        var throttle = HoldHintThrottle()
        let t0 = ContinuousClock.now
        let shown = [0, 30, 59, 60, 100].map { throttle.shouldShow(now: t0.advanced(by: .seconds($0))) }
        #expect(shown == [true, false, false, true, false])
    }

    @Test("Didn't catch that widens the plain pill to 128 and keeps still under Reduce Motion")
    func nothingHeardGeometry() {
        typealias F = FloatingIndicatorController
        #expect(F.nothingHeardTitle == "Didn't catch that")
        #expect(F.nothingHeardSize == NSSize(width: 128, height: 22))
        #expect(F.nothingHeardFontSize == 12)
        #expect(F.nothingHeardDuration == 1.5)
        #expect(F.nothingHeardResizeDuration(reduceMotion: false) == 0.14)
        #expect(F.nothingHeardResizeDuration(reduceMotion: true) == 0)
        #expect(F.nothingHeardShakeOffsets(reduceMotion: true).isEmpty)
        let shake = F.nothingHeardShakeOffsets(reduceMotion: false)
        #expect(shake.count > 2)
        #expect(shake.first == 0 && shake.last == 0)
        #expect(shake.contains { abs($0) > 1 })
    }

    @Test("cards and the hint keep their text readable on every accent; the default keeps white and blue")
    @MainActor
    func cardInkStaysReadable() {
        func rgb(_ color: NSColor) -> [CGFloat] {
            guard let srgb = color.usingColorSpace(.sRGB) else { return [] }
            return [srgb.redComponent, srgb.greenComponent, srgb.blueComponent]
        }
        func close(_ a: NSColor, _ b: NSColor) -> Bool {
            rgb(a).count == 3 && zip(rgb(a), rgb(b)).allSatisfy { abs($0 - $1) < 0.002 }
        }
        let model = IndicatorCardModel()
        // The default surface keeps every opacity the card was drawn with.
        for opacity: CGFloat in [0.5, 0.62, 0.92, 1] {
            #expect(close(model.ink(opacity), .white))
            #expect(abs(model.ink(opacity).alphaComponent - opacity) < 0.001)
        }
        for opacity: CGFloat in [0.7, 0.85] {
            #expect(abs(model.ink(opacity, minimumContrast: 3).alphaComponent - opacity) < 0.001)
        }
        #expect(close(model.palette.voice, IndicatorWaveformDynamics.voiceColor))
        let dark = NSColor.muesliHex(IndicatorWaveformDynamics.darkForegroundRGB)
        for hex in [0xf59e0b, 0x10b981] {
            model.surface = .muesliHex(hex)
            #expect(close(model.palette.foreground, dark), "\(String(hex, radix: 16)) text")
            #expect(close(model.palette.voice, dark), "\(String(hex, radix: 16)) check")
            for opacity: CGFloat in [0.5, 0.62, 0.92] {
                let ink = model.ink(opacity)
                #expect(close(ink, dark))
                let shown = IndicatorWaveformDynamics.composite(ink.withAlphaComponent(1),
                                                                opacity: ink.alphaComponent, over: model.surface)
                #expect(IndicatorWaveformDynamics.contrastRatio(shown, model.surface) >= 4.5,
                        "\(String(hex, radix: 16)) at \(opacity)")
            }
        }
        // Deepened Amber solid surface keeps white text and readable opacities.
        model.surface = FloatingIndicatorController.solidSurface(hex: "f59e0b")
        #expect(close(model.palette.foreground, .white), "deepened amber text")
        #expect(close(model.palette.voice, .white), "deepened amber check")
        #expect(IndicatorWaveformDynamics.contrastRatio(.white, model.surface) >= 4.5)
    }

    @Test("the card derives its ink once per surface, and its targets and text follow the design rules")
    @MainActor
    func cardCachesInkAndSizesTargets() {
        let model = IndicatorCardModel()
        _ = model.ink(0.92)
        _ = model.ink(0.92)
        _ = model.ink(0.92, minimumContrast: 3)
        #expect(model.inkDerivations == 2, "Drawing reuses each derived colour")
        model.surface = .muesliHex(0x1e1e2e)
        _ = model.ink(0.92)
        #expect(model.inkDerivations == 2, "The same surface keeps the cache")
        model.surface = .muesliHex(0xf59e0b)
        _ = model.ink(0.92)
        _ = model.ink(0.92)
        #expect(model.inkDerivations == 3, "A new surface derives again, once")

        typealias P = IndicatorCardPanel
        #expect(P.targetSize == 28)
        #expect(P.chipSize.height >= P.targetSize && P.bubbleHeight >= P.targetSize)
        #expect(P.menuRowHeight == 32)
        #expect(P.instructionFontSize == 13 && P.messageFontSize == 12)
        #expect(P.rowFontSize == 13 && P.metadataFontSize == 11)
        #expect(P.menuHeight(rows: 3) == P.menuPadding * 2 + P.menuHeaderHeight + 3 * 32)
        // Only a successful clipboard write marks a recent row as Copied.
        model.presentCopied(text: "current", recent: [.init(text: "first", age: "1m ago")])
        model.copyText = { _ in false }
        model.copyRecent(at: 0)
        #expect(model.copiedRow == nil)
        model.copyText = { _ in true }
        model.copyRecent(at: 0)
        #expect(model.copiedRow == 0)
    }

    @Test("the hold hint names the configured key and badges its symbol")
    @MainActor
    func holdHintCopy() {
        let model = IndicatorCardModel()
        let label = AppConfig().dictationHotkey.displayLabel
        model.presentHoldHint(keyLabel: label)
        #expect(model.kind == .holdHint(badge: "⌥", title: "Hold \(label) while you speak",
                                        detail: "Let go when you're done and your words get typed."))
        for (keyLabel, badge) in [("⌥ Option", "⌥"), ("Left ⌘", "⌘"), ("fn", "fn"), ("Space", "S")] {
            model.presentHoldHint(keyLabel: keyLabel)
            if case .holdHint(let shown, _, _) = model.kind {
                #expect(shown == badge, "\(keyLabel)")
            } else {
                Issue.record("No hint for \(keyLabel)")
            }
        }
    }

    @Test("CUA transcript pill wraps and grows vertically instead of truncating")
    @MainActor
    func computerUseTranscriptPillWrapsAndExpands() {
        let short = FloatingIndicatorController.computerUseTranscriptPillSizeForTesting(
            transcript: "Open Twitter",
            screenWidth: 1200
        )
        let long = FloatingIndicatorController.computerUseTranscriptPillSizeForTesting(
            transcript: "Open Twitter in Google Chrome and write a tweet saying this was written using Muesli CUA without posting it",
            screenWidth: 420
        )

        #expect(short.width >= 280)
        #expect(short.height >= 44)
        #expect(long.width <= 372)
        #expect(long.height > short.height)
    }

    @Test("CUA instruction fits the rendered text field at wrap boundaries", arguments: [300.0, 420.0, 1200.0])
    @MainActor
    func computerUseTranscriptFitsRenderedTextField(screenWidth: Double) {
        let transcript = "Open my Twitter and go to Muesli's page by swapping the profiles, then find the latest post and read every reply while keeping the final words of this command visible in the floating bubble."
        let heights = FloatingIndicatorController.computerUseTranscriptTextHeightsForTesting(
            transcript: transcript, screenWidth: screenWidth
        )
        #expect(heights.allocated >= heights.required)
    }

    @Test("Quill instruction pill reserves room for its progress spinner")
    @MainActor
    func quillInstructionPillIncludesProgressChrome() {
        let transcript = "Rewrite this as a concise professional email"
        let computerUseSize = FloatingIndicatorController.computerUseTranscriptPillSizeForTesting(
            transcript: transcript,
            screenWidth: 1200
        )
        let quillSize = FloatingIndicatorController.quillInstructionPillSizeForTesting(
            transcript: transcript,
            screenWidth: 1200
        )

        #expect(quillSize.width > computerUseSize.width)
        #expect(quillSize.height == computerUseSize.height)
    }

    @Test("Quill instruction pill keeps its final wrapped words visible")
    @MainActor
    func quillInstructionPillFitsRenderedTextField() {
        // This ends at an AppKit word-wrap boundary where NSString boundingRect
        // reports seven lines but NSTextField renders eight.
        let transcript = "Rewrite this as a concise professional email while preserving every detail and ensuring the final words remain visible in the floating pill please make the tone warm but direct and retain all"
        let heights = FloatingIndicatorController.quillInstructionTextHeightsForTesting(
            transcript: transcript,
            screenWidth: 300
        )

        #expect(heights.allocated >= heights.required)
    }
}

@Suite("Floating meeting transcript")
struct FloatingMeetingTranscriptTests {
    @Test("overlay routes header controls and leaves transcript body to SwiftUI")
    func overlayClickRouting() {
        let frame = NSRect(x: 100, y: 100, width: 360, height: 320)

        #expect(FloatingMeetingTranscriptInteraction.action(
            at: NSPoint(x: 390, y: 400), in: frame
        ) == .dismiss)
        #expect(FloatingMeetingTranscriptInteraction.action(
            at: NSPoint(x: 430, y: 400), in: frame
        ) == .copy)
        #expect(FloatingMeetingTranscriptInteraction.action(
            at: NSPoint(x: 368, y: 400), in: frame
        ) == .togglePause)
        #expect(FloatingMeetingTranscriptInteraction.action(
            at: NSPoint(x: 250, y: 250), in: frame
        ) == nil)
        #expect(FloatingMeetingTranscriptInteraction.action(
            at: NSPoint(x: 90, y: 250), in: frame
        ) == nil)
    }

    @Test("floating panel can receive controls without becoming the main window")
    @MainActor
    func floatingPanelIsInteractive() {
        let panel = InteractiveFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 320),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        var receivedMouseDown: NSPoint?
        panel.leftMouseDownHandler = { point in
            receivedMouseDown = point
            return true
        }
        let event = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 20, y: 20),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        )
        if let event {
            panel.sendEvent(event)
        }

        #expect(panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
        #expect(!panel.becomesKeyOnlyIfNeeded)
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(receivedMouseDown == NSPoint(x: 20, y: 20))
    }

    @Test("floating indicator panel joins full-screen spaces as a nonactivating panel")
    @MainActor
    func floatingIndicatorPanelJoinsFullScreenSpaces() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let indicator = FloatingIndicatorController(configStore: makeTestConfigStore(supportDirectory: directory))
        defer {
            indicator.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let existing = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        var config = AppConfig()
        config.showFloatingIndicator = true
        config.indicatorAnchor = .midLeading
        config.indicatorHoverStyle = .classic
        indicator.setState(.idle, config: config)

        let panel = try #require(NSApplication.shared.windows.compactMap { window -> InteractiveFloatingPanel? in
            guard !existing.contains(ObjectIdentifier(window)) else { return nil }
            return window as? InteractiveFloatingPanel
        }.first)
        #expect(panel.styleMask.contains(.borderless))
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.collectionBehavior.contains(.canJoinAllApplications))
        #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(panel.collectionBehavior.contains(.stationary))
        #expect(panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
        #expect(!panel.becomesKeyOnlyIfNeeded)
    }

    @Test("Only the black notch transcript forces dark appearance", arguments: [false, true])
    @MainActor
    func transcriptAppearance(usesNotchBackground: Bool) throws {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 320))
        container.appearance = NSAppearance(named: .aqua)
        let controller = FloatingMeetingTranscriptPanelController(
            usesNotchBackground: usesNotchBackground,
            onHoverChanged: { _ in }, onOpenNotes: {}, onDismiss: {}, onTogglePause: {})
        controller.show(in: container, frame: container.bounds)
        let hosting = try #require(container.subviews.first)
        #expect(hosting.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) ==
            (usesNotchBackground ? .darkAqua : .aqua))
        controller.hide()
    }

    @Test("shown overlay retains its hosting view and routes dismissal")
    @MainActor
    func shownOverlayRoutesDismissal() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 320),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        let container = NSView(frame: panel.contentView?.bounds ?? .zero)
        panel.contentView = container
        var dismissCount = 0
        let controller = FloatingMeetingTranscriptPanelController(
            onHoverChanged: { _ in },
            onOpenNotes: {},
            onDismiss: { dismissCount += 1 },
            onTogglePause: {}
        )

        controller.show(in: container, frame: container.bounds)

        #expect(controller.isVisible)
        #expect(!controller.handleClick(atWindowPoint: NSPoint(x: 180, y: 160)))
        #expect(controller.handleClick(atWindowPoint: NSPoint(x: 290, y: 300)))
        #expect(dismissCount == 1)
    }

    @Test("panel prefers the open side and remains inside the screen")
    func panelPlacement() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let trailingIndicator = NSRect(x: 1350, y: 440, width: 76, height: 22)
        let leadingIndicator = NSRect(x: 14, y: 440, width: 76, height: 22)

        let leftFrame = FloatingMeetingTranscriptPlacement.frame(
            beside: trailingIndicator,
            visibleFrame: screen
        )
        let rightFrame = FloatingMeetingTranscriptPlacement.frame(
            beside: leadingIndicator,
            visibleFrame: screen
        )

        #expect(leftFrame.maxX == trailingIndicator.minX)
        #expect(rightFrame.minX == leadingIndicator.maxX)
        #expect(screen.insetBy(dx: 8, dy: 8).contains(leftFrame))
        #expect(screen.insetBy(dx: 8, dy: 8).contains(rightFrame))
    }

    @Test("panel clamps vertically on short screens")
    func verticalPlacementClamp() {
        let screen = NSRect(x: 100, y: 50, width: 900, height: 360)
        let indicator = NSRect(x: 950, y: 380, width: 40, height: 22)

        let frame = FloatingMeetingTranscriptPlacement.frame(
            beside: indicator,
            visibleFrame: screen
        )

        #expect(frame.minY >= screen.minY + 8)
        #expect(frame.maxY == screen.maxY - 8)
    }

    @Test("copy includes committed transcript and current partials")
    func copyTextIncludesLiveTails() {
        let text = LiveTranscriptCopyContent.text(
            transcript: "[10:00:00] You: committed",
            partialYou: "speaking now",
            partialOthers: "current reply"
        )

        #expect(text == "[10:00:00] You: committed\nOthers: current reply\nYou: speaking now")
    }

    @Test("panel retains the complete committed transcript")
    func completeTranscriptHistory() {
        let transcript = (0..<12)
            .map { "[10:00:\(String(format: "%02d", $0))] You: line \($0)" }
            .joined(separator: "\n")

        let messages = TranscriptChatMessage.messages(from: transcript)

        #expect(messages.count == 12)
        #expect(messages.first?.text == "line 0")
        #expect(messages.last?.text == "line 11")
    }

    @Test("incremental panel updates retain unique message identities")
    @MainActor
    func incrementalUpdatesUseUniqueIDs() {
        let model = LiveTranscriptPresentationModel()

        model.update(
            transcript: "[10:00:00] You: first\n",
            partialYou: "",
            partialOthers: ""
        )
        model.update(
            transcript: "[10:00:00] You: first\n[10:00:05] Others: second\n",
            partialYou: "",
            partialOthers: ""
        )

        #expect(model.messages.map(\.id) == [0, 1])
        #expect(model.messages.map(\.text) == ["first", "second"])
    }
}

@Suite("Floating indicator pointer interaction", .serialized)
struct FloatingIndicatorPointerInteractionTests {
    /// Poll every 10 ms until `condition` holds or a generous deadline passes,
    /// so a loaded main actor that delays AppKit animation steps cannot flake.
    @MainActor
    @discardableResult
    static func waitUntil(timeout: Duration = .seconds(15), _ condition: () throws -> Bool) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while try !condition() {
            guard clock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    @MainActor
    @Test("a hands-free start from Shortcuts or the voice-note button shows cancel and finish and finishes on click",
          arguments: ["shortcuts", "voice-note"])
    func nonHotkeyToggleStartShowsControls(origin: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictationStore(databaseURL: directory.appendingPathComponent("test.db"))
        try store.migrateIfNeeded()
        let configStore = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.hasCompletedOnboarding = true
        config.soundEnabled = false
        config.enableScreenContext = false
        config.enablePostProcessor = false
        config.onboardingUseCase = OnboardingUseCase.voiceNotes.rawValue
        config.indicatorAnchor = .bottomLeading
        configStore.save(config)
        let route = FakeDictationRoute(routeKind: .headphoneLike, preferredInputDeviceID: nil)
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store, configStore: configStore, audioDuckingController: FakeDuckingManager(),
            dictationAudioRoutingController: route, downloadedBackendOptions: { [] })
        // The recorder is synthetic: host permissions must not open real sheets.
        controller.testingPermissionSnapshot = .init(microphone: true, accessibility: false,
            inputMonitoring: false, systemAudio: false, screenRecording: false)
        controller.testingIndicator.presentsWindows = false
        var completedDictations = 0
        controller.dictationTestCallback = { _ in completedDictations += 1 } // Synthetic admission; never pastes.
        await controller.transcriptionCoordinator.testingInstallASR(prepare: { _ in }, infer: { _, _ in
            .init(text: "Synthetic note.", segments: [])
        })
        let recorder = FakeDictationRecorder()
        recorder.stopURL = try WavWriter.writeTemporaryWAV(samples: Array(repeating: 0.25, count: 16_000))
        defer { if let url = recorder.stopURL { try? FileManager.default.removeItem(at: url) } }
        recorder.onStart = { [weak recorder] in recorder?.onFirstCapturedAudioBuffer?(Date(timeIntervalSinceNow: -1)) }
        let manager = DictationAudioSessionManager(recorder: recorder, duckingController: FakeDuckingManager(),
            routingController: route, queue: DispatchQueue(label: "toggle.manager"),
            eventQueue: DispatchQueue(label: "toggle.events"))
        let monitor = HotkeyMonitorTests.ManualHotkeyScheduler().makeMonitor()
        controller.testingInstallDictationCapture(manager, meeting: nil, hotkey: monitor)
        controller.testingInstallDictationIndicatorActions()
        let indicator = controller.testingIndicator

        if origin == "shortcuts" {
            #expect(controller.startDictationForShortcuts())
        } else {
            controller.toggleVoiceNoteRecording()
        }
        try #require(try await Self.waitUntil { controller.appState.dictationState == .recording })
        #expect(!monitor.isToggleRecording, "The hotkey never saw this start")
        #expect(indicator.isToggleDictation, "Pill and notch both draw hands-free cancel and finish")
        // The finish control answers its click and ends the take.
        indicator.handleClick(atX: 89)
        #expect(try await Self.waitUntil { recorder.stopCalls == 1 })
        #expect(!indicator.isToggleDictation)
        // Test mode drops the recording pill to .idle on stop before the audio session
        // finishes retiring and clears pendingDictationStopSessionID; wait for completion.
        #expect(try await Self.waitUntil {
            completedDictations == 1 && !manager.hasActiveSession && controller.appState.dictationState == .idle
        })

        // Escape on a hands-free take clears its controls, so the next held
        // press prepares at the held width.
        #expect(controller.startDictationForShortcuts())
        #expect(try await Self.waitUntil { controller.appState.dictationState == .recording })
        #expect(indicator.isToggleDictation)
        controller.testingDictationAction("cancel")
        #expect(try await Self.waitUntil { !manager.hasActiveSession && controller.appState.dictationState == .idle })
        #expect(!indicator.isToggleDictation, "Cancel leaves no hands-free flag behind")
        // So does a meeting that ends the take as it starts.
        controller.toggleVoiceNoteRecording()
        #expect(try await Self.waitUntil { controller.appState.dictationState == .recording })
        #expect(indicator.isToggleDictation)
        controller.testingDictationAction("meeting-restart")
        #expect(try await Self.waitUntil { !manager.hasActiveSession && controller.appState.dictationState == .idle })
        #expect(!indicator.isToggleDictation, "A meeting start leaves no hands-free flag behind")

        // A later held take never inherits hands-free controls, even from a
        // flag another path left behind.
        indicator.isToggleDictation = true
        controller.testingDictationAction("start")
        #expect(try await Self.waitUntil { controller.appState.dictationState == .recording })
        #expect(!indicator.isToggleDictation)
        controller.testingDictationAction("stop")
        #expect(try await Self.waitUntil {
            completedDictations == 2 && !manager.hasActiveSession && controller.appState.dictationState == .idle
        })

        // Latency lines land in this test's folder, never the real app's.
        let latencyLog = directory.appendingPathComponent("dictation-latency.log")
        #expect(try await Self.waitUntil { FileManager.default.fileExists(atPath: latencyLog.path) })
    }

    /// Review finding: the arm path skipped the permission check its prepare path
    /// makes, so a refused press drew the connecting pill and counted as admitted
    /// for the hold hint.
    @MainActor
    @Test("a press without microphone access arms nothing and draws no pill")
    func pressWithoutMicrophoneArmsNothing() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictationStore(databaseURL: directory.appendingPathComponent("test.db"))
        try store.migrateIfNeeded()
        let configStore = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.hasCompletedOnboarding = true
        config.soundEnabled = false
        config.enableScreenContext = false
        config.enablePostProcessor = false
        config.onboardingUseCase = OnboardingUseCase.voiceNotes.rawValue
        config.indicatorAnchor = .bottomLeading
        configStore.save(config)
        let route = FakeDictationRoute(routeKind: .headphoneLike, preferredInputDeviceID: nil)
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store, configStore: configStore, audioDuckingController: FakeDuckingManager(),
            dictationAudioRoutingController: route, downloadedBackendOptions: { [] })
        controller.testingIndicator.presentsWindows = false
        var completedDictations = 0
        controller.dictationTestCallback = { _ in completedDictations += 1 } // Synthetic admission; never pastes.
        let recorder = FakeDictationRecorder()
        let manager = DictationAudioSessionManager(recorder: recorder, duckingController: FakeDuckingManager(),
            routingController: route, queue: DispatchQueue(label: "arm.manager"),
            eventQueue: DispatchQueue(label: "arm.events"))
        let scheduler = HotkeyMonitorTests.ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor()
        controller.testingInstallDictationCapture(manager, meeting: nil, hotkey: monitor)

        for microphone in [false, true] {
            controller.testingPermissionSnapshot = .init(microphone: microphone, accessibility: false,
                inputMonitoring: false, systemAudio: false, screenRecording: false)
            monitor.handleFlagsChanged(keyCode: 55, flags: .command)
            #expect(controller.appState.dictationState == (microphone ? .preparing : .idle),
                    "microphone \(microphone)")
            #expect(manager.hasActiveSession == microphone)
            monitor.handleFlagsChanged(keyCode: 55, flags: [])
            scheduler.advance(by: 1)
            #expect(try await Self.waitUntil {
                controller.appState.dictationState == .idle && !manager.hasActiveSession
            })
        }
    }

    @MainActor
    @Test("a quick tap of a combination hotkey shows the hold hint on a fresh launch, only when a hold could record",
          arguments: ["ready", "no microphone", "model warming up"])
    func combinationTapAdmitsHoldHint(condition: String) async throws {
        let microphone = condition != "no microphone"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictationStore(databaseURL: directory.appendingPathComponent("test.db"))
        try store.migrateIfNeeded()
        let configStore = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.hasCompletedOnboarding = true
        config.soundEnabled = false
        config.enableScreenContext = false
        config.indicatorAnchor = .bottomLeading
        config.dictationHotkey.combinationModifiers = NSEvent.ModifierFlags([.control, .option]).rawValue
        config.dictationHotkey.combinationKeyCode = 49
        configStore.save(config)
        let route = FakeDictationRoute(routeKind: .headphoneLike, preferredInputDeviceID: nil)
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store, configStore: configStore, audioDuckingController: FakeDuckingManager(),
            dictationAudioRoutingController: route, downloadedBackendOptions: { [] })
        controller.testingPermissionSnapshot = .init(microphone: microphone, accessibility: true,
            inputMonitoring: true, systemAudio: false, screenRecording: false)
        let manager = DictationAudioSessionManager(recorder: FakeDictationRecorder(), duckingController: FakeDuckingManager(),
            routingController: route, queue: DispatchQueue(label: "chord.manager"),
            eventQueue: DispatchQueue(label: "chord.events"))
        let scheduler = HotkeyMonitorTests.ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor()
        monitor.combinationActivation = .pushToTalk
        monitor.combinationModifiers = [.control, .option]
        monitor.combinationKeyCode = 49
        controller.testingInstallDictationCapture(manager, meeting: nil, hotkey: monitor)
        // A fresh controller's local model is still warming up.
        if condition != "model warming up" { controller.testingDictationAction("backend-ready") }
        let indicator = controller.testingIndicator
        defer { indicator.close() }

        // Released before its prepare timer, so nothing armed or prepared it.
        monitor.handleCombinationForTests(type: .keyDown, keyCode: 49, flags: [.control, .option])
        scheduler.advance(by: 0.05)
        monitor.handleCombinationForTests(type: .keyUp, keyCode: 49, flags: [.control, .option])
        let shown = try await Self.waitUntil(timeout: .seconds(1)) { indicator.isShowingHoldHint }
        #expect(shown == (condition == "ready"), "The hint shows only when a held press could record")
    }

    @MainActor
    @Test("Escape cancels a Shortcuts dictation only while its microphone starts or its words are processed",
          arguments: ["idle", "startup", "recording", "processing"])
    func escapeCancelsUnheldDictation(phase: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictationStore(databaseURL: directory.appendingPathComponent("test.db"))
        try store.migrateIfNeeded()
        let configStore = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.hasCompletedOnboarding = true
        config.soundEnabled = false
        config.enableScreenContext = false
        config.enablePostProcessor = false
        config.onboardingUseCase = OnboardingUseCase.voiceNotes.rawValue
        config.indicatorAnchor = .bottomLeading
        configStore.save(config)
        let route = FakeDictationRoute(routeKind: .headphoneLike, preferredInputDeviceID: nil)
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store, configStore: configStore, audioDuckingController: FakeDuckingManager(),
            dictationAudioRoutingController: route, downloadedBackendOptions: { [] })
        controller.testingPermissionSnapshot = .init(microphone: true, accessibility: false,
            inputMonitoring: false, systemAudio: false, screenRecording: false)
        controller.testingIndicator.presentsWindows = false
        var completedDictations = 0
        controller.dictationTestCallback = { _ in completedDictations += 1 } // Synthetic admission; never pastes.
        await controller.transcriptionCoordinator.testingInstallASR(prepare: { _ in }, infer: { _, _ in
            try await Task.sleep(for: .seconds(1))
            return .init(text: "Synthetic note.", segments: [])
        })
        let recorder = FakeDictationRecorder()
        recorder.stopURL = try WavWriter.writeTemporaryWAV(samples: Array(repeating: 0.25, count: 16_000))
        defer { if let url = recorder.stopURL { try? FileManager.default.removeItem(at: url) } }
        if phase != "startup" {
            recorder.onStart = { [weak recorder] in recorder?.onFirstCapturedAudioBuffer?(Date(timeIntervalSinceNow: -1)) }
        }
        let manager = DictationAudioSessionManager(recorder: recorder, duckingController: FakeDuckingManager(),
            routingController: route, queue: DispatchQueue(label: "escape.manager"),
            eventQueue: DispatchQueue(label: "escape.events"))
        let monitor = HotkeyMonitorTests.ManualHotkeyScheduler().makeMonitor()
        controller.testingInstallDictationCapture(manager, meeting: nil, hotkey: monitor)
        controller.testingInstallDictationIndicatorActions()
        let indicator = controller.testingIndicator
        let indicatorCancel = indicator.onCancelDictation
        var cancels = 0
        indicator.onCancelDictation = { cancels += 1; indicatorCancel?() }
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))

        if phase != "idle" {
            #expect(controller.startDictationForShortcuts())
            let reached: DictationState = phase == "startup" ? .preparing : .recording
            #expect(try await Self.waitUntil { controller.appState.dictationState == reached })
        }
        if phase == "processing" {
            controller.testingDictationAction("stop")
            #expect(try await Self.waitUntil { controller.appState.dictationState == .transcribing })
        }
        _ = monitor.handleEventForTests(escape)
        let cancelsHere = phase == "startup" || phase == "processing"
        #expect(cancels == (cancelsHere ? 1 : 0),
                "Escape takes the indicator's cancel route only where the indicator shows no cancel")
        if phase == "startup" {
            #expect(try await Self.waitUntil(timeout: .milliseconds(500)) { controller.appState.dictationState == .idle })
            #expect(try await Self.waitUntil(timeout: .seconds(1)) { !manager.hasActiveSession },
                    "The microphone startup is withdrawn")
        }
        if phase == "recording" { controller.testingDictationAction("cancel") }
        // Let any take left running settle before the controller goes away.
        _ = try await Self.waitUntil(timeout: .seconds(2)) { controller.appState.dictationState == .idle }
    }

    @MainActor
    @Test("connecting pill cancels pending startup instead of acting like an active recording")
    func connectingPillCancels() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        let indicator = FloatingIndicatorController(configStore: store)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var cancels = 0, stops = 0
        indicator.onCancelDictation = { cancels += 1 }
        indicator.onStopToggleDictation = { stops += 1 }
        // Computer Use keeps its labelled pill and its click actions.
        indicator.instructionMode = .computerUse
        indicator.microphoneStartupPending = true
        indicator.setPreparingWaveformWaiting(config: config)
        indicator.handleClick(atX: 60)
        #expect(cancels == 1)
        #expect(stops == 0)
        indicator.microphoneStartupPending = false
        indicator.setState(.recording, config: config)
        indicator.handleClick(atX: 60)
        #expect(stops == 1)
    }

    @MainActor
    @Test("a held plain dictation pill ignores clicks; hands-free and insertion stops keep their controls")
    func heldPillIgnoresClicks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.showFloatingIndicator = false
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var cancels = 0, stops = 0
        indicator.onCancelDictation = { cancels += 1 }
        indicator.onStopToggleDictation = { stops += 1 }
        func clickEverywhere() {
            for x in [CGFloat(4), 10, 29, 32, 50, 60] { indicator.handleClick(atX: x) }
            indicator.handleClick()
            indicator.handleOptionClick()
        }
        // No control is drawn, so nothing is clickable: Esc still cancels.
        indicator.microphoneStartupPending = true
        indicator.setDictationState(.preparing, config: config)
        clickEverywhere()
        indicator.microphoneStartupPending = false
        indicator.setDictationState(.recording, config: config)
        clickEverywhere()
        #expect(cancels == 0)
        #expect(stops == 0)
        // An insertion stop draws today's cancel and stop, which act as before,
        // on today's translucent accent rather than the solid surface.
        indicator.setCursorInsertionStopped(true, config: config)
        let stopped = try #require(NSApp.windows.filter(\.isVisible).flatMap { $0.contentView?.subviews ?? [] }
            .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
        #expect(stopped.layer?.sublayers?.contains {
            $0.frame.width > 20 && abs(($0.backgroundColor?.alpha ?? 0) - 0.85) < 0.001 } == true)
        #expect(abs((stopped.layer?.borderColor?.alpha ?? 0) - 0.16) < 0.001)
        indicator.handleClick(atX: 10)
        #expect(cancels == 1)
        indicator.handleClick(atX: 60)
        #expect(stops == 1)
        indicator.setCursorInsertionStopped(false, config: config)
        // Hands-free: cancel on the left, finish on the right.
        indicator.isToggleDictation = true
        indicator.setDictationState(.recording, config: config)
        indicator.handleClick(atX: 10)
        #expect(cancels == 2)
        indicator.handleClick(atX: 89)
        #expect(stops == 2)
        // A press started on the waiting pill must not turn into a cancel click
        // if hands-free recording begins before mouse-up.
        indicator.isToggleDictation = false
        indicator.setDictationState(.preparing, config: config)
        indicator.pointerInteractionBegan(atX: 10)
        indicator.isToggleDictation = true
        indicator.setDictationState(.recording, config: config)
        indicator.handleClick(atX: 10)
        indicator.pointerInteractionEnded()
        #expect(cancels == 2, "Mouse-down on the waiting pill never cancels on release")
        // A fresh click during hands-free recording still cancels.
        indicator.pointerInteractionBegan(atX: 10)
        indicator.handleClick(atX: 10)
        indicator.pointerInteractionEnded()
        #expect(cancels == 3)
        indicator.isToggleDictation = false
    }

    @MainActor
    @Test("a hands-free start grows from the preparing pill into its controls")
    func handsFreeStartGrowsIntoControls() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.showFloatingIndicator = false
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        indicator.setDictationState(.preparing, config: config)
        try await Task.sleep(for: .milliseconds(250))
        #expect(indicator.currentFrame?.size == NSSize(width: 76, height: 22))
        let pill = try #require(NSApp.windows.filter(\.isVisible).flatMap { $0.contentView?.subviews ?? [] }
            .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
        func settled() -> Bool {
            indicator.currentFrame?.size == NSSize(width: 76, height: 22)
                && pill.subviews.contains { ($0 as? NSTextField)?.stringValue == "\u{2715}" && !$0.isHidden && $0.alphaValue == 1 }
                && pill.layer?.sublayers?.contains { $0.frame.size == CGSize(width: 14, height: 14) && $0.frame.maxX == 72
                    && $0.cornerRadius == 7 && $0.opacity == 1 } == true
        }
        // Hands-free becomes known as recording starts.
        indicator.isToggleDictation = true
        indicator.setDictationState(.recording, config: config)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while !settled(), clock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(settled())
        indicator.isToggleDictation = false
    }

    @MainActor
    @Test("waiting dots keep the silent height and only breathe their opacity")
    func waitingDotsStaySilentHeight() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.showFloatingIndicator = false
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        indicator.setDictationState(.preparing, config: config)
        let pill = try #require(NSApp.windows.filter(\.isVisible).flatMap { $0.contentView?.subviews ?? [] }
            .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
        // Sample across several animation ticks: a waiting dot never looks like speech.
        for _ in 0..<8 {
            try await Task.sleep(for: .milliseconds(50))
            let dots = pill.layer?.sublayers?.filter { $0.frame.width == 2.5 } ?? []
            #expect(dots.count == IndicatorWaveformDynamics.dotCount)
            for dot in dots {
                #expect(dot.frame.height == 2.5)
                let opacity = CGFloat(dot.opacity)
                if reduceMotion {
                    #expect(abs(opacity - 0.35) < 0.001)
                } else {
                    #expect(opacity >= 0.2 - 0.001 && opacity <= 0.5 + 0.001)
                }
            }
        }
    }

    @MainActor
    @Test("under Reduce Motion the pill's dots and bars land on their targets on the first frame")
    func pillHonorsReduceMotion() throws {
        typealias D = IndicatorWaveformDynamics
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.showFloatingIndicator = false
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store)
        // Synchronous on purpose: no other test can run while the override is set.
        FloatingIndicatorController.testingReducesMotion = true
        defer {
            FloatingIndicatorController.testingReducesMotion = nil
            indicator.close()
            try? FileManager.default.removeItem(at: directory)
        }
        func pill() throws -> HoverIndicatorView {
            try #require(NSApp.windows.filter(\.isVisible).flatMap { $0.contentView?.subviews ?? [] }
                .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
        }

        // Voice dots: loud speech, then processing holds the still shimmer at once.
        indicator.setDictationState(.preparing, config: config)
        indicator.setDictationState(.recording, config: config)
        indicator.powerProvider = { 0 }
        for _ in 0..<5 { indicator.tickWaveformForTesting() }
        let dots = { try pill().layer?.sublayers?.filter { $0.frame.width == 2.5 } ?? [] }
        #expect(try dots().contains { $0.frame.height > 5 })
        indicator.setDictationState(.transcribing, config: config)
        #expect(indicator.compactTranscribing)
        indicator.tickWaveformForTesting()
        #expect(try dots().count == D.dotCount)
        for (index, dot) in try dots().enumerated() {
            let shimmer = D.shimmerDot(index: index, count: D.dotCount, elapsed: 0, reduceMotion: true)
            #expect(abs(dot.frame.height - shimmer.height) < 1e-6, "dot \(index) height \(dot.frame.height)")
            #expect(abs(CGFloat(dot.opacity) - shimmer.opacity) < 1e-4, "dot \(index) opacity \(dot.opacity)")
        }
        indicator.setDictationState(.idle, config: config)

        // Synthetic bars (Computer Use keeps them): waiting bars stand still at once.
        indicator.instructionMode = .computerUse
        indicator.setPreparingWaveformWaiting(config: config)
        indicator.tickWaveformForTesting()
        let bars = try pill().layer?.sublayers?.filter { $0.cornerRadius == 1.5 && $0.frame.width == 3 } ?? []
        #expect(bars.count == 5)
        for (index, bar) in bars.enumerated() {
            let target = D.syntheticBar(.waiting, index: index, count: 5, elapsed: 0, reduceMotion: true)
            #expect(abs(bar.frame.height - (3 + 11 * target.amplitude)) < 1e-6, "bar \(index) height \(bar.frame.height)")
            #expect(abs(CGFloat(bar.opacity) - target.opacity) < 1e-4, "bar \(index) opacity \(bar.opacity)")
        }
    }

    @MainActor
    @Test("the pill reuses its cached colours on every state change")
    func pillReusesCachedColors() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.showFloatingIndicator = false
        config.recordingColorHex = "a1b2c4" // A colour no other test uses.
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        for _ in 0..<2 {
            for state in [DictationState.preparing, .recording, .transcribing, .idle] {
                indicator.setDictationState(state, config: config)
            }
        }
        #expect(RecordingIndicatorColors.derivations["a1b2c4"] == 1)
    }

    @MainActor
    @Test("only a finished plain dictation shrinks as it fades")
    func onlyPlainDictationShrinksOnExit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.showFloatingIndicator = false
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        func pill() throws -> HoverIndicatorView {
            try #require(NSApp.windows.filter(\.isVisible).flatMap { $0.contentView?.subviews ?? [] }
                .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
        }
        let scale: CGFloat = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1 : 0.94
        // Let each pill finish fading in so its exit dissolves rather than cuts.
        indicator.setDictationState(.recording, config: config)
        let dictation = try pill()
        try #require(try await Self.waitUntil { dictation.window?.alphaValue == 1 })
        indicator.setDictationState(.idle, config: config)
        #expect(dictation.window?.isVisible == true, "The finished pill dissolves rather than cuts")
        #expect(dictation.layer?.transform.m11 == scale)
        #expect(dictation.layer?.transform.m22 == scale)

        indicator.setMeetingRecording(true, config: config)
        let meeting = try pill()
        try #require(try await Self.waitUntil { meeting.window?.alphaValue == 1 })
        indicator.setMeetingRecording(false, config: config)
        // It dissolves too, so an identity transform means it did not shrink.
        #expect(meeting.window?.isVisible == true)
        #expect(CATransform3DIsIdentity(try #require(meeting.layer?.transform)))
    }

    @MainActor
    @Test("dictation keeps one pill from press to dismissal", arguments: [false, true])
    func dictationKeepsOnePill(startupPending: Bool) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.showFloatingIndicator = false
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        let pill = NSSize(width: 76, height: 22)
        indicator.microphoneStartupPending = startupPending
        indicator.setDictationState(.preparing, config: config)
        #expect(!indicator.showsMicrophoneStartupLabel, "A fast startup never shows text")
        #expect(indicator.currentFrame?.size == pill)
        indicator.microphoneStartupPending = false
        indicator.setDictationState(.recording, config: config)
        #expect(indicator.currentFrame?.size == pill)
        indicator.setDictationState(.transcribing, config: config)
        #expect(indicator.compactTranscribing)
        #expect(indicator.currentFrame?.size == pill)
        // As before, the transcribing pill is not a control: the retired cancel
        // glyph must not discard finished speech.
        var cancels = 0
        indicator.onCancelDictation = { cancels += 1 }
        indicator.handleClick(atX: 10)
        #expect(cancels == 0)
        indicator.setDictationState(.idle, config: config)
        #expect(!indicator.compactTranscribing)
        // The finished pill dissolves, but the controller releases it at once.
        #expect(indicator.currentFrame == nil)
        indicator.setDictationState(.preparing, config: config)
        #expect(indicator.currentFrame?.size == pill, "A new press builds a fresh pill mid-dissolve")
    }

    @MainActor
    @Test("plain dictation never relabels; instructions and meeting overlap keep their labels")
    func plainDictationNeverRelabels() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.showFloatingIndicator = false
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        let pill = NSSize(width: 76, height: 22)
        // A slow microphone keeps the waiting dots rather than a Connecting label.
        indicator.microphoneStartupPending = true
        indicator.setDictationState(.preparing, config: config)
        try await Task.sleep(for: .seconds(1))
        #expect(!indicator.showsMicrophoneStartupLabel)
        #expect(indicator.currentFrame?.size == pill)
        indicator.microphoneStartupPending = false
        indicator.setDictationState(.recording, config: config)
        indicator.setDictationState(.transcribing, config: config)
        try await Task.sleep(for: .seconds(5))
        #expect(indicator.compactTranscribing, "Slow transcription keeps the quiet pill")
        #expect(indicator.currentFrame?.size == pill)
        // A custom status still shows its label.
        indicator.setTranscribingTitle("Parsing command", config: config)
        #expect(!indicator.compactTranscribing)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try #require(indicator.currentFrame).width > pill.width)
        // Quill, Computer Use and dictation over a meeting keep their labelled pill.
        for mode in [FloatingIndicatorController.InstructionMode.quill, .computerUse] {
            indicator.setDictationState(.idle, config: config)
            indicator.instructionMode = mode
            indicator.setDictationState(.recording, config: config)
            indicator.setDictationState(.transcribing, config: config)
            #expect(!indicator.compactTranscribing)
        }
        indicator.setDictationState(.idle, config: config)
        indicator.setMeetingRecording(true, config: config)
        indicator.setDictationState(.recording, config: config)
        indicator.setDictationState(.transcribing, config: config)
        #expect(!indicator.compactTranscribing)
        indicator.setDictationState(.idle, config: config)
        indicator.setMeetingRecording(false, config: config)
        // Their slow microphone startup still explains itself.
        indicator.instructionMode = .computerUse
        indicator.microphoneStartupPending = true
        indicator.setDictationState(.preparing, config: config)
        try await Task.sleep(for: .seconds(FloatingIndicatorController.microphoneStartupLabelDelay + 0.25))
        #expect(indicator.showsMicrophoneStartupLabel)
        indicator.microphoneStartupPending = false
        indicator.setDictationState(.idle, config: config)
    }

    @MainActor
    @Test("the Connecting delay counts from the preparing pill's appearance")
    func startupLabelRemainingDelay() {
        let shown = Date(timeIntervalSinceReferenceDate: 1000)
        let delay = FloatingIndicatorController.microphoneStartupLabelDelay
        func remaining(after seconds: TimeInterval) -> TimeInterval {
            FloatingIndicatorController.microphoneStartupLabelRemainingDelay(
                shownAt: shown, now: shown.addingTimeInterval(seconds))
        }
        #expect(remaining(after: 0) == delay)
        #expect(abs(remaining(after: 0.45) - (delay - 0.45)) < 1e-9)
        #expect(remaining(after: delay) == 0)
        #expect(remaining(after: 5) == 0, "Already past: no further wait")
        #expect(remaining(after: -1) == delay, "A clock step back never lengthens the wait")
    }

    @MainActor
    @Test("a startup that becomes pending after the deadline shows Connecting at once")
    func lateStartupShowsLabelAtOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.showFloatingIndicator = false
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        // Preparation shows the waiting pill before the microphone starts opening.
        indicator.instructionMode = .computerUse
        indicator.setPreparingWaveformWaiting(config: config)
        #expect(indicator.currentFrame != nil)
        #expect(!indicator.showsMicrophoneStartupLabel)
        try await Task.sleep(for: .seconds(FloatingIndicatorController.microphoneStartupLabelDelay + 0.1))
        #expect(!indicator.showsMicrophoneStartupLabel, "Nothing is pending yet")
        indicator.microphoneStartupPending = true
        indicator.setPreparingWaveformWaiting(config: config)
        #expect(indicator.showsMicrophoneStartupLabel, "The pill has waited 0.6 s already")
        indicator.microphoneStartupPending = false
        indicator.setDictationState(.idle, config: config)

        // Pending early still waits out the 0.6 s from the pill's appearance.
        indicator.instructionMode = .computerUse
        let appeared = ContinuousClock.now
        indicator.setPreparingWaveformWaiting(config: config)
        indicator.microphoneStartupPending = true
        indicator.setPreparingWaveformWaiting(config: config)
        #expect(!indicator.showsMicrophoneStartupLabel)
        try #require(try await Self.waitUntil { indicator.showsMicrophoneStartupLabel })
        #expect(ContinuousClock.now - appeared >= .seconds(FloatingIndicatorController.microphoneStartupLabelDelay))
        indicator.microphoneStartupPending = false
        indicator.setDictationState(.idle, config: config)
    }

    @MainActor
    @Test("hold shows only the dots; hands-free adds cancel and a finish check")
    func dictationControlsMatchMode() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.showFloatingIndicator = false
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var cancels = 0, stops = 0
        indicator.onCancelDictation = { cancels += 1 }
        indicator.onStopToggleDictation = { stops += 1 }
        func pill() throws -> HoverIndicatorView {
            try #require(NSApp.windows.filter(\.isVisible).flatMap { $0.contentView?.subviews ?? [] }
                .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
        }
        func showsCancel(_ pill: HoverIndicatorView) -> Bool {
            pill.subviews.contains { ($0 as? NSTextField)?.stringValue == "\u{2715}" && !$0.isHidden && $0.alphaValue > 0 }
        }
        func finish(_ pill: HoverIndicatorView) -> CALayer? {
            pill.layer?.sublayers?.first { $0.frame.size == CGSize(width: 14, height: 14)
                && $0.cornerRadius == 7 && !$0.isHidden && $0.opacity > 0 }
        }
        /// No AppKit or Core Animation step is still in flight on the cancel glyph.
        func cancelAtRest(_ pill: HoverIndicatorView) -> Bool {
            pill.subviews.filter { ($0 as? NSTextField)?.stringValue == "\u{2715}" }
                .allSatisfy { $0.layer?.animationKeys()?.isEmpty ?? true }
        }
        indicator.setDictationState(.recording, config: config)
        let hold = try pill()
        #expect(hold.bounds.size == NSSize(width: 76, height: 22))
        #expect(hold.layer?.sublayers?.filter { $0.frame.width == 2.5 }.count == IndicatorWaveformDynamics.dotCount)
        #expect(hold.layer?.sublayers?.contains { $0.frame == hold.bounds && $0.backgroundColor?.alpha == 1 } == true,
                "A solid surface")
        #expect(abs((hold.layer?.borderColor?.alpha ?? 0) - 0.14) < 0.001)
        #expect(!showsCancel(hold))
        #expect(hold.layer?.sublayers?.contains { $0.frame.size == CGSize(width: 6, height: 6) } == false)
        #expect(finish(hold) == nil)
        indicator.setDictationState(.idle, config: config)

        indicator.isToggleDictation = true
        indicator.setDictationState(.recording, config: config)
        let handsFree = try pill()
        #expect(handsFree.bounds.size == NSSize(width: 76, height: 22))
        #expect(showsCancel(handsFree))
        let check = try #require(finish(handsFree))
        #expect(check.frame.maxX == 72, "4 pt from the right edge")
        indicator.handleClick(atX: check.frame.midX)
        #expect(stops == 1)
        indicator.handleClick(atX: 10)
        #expect(cancels == 1)
        // Let the pill finish appearing, so the stop's fades start from rest
        // rather than racing the appearance on a loaded main actor.
        try #require(try await Self.waitUntil {
            handsFree.window?.alphaValue == 1 && showsCancel(handsFree) && cancelAtRest(handsFree)
        })
        // On stop, even after handleToggleStop clears isToggleDictation before
        // `.transcribing`, the pill keeps its 76×22 width while controls fade out.
        indicator.isToggleDictation = false
        indicator.setDictationState(.transcribing, config: config)
        #expect(indicator.compactTranscribing)
        #expect(finish(handsFree) == nil)
        let keptWidth = NSSize(width: 76, height: 22)
        #expect(try await Self.waitUntil {
            indicator.currentFrame?.size == keptWidth && !showsCancel(handsFree) && cancelAtRest(handsFree)
        })
        #expect(indicator.currentFrame?.size == keptWidth)
        #expect(!showsCancel(handsFree))
        // The next held take starts and stays at 76×22.
        indicator.setDictationState(.idle, config: config)
        indicator.setDictationState(.preparing, config: config)
        indicator.setDictationState(.recording, config: config)
        indicator.setDictationState(.transcribing, config: config)
        #expect(indicator.currentFrame?.size == NSSize(width: 76, height: 22))
    }

    @MainActor
    @Test("deepened solid pill draws white marks, deepened fill, and deepened finish check")
    func lightAccentDrawsDarkMarks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.showFloatingIndicator = false
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        func components(_ color: CGColor?) -> [CGFloat] {
            guard let color, let ns = NSColor(cgColor: color)?.usingColorSpace(.sRGB) else { return [] }
            return [ns.redComponent, ns.greenComponent, ns.blueComponent]
        }
        func matches(_ color: CGColor?, _ expected: NSColor) -> Bool {
            let a = components(color), b = components(expected.cgColor)
            return a.count == 3 && zip(a, b).allSatisfy { abs($0 - $1) < 0.002 }
        }
        indicator.isToggleDictation = true
        defer { indicator.isToggleDictation = false }
        for (hex, ink) in [("f59e0b", NSColor.white),
                           ("ef4444", NSColor.white),
                           ("8b5cf6", NSColor.white),
                           ("1e1e2e", NSColor.white)] {
            config.recordingColorHex = hex
            indicator.setDictationState(.recording, config: config)
            let pill = try #require(NSApp.windows.filter(\.isVisible).flatMap { $0.contentView?.subviews ?? [] }
                .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
            let expectedSurface = FloatingIndicatorController.solidSurface(hex: hex)
            #expect(IndicatorWaveformDynamics.contrastRatio(.white, expectedSurface) >= 4.5, "\(hex) contrast")
            let fill = try #require(pill.layer?.sublayers?.first {
                $0.frame == pill.bounds && $0.backgroundColor?.alpha == 1
            })
            #expect(matches(fill.backgroundColor, expectedSurface), "\(hex) live fill")
            let dots = pill.layer?.sublayers?.filter { $0.frame.width == 2.5 } ?? []
            #expect(dots.count == IndicatorWaveformDynamics.dotCount)
            #expect(dots.allSatisfy { matches($0.backgroundColor, ink) }, "\(hex) dots")
            let circle = try #require(pill.layer?.sublayers?.first {
                $0.frame.size == CGSize(width: 14, height: 14) && $0.cornerRadius == 7 })
            #expect(matches(circle.backgroundColor, ink), "\(hex) finish circle")
            let check = try #require(circle.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
            #expect(matches(check.strokeColor, expectedSurface), "\(hex) finish check stroke")
            let cancel = try #require(pill.subviews.compactMap { $0 as? NSTextField }
                .first { $0.stringValue == "\u{2715}" })
            #expect(matches(cancel.textColor?.cgColor, ink), "\(hex) cancel")
            // The Classic idle pill shares the solid surface, so its mark follows the same ink.
            var idle = config
            idle.showFloatingIndicator = true
            indicator.setDictationState(.idle, config: idle)
            let idlePill = try #require(NSApp.windows.filter(\.isVisible).flatMap { $0.contentView?.subviews ?? [] }
                .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
            let idleFill = try #require(idlePill.layer?.sublayers?.first {
                $0.frame == idlePill.bounds && $0.backgroundColor?.alpha == 1
            })
            #expect(matches(idleFill.backgroundColor, expectedSurface), "\(hex) idle fill")
            let mark = try #require(idlePill.subviews.compactMap { $0 as? NSImageView }.first { !$0.isHidden })
            #expect(matches(mark.contentTintColor?.cgColor, ink), "\(hex) idle mark")
        }
    }

    @MainActor
    @Test("a dictation that heard nothing says so in the pill, then leaves",
          arguments: [DictationState.recording, .transcribing])
    func nothingHeardSaysSo(endingIn finalState: DictationState) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.showFloatingIndicator = false
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        indicator.setDictationState(.recording, config: config)
        if finalState == .transcribing { indicator.setDictationState(.transcribing, config: config) }
        try await Task.sleep(for: .milliseconds(150))
        let pill = try #require(NSApp.windows.filter(\.isVisible).flatMap { $0.contentView?.subviews ?? [] }
            .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
        indicator.showNothingHeard()
        #expect(indicator.isShowingNothingHeard)
        // The controller's idle update follows at once; the words stay.
        indicator.setDictationState(.idle, config: config)
        #expect(indicator.isShowingNothingHeard)
        func words() -> NSTextField? {
            pill.subviews.compactMap { $0 as? NSTextField }
                .first { $0.stringValue == "Didn't catch that" && !$0.isHidden && $0.alphaValue > 0 }
        }
        func settled() -> Bool {
            indicator.currentFrame?.size == FloatingIndicatorController.nothingHeardSize && words() != nil
                && pill.layer?.sublayers?.contains { $0.frame.width == 2.5 } == false
        }
        let clock = ContinuousClock()
        var deadline = clock.now.advanced(by: .seconds(3))
        while !settled(), clock.now < deadline { try await Task.sleep(for: .milliseconds(30)) }
        #expect(settled(), "The dots give way to the words and the pill widens to 128")
        #expect(words()?.font?.pointSize == 12)
        #expect(pill.layer?.sublayers?.contains { $0.frame == pill.bounds && $0.backgroundColor?.alpha == 1 } == true,
                "The same solid surface")
        // After 1.5 s the pill leaves as any finished dictation does.
        deadline = clock.now.advanced(by: .seconds(4))
        while indicator.isShowingNothingHeard, clock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(!indicator.isShowingNothingHeard)
        #expect(indicator.currentFrame == nil)
    }

    @MainActor
    @Test("Didn't catch that reads in white on every deepened solid pill preset")
    func nothingHeardWordsStayReadable() throws {
        func rgb(_ color: NSColor?) -> [CGFloat] {
            guard let srgb = color?.usingColorSpace(.sRGB) else { return [] }
            return [srgb.redComponent, srgb.greenComponent, srgb.blueComponent]
        }
        for (hex, ink) in [("f59e0b", NSColor.white),
                           ("ef4444", NSColor.white),
                           ("8b5cf6", NSColor.white),
                           ("1e1e2e", NSColor.white)] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let store = makeTestConfigStore(supportDirectory: directory)
            var config = AppConfig()
            config.indicatorAnchor = .bottomLeading
            config.showFloatingIndicator = false
            config.recordingColorHex = hex
            store.save(config)
            let indicator = FloatingIndicatorController(configStore: store)
            defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
            indicator.setDictationState(.recording, config: config)
            let pill = try #require(NSApp.windows.filter(\.isVisible).flatMap { $0.contentView?.subviews ?? [] }
                .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
            #expect(indicator.showNothingHeard())
            let words = try #require(pill.subviews.compactMap { $0 as? NSTextField }
                .first { $0.stringValue == FloatingIndicatorController.nothingHeardTitle })
            #expect(zip(rgb(words.textColor), rgb(ink)).allSatisfy { abs($0 - $1) < 0.002 }
                    && rgb(words.textColor).count == 3, "\(hex) words")
            indicator.setDictationState(.idle, config: config)
        }
    }

    @MainActor
    @Test("a new dictation retires Didn't catch that at once")
    func newDictationRetiresNothingHeard() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.showFloatingIndicator = false
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        indicator.setDictationState(.recording, config: config)
        indicator.showNothingHeard()
        indicator.setDictationState(.idle, config: config)
        #expect(indicator.isShowingNothingHeard)
        indicator.setDictationState(.preparing, config: config)
        #expect(!indicator.isShowingNothingHeard)
        #expect(indicator.currentFrame?.size == NSSize(width: 76, height: 22), "A fresh pill for the new press")
        // The retired message's timer must not end the new dictation.
        try await Task.sleep(for: .milliseconds(1700))
        #expect(indicator.state == .preparing)
        #expect(indicator.currentFrame?.size == NSSize(width: 76, height: 22))
    }

    @MainActor
    @Test("Didn't catch that is for plain dictation only")
    func nothingHeardIsPlainOnly() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.showFloatingIndicator = false
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        indicator.showNothingHeard()
        #expect(!indicator.isShowingNothingHeard, "Nothing to explain while idle")
        indicator.instructionMode = .quill
        indicator.setDictationState(.recording, config: config)
        indicator.showNothingHeard()
        #expect(!indicator.isShowingNothingHeard)
        indicator.setDictationState(.idle, config: config)
        indicator.setMeetingRecording(true, config: config)
        indicator.setDictationState(.recording, config: config)
        indicator.showNothingHeard()
        #expect(!indicator.isShowingNothingHeard)
        indicator.setDictationState(.idle, config: config)
        indicator.setMeetingRecording(false, config: config)
    }

    @MainActor
    @Test("the hold hint appears only when the pill is free and yields to a new dictation")
    func holdHintYieldsToDictation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.showFloatingIndicator = false
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        #expect(indicator.canShowHoldHint)
        indicator.showHoldHint(keyLabel: "Right ⌥")
        #expect(indicator.isShowingHoldHint)
        #expect(indicator.currentFrame == nil, "A quick tap leaves no pill")
        #expect(!indicator.canShowHoldHint, "One hint at a time")
        indicator.setDictationState(.preparing, config: config)
        #expect(!indicator.isShowingHoldHint)
        #expect(!indicator.canShowHoldHint)
        indicator.setDictationState(.idle, config: config)
        indicator.showCopiedCard(text: "Copied words", recent: [])
        #expect(!indicator.canShowHoldHint, "The Copied card keeps its place")
    }

    @MainActor
    @Test("notch Copied and hold-hint statuses survive idle refreshes and release payload on end")
    func notchStatusSurvivesIdleRefreshAndReleasesPayload() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .notch
        config.showFloatingIndicator = false
        store.save(config)
        let notch = NotchIndicatorController(resolveGeometry: { s in
            NotchIndicatorGeometry(cutout: CGRect(x: s.frame.midX - 90, y: s.frame.maxY - 32, width: 180, height: 32), wingWidth: 110)
        })
        let indicator = FloatingIndicatorController(configStore: store, notchIndicator: notch)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        indicator.setDictationState(.idle, config: config)

        indicator.showCopiedCard(text: "Private words", recent: [(text: "Prev", age: "1m ago")])
        #expect(notch.status == .copied)
        #expect(indicator.hasCopiedCardContentForTesting)
        let copiedDeadline = try #require(notch.statusDismissAt)
        indicator.ensureVisible(config: config)
        indicator.setState(.idle, config: config)
        #expect(notch.status == .copied)
        #expect(notch.statusDismissAt == copiedDeadline)
        #expect(indicator.hasCopiedCardContentForTesting)
        notch.hide()
        #expect(!indicator.hasCopiedCardContentForTesting)

        indicator.showCopiedCard(text: "Replaced words", recent: [])
        #expect(indicator.hasCopiedCardContentForTesting)
        indicator.setDictationState(.preparing, config: config)
        #expect(!indicator.hasCopiedCardContentForTesting)
        indicator.setDictationState(.idle, config: config)

        indicator.showHoldHint(keyLabel: "Right ⌥")
        #expect(notch.status == .hint)
        let hintDeadline = try #require(notch.statusDismissAt)
        indicator.ensureVisible(config: config)
        indicator.setState(.idle, config: config)
        #expect(notch.status == .hint)
        #expect(notch.statusDismissAt == hintDeadline)
        indicator.setDictationState(.preparing, config: config)
        #expect(notch.status != .hint)
    }

    @MainActor
    @Test("closing and reopening an expanded idle pill clears its hover state")
    func idleHoverCloseReopen() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.indicatorHoverStyle = .classic
        store.save(config)
        var pointer = NSPoint(x: -100_000, y: -100_000)
        let indicator = FloatingIndicatorController(configStore: store, pointerLocation: { pointer })
        defer {
            indicator.close()
            try? FileManager.default.removeItem(at: directory)
        }
        indicator.setState(.idle, config: config)
        try await Task.sleep(for: .milliseconds(300))
        let compact = try #require(indicator.currentFrame)
        pointer = NSPoint(x: compact.midX, y: compact.midY)
        indicator.setHovered(true)
        try await Task.sleep(for: .milliseconds(350))
        #expect(try #require(indicator.currentFrame).width > compact.width)
        // A visibility toggle can destroy the panel without a mouse-exit event.
        indicator.pointerInteractionBegan()
        indicator.close()
        pointer = NSPoint(x: -100_000, y: -100_000)
        indicator.ensureVisible(config: config)
        try await Task.sleep(for: .milliseconds(400))
        #expect(indicator.currentFrame?.size == compact.size)
        // Closing during a press must not leave the new panel unable to hover.
        let reopened = try #require(indicator.currentFrame)
        pointer = NSPoint(x: reopened.midX, y: reopened.midY)
        indicator.setHovered(true)
        try await Task.sleep(for: .milliseconds(350))
        #expect(try #require(indicator.currentFrame).width > compact.width)
    }

    @MainActor
    @Test("idle hover reconciles resize and preserves subsequent exit delivery", arguments: [false, true])
    func idleHoverTrackingSurvivesResize(leavesDuringExpansion: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.indicatorHoverStyle = .classic
        store.save(config)
        var pointer = NSPoint(x: -100_000, y: -100_000)
        let indicator = FloatingIndicatorController(configStore: store, pointerLocation: { pointer })
        defer {
            indicator.close()
            try? FileManager.default.removeItem(at: directory)
        }
        indicator.setState(.idle, config: config)
        try await Task.sleep(for: .milliseconds(300))
        let compact = try #require(indicator.currentFrame)
        pointer = NSPoint(x: compact.midX, y: compact.midY)
        let pill = try #require(NSApp.windows.flatMap { $0.contentView?.subviews ?? [] }
            .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
        // AppKit may defer its first tracking-area update in a headless test host.
        pill.updateTrackingAreas()
        let tracking = try #require(pill.trackingAreas.first)
        indicator.setHovered(true)
        if leavesDuringExpansion {
            try await Task.sleep(for: .milliseconds(50))
        } else {
            try await Task.sleep(for: .milliseconds(350))
            #expect(pill.trackingAreas.first === tracking)
            // A resize-related exit sees the pointer still inside; it must
            // neither collapse nor destroy the tracking area's inside state.
            try deliverExit(to: pill)
            try await Task.sleep(for: .milliseconds(200))
            #expect(try #require(indicator.currentFrame).width > compact.width)
        }
        pointer = NSPoint(x: -100_000, y: -100_000)
        // Resizing keeps the tracking area alive, so the normal exit remains
        // deliverable both during expansion and after a spurious inside check.
        #expect(pill.trackingAreas.first === tracking)
        try deliverExit(to: pill)
        try await Task.sleep(for: .milliseconds(650))
        #expect(indicator.currentFrame?.size == compact.size)
    }

    @MainActor
    @Test("idle hover stays expanded during drag and resumes checking after release inside")
    func idleHoverDragRecovery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        store.save(config)
        var pointer = NSPoint(x: -100_000, y: -100_000)
        let indicator = FloatingIndicatorController(configStore: store, pointerLocation: { pointer })
        defer {
            indicator.close()
            try? FileManager.default.removeItem(at: directory)
        }
        indicator.setState(.idle, config: config)
        try await Task.sleep(for: .milliseconds(300))
        let compact = try #require(indicator.currentFrame)
        let inside = NSPoint(x: compact.midX, y: compact.midY)
        pointer = inside
        indicator.setHovered(true)
        try await Task.sleep(for: .milliseconds(350))
        let expanded = try #require(indicator.currentFrame)
        indicator.pointerInteractionBegan()
        pointer = NSPoint(x: -100_000, y: -100_000)
        try await Task.sleep(for: .milliseconds(350))
        #expect(indicator.currentFrame == expanded)
        pointer = inside
        indicator.pointerInteractionEnded()
        try await Task.sleep(for: .milliseconds(350))
        #expect(indicator.currentFrame == expanded)
        pointer = NSPoint(x: -100_000, y: -100_000)
        let pill = try #require(NSApp.windows.flatMap { $0.contentView?.subviews ?? [] }
            .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
        try deliverExit(to: pill)
        try await Task.sleep(for: .milliseconds(650))
        #expect(indicator.currentFrame?.size == compact.size)
    }

    @MainActor
    @Test("idle hover checks do not retire other pill presentations", arguments: ["loading", "notice", "recording"])
    func idleHoverPresentationChange(presentation: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.indicatorHoverStyle = .classic
        config.dictationHotkey.label = "Fn"
        store.save(config)
        var pointer = NSPoint(x: -100_000, y: -100_000)
        let indicator = FloatingIndicatorController(configStore: store, pointerLocation: { pointer })
        defer {
            indicator.close()
            try? FileManager.default.removeItem(at: directory)
        }
        indicator.setState(.idle, config: config)
        try await Task.sleep(for: .milliseconds(300))
        let compact = try #require(indicator.currentFrame)
        pointer = NSPoint(x: compact.midX, y: compact.midY)
        indicator.setHovered(true)
        // Replace the hover before yielding the main actor to its animation completion.
        let screen = try #require(NSScreen.main?.visibleFrame)
        let size: NSSize
        let center: CGPoint
        let hoverSize = FloatingIndicatorController.idleHoverPillSize(
            hotkeyLabel: config.dictationHotkey.label, screenWidth: screen.width,
            isToggle: config.isDictationCombinationToggle)
        let hoverCenter = CGPoint(x: compact.minX + hoverSize.width / 2, y: compact.minY + hoverSize.height / 2)
        switch presentation {
        case "loading":
            size = indicator.loadingPillSize(message: "Transcribing audio…", screen: screen)
            center = hoverCenter
            indicator.showLoading("Transcribing audio…")
        case "notice":
            size = indicator.warningPillSize(message: "Microphone unavailable", icon: "⚡",
                                             font: AppFonts.font(size: 11, weight: .medium), screen: screen)
            center = hoverCenter
            indicator.showWarning("Microphone unavailable", duration: 60)
        default:
            size = FloatingIndicatorController.recordingPillSize(
                handsFree: false, insertionStopTitle: nil, cursorInsertionStopped: false)
            center = FloatingIndicatorController.anchorCenter(.bottomLeading, in: screen, size: size)
            indicator.setState(.recording, config: config)
        }
        pointer = NSPoint(x: -100_000, y: -100_000)
        let expected = NSRect(x: min(max(center.x - size.width / 2, screen.minX), screen.maxX - size.width),
                              y: min(max(center.y - size.height / 2, screen.minY), screen.maxY - size.height),
                              width: size.width, height: size.height)
        func matchesDestination(_ frame: NSRect) -> Bool {
            abs(frame.minX - expected.minX) <= 1 && abs(frame.minY - expected.minY) <= 1 &&
                abs(frame.width - expected.width) <= 1 && abs(frame.height - expected.height) <= 1
        }

        // One observation at the requested destination suffices, even when the
        // CI main actor resumes after the entrance animation has already ended.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        var frame = try #require(indicator.currentFrame)
        while !matchesDestination(frame), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            frame = try #require(indicator.currentFrame)
        }
        try #require(matchesDestination(frame), "Expected \(expected), reached \(frame)")
        // Allow the stale hover completion and deferred exit a turn; neither
        // may move or collapse the replacement presentation.
        try await Task.sleep(for: .milliseconds(400))
        let current = try #require(indicator.currentFrame)
        #expect(matchesDestination(current), "Expected \(expected), ended at \(current)")
    }

    @MainActor
    @Test("transparent shortcut canvas does not keep the idle hint hovered")
    func idleHoverShortcutCanvas() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.indicatorHoverStyle = .shortcutPill
        store.save(config)
        var pointer = NSPoint(x: -100_000, y: -100_000)
        let indicator = FloatingIndicatorController(configStore: store, pointerLocation: { pointer })
        defer {
            indicator.close()
            try? FileManager.default.removeItem(at: directory)
        }
        indicator.setState(.idle, config: config)
        try await Task.sleep(for: .milliseconds(300))
        let pill = try #require(NSApp.windows.flatMap { $0.contentView?.subviews ?? [] }
            .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
        let window = try #require(pill.window)
        let resting = indicator.pointerInteractiveRect(in: pill.bounds)
        let restingScreen = window.convertToScreen(pill.convert(resting, to: nil))
        pointer = NSPoint(x: restingScreen.midX, y: restingScreen.midY)
        indicator.setHovered(true)
        try await Task.sleep(for: .milliseconds(350))
        let expanded = indicator.pointerInteractiveRect(in: pill.bounds)
        #expect(expanded.width > resting.width)
        #expect(pill.trackingAreas.first?.options.contains(.assumeInside) == true)
        let corner = NSPoint(x: pill.bounds.minX + 1, y: pill.bounds.maxY - 1)
        #expect(!expanded.contains(corner))
        let cornerInWindow = pill.convert(corner, to: nil)
        pointer = window.convertToScreen(NSRect(origin: cornerInWindow, size: .zero)).origin
        // Still inside the panel, but outside the visible interactive hint.
        #expect(window.frame.contains(pointer))
        try deliverExit(to: pill)
        try await Task.sleep(for: .milliseconds(650))
        #expect(indicator.pointerInteractiveRect(in: pill.bounds) == resting)
    }

    @MainActor
    @Test("geometry completion reconciles a stationary pointer without an exit event")
    func idleHoverGeometryCompletion() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        store.save(config)
        var pointer = NSPoint(x: -100_000, y: -100_000)
        let indicator = FloatingIndicatorController(configStore: store, pointerLocation: { pointer })
        defer {
            indicator.close()
            try? FileManager.default.removeItem(at: directory)
        }
        indicator.setState(.idle, config: config)
        try await Task.sleep(for: .milliseconds(300))
        let compact = try #require(indicator.currentFrame)
        pointer = NSPoint(x: compact.midX, y: compact.midY)
        indicator.setHovered(true)
        try await Task.sleep(for: .milliseconds(350))
        #expect(try #require(indicator.currentFrame).width > compact.width)
        // Move the indicator under the stationary cursor without an exit event.
        config.indicatorAnchor = .topTrailing
        store.save(config)
        indicator.ensureVisible(config: config)
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline,
              indicator.currentFrame?.size != compact.size || indicator.currentFrame?.contains(pointer) != false {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(indicator.currentFrame?.size == compact.size)
        #expect(indicator.currentFrame?.contains(pointer) == false)
    }

    @MainActor
    @Test("stationary idle hover performs no recurring pointer checks", arguments: [IndicatorHoverStyle.classic, .shortcutPill])
    func idleHoverDoesNotPoll(style: IndicatorHoverStyle) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.indicatorHoverStyle = style
        store.save(config)
        var pointer = NSPoint(x: -100_000, y: -100_000)
        var reads = 0
        let indicator = FloatingIndicatorController(configStore: store, pointerLocation: {
            reads += 1
            return pointer
        })
        defer {
            indicator.close()
            try? FileManager.default.removeItem(at: directory)
        }
        indicator.setState(.idle, config: config)
        try await Task.sleep(for: .milliseconds(300))
        let pill = try #require(NSApp.windows.flatMap { $0.contentView?.subviews ?? [] }
            .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
        let window = try #require(pill.window)
        let rect = window.convertToScreen(pill.convert(indicator.pointerInteractiveRect(in: pill.bounds), to: nil))
        pointer = NSPoint(x: rect.midX, y: rect.midY)
        var geometryReconciled = false
        indicator.testingHoverGeometryReconciled = { geometryReconciled = true }
        indicator.setHovered(true)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        var previousFrame = try #require(indicator.currentFrame)
        var previousReads = reads
        var stableSamples = 0
        while (!geometryReconciled || stableSamples < 3), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            let frame = try #require(indicator.currentFrame)
            stableSamples = frame == previousFrame && reads == previousReads ? min(stableSamples + 1, 3) : 0
            previousFrame = frame
            previousReads = reads
        }
        try #require(geometryReconciled, "The hover geometry completion did not run")
        try #require(stableSamples == 3, "The hover entrance did not settle")
        let settledReads = reads
        try await Task.sleep(for: .milliseconds(500))
        #expect(reads == settledReads)
        try deliverExit(to: pill) // A spurious exit while still inside checks once.
        try await Task.sleep(for: .milliseconds(300))
        let afterExitReads = reads
        #expect(afterExitReads > settledReads)
        try await Task.sleep(for: .milliseconds(500))
        #expect(reads == afterExitReads)
    }

    @MainActor
    @Test("decorative views use the pill responder while explicit buttons retain their actions")
    func decorativeHitTargets() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 80))
        let pill = HoverIndicatorView(frame: NSRect(x: 20, y: 30, width: 76, height: 22))
        root.addSubview(pill)
        let label = NSTextField(labelWithString: "Pause")
        label.frame = NSRect(x: 0, y: 0, width: 24, height: 22)
        pill.addSubview(label)
        let button = NSButton(title: "Stop", target: nil, action: nil)
        button.frame = NSRect(x: 48, y: 0, width: 28, height: 22)
        pill.addSubview(button)
        #expect(root.hitTest(NSPoint(x: 32, y: 41)) === pill)
        #expect(root.hitTest(NSPoint(x: 80, y: 41)) === button)
    }

    @MainActor
    @Test("visible meeting controls receive the first click after the transcript offsets the pill",
          arguments: [IndicatorAnchor.topLeading, .topTrailing, .bottomLeading, .bottomTrailing, .midTrailing],
          [false, true])
    func meetingControlsWithTranscript(anchor: IndicatorAnchor, paused: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = anchor
        config.showMeetingTranscriptOnIndicatorHover = true
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store)
        defer {
            indicator.close()
            try? FileManager.default.removeItem(at: directory)
        }
        var stopCount = 0
        var pauseCount = 0
        var discardCount = 0
        indicator.onStopMeeting = { stopCount += 1 }
        indicator.onToggleMeetingPause = { pauseCount += 1 }
        indicator.onDiscardMeeting = { discardCount += 1 }
        indicator.powerProvider = { -24 }
        indicator.setMeetingRecording(true, config: config)
        indicator.setMeetingRecordingPaused(paused, config: config)
        // Wait for the real idle-to-recording AppKit transition before hover.
        try await Task.sleep(for: .milliseconds(350))
        indicator.setHovered(true)

        let pill = try #require(NSApp.windows.flatMap { $0.contentView?.subviews ?? [] }
            .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
        let root = try #require(pill.superview)
        #expect(root.bounds.width > pill.bounds.width)
        #expect(pill.bounds.size == NSSize(width: 76, height: 22))
        let buttons = pill.subviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
        #expect(buttons.count == 2)
        // Check the animated geometry after multiple real timer ticks, not just
        // setup: the timer previously moved the bars on top of a control.
        let bars = try #require(pill.layer?.sublayers).filter { $0.cornerRadius == 1.5 && $0.frame.width == 3 }
        #expect(bars.count == 5)
        let waveform = bars.reduce(CGRect.null) { $0.union($1.frame) }
        #expect(waveform.width == 27)
        #expect(waveform.midX == pill.bounds.midX)
        #expect(bars[0].frame.height == bars[4].frame.height)
        #expect(bars[1].frame.height == bars[3].frame.height)
        for button in buttons { #expect(!waveform.intersects(button.frame)) }
        // Resolve through the actual parent hit-test, rather than calling the
        // controller callback directly (which missed this regression).
        for x in [CGFloat(64), 12] {
            let localPoint = NSPoint(x: x, y: pill.bounds.midY)
            let hit = try #require(root.hitTest(pill.convert(localPoint, to: root)) as? NSButton)
            #expect(hit.acceptsFirstMouse(for: nil))
            let action = try #require(hit.action)
            #expect(hit.target === indicator)
            #expect(NSApp.sendAction(action, to: hit.target, from: hit))
        }
        let transcript = try #require(root.subviews.first { $0 !== pill })
        let window = try #require(pill.window)
        let pausePoint = NSPoint(x: transcript.frame.maxX - 92, y: transcript.frame.maxY - 21)
        let pauseEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: pausePoint, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        window.sendEvent(pauseEvent)
        #expect(pauseCount == 1)
        #expect(stopCount == 1)
        #expect(discardCount == 1)
    }

    @MainActor
    @Test("a new meeting pill has matching window and content geometry before animation")
    func newMeetingPillGeometryIsSynchronous() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .custom
        config.indicatorOrigin = CGPointCodable(x: 600, y: 400)
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        indicator.setMeetingRecording(true, config: config)
        let pill = try #require(NSApp.windows.flatMap { $0.contentView?.subviews ?? [] }
            .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
        let window = try #require(pill.window)
        #expect(window.frame.size == NSSize(width: 76, height: 22))
        #expect(indicator.currentFrame == window.frame)
    }

    @MainActor
    @Test("pause and resume retain meeting controls despite late dictation updates", arguments: [false, true])
    func pauseResumeRetainsPill(showIdleIndicator: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .custom
        config.indicatorOrigin = CGPointCodable(x: 600, y: 400)
        config.showFloatingIndicator = showIdleIndicator
        config.showMeetingTranscriptOnIndicatorHover = true
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var paused = false
        indicator.onToggleMeetingPause = {
            paused.toggle()
            indicator.setMeetingRecordingPaused(paused, config: config)
        }
        indicator.powerProvider = { -24 }
        indicator.setMeetingRecording(true, config: config)
        let originalFrame = try #require(indicator.currentFrame)
        indicator.showLoading("Warming up dictation")
        let notice = try #require(indicator.currentFrame)
        #expect(notice.width > originalFrame.width)
        #expect(abs(notice.midX - originalFrame.midX) < 1)
        indicator.hideLoading()
        #expect(indicator.currentFrame == originalFrame)
        for _ in 0..<6 {
            indicator.setHovered(true)
            let pill = try #require(NSApp.windows.flatMap { $0.contentView?.subviews ?? [] }
                .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
            let root = try #require(pill.superview)
            let transcript = try #require(root.subviews.first { $0 !== pill })
            let window = try #require(pill.window)
            let pausePoint = NSPoint(x: transcript.frame.maxX - 92, y: transcript.frame.maxY - 21)
            let event = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown, location: pausePoint, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(event)
            #expect(transcript.superview === root)
            #expect(!transcript.isHidden)
            // Dictation cleanup and warmup share this presentation controller.
            indicator.setState(.idle, config: config)
            indicator.setState(.transcribing, config: config)
            indicator.closeIfIdle()
            #expect(transcript.superview === root)
            #expect(!transcript.isHidden)
            #expect(root.bounds.width > pill.bounds.width)
            // Close only the hover transcript before measuring the compact pill.
            indicator.setHovered(false)
            try await Task.sleep(for: .milliseconds(250))
            let frame = try #require(indicator.currentFrame)
            #expect(abs(frame.midX - originalFrame.midX) < 1)
            #expect(abs(frame.midY - originalFrame.midY) < 1)
            #expect(frame.size == NSSize(width: 76, height: 22))
            #expect(pill.window?.isVisible == true)
            #expect(indicator.powerProvider?() == -24)
        }
        #expect(!paused)
        indicator.setMeetingRecording(false, config: config)
        try await Task.sleep(for: .milliseconds(250))
        if !showIdleIndicator { #expect(indicator.currentFrame == nil) }
    }

    @MainActor
    @Test("visibility refresh preserves the expanded transcript and its pause control", arguments: [false, true])
    func visibilityRefreshPreservesTranscript(paused: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = .custom
        config.indicatorOrigin = CGPointCodable(x: 600, y: 400)
        config.showMeetingTranscriptOnIndicatorHover = true
        store.save(config)
        let indicator = FloatingIndicatorController(configStore: store, pointerLocation: { NSPoint(x: 600, y: 400) })
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var pauseCount = 0
        indicator.onToggleMeetingPause = { pauseCount += 1 }
        indicator.powerProvider = { -24 }
        indicator.setMeetingRecording(true, config: config)
        indicator.setMeetingRecordingPaused(paused, config: config)
        try await Task.sleep(for: .milliseconds(350))
        indicator.setHovered(true)
        let pill = try #require(NSApp.windows.flatMap { $0.contentView?.subviews ?? [] }
            .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
        let root = try #require(pill.superview)
        let transcript = try #require(root.subviews.first { $0 !== pill })
        let window = try #require(pill.window)
        let originalFrame = window.frame
        for _ in 0..<3 {
            indicator.ensureVisible(config: config)
            try await Task.sleep(for: .milliseconds(250))
            #expect(transcript.superview === root)
            #expect(!transcript.isHidden)
            #expect(root.bounds.contains(transcript.frame))
            #expect(root.bounds.contains(pill.frame))
            #expect(window.frame == originalFrame)
            let pausePoint = NSPoint(x: transcript.frame.maxX - 92, y: transcript.frame.maxY - 21)
            let event = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown, location: pausePoint, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
        #expect(pauseCount == 3)
        #expect(indicator.powerProvider?() == -24)
        config.showMeetingTranscriptOnIndicatorHover = false
        indicator.ensureVisible(config: config)
        try await Task.sleep(for: .milliseconds(250))
        #expect(transcript.superview == nil)
        #expect(window.frame.size == NSSize(width: 76, height: 22))
    }

    @MainActor
    @Test("loading pill accepts pointer input across its full bounds and defers updates during drag")
    func loadingPillDragging() throws {
        let indicator = makeIndicator()
        defer { indicator.close() }
        indicator.showLoading("Transcribing audio…")
        let frame = try #require(indicator.currentFrame)
        let bounds = NSRect(origin: .zero, size: frame.size)
        #expect(indicator.pointerInteractiveRect(in: bounds) == bounds)
        indicator.pointerInteractionBegan()
        indicator.showLoading("Generating a much longer summary stage…")
        #expect(indicator.currentFrame == frame)
        indicator.hideLoading() // A cancelled import must not reappear on mouse-up.
        indicator.pointerInteractionEnded()
    }

    @Test("small pointer movement remains a click while deliberate movement drags")
    func dragThreshold() {
        let start = NSPoint(x: 100, y: 100)
        #expect(!FloatingIndicatorPointerIntent.isDrag(
            from: start,
            to: NSPoint(x: 102, y: 102)
        ))
        #expect(FloatingIndicatorPointerIntent.isDrag(
            from: start,
            to: NSPoint(x: 104, y: 100)
        ))
    }

    @MainActor
    @Test("clicking the meeting waveform does not stop or discard")
    func meetingBodyDoesNotStop() {
        let indicator = makeIndicator()
        var stopCount = 0
        indicator.onStopMeeting = { stopCount += 1 }
        indicator.setMeetingRecording(true, config: AppConfig())

        indicator.handleClick(atX: 50)

        indicator.handleClick()
        #expect(stopCount == 0)
        indicator.close()
    }

    @MainActor
    private func deliverExit(to pill: HoverIndicatorView) throws {
        let event = try #require(NSEvent.enterExitEvent(
            with: .mouseExited, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: pill.window?.windowNumber ?? 0, context: nil,
            eventNumber: 1, trackingNumber: 0, userData: nil))
        pill.mouseExited(with: event)
    }

    @MainActor
    private func makeIndicator() -> FloatingIndicatorController {
        let supportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        return FloatingIndicatorController(configStore: makeTestConfigStore(supportDirectory: supportDirectory))
    }
}

// MARK: - OpenAI Logo Shape

@Suite("OpenAI Logo Shape")
struct OpenAILogoShapeTests {

    @Test("shape produces non-empty path")
    func nonEmptyPath() {
        let shape = OpenAILogoShape()
        let rect = CGRect(x: 0, y: 0, width: 24, height: 24)
        let path = shape.path(in: rect)
        #expect(!path.isEmpty)
    }

    @Test("shape scales to arbitrary rect")
    func scalesCorrectly() {
        let shape = OpenAILogoShape()
        let small = shape.path(in: CGRect(x: 0, y: 0, width: 10, height: 10))
        let large = shape.path(in: CGRect(x: 0, y: 0, width: 100, height: 100))
        #expect(!small.isEmpty)
        #expect(!large.isEmpty)
        // Larger rect should produce a larger bounding box
        #expect(large.boundingRect.width > small.boundingRect.width)
    }

    @Test("shape handles zero rect without crash")
    func zeroRect() {
        let shape = OpenAILogoShape()
        let path = shape.path(in: .zero)
        // Should not crash; path will be empty or degenerate
        let _ = path.boundingRect
    }
}

// MARK: - DictationState

@Suite("DictationState idle check")
struct DictationStateIdleTests {

    @Test("all dictation states are defined")
    func allStates() {
        let states: [DictationState] = [.idle, .preparing, .recording, .transcribing]
        #expect(states.count == 4)
    }

    @Test("idle is distinct from active states")
    func idleDistinct() {
        #expect(DictationState.idle != .recording)
        #expect(DictationState.idle != .preparing)
        #expect(DictationState.idle != .transcribing)
    }
}

// MARK: - Meeting chunk collection

@Suite("Meeting chunk collection")
struct MeetingChunkCollectorTests {

    @Test("collector waits for tasks, keeps completed segments, and sorts by start")
    func collectorSortsSegments() async {
        let collector = MeetingChunkCollector()

        _ = collector.add(
            Task {
                try? await Task.sleep(for: .milliseconds(30))
                return [SpeechSegment(start: 30, end: 31, text: "later")]
            }
        )
        _ = collector.add(
            Task {
                try? await Task.sleep(for: .milliseconds(5))
                return []
            }
        )
        _ = collector.add(
            Task {
                try? await Task.sleep(for: .milliseconds(10))
                return [SpeechSegment(start: 10, end: 11, text: "earlier")]
            }
        )

        let segments = await collector.closeAndDrainSortedSegments()

        #expect(segments.map(\.text) == ["earlier", "later"])
        #expect(segments.map(\.start) == [10, 30])
    }

    @Test("collector rejects tasks after closing")
    func collectorRejectsLateTasks() async {
        let collector = MeetingChunkCollector()
        let initialTask = Task<[SpeechSegment], Never> {
            [SpeechSegment(start: 1, end: 2, text: "first")]
        }
        #expect(collector.add(initialTask).registered)

        let initial = await collector.closeAndDrainSortedSegments()
        #expect(initial.map(\.text) == ["first"])

        let lateTask = Task<[SpeechSegment], Never> {
            [SpeechSegment(start: 3, end: 4, text: "late")]
        }
        #expect(!collector.add(lateTask).registered)
        lateTask.cancel()
    }

    @Test("collector retire returns false after drain closes collector")
    func collectorRetireReturnsFalseAfterDrain() async {
        let collector = MeetingChunkCollector()
        let task = Task<[SpeechSegment], Never> {
            try? await Task.sleep(for: .milliseconds(10))
            return [SpeechSegment(start: 1, end: 2, text: "first")]
        }
        let registration = collector.add(task)
        #expect(registration.registered)

        let drained = await collector.closeAndDrainSortedSegments()
        let retired = collector.retire(id: registration.retireID, segments: await task.value)

        #expect(drained.map(\.text) == ["first"])
        #expect(retired == false)
    }

    @Test("collector flattens timed segments from a single chunk and sorts them")
    func collectorFlattensChunkSegments() async {
        let collector = MeetingChunkCollector()

        _ = collector.add(
            Task {
                [
                    SpeechSegment(start: 12, end: 12.5, text: "second"),
                    SpeechSegment(start: 11, end: 11.5, text: "first")
                ]
            }
        )

        let segments = await collector.closeAndDrainSortedSegments()

        #expect(segments.map(\.text) == ["first", "second"])
        #expect(segments.map(\.start) == [11, 12])
    }
}

@Suite("Meeting chunk timing")
struct MeetingChunkTimingTrackerTests {

    @Test("tracks chunk offsets from processed sample counts")
    func tracksChunkOffsets() {
        var tracker = MeetingChunkTimingTracker()
        tracker.start()
        tracker.append(sampleCount: 1600)

        let first = tracker.rotate()
        tracker.append(sampleCount: 800)
        let second = tracker.finish()

        #expect(first?.startSampleIndex == 0)
        #expect(first?.sampleCount == 1600)
        #expect(first?.startTimeSeconds == 0)
        #expect(first?.durationSeconds == 0.1)

        #expect(second?.startSampleIndex == 1600)
        #expect(second?.sampleCount == 800)
        #expect(second?.startTimeSeconds == 0.1)
        #expect(second?.durationSeconds == 0.05)
    }
}
