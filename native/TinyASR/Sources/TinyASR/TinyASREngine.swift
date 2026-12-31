import CTinyASR
import Darwin
import Dispatch
import Foundation

private struct UncheckedSendableRawPointer: @unchecked Sendable {
    let rawValue: UnsafeMutableRawPointer?
}

private func tinyASRGCDParallelFor(
    _ user: UnsafeMutableRawPointer?,
    _ count: Int,
    _ task: tinyasr_task?,
    _ ctx: UnsafeMutableRawPointer?
) {
    guard let task, count > 0 else { return }
    let boxedContext = UncheckedSendableRawPointer(rawValue: ctx)
    DispatchQueue.concurrentPerform(iterations: count) { index in
        task(boxedContext.rawValue, index)
    }
}

private func tinyASRMonotonicSeconds() -> Double {
    Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000.0
}

/// Immutable loaded TinyASR model bundle (`.tzf` recognizer + Silero VAD + optional
/// `tinypar` paragraph formatter + optional `tinylid` spoken language identifier).
///
/// Safe to share across threads; each `TinyASRStreamingSession` or file transcription
/// holds a strong reference to `TinyASRRuntime` so the underlying C models always
/// outlive every active session.
public final class TinyASRRuntime: @unchecked Sendable {
    public static let sampleRate: Int = 16_000
    public static let fileLIDSilenceTailSamples = sampleRate * 2 // 2.0 s rolling tail while leading audio is silent
    public static var libraryVersion: UInt32 { tinyasr_version() }

    public enum FileLIDDecision: Equatable, Sendable {
        case resolve(String)
        case trimSilence(droppedCount: Int, retained: [Float])
        case keepBuffering
    }

    /// Evaluates a single opening-buffer LID check during chunked file transcription.
    /// Silent audio trims to a bounded rolling tail instead of prematurely locking the
    /// preferred locale before real speech supplies detection evidence.
    public static func evaluateFileLID(
        buffered: [Float],
        detection: TinyASRLanguageDetection,
        threshold: Float = 0.65,
        maxSpeechBufferSamples: Int = TinyASRRuntime.sampleRate * 30,
        silenceTailSamples: Int = TinyASRRuntime.fileLIDSilenceTailSamples
    ) -> FileLIDDecision {
        if !detection.didDetectSpeech {
            guard buffered.count > silenceTailSamples else { return .keepBuffering }
            let dropCount = buffered.count - silenceTailSamples
            return .trimSilence(droppedCount: dropCount, retained: Array(buffered.suffix(silenceTailSamples)))
        }
        if detection.probability >= threshold || buffered.count >= maxSpeechBufferSamples {
            return .resolve(detection.code)
        }
        return .keepBuffering
    }

    fileprivate let models: OpaquePointer
    private let lid: OpaquePointer?
    public let languages: [String]
    public let chunkMilliseconds: UInt32
    public let hasParagraphFormatter: Bool
    public let hasLanguageIdentifier: Bool

    /// Loads models directly from uncompressed disk files using `tinyasr_load_file`,
    /// streaming the `.tzf` one tensor at a time so the raw file is never held in RAM
    /// alongside the packed INT4 weights.
    public init(
        asrURL: URL,
        vadURL: URL,
        paraURL: URL? = nil,
        lidURL: URL? = nil,
        threads: Int? = nil
    ) throws {
        var errorBuffer = [CChar](repeating: 0, count: 512)
        guard let loadedModels = tinyasr_load_file(
            asrURL.path,
            vadURL.path,
            &errorBuffer,
            errorBuffer.count
        ) else {
            let reason = Self.extractCString(errorBuffer)
            throw TinyASRError.loadFailed(reason.isEmpty ? "Unknown load failure" : reason)
        }

        let threadCount = UInt32(max(1, threads ?? Self.recommendedThreadCount()))
        if threadCount > 1 {
            tinyasr_set_parallel_for(loadedModels, tinyASRGCDParallelFor, nil, threadCount)
        }

        var paraLoaded = false
        if let paraURL, FileManager.default.fileExists(atPath: paraURL.path) {
            errorBuffer = [CChar](repeating: 0, count: 512)
            if tinyasr_set_para_file(loadedModels, paraURL.path, &errorBuffer, errorBuffer.count) == 1 {
                paraLoaded = true
            }
        }

        var loadedLID: OpaquePointer?
        if let lidURL,
           FileManager.default.fileExists(atPath: lidURL.path),
           let lidData = try? Data(contentsOf: lidURL),
           !lidData.isEmpty {
            loadedLID = lidData.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
                return tinylid_load(base, raw.count)
            }
            if let lidPtr = loadedLID {
                if threadCount > 1 {
                    tinylid_set_parallel_for(lidPtr, tinyASRGCDParallelFor, nil, threadCount)
                }
                if let vadData = try? Data(contentsOf: vadURL), !vadData.isEmpty {
                    vadData.withUnsafeBytes { raw in
                        guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                        _ = tinylid_set_vad(lidPtr, base, raw.count)
                    }
                }
            }
        }

