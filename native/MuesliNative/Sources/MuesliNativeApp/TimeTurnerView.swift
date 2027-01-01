import SwiftUI
import AppKit
import AVFoundation
import ImageIO
import MuesliCore

private struct TimeTurnerEmptyState: View {
    let title: String
    let symbol: String
    let detail: String

    var body: some View {
        VStack(spacing: MuesliTheme.spacing12) {
            Image(systemName: symbol)
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(MuesliTheme.textSecondary)
            Text(title).font(MuesliTheme.title2()).foregroundStyle(MuesliTheme.textPrimary)
            Text(detail).font(MuesliTheme.body()).foregroundStyle(MuesliTheme.textSecondary)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(MuesliTheme.spacing24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

@MainActor private enum MemoryPreviewCache {
    static let images: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 48 * 1024 * 1024
        cache.countLimit = 80
        return cache
    }()
}

struct MemoryImageView: View {
    let item: VisualMemoryItem
    let memory: VisualMemoryController
    var maximumSize: CGFloat = 400
    var compact = false
    @State private var image: NSImage?
    @State private var unavailable = false
    var body: some View {
        Group {
            if compact && (item.mediaDeletedAt != nil || unavailable) {
                Label(item.mediaDeletedAt != nil ? "Screenshot expired" : "Preview unavailable", systemImage: "photo")
                    .font(MuesliTheme.caption()).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            else if item.mediaDeletedAt != nil {
                VStack(spacing: 12) {
                    Label("Screenshot expired", systemImage: "text.page")
                    Text(item.text.isEmpty ? "App history is still available." : item.text)
                        .lineLimit(12).textSelection(.enabled)
                }.font(MuesliTheme.body()).padding(20)
            }
            else if let image { Image(nsImage: image).resizable().scaledToFit() }
            else if unavailable { Label("Capture unavailable or incomplete", systemImage: "photo.badge.exclamationmark").font(MuesliTheme.font(.caption)).multilineTextAlignment(.center) }
            else { ProgressView().controlSize(.small) }
        }
        .task(id: item.id + item.path + String(describing: item.mediaDeletedAt)) {
            image = nil; unavailable = false
            guard let url = memory.mediaURL(item) else { unavailable = true; return }
            let key = "\(item.path):\(item.frameIndex ?? -1):\(maximumSize)" as NSString
            if let cached = MemoryPreviewCache.images.object(forKey: key) { image = cached; return }
            do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
            let index = item.frameIndex, size = maximumSize
            let loaded = await Task.detached(priority: .utility) { () -> NSImage? in
                if let index {
                    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                    generator.appliesPreferredTrackTransform = true
                    generator.maximumSize = CGSize(width: size, height: size)
                    generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
                    guard let cg = try? generator.copyCGImage(at: CMTime(value: Int64(index), timescale: 1), actualTime: nil) else { return nil }
                    return NSImage(cgImage: cg, size: .zero)
                }
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let width = properties[kCGImagePropertyPixelWidth] as? Int,
                      let height = properties[kCGImagePropertyPixelHeight] as? Int,
                      width >= 100, height >= 100,
                      let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: size
                      ] as CFDictionary) else { return nil }
                return NSImage(cgImage: cg, size: .zero)
            }.value
            guard !Task.isCancelled else { return }
            image = loaded; unavailable = loaded == nil
            if let loaded {
                MemoryPreviewCache.images.setObject(loaded, forKey: key, cost: Int(maximumSize * maximumSize * 4))
            }
        }
    }
}

struct TimeTurnerControls: View {
    let controller: MuesliController
    let appState: AppState
    @Binding var isExpanded: Bool
    var standalone = false
    @State private var showsSettings = false
    @State private var showsSetup = false
    @State private var setupInitialStep = TimeTurnerSetupStep.introduction
    private var memory: VisualMemoryController { controller.visualMemory }
    var body: some View {
        HStack {
            if !standalone {
            Button { isExpanded.toggle() } label: {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold)).frame(width: 12)
                    Label { Text("Time Turner") } icon: { Image(nsImage: TimeTurnerIcon.image()) }.font(MuesliTheme.font(.headline))
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded ? "Collapse Time Turner" : "Expand Time Turner")
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            }
            if memory.ambientMissingPermission != nil {
                Button("Review access…") { setupInitialStep = .permissions; showsSetup = true }
            }
            Text(memory.ambientStatus)
                .font(MuesliTheme.font(.caption)).foregroundStyle(.secondary).lineLimit(1)
                .help(memory.ambientStatus == "Skipping this app" ? "The current app is excluded from screen capture. Capture resumes when you switch to an allowed app." : memory.ambientStatus)
            if !standalone { Spacer() }
            if appState.config.timeTurnerEnabled {
                RecordingPauseButton(isPaused: memory.ambientPaused) { memory.toggleAmbientPause() }
                    .help(memory.ambientPaused ? "Resume screen history" : "Pause screen history")
            }
            if !appState.config.timeTurnerEnabled {
                Button("Set up Time Turner") { setupInitialStep = .introduction; showsSetup = true }
            }
            Button { showsSettings = true } label: {
                if standalone { Image(systemName: "gearshape") }
                else { Text("Settings…") }
            }.accessibilityLabel("Time Turner settings").help("Time Turner settings")
        }
        .task {
            memory.configureAmbient(appState.config, audioFallbackActive: appState.isMeetingRecording && !appState.config.useCoreAudioTap)
        }
        .padding(standalone ? 0 : 12)
        .background(standalone ? Color.clear : MuesliTheme.backgroundRaised, in: RoundedRectangle(cornerRadius: 10))
        .sheet(isPresented: $showsSettings) {
            VStack(spacing: 0) {
                HStack {
                    Text("Time Turner").font(MuesliTheme.font(.title2).bold())
                    Spacer()
                    Button("Open in Settings") {
                        showsSettings = false
                        appState.selectedSettingsPane = .experimental
                        controller.openSettingsTab()
                    }
                    Button("Done") { showsSettings = false }.keyboardShortcut(.cancelAction)
                }.padding(20)
                ScrollView { TimeTurnerSettingsView(controller: controller, appState: appState).padding(20) }
            }.frame(width: 680, height: 650)
        }
        .sheet(isPresented: $showsSetup) {
            TimeTurnerSetupView(controller: controller, appState: appState, initialStep: setupInitialStep)
        }
        .onAppear { consumePermissionSetupRequest() }
        .onChange(of: appState.requestsTimeTurnerPermissionSetup) { _, _ in consumePermissionSetupRequest() }
    }