        let count = tinyasr_lang_count(loadedModels)
        var parsedLanguages: [String] = []
        parsedLanguages.reserveCapacity(Int(count))
        for i in 0..<count {
            if let cStr = tinyasr_lang(loadedModels, i) {
                parsedLanguages.append(String(cString: cStr))
            }
        }

        guard !parsedLanguages.isEmpty else {
            if let lidPtr = loadedLID { tinylid_free(lidPtr) }
            tinyasr_free(loadedModels)
            throw TinyASRError.loadFailed("Model file reports no languages")
        }

        self.models = loadedModels
        self.lid = loadedLID
        self.languages = parsedLanguages
        self.chunkMilliseconds = tinyasr_chunk_ms(loadedModels)
        self.hasParagraphFormatter = paraLoaded
        self.hasLanguageIdentifier = loadedLID != nil
    }

    deinit {
        if let lid {
            tinylid_free(lid)
        }
        tinyasr_free(models)
    }

    /// Number of performance CPU cores (clamped to 1...4) as recommended by `tinyasr.h`.
    public static func recommendedThreadCount() -> Int {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &value, &size, nil, 0) == 0, value > 0 {
            return min(max(Int(value), 1), 4)
        }
        return min(max(ProcessInfo.processInfo.activeProcessorCount, 1), 2)
    }

    /// Picks the best language supported by this model from user-preferred locales,
    /// falling back to the model's first language.
    public func preferredLanguage(
        preferredLocales: [String] = Locale.preferredLanguages
    ) -> String {
        Self.preferredLanguage(from: languages, preferredLocales: preferredLocales)
    }

    /// Selects the closest language/script code in `availableLanguages` for `preferredLocales`,
    /// preserving script subtags (e.g. `zh-Hant-TW` → `zh-Hant`, `sr-Latn-RS` → `sr_latn`)
    /// before falling back to base language codes.
    public static func preferredLanguage(
        from availableLanguages: [String],
        preferredLocales: [String] = Locale.preferredLanguages
    ) -> String {
        guard !availableLanguages.isEmpty else { return "" }
        let normalizedAvailable = availableLanguages.map {
            ($0, $0.replacingOccurrences(of: "_", with: "-").lowercased())
        }

        for rawLocale in preferredLocales {
            let normalized = rawLocale.replacingOccurrences(of: "_", with: "-").lowercased()
            if let exact = normalizedAvailable.first(where: { $0.1 == normalized }) {
                return exact.0
            }

            let components = Locale.Components(identifier: rawLocale)
            let lang = components.languageComponents.languageCode?.identifier.lowercased()
                ?? baseLanguageCode(of: normalized)
            if let script = components.languageComponents.script?.identifier.lowercased(), !script.isEmpty {
                let langScript = "\(lang)-\(script)"
                if let scriptMatch = normalizedAvailable.first(where: { $0.1 == langScript }) {
                    return scriptMatch.0
                }
            }

            if lang == "nb" || lang == "nn" {
                if let norwegian = availableLanguages.first(where: {
                    let lc = $0.lowercased()
                    return lang == "nn" ? lc.contains("nynorsk") : lc.contains("bokm")
                }) {
                    return norwegian
                }
            }
            if lang == "kmr", let kurmanji = normalizedAvailable.first(where: { $0.1 == "ku-kurmanji" }) {
                return kurmanji.0
            }
            if lang == "ckb", let sorani = normalizedAvailable.first(where: { $0.1 == "ku-sorani" }) {
                return sorani.0
            }

            if let matched = availableLanguages.first(where: { baseLanguageCode(of: $0) == lang }) {
                return matched
            }
        }
        return availableLanguages[0]
    }

    /// Detects the spoken language among this model's languages (or `candidates`) using `tinylid`.
    /// When the model only has one spoken language class, returns it immediately without running LID.
    public func detectLanguage(
        samples: [Float],
        candidates: [String]? = nil,
        fallback: String? = nil
    ) -> TinyASRLanguageDetection {
        let requested = (candidates?.isEmpty == false ? candidates! : languages)
        let resolvedAllowed = requested.compactMap { resolvedLanguageCode($0) }
        let allowed = resolvedAllowed.isEmpty ? languages : resolvedAllowed
        let fallbackInAllowed = fallback.flatMap { code -> String? in
            guard let resolved = resolvedLanguageCode(code), allowed.contains(resolved) else { return nil }
            return resolved
        }
        let defaultCode = fallbackInAllowed ?? Self.preferredLanguage(from: allowed, preferredLocales: Locale.preferredLanguages)

        guard allowed.count > 1,
              Self.distinctSpokenLanguageKeys(in: allowed).count > 1,
              let lid,
              !samples.isEmpty else {
            return TinyASRLanguageDetection(code: defaultCode, probability: 1.0, didDetectSpeech: !samples.isEmpty)
        }

        // tinylid only inspects up to the first 30 s of speech; cap input to 60 s of raw audio.
        // Order spelling variants so the user's preferred script/orthography comes first
        // within each spoken-language group (tinylid_detect returns the first listed variant).
        let sampleCount = min(samples.count, Self.sampleRate * 60)
        let ordered = Self.orderedCandidates(allowed, preferredLocales: Locale.preferredLanguages)
        let candidateList = ordered.joined(separator: ",")
        var langOut = [CChar](repeating: 0, count: 64)
        var probability: Float = 0

        let status = samples.withUnsafeBufferPointer { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return candidateList.withCString { cCandidates in
                tinylid_detect(lid, base, sampleCount, cCandidates, &langOut, langOut.count, &probability)
            }
        }

        if status == 1 {
            let detected = Self.extractCString(langOut)
            if let resolved = resolvedLanguageCode(detected) {
                return TinyASRLanguageDetection(code: resolved, probability: probability, didDetectSpeech: true)
            }
        }
        return TinyASRLanguageDetection(code: defaultCode, probability: 0, didDetectSpeech: false)
    }

    /// Full-context chunked transcription over a 16 kHz mono float buffer (`tinyasr_file`).
    /// Keeps working audio RAM bounded (~2–3 MiB) even for long recordings.
    public func transcribeFile(
        samples: [Float],
        language: String? = nil,
        beam: UInt32 = 0,
        context: TinyASRContext? = nil,
        isCancelled: (() -> Bool)? = nil,
        progress: ((Float) -> Void)? = nil
    ) throws -> TinyASRTranscription {
        guard !samples.isEmpty else {
            let lang = language.flatMap { resolvedLanguageCode($0) } ?? preferredLanguage()
            return TinyASRTranscription(text: "", words: [], language: lang)
        }

        let resolvedLang: String
        if let explicit = language, let matched = resolvedLanguageCode(explicit) {
            resolvedLang = matched
        } else {
            resolvedLang = detectLanguage(samples: samples).code
        }

        var errorBuffer = [CChar](repeating: 0, count: 512)
        guard let fileHandle = resolvedLang.withCString({ cLang in
            tinyasr_file_new(models, cLang, beam, &errorBuffer, errorBuffer.count)
        }) else {
            let reason = Self.extractCString(errorBuffer)
            throw TinyASRError.fileCreationFailed(reason.isEmpty ? "Unable to create file transcriber" : reason)
        }
        defer { tinyasr_file_free(fileHandle) }

        if let context, !context.isEmpty {
            Self.applyContext(context) { title, desc, caption, score in
                tinyasr_file_set_context(fileHandle, title, desc, caption, score)
            }
        }

        let chunkSamples = Self.sampleRate * 5 // 5 s chunks keep streaming memory bounded
        var allWords: [TinyASRWord] = []

        func drainPieces() {
            while let rawPtr = tinyasr_file_next(fileHandle) {
                let json = String(cString: rawPtr)
                allWords.append(contentsOf: TinyASRTextFormatting.parseWords(json: json))
            }
        }

        var offset = 0
        while offset < samples.count {
            if isCancelled?() == true {
                throw CancellationError()
            }
            let end = min(offset + chunkSamples, samples.count)
            samples[offset..<end].withUnsafeBufferPointer { slice in
                guard let base = slice.baseAddress else { return }
                tinyasr_file_push(fileHandle, base, slice.count)
            }
            drainPieces()
            let fileProgress = tinyasr_file_progress(fileHandle)
            if fileProgress >= 0 {
                let overall = min(1.0, Float(end) / Float(samples.count) * max(fileProgress, 0.01))
                progress?(overall)
            }
            offset = end
        }

        if isCancelled?() == true {
            throw CancellationError()
        }
        tinyasr_file_finish(fileHandle)
        drainPieces()
        progress?(1.0)

        let actualLang = tinyasr_file_lang(fileHandle).map { String(cString: $0) } ?? resolvedLang
        return TinyASRTranscription(
            text: TinyASRTextFormatting.format(allWords),
            words: allWords,
            language: actualLang
        )
    }

    /// Streams 16 kHz mono PCM chunks from `nextChunk` through `tinyasr_file` so long
    /// recordings keep working RAM bounded while supporting per-chunk cancellation.
    /// Samples are clamped to `[-1, 1]`. When `language` is nil on a multi-language pack
    /// with `tinylid`, up to 30 s of initial audio is inspected for language detection
    /// before starting the recognizer.
    public func transcribeChunks(
        language: String? = nil,
        beam: UInt32 = 0,
        context: TinyASRContext? = nil,
        isCancelled: (() -> Bool)? = nil,
        nextChunk: () throws -> [Float]?
    ) throws -> TinyASRTranscription {
        let needsLID = language == nil
            && hasLanguageIdentifier
            && Self.distinctSpokenLanguageKeys(in: languages).count > 1

        var openingBuffer: [Float] = []
        var droppedSilentSamples = 0
        let maxLIDBufferSamples = Self.sampleRate * 30
        var resolvedLang: String?
        if let explicit = language, let matched = resolvedLanguageCode(explicit) {
            resolvedLang = matched
        } else if !needsLID {
            resolvedLang = preferredLanguage()
        }

        if needsLID {
            var lastDetection: TinyASRLanguageDetection?
            while resolvedLang == nil, let rawChunk = try nextChunk() {
                if isCancelled?() == true { throw CancellationError() }
                guard !rawChunk.isEmpty else { continue }
                let clamped = rawChunk.map { min(1, max(-1, $0)) }
                openingBuffer.append(contentsOf: clamped)
                let detection = detectLanguage(samples: openingBuffer, fallback: preferredLanguage())
                lastDetection = detection
                switch Self.evaluateFileLID(
                    buffered: openingBuffer,
                    detection: detection,
                    maxSpeechBufferSamples: maxLIDBufferSamples
                ) {
                case .resolve(let code):
                    resolvedLang = code
                case .trimSilence(let dropped, let retained):
                    droppedSilentSamples += dropped
                    openingBuffer = retained
                case .keepBuffering:
                    break
                }
                if resolvedLang != nil {
                    break
                }
            }
            if openingBuffer.isEmpty && droppedSilentSamples == 0 && resolvedLang == nil {
                return TinyASRTranscription(text: "", words: [], language: preferredLanguage())
            }
            if resolvedLang == nil {
                resolvedLang = (lastDetection?.didDetectSpeech == true) ? lastDetection!.code : preferredLanguage()
            }
        }

        let finalLang = resolvedLang ?? preferredLanguage()
        var errorBuffer = [CChar](repeating: 0, count: 512)
        guard let fileHandle = finalLang.withCString({ cLang in
            tinyasr_file_new(models, cLang, beam, &errorBuffer, errorBuffer.count)
        }) else {
            let reason = Self.extractCString(errorBuffer)
            throw TinyASRError.fileCreationFailed(reason.isEmpty ? "Unable to create file transcriber" : reason)
        }
        defer { tinyasr_file_free(fileHandle) }

        if let context, !context.isEmpty {
            Self.applyContext(context) { title, desc, caption, score in
                tinyasr_file_set_context(fileHandle, title, desc, caption, score)
            }
        }

        let sliceSamples = Self.sampleRate * 5
        var allWords: [TinyASRWord] = []
        var didReceiveSamples = false

        func drainPieces() {
            while let rawPtr = tinyasr_file_next(fileHandle) {
                let json = String(cString: rawPtr)
                allWords.append(contentsOf: TinyASRTextFormatting.parseWords(json: json))
            }
        }

        func feed(_ samples: [Float]) throws {
            var offset = 0
            while offset < samples.count {
                if isCancelled?() == true { throw CancellationError() }
                let end = min(offset + sliceSamples, samples.count)
                samples[offset..<end].withUnsafeBufferPointer { slice in
                    guard let base = slice.baseAddress else { return }
                    tinyasr_file_push(fileHandle, base, slice.count)
                }
                didReceiveSamples = true
                drainPieces()
                offset = end
            }
        }

        if droppedSilentSamples > 0 {
            let zeroSlice = [Float](repeating: 0, count: min(droppedSilentSamples, sliceSamples))
            var remainingSilence = droppedSilentSamples
            while remainingSilence > 0 {
                if isCancelled?() == true { throw CancellationError() }
                let count = min(remainingSilence, zeroSlice.count)
                zeroSlice.withUnsafeBufferPointer { slice in
                    guard let base = slice.baseAddress else { return }
                    tinyasr_file_push(fileHandle, base, count)
                }
                didReceiveSamples = true
                drainPieces()
                remainingSilence -= count
            }
        }
        if !openingBuffer.isEmpty {
            try feed(openingBuffer)
            openingBuffer.removeAll(keepingCapacity: false)
        }
        while let rawChunk = try nextChunk() {
            if isCancelled?() == true { throw CancellationError() }
            guard !rawChunk.isEmpty else { continue }
            let clamped = rawChunk.map { min(1, max(-1, $0)) }
            try feed(clamped)
        }

        guard didReceiveSamples else {
            return TinyASRTranscription(text: "", words: [], language: finalLang)
        }
        if isCancelled?() == true { throw CancellationError() }
        tinyasr_file_finish(fileHandle)
        drainPieces()

        let actualLang = tinyasr_file_lang(fileHandle).map { String(cString: $0) } ?? finalLang
        return TinyASRTranscription(
            text: TinyASRTextFormatting.format(allWords),
            words: allWords,
            language: actualLang
        )
    }

    /// Creates a live streaming session with full-context pause re-decoding and EOU detection.
    /// When `language` is nil on a multi-language pack with `tinylid`, the session starts
    /// immediately in the user's preferred pack language and automatically switches if
    /// `tinylid` detects another language in the pack during the opening seconds.
    public func makeStreamingSession(
        language: String? = nil,
        beam: UInt32 = 0,
        lowCPU: Bool = false,
        context: TinyASRContext? = nil
    ) throws -> TinyASRStreamingSession {
        try TinyASRStreamingSession(
            runtime: self,
            explicitLanguage: language,
            beam: beam,
            lowCPU: lowCPU,
            context: context
        )
    }

    public func resolvedLanguageCode(_ code: String) -> String? {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let target = trimmed.replacingOccurrences(of: "_", with: "-").lowercased()
        if let exact = languages.first(where: { $0.replacingOccurrences(of: "_", with: "-").lowercased() == target }) {
            return exact
        }
        let targetBase = Self.baseLanguageCode(of: target)
        return languages.first(where: { Self.baseLanguageCode(of: $0) == targetBase })
    }

    public static func baseLanguageCode(of code: String) -> String {
        let lower = code.replacingOccurrences(of: "_", with: "-").lowercased()
        return lower.split(separator: "-").first.map(String.init) ?? lower
    }

    /// Spoken-language identity used by TinyLID. Script-only or dialect variants
    /// (such as `zh-Hans`/`zh-Hant`, `sr`/`sr_latn`, `uz-Latn`/`uz-Cyrl`, `ar-*`)
    /// share one spoken identity, while distinct spoken classes under a shared ISO
    /// prefix (`ku-Kurmanji` vs `ku-Sorani`, per `tinylid.h`) stay separate.
    public static func spokenLanguageKey(of code: String) -> String {
        let lower = code.replacingOccurrences(of: "_", with: "-").lowercased()
        if lower == "ku-kurmanji" || lower == "ku-sorani" {
            return lower
        }
        return baseLanguageCode(of: lower)
    }

    public static func distinctSpokenLanguageKeys(in codes: [String]) -> Set<String> {
        Set(codes.map { spokenLanguageKey(of: $0) })
    }

    /// Reorders `candidates` so that within each spoken-language group (e.g. `no-Bokmål` /
    /// `no-Nynorsk`, `sr` / `sr_latn`, `hi` / `hi-Deva`), the variant matching `preferredLocales`
    /// appears first. Per `tinylid.h`, `tinylid_detect` always returns the first listed spelling
    /// variant for a detected spoken language.
    public static func orderedCandidates(
        _ candidates: [String],
        preferredLocales: [String] = Locale.preferredLanguages
    ) -> [String] {
        guard candidates.count > 1 else { return candidates }
        var groupOrder: [String] = []
        var groups: [String: [String]] = [:]
        for code in candidates {
            let key = spokenLanguageKey(of: code)
            if groups[key] == nil {
                groupOrder.append(key)
                groups[key] = []
            }
            groups[key]?.append(code)
        }

        var result: [String] = []
        result.reserveCapacity(candidates.count)
        for key in groupOrder {
            guard var variants = groups[key] else { continue }
            if variants.count > 1 {
                let preferred = preferredLanguage(from: variants, preferredLocales: preferredLocales)
                if let index = variants.firstIndex(of: preferred), index > 0 {
                    variants.remove(at: index)
                    variants.insert(preferred, at: 0)
                }
            }
            result.append(contentsOf: variants)
        }
        return result
    }

    fileprivate static func extractCString(_ buffer: [CChar]) -> String {
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    fileprivate static func applyContext(
        _ context: TinyASRContext,
        body: (UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, Float) -> Void
    ) {
        let title = context.title
        let description = context.description
        let caption = context.caption
        let score = context.score
        func withOptionalCString(_ value: String?, _ next: (UnsafePointer<CChar>?) -> Void) {
            if let value, !value.isEmpty {
                value.withCString { next($0) }
            } else {
                next(nil)
            }
        }
        withOptionalCString(title) { tPtr in
            withOptionalCString(description) { dPtr in
                withOptionalCString(caption) { cPtr in
                    body(tPtr, dPtr, cPtr, score)
                }
            }
        }
    }
}

/// Live streaming session backed by `tinyasr_session`.
/// Thread-safe via an internal lock; holds a strong reference to `TinyASRRuntime`.
public final class TinyASRStreamingSession: @unchecked Sendable {
    static let lidMinimumSamples = 20_480 // 1.28 s (four 320 ms chunks)
    static let lidRetryStepSamples = 10_240 // 0.64 s (two 320 ms chunks)
    public static let lidSilenceTailSamples = TinyASRRuntime.sampleRate // 1.0 s rolling silence tail
    private static let lidMaximumBufferSamples = TinyASRRuntime.sampleRate * 4 // 4.0 s
    private static let lidFinishMinimumSamples = TinyASRRuntime.sampleRate / 2 // 0.5 s
    private static let lidSwitchThreshold: Float = 0.72

    public enum OpeningLIDAction: Equatable, Sendable {
        case keepListening
        case trimSilenceTail([Float])
        case lock(shouldSwitch: Bool)
    }

    /// Evaluates one auto-detect LID check against the opening buffer.
    /// During live pushes (`forceLock == false`), silent buffers trim to a bounded rolling tail
    /// and never lock the language before real speech supplies detection evidence.
    public static func evaluateOpeningLID(
        buffered: [Float],
        detection: TinyASRLanguageDetection,
        currentLanguage: String,
        threshold: Float,
        forceLock: Bool,
        silenceTailSamples: Int = TinyASRStreamingSession.lidSilenceTailSamples
    ) -> OpeningLIDAction {
        let isConfident = detection.didDetectSpeech && detection.probability >= threshold
        if !detection.didDetectSpeech && !forceLock {
            return .trimSilenceTail(Array(buffered.suffix(max(0, silenceTailSamples))))
        }
        guard isConfident || forceLock else {
            return .keepListening
        }
        let shouldSwitch = isConfident
            && TinyASRRuntime.spokenLanguageKey(of: detection.code)
                != TinyASRRuntime.spokenLanguageKey(of: currentLanguage)
        return .lock(shouldSwitch: shouldSwitch)
    }