    private func consumePermissionSetupRequest() {
        guard standalone, appState.requestsTimeTurnerPermissionSetup else { return }
        appState.requestsTimeTurnerPermissionSetup = false
        setupInitialStep = .permissions
        showsSettings = false
        showsSetup = true
    }
}

/// A native mouse tracking surface keeps scrubbing independent of the page's
/// vertical scroll gestures. Coordinates always use the whole track's bounds.
/// Pinching (or Command-scrolling) over it zooms the track around the pointer.
private struct MemoryScrubSurface: NSViewRepresentable {
    var onScrub: (Double) -> Void
    var onZoom: (_ factor: Double, _ position: Double) -> Void
    func makeNSView(context: Context) -> ScrubView { ScrubView() }
    func updateNSView(_ view: ScrubView, context: Context) {
        view.onScrub = onScrub
        view.onZoom = onZoom
    }
    final class ScrubView: NSView {
        var onScrub: ((Double) -> Void)?
        var onZoom: ((Double, Double) -> Void)?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { scrub(event) }
        override func mouseDragged(with event: NSEvent) { scrub(event) }
        override func mouseUp(with event: NSEvent) { scrub(event) }
        override func magnify(with event: NSEvent) {
            onZoom?(1 + Double(event.magnification), position(of: event))
        }
        override func scrollWheel(with event: NSEvent) {
            guard event.modifierFlags.contains(.command), event.scrollingDeltaY != 0 else { return super.scrollWheel(with: event) }
            let step = event.hasPreciseScrollingDeltas ? Double(event.scrollingDeltaY) / 100 : Double(event.scrollingDeltaY) / 10
            onZoom?(1 + min(0.5, max(-0.5, step)), position(of: event))
        }
        private func position(of event: NSEvent) -> Double {
            let point = convert(event.locationInWindow, from: nil)
            return Double(min(1, max(0, point.x / max(1, bounds.width))))
        }
        private func scrub(_ event: NSEvent) { onScrub?(position(of: event)) }
    }
}

/// Turns horizontal trackpad swipes and Shift-wheel scrolling anywhere over the
/// explorer into scrubbing. Vertical scrolling still reaches the page. A local
/// monitor is used because SwiftUI content above this view would otherwise
/// receive the scroll events first.
private struct HorizontalScrollScrubber: NSViewRepresentable {
    var onScroll: (_ deltaX: CGFloat, _ precise: Bool) -> Void
    func makeNSView(context: Context) -> MonitorView { MonitorView() }
    func updateNSView(_ view: MonitorView, context: Context) { view.onScroll = onScroll }
    static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.stopMonitoring() }
    final class MonitorView: NSView {
        private enum Axis { case undecided, horizontal, vertical }
        var onScroll: ((CGFloat, Bool) -> Void)?
        private var monitor: Any?
        private var axis = Axis.undecided
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            // AppKit delivers local monitor callbacks on the main thread.
            // Only a Bool crosses into the main-actor closure: NSEvent isn't Sendable.
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                let sample = ScrollSample(event)
                let consumed = MainActor.assumeIsolated { self?.handle(sample) ?? false }
                return consumed ? nil : event
            }
        }
        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
        /// A trackpad gesture keeps the axis it starts with (momentum included),
        /// so a diagonal wobble neither scrubs nor leaks into vertical scrolling.
        private func handle(_ event: ScrollSample) -> Bool {
            guard let window, event.windowNumber == window.windowNumber, !isHiddenOrHasHiddenAncestor else { return false }
            let isGesture = !event.phase.isEmpty || !event.momentumPhase.isEmpty
            if !isGesture || event.phase.contains(.began) || event.phase.contains(.mayBegin) { axis = .undecided }
            let dx = event.deltaX, dy = event.deltaY
            if axis == .undecided {
                guard dx != 0 || dy != 0 else { return false }
                // visibleRect excludes parts of the card scrolled out of the page.
                let inside = visibleRect.contains(convert(event.locationInWindow, from: nil))
                // Command-scroll is zoom: leave it for the timeline bar, even when diagonal.
                axis = inside && !event.command && abs(dx) > abs(dy) ? .horizontal : .vertical
            }
            guard axis == .horizontal else { return false }
            if dx != 0 { onScroll?(dx, event.precise) }
            return true
        }
    }
    /// The parts of a scroll event the scrubber reads, copied so they can cross
    /// into main-actor code (NSEvent itself isn't Sendable).
    struct ScrollSample: Sendable {
        let deltaX: CGFloat, deltaY: CGFloat, precise: Bool
        let phase: NSEvent.Phase, momentumPhase: NSEvent.Phase
        let locationInWindow: CGPoint, windowNumber: Int, command: Bool
        init(_ event: NSEvent) {
            deltaX = event.scrollingDeltaX; deltaY = event.scrollingDeltaY; precise = event.hasPreciseScrollingDeltas
            phase = event.phase; momentumPhase = event.momentumPhase
            locationInWindow = event.locationInWindow; windowNumber = event.windowNumber
            command = event.modifierFlags.contains(.command)
        }
    }
}