    private let lock = NSLock()
    private let runtime: TinyASRRuntime
    private let beam: UInt32
    private let lowCPU: Bool
    private let context: TinyASRContext?

    private var session: OpaquePointer?
    private var currentLanguage: String
    private var committedWords: [TinyASRWord] = []
    private var openWords: [TinyASRWord] = []
    private var tailWords: [TinyASRWord] = []
    private var isFinished = false

    // Bounded opening buffer used only when auto-detecting language across a multi-language pack.
    private var autoDetectBuffer: [Float]?
    private var autoDetectLocked: Bool
    private var lastLIDCheckSamples = 0

    fileprivate init(
        runtime: TinyASRRuntime,
        explicitLanguage: String?,
        beam: UInt32,
        lowCPU: Bool,
        context: TinyASRContext?
    ) throws {
        self.runtime = runtime
        self.beam = beam
        self.lowCPU = lowCPU
        self.context = context

        let initialLang: String
        let shouldAutoDetect: Bool
        if let explicitLanguage, let resolved = runtime.resolvedLanguageCode(explicitLanguage) {
            initialLang = resolved
            shouldAutoDetect = false
        } else {
            initialLang = runtime.preferredLanguage()
            shouldAutoDetect = runtime.hasLanguageIdentifier
                && TinyASRRuntime.distinctSpokenLanguageKeys(in: runtime.languages).count > 1
        }

        self.currentLanguage = initialLang
        self.autoDetectLocked = !shouldAutoDetect
        self.autoDetectBuffer = shouldAutoDetect ? [] : nil
        self.session = try Self.createCSession(
            runtime: runtime,
            language: initialLang,
            beam: beam,
            lowCPU: lowCPU,
            context: context
        )
    }

    deinit {
        if let session {
            tinyasr_session_free(session)
        }
    }

    public var language: String {
        lock.lock()
        defer { lock.unlock() }
        return currentLanguage
    }

    public var isLanguageLocked: Bool {
        lock.lock()
        defer { lock.unlock() }
        return autoDetectLocked
    }

    public var currentText: String {
        lock.lock()
        defer { lock.unlock() }
        return TinyASRTextFormatting.format(committedWords + openWords + tailWords)
    }

    /// Feeds 16 kHz mono Float32 PCM samples and returns updated live transcript state.
    public func push(_ samples: [Float]) -> TinyASRStreamingUpdate {
        lock.lock()
        defer { lock.unlock() }

        guard !isFinished, let activeSession = session, !samples.isEmpty else {
            return snapshotLocked(events: [])
        }

        if !autoDetectLocked {
            if autoDetectBuffer == nil { autoDetectBuffer = [] }
            autoDetectBuffer?.append(contentsOf: samples)
        }

        var events = pushIntoCSessionLocked(activeSession, samples: samples)

        if !autoDetectLocked,
           let buffered = autoDetectBuffer,
           buffered.count >= Self.lidMinimumSamples {
            let reachedLimit = buffered.count >= Self.lidMaximumBufferSamples
            let readyForRetry = lastLIDCheckSamples == 0
                || (buffered.count - lastLIDCheckSamples) >= Self.lidRetryStepSamples
            if reachedLimit || readyForRetry {
                lastLIDCheckSamples = buffered.count
                let switchedEvents = attemptLanguageSwitchLocked(
                    buffered: buffered,
                    threshold: Self.lidSwitchThreshold,
                    forceLock: reachedLimit
                )
                if let switchedEvents {
                    events = switchedEvents
                }
            }
        }

        return snapshotLocked(events: events)
    }