/// Explicit navigation invalidates accumulated scrolling even when two moments
/// share a timestamp. Only uninterrupted scrolling carries its cursor forward.
struct TimeTurnerScrubState {
    var playhead: Date {
        didSet { scrollCursor = nil }
    }
    private(set) var scrollCursor: VisualMemoryScrollCursor?

    init(playhead: Date) { self.playhead = playhead }

    mutating func resetScroll() { scrollCursor = nil }

    mutating func refreshScale(orderedDates: [Date], scale: inout VisualMemoryScrubScale,
                               viewport: inout VisualMemoryScrubViewport) {
        guard !scale.matchesOrderedDates(orderedDates) else { return }
        let old = scale
        scale = VisualMemoryScrubScale(dates: orderedDates)
        viewport = viewport.rebased(from: old, to: scale)
        resetScroll()
    }

    func scrolling(deltaX: Double, trackWidth: Double, scale: VisualMemoryScrubScale) -> Self? {
        guard let next = VisualMemoryScrollCursor.advance(scrollCursor, playhead: playhead,
                                                         deltaX: deltaX, trackWidth: trackWidth, scale: scale) else { return nil }
        var result = Self(playhead: next.date)
        result.scrollCursor = next
        return result
    }
}

struct MemoryExplorerView: View {
    let externalDay: Binding<Date>?
    let memory: VisualMemoryController
    @Environment(\.dismiss) private var dismiss
    @State private var daySnapshot = TimeTurnerDaySnapshot()
    @State private var day: Date
    @State private var scrubState: TimeTurnerScrubState
    private var playhead: Date {
        get { scrubState.playhead }
        nonmutating set { scrubState.playhead = newValue }
    }
    @State private var selectedCaptureID: String?
    @State private var showsSearch = false
    let inline: Bool
    let onNavigate: ((Date, Date, VisualMemoryItem?, String?) -> Void)?
    let focusedSize: CGSize?
    let onClose: (() -> Void)?
    private var focusPresenter: TimeTurnerFocusPresenter { .shared }
    @State private var lastHapticTime = Date.distantPast
    init(initialMoment: VisualMemoryItem?, memory: VisualMemoryController, inline: Bool = false, externalDay: Binding<Date>? = nil, focusedSize: CGSize? = nil, initialDisplayFilter: String? = nil, onClose: (() -> Void)? = nil, onNavigate: ((Date, Date, VisualMemoryItem?, String?) -> Void)? = nil) {
        self.memory = memory
        self.externalDay = externalDay
        self.inline = inline
        self.focusedSize = focusedSize
        _displayFilter = State(initialValue: initialDisplayFilter)
        self.onClose = onClose
        self.onNavigate = onNavigate
        let selectedDay = externalDay?.wrappedValue ?? initialMoment?.capturedAt ?? Date()
        let initial = initialMoment.flatMap { Calendar.current.isDate($0.capturedAt, inSameDayAs: selectedDay) ? $0 : nil }
        _day = State(initialValue: selectedDay)
        _scrubState = State(initialValue: TimeTurnerScrubState(playhead: initial?.capturedAt ?? selectedDay))
        _selectedCaptureID = State(initialValue: initial?.id)
    }
    @State private var confirmForget = false
    @State private var showsText = false
    private func expandExplorer() {
        guard inline, let selected else { return }
        focusPresenter.present(owner: NSApp.keyWindow, moment: selected, memory: memory, displayFilter: displayFilter) { date, time, moment, filter in
            day = date
            if filter != displayFilter { filterDisplay(filter) }
            selectedCaptureID = moment?.id
            playhead = time; revealPlayhead()
        }
    }
    private func closeExplorer() { if let onClose { onClose() } else { dismiss() } }
    @State private var displayFilter: String?
    @State private var connectedDisplays = TimeTurnerDisplayIdentity.connected
    private var displayChoices: [String: String] {
        var names = daySnapshot.displays
        if Calendar.current.isDateInToday(day) {
            for display in connectedDisplays where memory.selectsDisplay(uuid: display.uuid) {
                names[display.uuid] = display.name
            }
        }
        return names
    }
    private var ordered: [VisualMemoryItem] { daySnapshot.moments(for: displayFilter) }
    private func filterDisplay(_ uuid: String?) {
        displayFilter = uuid
        selectedCaptureID = nil
        let filtered = daySnapshot.moments(for: uuid)
        resetScrubScale()
        if let nearest = VisualMemoryDayTimeline.nearestIndex(in: filtered, to: playhead) {
            playhead = filtered[nearest].capturedAt
            selectedCaptureID = filtered[nearest].id
        }
    }
    private var emptyDetail: String {
        guard let displayFilter else { return "Choose another day to browse your screen history." }
        guard Calendar.current.isDateInToday(day) else { return "There are no saved captures for this display on this day." }
        if memory.ambientPaused { return "Capture is paused. Resume capture to save new moments." }
        if memory.pausedDisplays.contains(displayFilter) { return "Capture is paused for this display." }
        return memory.displayStatuses[displayFilter] ?? "Waiting for an eligible capture."
    }
    private var index: Int {
        if let selectedCaptureID, let exact = ordered.firstIndex(where: { $0.id == selectedCaptureID }) { return exact }
        return VisualMemoryDayTimeline.nearestIndex(in: ordered, to: playhead) ?? 0
    }
    private var dayInterval: DateInterval { Calendar.current.dateInterval(of: .day, for: day)! }
    private var scrubInterval: DateInterval { VisualMemoryDayTimeline.captureInterval(in: ordered) ?? DateInterval(start: dayInterval.start, duration: 1) }
    @State private var scrubScale = VisualMemoryScrubScale(dates: [])
    private var appNames: [String] { Array(Set(ordered.flatMap { $0.includedApps?.map(\.bundleID) ?? [$0.bundleID] }.filter { !$0.isEmpty })).sorted() }
    private func select(_ offset: Int) { guard ordered.indices.contains(offset) else { return }; selectedCaptureID = ordered[offset].id; playhead = ordered[offset].capturedAt; revealPlayhead() }
    private var earliestDay: Date { Calendar.current.startOfDay(for: min(memory.captureReadyAt ?? Date(), Date())) }
    private func moveDay(_ amount: Int) {
        if let next = Calendar.current.date(byAdding: .day, value: amount, to: day) { day = max(earliestDay, min(Date(), next)) }
    }
    private func sourceLabel(_ item: VisualMemoryItem) -> String {
        if let display = item.display, let apps = item.includedApps, !apps.isEmpty {
            return apps.map(\.name).joined(separator: ", ") + " · " + display.name
        }
        return item.source.trimmingCharacters(in: CharacterSet(charactersIn: " ·"))
    }
    @ViewBuilder private func appIcon(_ item: VisualMemoryItem, size: CGFloat = 22) -> some View {
        if let apps = item.includedApps, !apps.isEmpty {
            HStack(spacing: -size * 0.45) {
                ForEach(apps.prefix(2), id: \.bundleID) { app in
                    TargetApplicationIconView(appName: app.name, bundleIdentifier: app.bundleID, size: size)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.source).help(item.source)
        } else if let display = item.display {
            Image(systemName: "display").frame(width: size, height: size)
                .accessibilityLabel(display.name).help(item.source)
        } else {
            TargetApplicationIconView(appName: item.source, bundleIdentifier: item.bundleID, size: size)
                .accessibilityLabel(item.source).help(item.source)
        }
    }
    @State private var trackWidth: CGFloat = 800
    private struct AppMarker: Identifiable {
        let item: VisualMemoryItem
        let x: CGFloat
        let lane: Int
        var id: String { item.id }
    }
    // Keep a single icon row; all captures remain reachable through the scrubber.
    // The current app is always visible in the header, including dense sections.
    // When zoomed, the app already open at the left edge keeps a marker there.
    private func iconMarkers(width: CGFloat) -> [AppMarker] {
        let scale = scrubScale, viewport = scrubViewport
        var markers: [AppMarker] = []
        var previous: VisualMemoryItem?
        var leading: VisualMemoryItem?
        for item in ordered {
            defer { previous = item }
            if let previous, previous.bundleID == item.bundleID,
               previous.includedApps == item.includedApps, previous.display?.uuid == item.display?.uuid { continue }
            let raw = viewport.position(of: scale.fraction(for: item.capturedAt)) * width
            if raw < 0 { leading = item; continue }
            if raw > width { break }
            if markers.isEmpty, let leading, raw >= 52 { markers.append(AppMarker(item: leading, x: 14, lane: 0)) }
            let x = min(max(14, width - 14), max(14, raw))
            guard markers.last.map({ x - $0.x >= 38 }) ?? true else { continue }
            markers.append(AppMarker(item: item, x: x, lane: 0))
        }
        if markers.isEmpty, let leading { markers.append(AppMarker(item: leading, x: 14, lane: 0)) }
        return markers
    }
    @State private var scrubViewport = VisualMemoryScrubViewport.whole
    /// A new day or display starts unzoomed.
    private func resetScrubScale() {
        scrubScale = VisualMemoryScrubScale(dates: ordered.map(\.capturedAt))
        scrubViewport = .whole
        scrubState.resetScroll()
    }
    /// Refreshed captures for the same day keep the zoom on the same moments.
    private func rebuildScrubScale() {
        scrubState.refreshScale(orderedDates: ordered.map(\.capturedAt), scale: &scrubScale,
                                viewport: &scrubViewport)
    }
    private func zoomScrubber(by factor: Double, around position: Double) {
        guard !ordered.isEmpty else { return }
        scrubViewport = scrubViewport.zoomed(by: factor, around: position, maximumZoom: VisualMemoryScrubViewport.maximumZoom(for: scrubScale))
    }
    /// Keyboard, wheel, swipe and outside navigation keep the playhead on screen.
    private func revealPlayhead() {
        scrubViewport = scrubViewport.revealing(scrubScale.fraction(for: playhead))
    }
    private func scrub(to fraction: Double) {
        let nextTime = scrubScale.date(at: fraction) ?? playhead
        let nextIndex = VisualMemoryDayTimeline.nearestIndex(in: ordered, to: nextTime)
        if let nextIndex, (ordered[nextIndex].bundleID != selected?.bundleID || ordered[nextIndex].includedApps != selected?.includedApps),
           Date().timeIntervalSince(lastHapticTime) > 0.08 {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            lastHapticTime = Date()
        }
        selectedCaptureID = nil
        playhead = nextTime
    }
    /// Trackpads scrub continuously across the track; wheel notches step one moment.
    private func scrollScrub(deltaX: CGFloat, precise: Bool) {
        guard !ordered.isEmpty else { return }
        if precise {
            guard let next = scrubState.scrolling(deltaX: Double(deltaX), trackWidth: Double(trackWidth) * scrubViewport.zoom,
                                                 scale: scrubScale), let cursor = next.scrollCursor else { return }
            scrub(to: cursor.fraction)
            scrubState = next
            revealPlayhead()
        } else {
            select(deltaX < 0 ? min(ordered.count - 1, index + 1) : max(0, index - 1))
        }
    }
    /// Previous/next sit beside the screenshot; ← and → still step one moment.
    /// At either end of the day the button hides rather than greying out.
    private func momentStepButton(forward: Bool) -> some View {
        let atEnd = forward ? index >= ordered.count - 1 : index <= 0
        return Button { select(forward ? min(ordered.count - 1, index + 1) : max(0, index - 1)) } label: {
            Image(systemName: forward ? "chevron.right" : "chevron.left")
                .font(.system(size: 15, weight: .semibold)).frame(width: 34, height: 34)
        }
        .modifier(TimeTurnerGlassButtons(enabled: true))
        .disabled(atEnd).opacity(atEnd ? 0 : 1).accessibilityHidden(atEnd)
        .accessibilityLabel(forward ? "Next moment" : "Previous moment")
        .help(forward ? "Next moment (→)" : "Previous moment (←)")
        .keyboardShortcut(forward ? .rightArrow : .leftArrow, modifiers: [])
        .padding(.horizontal, 20)
    }
    private var trackHeight: CGFloat { 34 }
    private var selected: VisualMemoryItem? { ordered.indices.contains(index) ? ordered[index] : nil }
    private var dayScrubber: some View {
        let scale = scrubScale, viewport = scrubViewport
        let visibleStart = scale.date(at: viewport.start) ?? scrubInterval.start
        let visibleEnd = scale.date(at: viewport.start + viewport.span) ?? scrubInterval.end
        let tickStyle: Date.FormatStyle.TimeStyle = visibleEnd.timeIntervalSince(visibleStart) < 300 ? .standard : .shortened
        return VStack(spacing: 8) {
            HStack {
                Text(playhead.formatted(date: .omitted, time: .standard)).monospacedDigit()
                if let selected, abs(selected.capturedAt.timeIntervalSince(playhead)) > 120 {
                    Text("Gap · showing nearest capture at \(selected.capturedAt.formatted(date: .omitted, time: .standard))").foregroundStyle(.secondary)
                }
                if scale.compressesGaps { Text("Gaps compressed").foregroundStyle(.secondary).help("Long gaps use less space. Timestamps remain exact.") }
                Spacer()
            }.font(MuesliTheme.font(.caption))
            GeometryReader { geometry in
                ZStack(alignment: .topLeading) {
                    Capsule().fill(.primary.opacity(0.07)).frame(height: 4).offset(y: 14)
                    Canvas { context, size in
                        for (offset, item) in ordered.enumerated() {
                            let next = offset + 1 < ordered.count ? ordered[offset + 1].capturedAt : item.capturedAt.addingTimeInterval(1)
                            let duration = min(120, max(1, next.timeIntervalSince(item.capturedAt)))
                            let left = viewport.position(of: scale.fraction(for: item.capturedAt)) * size.width
                            let right = max(left + 2, viewport.position(of: scale.fraction(for: item.capturedAt.addingTimeInterval(duration))) * size.width)
                            guard right > 0, left < size.width else { continue }
                            let x = min(max(0, size.width - 2), max(0, left))
                            context.fill(Path(roundedRect: CGRect(x: x, y: 14, width: max(2, min(right, size.width) - x), height: 4), cornerRadius: 3), with: .color(.primary.opacity(0.25)))
                        }
                    }
                    ForEach(iconMarkers(width: geometry.size.width)) { marker in
                        appIcon(marker.item)
                            .padding(3)
                            .background(MuesliTheme.backgroundRaised, in: RoundedRectangle(cornerRadius: 7))
                            .offset(x: marker.x - 14, y: CGFloat(marker.lane) * 30)
                            .allowsHitTesting(false)
                    }
                    if let position = viewport.visiblePosition(of: scale.fraction(for: playhead)) {
                        RoundedRectangle(cornerRadius: 2).fill(MuesliTheme.accent).frame(width: 3, height: trackHeight)
                            .offset(x: max(0, min(geometry.size.width - 3, position * geometry.size.width)))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .onAppear { trackWidth = geometry.size.width }
                .onChange(of: geometry.size.width) { _, width in trackWidth = width }
                .contentShape(Rectangle())
                .overlay {
                    MemoryScrubSurface(onScrub: { scrub(to: viewport.fraction(atPosition: $0)) },
                                       onZoom: { zoomScrubber(by: $0, around: $1) })
                }
                .accessibilityElement().accessibilityLabel("Scrub entire day across apps")
                .accessibilityValue(playhead.formatted(date: .omitted, time: .standard))
                .accessibilityAdjustableAction { direction in
                    if direction == .increment { select(min(ordered.count - 1, index + 1)) }
                    else if direction == .decrement { select(max(0, index - 1)) }
                }
            }.frame(height: trackHeight)
            HStack {
                ForEach(0..<5) { tick in
                    if tick > 0 { Spacer() }
                    Text((scale.date(at: viewport.fraction(atPosition: Double(tick) / 4)) ?? visibleStart).formatted(date: .omitted, time: tickStyle))
                }
            }.font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
        }
    }
    var body: some View { explorerContent }
    private var explorerContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if !inline {
                    Image(systemName: "clock.arrow.circlepath").foregroundStyle(MuesliTheme.textPrimary)
                    Text("Time Turner").font(MuesliTheme.font(size: 16, weight: .semibold))
                } else if let selected {
                    appIcon(selected, size: 20)
                    Text(sourceLabel(selected))
                        .font(MuesliTheme.font(.caption)).lineLimit(1).frame(maxWidth: 220, alignment: .leading)
                }
                Spacer()
                if externalDay == nil {
                HStack(spacing: 8) {
                Button { moveDay(-1) } label: { Image(systemName: "chevron.left") }.accessibilityLabel("Previous day").disabled(Calendar.current.startOfDay(for: day) <= earliestDay)
                DatePicker("Day", selection: $day, in: earliestDay...Date(), displayedComponents: .date).tint(MuesliTheme.accent).labelsHidden().fixedSize()
                Button { moveDay(1) } label: { Image(systemName: "chevron.right") }.accessibilityLabel("Next day").disabled(Calendar.current.isDateInToday(day))
                }
                .padding(inline ? 0 : 6)
                .modifier(TimeTurnerControlSurface(enabled: !inline))
                }
                Spacer()
                let choices = displayChoices
                if choices.count > 1 || displayFilter != nil || (!choices.isEmpty && selected == nil) {
                    Menu {
                        Picker("Display", selection: Binding(get: { displayFilter }, set: filterDisplay)) {
                            Text("All displays").tag(String?.none)
                            ForEach(choices.keys.sorted { (choices[$0] ?? "", $0) < (choices[$1] ?? "", $1) }, id: \.self) { uuid in
                                Text(choices[uuid] ?? "Display").tag(Optional(uuid))
                            }
                        }
                    } label: {
                        Label(displayFilter.flatMap { choices[$0] } ?? "All displays", systemImage: "display.2")
                    }.fixedSize().accessibilityLabel("Filter history by display")
                }
                Button { showsSearch.toggle() } label: { Image(systemName: "magnifyingglass") }
                    .accessibilityLabel("Search screen history")
                    .help("Search by text, app, and date")
                    .popover(isPresented: $showsSearch) {
                        TimeTurnerSearchView(memory: memory, initialDay: day) { item in
                            daySnapshot.prepare(for: item.capturedAt)
                            filterDisplay(nil)
                            day = item.capturedAt
                            selectedCaptureID = item.id
                            playhead = item.capturedAt
                            showsSearch = false
                        }
                    }
                Label("On this Mac", systemImage: "lock").font(MuesliTheme.font(.caption)).foregroundStyle(.secondary)
                if inline {
                    Button { expandExplorer() } label: { Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 26, height: 26) }
                        .buttonStyle(.plain).accessibilityLabel("Expand screen history").disabled(selected == nil)
                } else {
                    Button { closeExplorer() } label: { Image(systemName: "xmark").frame(width: 26, height: 26) }
                        .modifier(TimeTurnerGlassButtons(enabled: true)).accessibilityLabel("Close screen history").keyboardShortcut(.cancelAction)
                }
            }.modifier(TimeTurnerGlassButtons(enabled: !inline))
                .padding(.horizontal, 24).padding(.vertical, 16)
            if let selected {
                HStack(alignment: .top, spacing: 0) {
                    ZStack(alignment: .bottom) {
                        RoundedRectangle(cornerRadius: 14).fill(.black.opacity(0.08))
                        MemoryImageView(item: selected, memory: memory, maximumSize: inline ? 1800 : 3000)
                            .padding(12).frame(maxWidth: .infinity, maxHeight: .infinity)
                        if !inline {
                        HStack(spacing: 12) {
                            appIcon(selected)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(sourceLabel(selected)).lineLimit(1).font(MuesliTheme.font(size: 12, weight: .medium))
                                Text(selected.capturedAt.formatted(date: .abbreviated, time: .standard)).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Button { if inline { expandExplorer() } else { showsText.toggle() } } label: { Image(systemName: "text.viewfinder").frame(width: 28, height: 28) }
                                .help("Show captured text").accessibilityLabel("Show captured text")
                            Menu {
                                Button("Forget this chunk…", role: .destructive) { confirmForget = true }
                            } label: { Image(systemName: "ellipsis").frame(width: 20) }.menuStyle(.borderlessButton).fixedSize()
                        }
                        .padding(12).modifier(TimeTurnerControlSurface(enabled: true))
                        .modifier(TimeTurnerGlassButtons(enabled: true))
                        .padding(18)
                        }
                    }
                    .onTapGesture(count: 2) { if inline { expandExplorer() } }
                    .overlay(alignment: .leading) { momentStepButton(forward: false) }
                    .overlay(alignment: .trailing) { momentStepButton(forward: true) }
                    if showsText {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text("Captured text").font(MuesliTheme.font(.headline))
                                Spacer()
                                Button { showsText = false } label: { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("Hide captured text")
                            }
                            ScrollView { Text(selected.text.isEmpty ? "No readable text in this moment." : selected.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                            if !selected.text.isEmpty {
                                Button("Copy text") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(selected.text, forType: .string) }
                            }
                        }.padding(18).frame(width: 260)
                    }
                }
                .padding(.horizontal, 20).frame(maxWidth: .infinity, maxHeight: .infinity)
                dayScrubber
                    .buttonStyle(.plain)
                    .padding(.horizontal, 20).padding(.vertical, 12)
            } else {
                TimeTurnerEmptyState(title: displayFilter == nil ? "No captures on this day" : "No captures for this display", symbol: displayFilter == nil ? "calendar" : "display",
                                     detail: emptyDetail)
            }
        }
        .task(id: "\(day)|\(memory.catalogRevision)") {
            let requestedDay = day
            let moments = (try? await memory.moments(on: requestedDay)) ?? []
            guard !Task.isCancelled, requestedDay == day else { return }
            daySnapshot.load(moments, on: requestedDay)
            if let displayFilter, displayChoices[displayFilter] == nil {
                self.displayFilter = nil
                resetScrubScale()
            } else {
                rebuildScrubScale()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            connectedDisplays = TimeTurnerDisplayIdentity.connected
        }
        .onChange(of: externalDay?.wrappedValue) { _, value in
            if let value { day = value }
        }
        .onChange(of: day) { _, _ in
            externalDay?.wrappedValue = day
            daySnapshot.prepare(for: day)
            displayFilter = nil
            resetScrubScale()
            if !Calendar.current.isDate(playhead, inSameDayAs: day) {
                playhead = ordered.first?.capturedAt ?? dayInterval.start
            }
        }
        .onChange(of: selected?.id) { _, _ in onNavigate?(day, playhead, selected, displayFilter) }
        .frame(width: inline ? nil : (focusedSize?.width ?? 1000), height: inline ? (ordered.isEmpty ? nil : 520) : (focusedSize?.height ?? 760))
        .frame(minHeight: inline && ordered.isEmpty ? 220 : nil)
        .background { HorizontalScrollScrubber { scrollScrub(deltaX: $0, precise: $1) } }
        .modifier(TimeTurnerGlass(cornerRadius: inline ? 18 : 24))
        .confirmationDialog("Forget this recording chunk?", isPresented: $confirmForget) {
            Button("Delete chunk, history and recaps", role: .destructive) { if let selected { memory.delete(selected) }; closeExplorer() }
        } message: { Text("All moments sharing this archive chunk, their captured text and associated recaps will be deleted together.") }
    }
}