    /// Finalizes the live session, running TinyASR's full-context final pass (and optional
    /// `tinypar` paragraphing) and returning the final transcript + word timings.
    public func finish() -> TinyASRTranscription {
        lock.lock()
        defer { lock.unlock() }

        guard !isFinished, session != nil else {
            let all = committedWords + openWords + tailWords
            return TinyASRTranscription(
                text: TinyASRTextFormatting.format(all),
                words: all,
                language: currentLanguage
            )
        }

        // For short recordings (<2 s) or low-confidence openings on a multi-language pack,
        // run LID once before finalizing.
        if !autoDetectLocked,
           let buffered = autoDetectBuffer,
           buffered.count >= Self.lidFinishMinimumSamples {
            _ = attemptLanguageSwitchLocked(buffered: buffered, threshold: 0.75, forceLock: true)
        }
        autoDetectBuffer = nil
        autoDetectLocked = true

        if let currentSession = session, let rawPtr = tinyasr_session_finish(currentSession) {
            let events = TinyASRTextFormatting.parseEvents(json: String(cString: rawPtr))
            applyEventsLocked(events)
        }

        isFinished = true
        let finalWords = committedWords + openWords + tailWords
        return TinyASRTranscription(
            text: TinyASRTextFormatting.format(finalWords),
            words: finalWords,
            language: currentLanguage
        )
    }

    private func pushIntoCSessionLocked(_ cSession: OpaquePointer, samples: [Float]) -> [TinyASREvent] {
        let json: String? = samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return nil }
            guard let rawPtr = tinyasr_session_push(cSession, base, buffer.count) else { return nil }
            return String(cString: rawPtr)
        }
        guard let json else { return [] }
        let events = TinyASRTextFormatting.parseEvents(json: json)
        applyEventsLocked(events)
        return events
    }

    private func attemptLanguageSwitchLocked(
        buffered: [Float],
        threshold: Float,
        forceLock: Bool
    ) -> [TinyASREvent]? {
        let detection = runtime.detectLanguage(samples: buffered, fallback: currentLanguage)
        let action = Self.evaluateOpeningLID(
            buffered: buffered,
            detection: detection,
            currentLanguage: currentLanguage,
            threshold: threshold,
            forceLock: forceLock
        )
        switch action {
        case .trimSilenceTail(let retained):
            autoDetectBuffer = retained
            lastLIDCheckSamples = 0
            return nil
        case .keepListening:
            return nil
        case .lock(let shouldSwitch):
            autoDetectLocked = true
            autoDetectBuffer = nil
            guard shouldSwitch else { return nil }
        }

        guard let replacement = try? Self.createCSession(
                runtime: runtime,
                language: detection.code,
                beam: beam,
                lowCPU: lowCPU,
                context: context
              ) else {
            return nil
        }

        if let old = session {
            tinyasr_session_free(old)
        }
        session = replacement
        currentLanguage = detection.code
        committedWords = []
        openWords = []
        tailWords = []
        return pushIntoCSessionLocked(replacement, samples: buffered)
    }

    private func applyEventsLocked(_ events: [TinyASREvent]) {
        for event in events {
            switch event {
            case .commit(let words):
                committedWords.append(contentsOf: words)
            case .replace(let words):
                committedWords = words
                openWords = []
                tailWords = []
            case .partial(let open, let tail):
                openWords = open
                tailWords = tail
            case .eou:
                break
            }
        }
    }

    private func snapshotLocked(events: [TinyASREvent]) -> TinyASRStreamingUpdate {
        let all = committedWords + openWords + tailWords
        return TinyASRStreamingUpdate(
            text: TinyASRTextFormatting.format(all),
            committedWords: committedWords,
            openWords: openWords,
            tailWords: tailWords,
            events: events,
            language: currentLanguage
        )
    }

    private static func createCSession(
        runtime: TinyASRRuntime,
        language: String,
        beam: UInt32,
        lowCPU: Bool,
        context: TinyASRContext?
    ) throws -> OpaquePointer {
        var errorBuffer = [CChar](repeating: 0, count: 512)
        guard let handle = language.withCString({ cLang in
            tinyasr_session_new(
                runtime.models,
                cLang,
                tinyASRMonotonicSeconds,
                beam,
                lowCPU ? 1 : 0,
                &errorBuffer,
                errorBuffer.count
            )
        }) else {
            let reason = TinyASRRuntime.extractCString(errorBuffer)
            throw TinyASRError.sessionCreationFailed(reason.isEmpty ? "Unable to start streaming session" : reason)
        }

        if let context, !context.isEmpty {
            TinyASRRuntime.applyContext(context) { title, desc, caption, score in
                tinyasr_session_set_context(handle, title, desc, caption, score)
            }
        }
        return handle
    }
}