/// Transient search filters share the CLI's read-only SQLite retrieval contract.
private struct TimeTurnerSearchView: View {
    let memory: VisualMemoryController
    let initialDay: Date
    let onSelect: (VisualMemoryItem) -> Void
    @State private var query = ""
    @State private var app = ""
    @State private var restrictDate = false
    @State private var date = Date()
    @State private var results: [VisualMemoryItem] = []
    @State private var cursor: VisualMemoryCursor?
    @State private var loading = false
    @State private var error: String?
    @State private var page = 0
    @State private var generation = UUID()

    private var apps: [VisualMemoryController.HistoryApp] { memory.historyApps }
    private var request: String { "\(query)|\(app)|\(restrictDate)|\(restrictDate ? date.timeIntervalSince1970 : 0)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Search screen history").font(MuesliTheme.font(.headline))
            TextField("Search captured text or window titles", text: $query)
                .textFieldStyle(.roundedBorder).accessibilityLabel("Search captured text")
            HStack {
                Picker("App", selection: $app) {
                    Text("All apps").tag("")
                    ForEach(apps, id: \.id) { entry in Text(entry.name).tag(entry.id) }
                }.frame(maxWidth: 260)
                Toggle("On date", isOn: $restrictDate).toggleStyle(.checkbox)
                if restrictDate {
                    DatePicker("Capture date", selection: $date, in: ...Date(), displayedComponents: .date)
                        .tint(MuesliTheme.accent)
                        .labelsHidden().accessibilityLabel("Capture date")
                }
            }
            Divider()
            if let error {
                Text(error).foregroundStyle(.secondary)
                Button("Retry") { page += 1 }
            }
            if results.isEmpty && cursor == nil && !loading && error == nil {
                TimeTurnerEmptyState(title: "No matching captures", symbol: "magnifyingglass",
                                     detail: "Try different words, another app, or a wider date range.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(results) { item in
                            Button { onSelect(item) } label: {
                                HStack(spacing: 12) {
                                    MemoryImageView(item: item, memory: memory, maximumSize: 200)
                                        .frame(width: 100, height: 64).clipped()
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(item.source).font(MuesliTheme.font(.callout).weight(.medium)).lineLimit(1)
                                        Text(item.capturedAt.formatted(date: .abbreviated, time: .standard))
                                            .font(MuesliTheme.font(.caption)).foregroundStyle(.secondary)
                                        Text(item.text).font(MuesliTheme.font(.caption)).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                    Spacer(minLength: 0)
                                    Image(systemName: "arrow.up.right")
                                }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            .accessibilityLabel("Open \(item.source), \(item.capturedAt.formatted())")
                        }
                        if cursor != nil && !loading {
                            Button("Load more") { page += 1 }.frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            if loading { ProgressView().controlSize(.small).frame(maxWidth: .infinity) }
            Text("Matches captured words and phrases · newest first")
                .font(MuesliTheme.font(.caption)).foregroundStyle(.secondary)
        }
        .padding(18).frame(width: 580, height: 460)
        .onAppear { date = initialDay }
        .task(id: request) {
            generation = UUID()
            results = []; cursor = nil
            await search(append: false)
        }
        .task(id: memory.catalogRevision) {
            await revalidateLoadedResults()
        }
        .task(id: page) {
            guard page > 0 else { return }
            await search(append: cursor != nil)
        }
    }

    /// Refresh only already loaded identities; new captures must not reset pagination.
    @MainActor private func revalidateLoadedResults() async {
        guard let store = memory.store, !results.isEmpty else { return }
        let token = generation
        let ids = results.map(\.id)
        let revision = memory.catalogRevision
        do {
            let current = try await Task.detached(priority: .utility) {
                try ids.compactMap { try store.moment(id: $0) }
            }.value
            guard !Task.isCancelled, token == generation else { return }
            guard revision == memory.catalogRevision else { return }
            // Preserve pages appended while this snapshot was being read.
            let refreshed = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
            let checked = Set(ids)
            results = results.compactMap { checked.contains($0.id) ? refreshed[$0.id] : $0 }
        } catch { /* A transient read error must not discard loaded pages. */ }
    }

    @MainActor private func search(append: Bool) async {
        let token = generation
        loading = true; error = nil
        do {
            if !append { try await Task.sleep(for: .milliseconds(250)) }
            guard let root = memory.store?.root else {
                throw NSError(domain: "TimeTurner", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Screen history is unavailable."])
            }
            let text = query, bundle = app.isEmpty ? nil : app
            let interval = restrictDate ? Calendar.current.dateInterval(of: .day, for: date) : nil
            let after = append ? cursor : nil
            let rows = try await Task.detached(priority: .userInitiated) {
                let store = try VisualMemoryStore(root: root, readOnly: true)
                return try store.searchMoments(text: text, from: interval?.start ?? .distantPast,
                    until: interval?.end ?? .distantFuture, app: bundle, limit: 51, after: after)
            }.value
            guard !Task.isCancelled, token == generation else { return }
            let batch = Array(rows.prefix(50))
            if append { results += batch } else { results = batch }
            await revalidateLoadedResults()
            guard !Task.isCancelled, token == generation else { return }
            cursor = rows.count > 50 ? batch.last.map {
                VisualMemoryCursor(capturedAtUnix: $0.capturedAt.timeIntervalSince1970, id: $0.id)
            } : nil
            loading = false
        } catch {
            guard !Task.isCancelled, token == generation else { return }
            self.error = error.localizedDescription
            loading = false
        }
    }
}

private struct TimeTurnerGlass: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(MuesliTheme.backgroundRaised, in: RoundedRectangle(cornerRadius: cornerRadius))
        } else if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius))
        } else {
            content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: cornerRadius))
        }
    }
}

/// Native control glass, with legible fallbacks for older systems and accessibility.
private struct TimeTurnerGlassButtons: ViewModifier {
    let enabled: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    func body(content: Content) -> some View {
        if enabled, !reduceTransparency, #available(macOS 26.0, *) {
            content.buttonStyle(.glass).buttonBorderShape(.capsule)
        } else if enabled {
            content.buttonStyle(.bordered)
        } else {
            content
        }
    }
}

private struct TimeTurnerControlSurface: ViewModifier {
    let enabled: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    func body(content: Content) -> some View {
        if !enabled { content }
        else if reduceTransparency {
            content.background(MuesliTheme.backgroundRaised, in: RoundedRectangle(cornerRadius: 14))
        } else if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 12) {
                content.glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 14))
            }
        } else {
            content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        }
    }
}
