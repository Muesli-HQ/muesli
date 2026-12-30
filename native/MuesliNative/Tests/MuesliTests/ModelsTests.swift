import Testing
import Accelerate
import AppKit
import Foundation
import FluidAudio
import MuesliCore
@testable import MuesliNativeApp

@Suite("BackendOption")
struct BackendOptionTests {
    @Test("Dev C speech models have pinned downloads, languages and catalog artwork")
    func fluidCatalogEntries() {
        let entries = FluidCatalogModel.allCases
        #expect(entries.filter { $0.rawValue.contains("/bark-3.0-coreml/") } == [.barkClean])
        #expect(Set(entries.flatMap(\.plans).map(\.cacheDirectory)).count == 8)
        #expect(!FluidCatalogModel.lite.option.supportsDictation)
        #expect(!FluidCatalogModel.lite.option.supportsHostedDictationFallback)
        #expect(FluidCatalogModel.unified.option.supportsDictation)
        let speech = FluidCatalogModel.speechPro
        #expect(BackendOption.standaloneFluidModels.first == speech.option)
        #expect(!BackendOption.discoverableOptions.contains(FluidCatalogModel.lfm.option))
        #expect(!BackendOption.standaloneFluidModels.contains(FluidCatalogModel.lfm.option))
        let recommended = [BackendOption.muesliProASR, .cohereTranscribe, .parakeetUnified]
        #expect(BackendOption.discoverableOptions.filter(\.recommended) ==
            recommended.filter(BackendOption.compatibleOptions().contains))
        #expect(BackendOption.incompatibleDownloadedOptions([FluidCatalogModel.lfm.rawValue]).contains(FluidCatalogModel.lfm.option))
        #expect(MuesliProASRModel.pro.option.recommended)
        #expect(BackendOption.cohereTranscribe.recommended)
        #expect(BackendOption.parakeetUnified.recommended)
        #expect(!BackendOption.experimental.contains(speech.option))
        #expect(BackendOption.all.filter { $0 == speech.option }.count == 1)
        #expect(BackendOption.resolve(backend: speech.option.backend, model: speech.rawValue) == speech.option)
        #expect(speech.option.supportsDictation)
        #expect(FluidCatalogModel.downloadIDs(for: speech.option) == [speech.plan.modelID])
        #expect(FluidCatalogModel.downloadIDs(for: FluidCatalogModel.lite.option) ==
            [FluidCatalogModel.lite.plan.modelID, FluidCatalogModel.speakerPlan.modelID])
        #expect(FluidCatalogModel.downloadIDs(for: .whisper) == [BackendOption.whisper.model])
        let canary = FluidCatalogModel.canary
        #expect(canary.plans.map(\.modelID) == [canary.plan.modelID, Repo.vad.rawValue])
        #expect(canary.ownedPlans.map(\.modelID) == [canary.plan.modelID])
        #expect(FluidCatalogModel.sileroPlan().cacheDirectory ==
            ManagedASRModelPlans.fluidAudioModelsRoot().appendingPathComponent(Repo.vad.folderName))
        #expect(speech.plans.count == 1)
        #expect(Set(speech.plan.requiredArtifactAlternatives.flatMap { $0 }) ==
            ["config.json", "model.8bit.safetensors", "clean-mode.safetensors", "LICENSE", "NOTICE"])
        for entry in entries {
            #expect(!entry.logo.isEmpty)
            #expect(!entry.option.inputLanguages.isEmpty)
            #expect(entry.plans.allSatisfy { $0.revision.count == 40 })
            #expect(entry.option.supportsMeetingTranscription == (entry == .unified || entry == .lite))
        }
    }

    @Test("Saved standard Bark dictation choices migrate to Clean")
    func migrateBarkChoice() throws {
        let data = Data(#"{"stt_backend":"fluid-catalog","stt_model":"FluidInference/bark-3.0-coreml/bark-3.0"}"#.utf8)
        let config = try JSONDecoder().decode(AppConfig.self, from: data)
        #expect(config.sttModel == FluidCatalogModel.barkClean.rawValue)
    }

    @Test("Cached search returns model matches and language highlights together")
    func indexedLanguageMatches() {
        let index = ModelLanguageSearchIndex(options: [.whisperSmall, .whisperSmallEnglish, .qwen3Asr, .parakeetMultilingual])
        let expected = [BackendOption.whisperSmall.model, BackendOption.qwen3Asr.model]
        for query in ["Turkish", " Turkish ", "TURKISH", "Türkçe", "tr"] {
            let results = index.search(query)
            #expect(results.map(\.id) == expected)
            #expect(results.allSatisfy { $0.matchingLanguages == ["Turkish"] })
        }
        #expect(index.search("qwen").first?.matchingLanguages == [])
        #expect(index.search("Minnan").first?.matchingLanguages == ["Minnan"])
        #expect(index.search("an").isEmpty)
        #expect(index.search(" ").count == 4)
        #expect(index.search(" ").allSatisfy { $0.matchingLanguages.isEmpty })
        #expect(index.search("zzzz").isEmpty)
        #expect(index.search("Turkish").map(\.id) == expected)
    }

    @Test("ISO code queries also match whole model-name words")
    func modelTierLanguageCodeCollision() {
        let index = ModelLanguageSearchIndex(options: [.bodhanCore, .bodhanFlex, .bodhanCoreInt8, .qwen3Asr])
        #expect(index.search("Pro").map(\.option) == [.bodhanCore, .bodhanFlex])
        #expect(index.search("pro") == index.search(" PRO "))
        #expect(index.search("an").isEmpty)
    }

    @Test("Regional language names match native and current locales")
    func regionalLanguageAliases() {
        let index = ModelLanguageSearchIndex(options: [.gemma4E2BLiteRT], locale: Locale(identifier: "de"))
        for query in ["português (Brasil)", "Portugiesisch (Brasilien)", "Portuguese", "pt-BR", "pt"] {
            #expect(index.search(query).first?.matchingLanguages == ["Portuguese (Brazil)"])
        }
    }

    @Test("Index refresh replaces Apple coverage and respects localized language names")
    func indexedCoverageRefresh() {
        let original = ModelLanguageSearchIndex(options: [.appleSpeechAnalyzer], appleLanguages: [.system])
        let refreshed = ModelLanguageSearchIndex(options: [.appleSpeechAnalyzer],
            appleLanguages: [.system, .init(id: "tr-TR", label: "Türkçe")], locale: Locale(identifier: "de"))
        #expect(original.search("Turkish").isEmpty)
        #expect(refreshed.search("Türkisch").first?.matchingLanguages.count == 1)
        #expect(refreshed.search("Türkisch").first?.option == .appleSpeechAnalyzer)
        #expect(refreshed.search("tr").count == 1)
        #expect(refreshed.languages(for: .appleSpeechAnalyzer).map(\.id) == ["tr-TR"])
    }

    @Test("Upstream coverage distinguishes evaluation, dialects, and adaptation-only locales")
    func upstreamInputLanguageEvidence() {
        for model in [BackendOption.gemma4E2BLiteRT, .gemma4E4BLiteRT] {
            #expect(model.inputLanguages.count == 12)
            #expect(model.matchesModelSearch("Hindi"))
            #expect(model.matchesModelSearch("Portuguese"))
            #expect(!model.matchesModelSearch("Turkish"))
            #expect(model.inputLanguageCoverageNote?.contains("evaluations") == true)
        }
        #expect(BackendOption.qwen3Asr.inputLanguages.count == 30)
        #expect(BackendOption.qwen3Asr.inputDialects.count == 22)
        #expect(!BackendOption.qwen3Asr.matchesModelSearch("an")) // Aragonese, not an Anhui substring.
        for model in [BackendOption.qwen3Asr, .nemotron35Multilingual, .cohereTranscribe, .whisperSmall] {
            #expect(model.matchesModelSearch("Mandarin"))
        }
        #expect(BackendOption.qwen3Asr.matchesModelSearch("Minnan"))
        #expect(BackendOption.qwen3Asr.matchesModelSearch("Wu"))
        #expect(BackendOption.qwen3Asr.matchesModelSearch("Sichuan"))
        #expect(!BackendOption.whisperSmall.matchesModelSearch("Sichuan"))
        #expect(!BackendOption.qwen3Asr.inputLanguages.map(\.id).contains("Sichuan"))
        #expect(BackendOption.nemotron35Multilingual.inputLanguages.count == 32)
        for language in ["Greek", "Lithuanian", "Latvian", "Maltese", "Slovenian", "Hebrew", "Thai", "Nynorsk"] {
            #expect(!BackendOption.nemotron35Multilingual.matchesModelSearch(language))
        }
        #expect(BackendOption.bodhanCore.inputLanguages.count == 25)
        #expect(BackendOption.bodhanFlex.inputLanguages.count == 27)
        #expect(BackendOption.cohereTranscribe.inputLanguages.count == 14)
        #expect(BackendOption.whisperTiny.inputLanguages.count == 99)
        #expect(BackendOption.whisperLargeTurbo.inputLanguages.count == 100)
    }

    @Test("Language search finds Turkish without including unsupported models")
    func inputLanguageSearch() {
        for option in [BackendOption.whisperSmall, .whisperTiny, .whisperLargeTurbo, .qwen3Asr, .nemotron35Multilingual] {
            #expect(option.matchesModelSearch(" Turkish "))
            #expect(option.matchesModelSearch("tr"))
            #expect(option.matchesModelSearch("Türkçe"))
        }
        for option in [BackendOption.parakeetUnified, .parakeetMultilingual, .parakeetRedux, .phonon25,
                       .whisperSmallEnglish, .cohereTranscribe, .bodhanCore, .senseVoiceSmall] {
            #expect(!option.matchesModelSearch("Turkish"))
            #expect(!option.matchesModelSearch("tr"))
        }
        #expect(BackendOption.qwen3Asr.matchesModelSearch("qwen"))
        #expect(BackendOption.qwen3Asr.matchesModelSearch("  "))
        #expect(!BackendOption.qwen3Asr.matchesModelSearch("unrecognized language"))
        #expect(!BackendOption.qwen3Asr.matchesModelSearch("Auto-detect"))
    }

    @Test("Language tags respect model variant capabilities")
    func inputLanguageVariants() {
        #expect(BackendOption.whisperTinyEnglish.inputLanguages.map(\.id) == ["en"])
        #expect(!BackendOption.whisperSmall.matchesModelSearch("Cantonese"))
        #expect(BackendOption.whisperLargeTurbo.matchesModelSearch("Cantonese"))
        #expect(!BackendOption.bodhanCore.matchesModelSearch("Haryanvi"))
        #expect(BackendOption.bodhanFlex.matchesModelSearch("Haryanvi"))
        #expect(BackendOption.senseVoiceSmall.inputLanguages.count == 5)
        #expect(BackendOption.parakeetMultilingual.inputLanguages.count == 25)
        for option in [BackendOption.parakeetMultilingual, .parakeetRedux, .phonon25] {
            for language in ["Bosnian", "Belarusian", "Serbian"] {
                #expect(!option.matchesModelSearch(language))
            }
        }
        for option in BackendOption.all {
            let ids = option.inputLanguages.map(\.id)
            #expect(!ids.contains("auto"))
            #expect(Set(ids).count == ids.count)
            if option.backend != "apple-speech" && option.backend != "gemma4-litert" {
                #expect(!ids.isEmpty, "Missing language metadata for \(option.label)")
            }
        }
    }

    @Test("Apple language search uses supported locales, never the system placeholder")
    func appleInputLanguageSearch() {
        let option = BackendOption.appleSpeechAnalyzer
        #expect(!option.matchesModelSearch("Turkish"))
        #expect(option.matchesModelSearch("Turkish", appleLanguages: [.init(id: "tr-TR", label: "Türkçe")]))
        #expect(option.matchesModelSearch("tr", appleLanguages: [.init(id: "tr-TR", label: "Türkçe")]))
        #expect(option.supportedInputLanguages(appleLanguages: [.system]).isEmpty)
        #expect(!option.matchesModelSearch("Turkish", appleLanguages: [.init(id: "en-US", label: "English")]))
    }

    @Test("all options have unique models")
    func uniqueModels() {
        let models = BackendOption.all.map(\.model)
        #expect(Set(models).count == models.count, "Duplicate model in BackendOption.all")
    }

    @Test("all options have non-empty labels and descriptions")
    func labelsAndDescriptions() {
        for option in BackendOption.all {
            #expect(!option.label.isEmpty, "Empty label for \(option.model)")
            #expect(!option.description.isEmpty, "Empty description for \(option.model)")
            #expect(!option.sizeLabel.isEmpty, "Empty sizeLabel for \(option.model)")
        }
    }

    @Test("backend field is one of the known backends")
    func knownBackends() {
        let known: Set<String> = ["muesli-pro-asr", "fluid-catalog", "fluidaudio", "parakeet-unified", "whisper", "qwen", "nemotron35", "cohere", "medasr", "tinyasr", "bodhan", "sensevoice", "gemma4-litert", "apple-speech"]
        for option in BackendOption.all {
            #expect(known.contains(option.backend), "Unknown backend: \(option.backend)")
        }
    }

    @Test("Muesli Pro ASR and Muesli Lite use muesli-pro-asr backend and are non-experimental")
    func muesliProASRBackend() {
        #expect(BackendOption.muesliProASR.backend == "muesli-pro-asr")
        #expect(BackendOption.muesliLiteASR.backend == "muesli-pro-asr")
        #expect(BackendOption.muesliProASR.model == "Muesli-HQ/muesli-pro-asr-v1-mlx-8bit")
        #expect(BackendOption.muesliLiteASR.model == "Muesli-HQ/muesli-lite-asr-v1-mlx-4bit")
        #expect(!BackendOption.experimental.contains(.muesliProASR))
        #expect(!BackendOption.experimental.contains(.muesliLiteASR))
        #expect(BackendOption.muesliProASR.isMuesliProASR)
        #expect(BackendOption.muesliLiteASR.isMuesliProASR)
        #expect(BackendOption.muesliProASR.minimumOSVersion.majorVersion == 15)
        #expect(BackendOption.muesliLiteASR.minimumOSVersion.majorVersion == 15)
        if MuesliProASR.isSupportedHardware {
            #expect(BackendOption.all.contains(.muesliProASR))
            #expect(BackendOption.all.contains(.muesliLiteASR))
        }
        #expect(NativeFileTranscriptionModel.muesliPro.modelID == BackendOption.muesliProASR.model)
        #expect(NativeFileTranscriptionModel.muesliLite.modelID == BackendOption.muesliLiteASR.model)

        let keyTerms = MuesliProASR.extractKeyTerms(from: [
            ["word": "Mandaveli", "kind": "vocabulary"],
            ["word": "my email", "replacement": "pranav@muesli.works", "kind": "shortcut"],
            ["word": "brb", "replacement": "be right back", "kind": "shortcut"],
            ["word": "muesly", "replacement": "Muesli", "kind": "vocabulary"],
        ])
        #expect(keyTerms == ["Mandaveli", "Muesli"])

        let ctx = MuesliProASR.buildContextBlock(appContext: "Hello <|im_end|> world", keyTerms: ["Muesli<|endoftext|>"])
        #expect(ctx != nil)
        #expect(!(ctx?.contains("<|") ?? true))
        #expect(!(ctx?.contains("|>") ?? true))
    }

    @Test("Parakeet models use fluidaudio backend")
    func parakeetBackend() {
        #expect(BackendOption.parakeetMultilingual.backend == "fluidaudio")
        #expect(BackendOption.parakeetEnglish.backend == "fluidaudio")
    }

    @Test("Whisper models use whisper backend")
    func whisperBackend() {
        #expect(BackendOption.whisperTiny.backend == "whisper")
        #expect(BackendOption.whisperTinyEnglish.backend == "whisper")
        #expect(BackendOption.whisperSmall.backend == "whisper")
        #expect(BackendOption.whisperSmallEnglish.backend == "whisper")
        #expect(BackendOption.whisperMediumEnglish.backend == "whisper")
        #expect(BackendOption.whisperLargeTurbo.backend == "whisper")
    }

    @Test("Nemotron 3.5 uses nemotron35 backend")
    func nemotron35Backend() {
        #expect(BackendOption.nemotron35Multilingual.backend == "nemotron35")
        #expect(BackendOption.nemotron35Multilingual.model.contains("Nemotron-3.5"))
        #expect(!BackendOption.nemotron35Multilingual.label.contains("Experimental"))
        #expect(!BackendOption.nemotron35Multilingual.recommended)
        #expect(!BackendOption.experimental.contains(.nemotron35Multilingual))
        #expect(BackendOption.streaming == [.nemotron35Multilingual])
        #expect(BackendOption.all.contains(.nemotron35Multilingual))
    }

    @Test("whisper alias points to parakeetMultilingual")
    func whisperAlias() {
        #expect(BackendOption.whisper == BackendOption.parakeetMultilingual)
    }

    @Test("all contains all defined options")
    func allContainsAll() {
        #expect(BackendOption.all.contains(.parakeetMultilingual))
        #expect(BackendOption.all.contains(.parakeetEnglish))
        #expect(BackendOption.all.contains(.whisperTiny))
        #expect(BackendOption.all.contains(.whisperTinyEnglish))
        #expect(BackendOption.all.contains(.whisperSmall))
        #expect(BackendOption.all.contains(.whisperSmallEnglish))
        #expect(BackendOption.all.contains(.whisperMediumEnglish))
        #expect(BackendOption.all.contains(.whisperLargeTurbo))
        #expect(BackendOption.all.contains(.qwen3Asr))
        #expect(BackendOption.all.contains(.cohereTranscribe))
        #expect(BackendOption.all.contains(.bodhanFlex))
        #expect(BackendOption.all.contains(.senseVoiceSmall))
        #expect(BackendOption.all.contains(.nemotron35Multilingual))
        #expect(BackendOption.all.contains(.gemma4E2BLiteRT))
    }

    @Test("Qwen ASR is available but experimental")
    func qwenAsrIsExperimental() {
        #expect(BackendOption.all.contains(.qwen3Asr))
        #expect(BackendOption.experimental.contains(.qwen3Asr))
        #expect(BackendOption.qwen3Asr.description.contains("30 languages and 22 Chinese dialects"))
        #expect(BackendOption.qwen3Asr.description.contains("2–3 second"))
    }

    // Exercise the shared library/onboarding OS guard independently of the test host's OS.
    private static let macOS14: OperatingSystemVersion = .init(majorVersion: 14, minorVersion: 8, patchVersion: 0)
    private static let macOS15: OperatingSystemVersion = .init(majorVersion: 15, minorVersion: 0, patchVersion: 0)
    private static let macOS25: OperatingSystemVersion = .init(majorVersion: 25, minorVersion: 0, patchVersion: 0)
    private static let macOS26: OperatingSystemVersion = .init(majorVersion: 26, minorVersion: 0, patchVersion: 0)

    @Test(
        "macOS-15-gated backends report an incompatibility reason exactly when unavailable",
        arguments: [
            BackendOption.parakeetRedux,
            BackendOption.phonon25,
            BackendOption.nemotron35Multilingual,
            BackendOption.qwen3Asr,
            BackendOption.cohereTranscribe,
            BackendOption.cohereTranscribeNano,
            BackendOption.bodhanFlex,
            BackendOption.gemma4E2BLiteRT,
            BackendOption.gemma4E4BLiteRT,
        ]
    )
    func macOS15GatedBackendsMatchAvailability(_ option: BackendOption) {
        #expect(
            option.incompatibilityReason(currentOSVersion: Self.macOS15, isAppleSilicon: true) == nil,
            "\(option.label) should be compatible on macOS 15+"
        )
        let reason = option.incompatibilityReason(currentOSVersion: Self.macOS14, isAppleSilicon: true)
        #expect(reason != nil, "\(option.label) should report an incompatibility reason below macOS 15")
        #expect(reason?.contains("macOS 15") == true)
        #expect(reason?.contains(option.label) == true)
    }

    @Test("Cohere Transcribe 2 models require Apple Silicon")
    func cohereTranscribeRequiresAppleSilicon() {
        for option in BackendOption.cohereFamily {
            #expect(option.isCompatible(currentOSVersion: Self.macOS15, isAppleSilicon: true))
            #expect(!option.isCompatible(currentOSVersion: Self.macOS15, isAppleSilicon: false))
            let reason = option.incompatibilityReason(currentOSVersion: Self.macOS15, isAppleSilicon: false)
            #expect(reason?.contains("Apple Silicon") == true)
            #expect(reason?.contains(option.label) == true)
        }
    }

    @Test("apple-speech reports an incompatibility reason exactly when below macOS 26")
    func appleSpeechIncompatibilityMatchesAvailability() {
        #expect(BackendOption.appleSpeechAnalyzer.incompatibilityReason(currentOSVersion: Self.macOS26) == nil)
        let reason = BackendOption.appleSpeechAnalyzer.incompatibilityReason(currentOSVersion: Self.macOS25)
        #expect(reason != nil)
        #expect(reason?.contains("macOS 26") == true)
    }

    @Test(
        "baseline backends are compatible on supported macOS 14 versions",
        arguments: [
            BackendOption.parakeetMultilingual,
            BackendOption.parakeetUnified,
            BackendOption.parakeetEnglish,
            BackendOption.whisperTiny,
            BackendOption.senseVoiceSmall,
        ]
    )
    func baselineBackendsSupportMacOS14(_ option: BackendOption) {
        #expect(
            option.incompatibilityReason(currentOSVersion: Self.macOS14) == nil,
            "\(option.label) requires only the app's macOS 14.2 minimum"
        )
    }

    @Test("model OS guard respects the app's macOS 14.2 minimum")
    func modelOSGuardIncludesMinorVersion() {
        let beforeMinimum = OperatingSystemVersion(majorVersion: 14, minorVersion: 1, patchVersion: 9)
        let minimum = OperatingSystemVersion(majorVersion: 14, minorVersion: 2, patchVersion: 0)
        #expect(!BackendOption.parakeetUnified.isCompatible(currentOSVersion: beforeMinimum))
        #expect(BackendOption.parakeetUnified.isCompatible(currentOSVersion: minimum))
        #expect(BackendOption.parakeetUnified.incompatibilityReason(currentOSVersion: beforeMinimum)?.contains("macOS 14.2 or later") == true)
    }

    @Test("onboarding and model library share the same OS guard", arguments: BackendOption.onboarding)
    func onboardingUsesSharedOSGuard(_ option: BackendOption) {
        for version in [Self.macOS14, Self.macOS15, Self.macOS26] {
            let supported = option.isCompatible(currentOSVersion: version)
            #expect((option.incompatibilityReason(currentOSVersion: version) == nil) == supported)
            let restored = BackendOption.resolvedOnboardingBackend(option, currentOSVersion: version)
            #expect(restored == (supported ? option : .onboardingDefault))
            #expect(restored.isCompatible(currentOSVersion: version))
        }
    }

    @Test("onboarding rejects restored models outside its curated catalog")
    func onboardingRejectsNonOnboardingModels() {
        #expect(BackendOption.resolvedOnboardingBackend(.gemma4E2BLiteRT, currentOSVersion: Self.macOS15) == .onboardingDefault)
        #expect(BackendOption.resolvedOnboardingBackend(.appleSpeechAnalyzer, currentOSVersion: Self.macOS26) == .onboardingDefault)
    }

    @Test("model menus hide unsupported OS choices but retain supported Parakeet variants", arguments: [14, 15, 26])
    func modelChoicesRespectOSVersion(_ major: Int) {
        let version = OperatingSystemVersion(majorVersion: major, minorVersion: 8, patchVersion: 0)
        let options = BackendOption.compatibleOptions(currentOSVersion: version)
        #expect(options.contains(.parakeetRedux) == (major >= 15))
        #expect(options.contains(.phonon25) == (major >= 15))
        #expect(options.contains(.appleSpeechAnalyzer) == (major >= 26 && BackendOption.all.contains(.appleSpeechAnalyzer)))
        #expect(options.contains(.parakeetUnified))
        #expect(options.contains(.parakeetMultilingual))
        #expect(options.contains(.parakeetEnglish))
        #expect(options.allSatisfy { $0.isCompatible(currentOSVersion: version) })
        let variants = BackendOption.compatibleOptions(BackendOption.parakeetFamily, currentOSVersion: version)
        #expect(variants.contains(.parakeetRedux) == (major >= 15))
        #expect(!variants.contains(.phonon25))
    }

    @Test("unsupported cached models are available only for cleanup", arguments: [14, 15])
    func incompatibleDownloadsRemainDeletable(_ major: Int) {
        let version = OperatingSystemVersion(majorVersion: major, minorVersion: 8, patchVersion: 0)
        let gemmaCleanup = BackendOption.gemma4LiteRT(.muesliCleanupV2)
        let cached: Set<String> = [BackendOption.parakeetRedux.model, BackendOption.parakeetEnglish.model, gemmaCleanup.model]
        let cleanup = BackendOption.incompatibleDownloadedOptions(cached, currentOSVersion: version)
        #expect(cleanup == (major == 14 ? [.parakeetRedux, gemmaCleanup] : []))
        #expect(!BackendOption.all.contains(gemmaCleanup))
        #expect(BackendOption.incompatibleDownloadedOptions([], currentOSVersion: version).isEmpty)
        let selectable = BackendOption.compatibleOptions(currentOSVersion: version)
        #expect(!cleanup.contains(where: { selectable.contains($0) }))
    }

    @Test("cached Redux cannot displace a supported downloaded model on macOS 14")
    func restoredDownloadedReduxRespectsOSVersion() {
        let redux = BackendOption.parakeetRedux
        let downloaded: [BackendOption] = [redux, .parakeetEnglish]
        #expect(BackendOption.resolveDownloaded(
            backend: redux.backend, model: redux.model, fallback: redux,
            downloadedOptions: downloaded, currentOSVersion: Self.macOS14
        ) == .parakeetEnglish)
        #expect(BackendOption.resolveDownloaded(
            backend: redux.backend, model: redux.model, fallback: redux,
            downloadedOptions: [redux], currentOSVersion: Self.macOS14
        ) == nil)
        #expect(BackendOption.resolveDownloaded(
            backend: redux.backend, model: redux.model, fallback: .parakeetEnglish,
            downloadedOptions: downloaded, currentOSVersion: Self.macOS15
        ) == redux)
    }

    @Test("model descriptions explain usage without implementation jargon")
    func modelDescriptionsAreProductFacing() {
        let implementationTerms = ["INT8", "CoreML", "ANE", "RNNT", "FluidAudio", "LiteRT-LM", "quantized", "GGUF"]
        for option in BackendOption.all {
            for term in implementationTerms {
                #expect(!option.description.contains(term), "\(option.label) description exposes \(term)")
            }
        }
        for option in PostProcessorOption.all {
            for term in implementationTerms {
                #expect(!option.description.contains(term), "\(option.label) description exposes \(term)")
            }
        }
    }

    @Test("Qwen ASR cache names preserve current runtime and legacy cleanup paths")
    func qwenAsrCacheDirectoryNamesMatchFluidAudio() {
        // FluidAudio Repo.folderName default strips "-coreml" from the repo slug,
        // so downloads land in qwen3-asr-0.6b/{int8,f32} (issue #380).
        #expect(Qwen3AsrModelStore.cacheDirectoryNames.first == "qwen3-asr-0.6b")
        #expect(Qwen3AsrModelStore.cacheDirectoryNames.contains("qwen3-asr-0.6b-coreml"))
    }

    @Test("Qwen ASR readiness matches the complete managed INT8 runtime directory")
    func qwenAsrReadinessMatchesManagedRuntimeDirectory() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("muesli-qwen-asr-path-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        func installRequiredArtifacts(in directory: URL) throws {
            for relativePath in [
                "qwen3_asr_audio_encoder_v2.mlmodelc/coremldata.bin",
                "qwen3_asr_audio_encoder_v2.mlmodelc/weights/weight.bin",
                "qwen3_asr_decoder_stateful.mlmodelc/coremldata.bin",
                "qwen3_asr_decoder_stateful.mlmodelc/weights/weight.bin",
                "qwen3_asr_embeddings.bin",
                "vocab.json",
            ] {
                let url = directory.appendingPathComponent(relativePath)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data([0x01]).write(to: url)
            }
        }

        #expect(!Qwen3AsrModelStore.isModelDownloaded(in: root, fileManager: fm))

        let legacyDirectory = root
            .appendingPathComponent("qwen3-asr-0.6b-coreml/int8", isDirectory: true)
        try installRequiredArtifacts(in: legacyDirectory)
        #expect(!Qwen3AsrModelStore.isModelDownloaded(in: root, fileManager: fm))

        let managedDirectory = ManagedASRModelPlans.qwen3ASRInt8(modelsRoot: root).cacheDirectory
        try installRequiredArtifacts(in: managedDirectory)
        let managedPlan = ManagedASRModelPlans.qwen3ASRInt8(modelsRoot: root)
        #expect(Qwen3AsrModelStore.isModelDownloaded(in: root, fileManager: fm))
        let installedPaths = [
            "qwen3_asr_audio_encoder_v2.mlmodelc/coremldata.bin",
            "qwen3_asr_audio_encoder_v2.mlmodelc/weights/weight.bin",
            "qwen3_asr_decoder_stateful.mlmodelc/coremldata.bin",
            "qwen3_asr_decoder_stateful.mlmodelc/weights/weight.bin",
            "qwen3_asr_embeddings.bin",
            "vocab.json",
        ]
        let installedManifest = ModelDownloadManifest(
            id: managedPlan.modelID,
            version: "test-install",
            files: installedPaths.map { relativePath in
                ModelDownloadFile(
                    relativePath: relativePath,
                    remoteURL: URL(string: "https://example.com/model")!,
                    expectedByteCount: 1
                )
            }
        )
        try managedPlan.recordSuccessfulInstallation(installedManifest)
        #expect(Qwen3AsrModelStore.isModelDownloaded(in: root, fileManager: fm))

        let completionMarker = managedDirectory
            .appendingPathComponent(".muesli-managed-model-complete.json")
        try Data("not-json".utf8).write(to: completionMarker)
        #expect(!Qwen3AsrModelStore.isModelDownloaded(in: root, fileManager: fm))

        try managedPlan.recordSuccessfulInstallation(installedManifest)
        try fm.removeItem(at: managedDirectory.appendingPathComponent("vocab.json"))
        #expect(!Qwen3AsrModelStore.isModelDownloaded(in: root, fileManager: fm))

        try Qwen3AsrModelStore.deleteModelFiles(from: root, fileManager: fm)
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("qwen3-asr-0.6b").path))
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("qwen3-asr-0.6b-coreml").path))
    }

    @Test("Qwen ASR warmup publishes readiness only for the current uncancelled load")
    func qwenAsrWarmupReadinessGate() throws {
        try Qwen3AsrWarmupReadiness.validate(isCancelled: false, isCurrent: true)
        #expect(throws: CancellationError.self) {
            try Qwen3AsrWarmupReadiness.validate(isCancelled: true, isCurrent: true)
        }
        #expect(throws: CancellationError.self) {
            try Qwen3AsrWarmupReadiness.validate(isCancelled: false, isCurrent: false)
        }
    }

    @Test("Redux is selectable for dictation and meetings without changing defaults")
    func parakeetReduxCatalog() {
        let redux = BackendOption.parakeetRedux
        #expect(BackendOption.all.contains(redux))
        #expect(BackendOption.parakeetFamily.contains(redux))
        #expect(BackendOption.resolve(backend: redux.backend, model: redux.model) == redux)
        #expect(redux.supportsMeetingTranscription)
        #expect(redux.supportsHostedDictationFallback)
        #expect(!redux.isStreamingDictationBackend)
        #expect(!redux.recommended)
        #expect(BackendOption.onboardingDefault == .parakeetUnified)
        #expect(BackendOption.parakeetMultilingual.isCompatible(currentOSVersion: Self.macOS14))
        #expect(BackendOption.parakeetEnglish.isCompatible(currentOSVersion: Self.macOS14))
    }

    @Test("FluidAudio model routing keeps Redux separate from v2 and v3")
    func parakeetReduxRouting() {
        for (option, version) in [
            (BackendOption.parakeetEnglish, AsrModelVersion.v2),
            (.parakeetMultilingual, .v3), (.parakeetRedux, .redux),
        ] {
            let resolved = FluidAudioModel.version(for: option.model)
            #expect(resolved == version)
            let plan = FluidAudioModel.plan(for: option.model)
            #expect(plan.modelID == option.model)
            #expect(plan.cacheDirectory == AsrModels.defaultCacheDirectory(for: version))
        }
        #expect(!FluidAudioUnloadPolicy.shouldUnload(loadedModelID: BackendOption.parakeetMultilingual.model, deletingModelID: BackendOption.parakeetRedux.model))
        #expect(!FluidAudioUnloadPolicy.shouldUnload(loadedModelID: BackendOption.parakeetRedux.model, deletingModelID: BackendOption.parakeetMultilingual.model))
        #expect(FluidAudioUnloadPolicy.shouldUnload(loadedModelID: BackendOption.parakeetRedux.model, deletingModelID: BackendOption.parakeetRedux.model))
    }

    @Test("Parakeet deletion unloads only the matching runtime variant")
    func parakeetDeletionUnloadPolicy() {
        #expect(FluidAudioUnloadPolicy.shouldUnload(
            loadedModelID: BackendOption.parakeetEnglish.model,
            deletingModelID: BackendOption.parakeetEnglish.model
        ))
        #expect(!FluidAudioUnloadPolicy.shouldUnload(
            loadedModelID: BackendOption.parakeetMultilingual.model,
            deletingModelID: BackendOption.parakeetEnglish.model
        ))
        #expect(!FluidAudioUnloadPolicy.shouldUnload(
            loadedModelID: nil,
            deletingModelID: BackendOption.parakeetMultilingual.model
        ))
    }

    @Test("Phonon has its own identity despite sharing the v3 decoder contract")
    func phonon25RoutingAndDeletion() {
        let phonon = BackendOption.phonon25
        #expect(!BackendOption.parakeetFamily.contains(phonon))
        #expect(BackendOption.all.contains(phonon))
        #expect(phonon.supportsMeetingTranscription)
        #expect(phonon.supportsHostedDictationFallback)
        #expect(!phonon.isStreamingDictationBackend)
        #expect(!phonon.recommended)
        #expect(BackendOption.onboardingDefault == .parakeetUnified)
        #expect(FluidAudioModel.version(for: phonon.model) == .v3)
        #expect(FluidAudioModel.plan(for: phonon.model).modelID == phonon.model)
        #expect(FluidAudioModel.plan(for: phonon.model).cacheDirectory != FluidAudioModel.plan(for: BackendOption.parakeetMultilingual.model).cacheDirectory)
        let options: [BackendOption] = [.parakeetEnglish, .parakeetMultilingual, .parakeetRedux, .phonon25]
        for loaded in options {
            for deleted in options {
                #expect(FluidAudioUnloadPolicy.shouldUnload(loadedModelID: loaded.model, deletingModelID: deleted.model) == (loaded == deleted))
            }
        }
        let restored = BackendOption.resolveDownloaded(
            backend: phonon.backend, model: phonon.model, fallback: .parakeetEnglish,
            downloadedOptions: [phonon, .parakeetEnglish], currentOSVersion: Self.macOS14
        )
        #expect(restored == .parakeetEnglish)
    }

    @Test("Cohere uses cohere backend")
    func cohereBackend() {
        #expect(BackendOption.cohereTranscribe.backend == "cohere")
        #expect(BackendOption.cohereTranscribe.model == CohereTranscribeModel.standard.rawValue)
        #expect(BackendOption.cohereTranscribeNano.backend == "cohere")
        #expect(BackendOption.cohereTranscribeNano.model == CohereTranscribeModel.nano.rawValue)
        #expect(BackendOption.resolve(backend: "cohere", model: CohereTranscribeModel.legacyV1ModelID) == .cohereTranscribe)
        #expect(BackendOption.resolve(backend: "cohere", model: "phequals/cohere-transcribe-coreml-mixed-precision") == .cohereTranscribe)
        #expect(NativeFileTranscriptionModel.cohere.modelID == BackendOption.cohereTranscribe.model)
        #expect(NativeFileTranscriptionModel.cohereNano.modelID == BackendOption.cohereTranscribeNano.model)
        #expect(CohereTranscribeUtils.decodeByteFallback("<0xE7><0xA3><0x81>気") == "磁気")
    }

    @Test("Bodhan checkpoints have distinct production catalog entries and output modes")
    func bodhanCheckpoints() {
        #expect(BackendOption.bodhanFamily.contains(.bodhanCore))
        #expect(BackendOption.bodhanFamily.contains(.bodhanFlex))
        #expect(BackendOption.bodhanCore.model != BackendOption.bodhanFlex.model)
        #expect(BodhanModel(rawValue: BackendOption.bodhanCore.model) == .core)
        #expect(BodhanModel(rawValue: BackendOption.bodhanFlex.model) == .flex)
        #expect(!BodhanModel.core.mixedScript)
        #expect(BodhanModel.flex.mixedScript)
        #expect(BodhanModel.core.cacheDirectory != BodhanModel.flex.cacheDirectory)
    }

    @Test("Bodhan chunk merge deduplicates Indic overlap")
    func bodhanChunkMergeDeduplicatesIndicOverlap() {
        let result = BodhanTranscriptMerger.mergeOverlappingTranscripts([
            "मैं हिंदी में बोल सकता हूँ",
            "बोल सकता हूँ और तमिल भी",
            "தமிழ் கூட பேச முடியும்",
            "பேச முடியும் இப்போ",
        ])

        #expect(result == "मैं हिंदी में बोल सकता हूँ और तमिल भी தமிழ் கூட பேச முடியும் இப்போ")
    }

    @Test("Bodhan chunk merge preserves non-overlapping text")
    func bodhanChunkMergePreservesNonOverlappingText() {
        let result = BodhanTranscriptMerger.mergeOverlappingTranscripts([
            "நான் தமிழ் பேசுகிறேன்",
            "यह नया वाक्य है",
        ])

        #expect(result == "நான் தமிழ் பேசுகிறேன் यह नया वाक्य है")
    }

    @Test("SenseVoice uses the native speech model")
    func senseVoiceBackend() {
        #expect(BackendOption.senseVoiceSmall.backend == "sensevoice")
        #expect(BackendOption.senseVoiceSmall.model == "FluidInference/sensevoice-small-coreml")
    }

    @Test("Gemma 4 variants remain experimental managed models")
    func gemma4LiteRTBackend() {
        #expect(BackendOption.gemma4E2BLiteRT.backend == "gemma4-litert")
        #expect(BackendOption.gemma4E2BLiteRT.model == Gemma4LiteRTModelStore.repoID)
        #expect(BackendOption.gemma4E2BLiteRT.label == "Gemma 4 E2B")
        #expect(BackendOption.gemma4E2BLiteRT.sizeLabel == "~3.55 GB")
        #expect(BackendOption.gemma4E2BLiteRT.description.contains("research preview"))
        #expect(BackendOption.gemma4E2BLiteRT.description.contains("macOS 15"))
        #expect(BackendOption.experimental.contains(.gemma4E2BLiteRT))
        #expect(!BackendOption.onboarding.contains(.gemma4E2BLiteRT))
        #expect(BackendOption.gemma4E4BLiteRT.backend == "gemma4-litert")
        #expect(BackendOption.gemma4E4BLiteRT.model == Gemma4LiteRTModel.e4b.repoID)
        #expect(BackendOption.gemma4E4BLiteRT.label == "Gemma 4 E4B")
        #expect(BackendOption.gemma4E4BLiteRT.sizeLabel == "~5.15 GB")
        #expect(BackendOption.experimental.contains(.gemma4E4BLiteRT))
        #expect(!BackendOption.onboarding.contains(.gemma4E4BLiteRT))
    }

    @Test("Cohere is not in experimental list")
    func cohereNotExperimental() {
        #expect(!BackendOption.experimental.contains(.cohereTranscribe))
    }

    @Test("onboarding prefers Parakeet Unified and v3 over Apple Speech")
    func onboardingModelChoices() {
        #expect(BackendOption.onboardingRecommended == [.parakeetUnified, .cohereTranscribeNano, .muesliLiteASR])
        #expect(BackendOption.onboardingLarger == [.cohereTranscribe, .muesliProASR])
        #expect(BackendOption.onboardingOther == [.parakeetMultilingual, .whisperTiny, .whisperSmall, .nemotron35Multilingual])
        let groups = BackendOption.onboardingRecommended + BackendOption.tinyASRFamily + BackendOption.onboardingLarger + BackendOption.onboardingOther
        #expect(BackendOption.onboarding == groups.filter(BackendOption.all.contains))
        #expect(Set(groups.map(\.model)).count == groups.count)
        #expect(BackendOption.onboarding.first == BackendOption.onboardingDefault)
        #expect(BackendOption.onboardingDefault == .parakeetUnified)
        #expect(BackendOption.onboarding.contains(.parakeetUnified))
        #expect(BackendOption.onboarding.contains(.parakeetMultilingual))
        #expect(BackendOption.onboarding.contains(.whisperTiny))
        #expect(BackendOption.onboarding.contains(.whisperSmall))
        #expect(BackendOption.onboarding.contains(.cohereTranscribe))
        for option in BackendOption.experimental {
            #expect(!BackendOption.onboarding.contains(option))
        }
        #expect(BackendOption.onboarding.contains(.nemotron35Multilingual))
        if #available(macOS 26.0, *), AppleSpeechAnalyzerTranscriber.isSupportedOnCurrentSystem {
            #expect(!BackendOption.onboarding.contains(.appleSpeechAnalyzer))
        } else {
            #expect(!BackendOption.onboarding.contains(.appleSpeechAnalyzer))
        }
    }

    @Test("OpenAI never uses local streaming")
    func providerStreamingRouting() {
        #expect(DictationProvider.local.usesStreamingBackend(.nemotron35Multilingual))
        #expect(!DictationProvider.openAI.usesStreamingBackend(.nemotron35Multilingual))
        #expect(!DictationProvider.local.usesStreamingBackend(.parakeetMultilingual))
    }

    @Test("Hosted dictation fallback excludes streaming backends")
    func openAIFallbackResolution() {
        let available: [BackendOption] = [
            .nemotron35Multilingual,
            .parakeetUnified,
            .whisperSmall,
        ]
        #expect(BackendOption.resolveHostedDictationFallback(
            selected: .nemotron35Multilingual,
            available: available
        ) == .parakeetUnified)
        #expect(BackendOption.resolveHostedDictationFallback(
            selected: .whisperSmall,
            available: available
        ) == .whisperSmall)
        #expect(BackendOption.resolveHostedDictationFallback(
            selected: .nemotron35Multilingual,
            available: [.nemotron35Multilingual]
        ) == nil)
    }

    @Test("meeting transcription offers supported families without experimental or oversized models")
    func meetingModelEligibility() {
        #expect(BackendOption.nemotron35Multilingual.supportsMeetingTranscription)
        #expect(BackendOption.parakeetUnified.supportsMeetingTranscription)
        #expect(BackendOption.muesliProASRFamily.allSatisfy { $0.supportsMeetingTranscription })
        #expect(BackendOption.parakeetMultilingual.supportsMeetingTranscription)
        #expect(BackendOption.whisperLargeTurbo.supportsMeetingTranscription)
        #expect(BackendOption.cohereTranscribe.supportsMeetingTranscription)
        #expect(BackendOption.cohereTranscribeNano.supportsMeetingTranscription)
        #expect(BackendOption.experimental.allSatisfy { !$0.supportsMeetingTranscription })
        for option in FluidCatalogModel.allCases.map(\.option) {
            #expect(BackendOption.all.filter { $0 == option }.count == 1)
            #expect(BackendOption.experimental.contains(option) == (option == FluidCatalogModel.canary.option))
            #expect(BackendOption.nemotronFamily.contains(option) == option.supportsMeetingTranscription)
        }
        #expect(BackendOption.bodhanFamily.allSatisfy { $0.supportsMeetingTranscription })
    }

    @Test("only multilingual Whisper models expose language selection")
    func whisperLanguageSelectionAvailability() {
        #expect(BackendOption.whisperTiny.supportsWhisperLanguageSelection)
        #expect(BackendOption.whisperSmall.supportsWhisperLanguageSelection)
        #expect(BackendOption.whisperLargeTurbo.supportsWhisperLanguageSelection)
        #expect(!BackendOption.whisperTinyEnglish.supportsWhisperLanguageSelection)
        #expect(!BackendOption.whisperSmallEnglish.supportsWhisperLanguageSelection)
        #expect(!BackendOption.whisperMediumEnglish.supportsWhisperLanguageSelection)
        #expect(!BackendOption.parakeetMultilingual.supportsWhisperLanguageSelection)
    }

    @Test("Whisper models use WhisperKit CoreML identifiers")
    func whisperKitModels() {
        // WhisperKit models use short variant names, not ggml- prefixed binaries
        #expect(BackendOption.whisperTiny.model == "tiny")
        #expect(BackendOption.whisperTinyEnglish.model == "tiny.en")
        #expect(BackendOption.whisperSmall.model == "small")
        #expect(BackendOption.whisperSmallEnglish.model == "small.en")
        #expect(BackendOption.whisperMediumEnglish.model == "medium.en")
        #expect(BackendOption.whisperLargeTurbo.model.contains("large"))
    }

    @Test("Traditional Chinese is additive and maps to existing decoder languages")
    func traditionalChineseLanguageChoices() throws {
        #expect(WhisperKitLanguage.chinese.rawValue == "zh")
        #expect(WhisperKitLanguage.chineseTraditional.rawValue == "zh-TW")
        #expect(WhisperKitLanguage.chineseTraditional.label == "Chinese (Traditional)")
        #expect(Nemotron35Language.chineseTraditional.promptId == Nemotron35Language.chinese.promptId)
        #expect(CohereTranscribeLanguage.chineseTraditional.promptIds == CohereTranscribeLanguage.chinese.promptIds)
        #expect(Qwen3AsrLanguage.chineseTraditional.pinnedCode == "zh")
        for code in ["zh-TW", "zh-tw", " ZH-TW "] {
            #expect(WhisperKitLanguage.resolved(code) == .chineseTraditional)
            #expect(Nemotron35Language.resolved(code) == .chineseTraditional)
            #expect(CohereTranscribeLanguage.resolved(code) == .chineseTraditional)
            #expect(Qwen3AsrLanguage.resolved(code) == .chineseTraditional)
        }
        for code in ["zh", "zh-TW"] {
            let json = "{\"whisper_language\":\"\(code)\",\"nemotron35_language\":\"\(code)\",\"cohere_language\":\"\(code)\",\"qwen3_asr_language\":\"\(code)\"}"
            let decoded = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
            let reloaded = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(decoded))
            #expect(reloaded.whisperLanguage == code)
            #expect(reloaded.nemotron35Language == code)
            #expect(reloaded.cohereLanguage == code)
            #expect(reloaded.qwen3AsrLanguage == code)
        }
    }

    @Test("Whisper Traditional output uses Chinese decoding and a Traditional prompt")
    func traditionalWhisperDecodeOptions() {
        let options = WhisperKitTranscriber.makeDecodeOptions(language: .chineseTraditional, modelName: "small", promptTokens: [11, 22])
        #expect(options.language == "zh")
        #expect(options.promptTokens == [11, 22])
        #expect(options.skipSpecialTokens)
        let english = WhisperKitTranscriber.makeDecodeOptions(language: .chineseTraditional, modelName: "tiny.en", promptTokens: [11])
        #expect(english.promptTokens?.isEmpty != false)
    }

    @Test("Whisper decode options always skip special tokens")
    func whisperDecodeOptionsSkipSpecialTokens() {
        let cases: [(WhisperKitLanguage, String)] = [
            (.auto, "small"),
            (.english, "small"),
            (.norwegian, "small"),
            (.auto, "tiny.en"),
        ]
        for (language, model) in cases {
            #expect(WhisperKitTranscriber.makeDecodeOptions(language: language, modelName: model).skipSpecialTokens)
        }
        #expect(WhisperKitTranscriber.makeDecodeOptions(language: .norwegian, modelName: "small").language == "no")
    }

    @Test("English-only and multilingual Whisper checkpoints are always in the catalog")
    func whisperCatalogIncludesEveryVariant() {
        #expect(BackendOption.whisperFamily == [
            .whisperTiny, .whisperTinyEnglish,
            .whisperSmall, .whisperSmallEnglish,
            .whisperMediumEnglish, .whisperLargeTurbo,
        ])
        #expect(BackendOption.resolve(backend: "whisper", model: "tiny.en") == .whisperTinyEnglish)
        #expect(BackendOption.resolve(backend: "whisper", model: "small.en") == .whisperSmallEnglish)
        #expect(BackendOption.resolve(backend: "whisper", model: "medium.en") == .whisperMediumEnglish)
    }

    @Test("resolveDownloaded falls back when an English-only selection is not downloaded")
    func resolveDownloadedFallsBackForMissingEnglishWhisperSelection() {
        let resolved = BackendOption.resolveDownloaded(
            backend: "whisper",
            model: "small.en",
            fallback: .parakeetMultilingual,
            downloadedOptions: [.parakeetMultilingual, .whisperSmall]
        )

        #expect(resolved == .parakeetMultilingual)
    }

    @Test("resolveDownloaded keeps an installed English-only Whisper selection")
    func resolveDownloadedKeepsEnglishWhisperSelection() {
        let resolved = BackendOption.resolveDownloaded(
            backend: "whisper",
            model: "small.en",
            fallback: .parakeetMultilingual,
            downloadedOptions: [.parakeetMultilingual, .whisperSmallEnglish]
        )

        #expect(resolved == .whisperSmallEnglish)
    }

    @Test("resolveDownloaded keeps selected downloaded meeting model")
    func resolveDownloadedKeepsSelectedDownloadedModel() {
        let resolved = BackendOption.resolveDownloaded(
            backend: BackendOption.whisperLargeTurbo.backend,
            model: BackendOption.whisperLargeTurbo.model,
            fallback: .parakeetMultilingual,
            downloadedOptions: [.parakeetMultilingual, .whisperLargeTurbo]
        )

        #expect(resolved == .whisperLargeTurbo)
    }

    @Test("resolveDownloaded falls back when selected meeting model is unavailable")
    func resolveDownloadedFallsBackWhenSelectedUnavailable() {
        let resolved = BackendOption.resolveDownloaded(
            backend: BackendOption.whisperLargeTurbo.backend,
            model: BackendOption.whisperLargeTurbo.model,
            fallback: .parakeetMultilingual,
            downloadedOptions: [.parakeetMultilingual, .whisperSmall]
        )

        #expect(resolved == .parakeetMultilingual)
    }

    @Test("resolveDownloaded uses first downloaded model when fallback is unavailable")
    func resolveDownloadedUsesFirstDownloadedWhenFallbackUnavailable() {
        let resolved = BackendOption.resolveDownloaded(
            backend: BackendOption.whisperLargeTurbo.backend,
            model: BackendOption.whisperLargeTurbo.model,
            fallback: .parakeetMultilingual,
            downloadedOptions: [.whisperSmall]
        )

        #expect(resolved == .whisperSmall)
    }
}

@Suite("PostProcessorOption")
struct PostProcessorOptionTests {

    @Test("all options have unique ids")
    func uniqueIDs() {
        let ids = PostProcessorOption.all.map(\.id)
        #expect(Set(ids).count == ids.count, "Duplicate id in PostProcessorOption.all")
    }

    @Test("all options have unique cached model paths")
    func uniqueFilenames() {
        let filenames = PostProcessorOption.all.map { $0.modelURL.path }
        #expect(Set(filenames).count == filenames.count, "Duplicate model path in PostProcessorOption.all")
    }

    @Test("all options use HTTPS downloads with verified MLX manifests")
    func validDownloadMetadata() {
        for option in PostProcessorOption.all {
            #expect(option.downloadURL.scheme == "https", "Non-HTTPS download URL for \(option.id)")
            if option.modelURL.pathExtension == "safetensors" {
                #expect(option.cleanupSlot != nil)
                #expect(option.cleanupSlot?.bundled.artifact.files.allSatisfy { $0.expectedByteCount != nil && $0.sha256 != nil } == true)
            } else {
                #expect(option.modelURL.pathExtension == "gguf")
            }
            #expect(!option.label.isEmpty, "Empty label for \(option.id)")
            #expect(!option.description.isEmpty, "Empty description for \(option.id)")
            #expect(!option.sizeLabel.isEmpty, "Empty size label for \(option.id)")
        }
    }

    @Test("S1-mini retains its trained normalization contract")
    func s1MiniNormalizationContract() {
        let option = PostProcessorOption.s1Mini

        #expect(option.label == "S1-mini by Superwhisper")
        #expect(option.inputFormat == .s1Mini)
        #expect(option.effectiveSystemPrompt(configuredSystemPrompt: "Custom prompt") == PostProcessorOption.s1MiniSystemPrompt)
        #expect(option.downloadURL.lastPathComponent == "s1-mini-q4_k_m.gguf")
        #expect(option.logoResourceName == "superwhisper-logo")
    }

    @Test("S1-mini is unavailable for Bodhan only")
    func s1MiniBodhanCompatibility() {
        #expect(!PostProcessorOption.s1Mini.isCompatible(with: .bodhanFlex))
        #expect(!PostProcessorOption.s1Mini.isCompatible(with: .bodhanCore))
        #expect(PostProcessorOption.s1Mini.isCompatible(with: .parakeetMultilingual))
        #expect(PostProcessorOption.finetunedV3.isCompatible(with: .bodhanFlex))
    }

    @Test("default option is first and matches config default")
    func defaultOption() {
        #expect(PostProcessorOption.all.first == PostProcessorOption.defaultOption)
        #expect(AppConfig().activePostProcessorId == PostProcessorOption.defaultOption.id)
    }

    @Test("unknown ids resolve to default")
    func unknownIDResolvesToDefault() {
        #expect(PostProcessorOption.resolve(id: "missing") == PostProcessorOption.defaultOption)
    }

    @Test("retired Lite selections migrate without exposing old downloads")
    func retiredLiteMigration() throws {
        for old in [PostProcessorOption.legacyV2, .finetunedV3] {
            #expect(!PostProcessorOption.all.contains(old))
            #expect(!old.isDownloadable)
            #expect(PostProcessorOption.resolve(id: old.id) == .finetunedV4)
            #expect(PostProcessorOption.runtimeOption(id: old.id, downloadedIDs: [old.id], hasDevOverride: false) == nil)
            let data = Data("{\"active_post_processor_id\":\"\(old.id)\"}".utf8)
            let config = try JSONDecoder().decode(AppConfig.self, from: data)
            #expect(config.activePostProcessorId == PostProcessorOption.finetunedV4.id)
        }
        #expect(PostProcessorOption.finetunedV4.label == "muesli Cleanup Lite")
    }

    @Test("muesli cleanup cards say they are English only")
    func muesliCleanupCardsSayEnglishOnly() {
        let descriptions = PostProcessorOption.all.filter { $0.cleanupSlot != nil }.map(\.description)
            + [BackendOption.gemma4LiteRT(.muesliCleanupV2).description]
        for description in descriptions {
            #expect(description.contains("Languages: English"), "No English-only note: \(description)")
        }
    }

    @Test("cleanup intro points other languages to Gemma 4 only when it is listed")
    func cleanupIntroGemmaPointer() {
        let listed = PostProcessorOption.cleanupSectionIntro(listsGeneralGemma: true)
        let unlisted = PostProcessorOption.cleanupSectionIntro(listsGeneralGemma: false)
        #expect(listed.contains("English"))
        #expect(unlisted.contains("English"))
        #expect(listed.contains("Gemma 4 E2B"))
        #expect(!unlisted.contains("Gemma"))
    }

    @Test("resolveDownloaded prefers selected downloaded option")
    func resolveDownloadedPrefersSelected() {
        let downloadedIDs: Set<String> = [
            PostProcessorOption.s1Mini.id,
            PostProcessorOption.qwen35_0_8b.id,
        ]
        #expect(PostProcessorOption.resolveDownloaded(
            id: PostProcessorOption.qwen35_0_8b.id,
            downloadedIDs: downloadedIDs
        ) == PostProcessorOption.qwen35_0_8b)
    }

    @Test("resolveDownloaded falls back to first downloaded option")
    func resolveDownloadedFallsBack() {
        let downloadedIDs: Set<String> = [PostProcessorOption.s1Mini.id]
        #expect(PostProcessorOption.resolveDownloaded(
            id: PostProcessorOption.finetunedV3.id,
            downloadedIDs: downloadedIDs
        ) == PostProcessorOption.s1Mini)
    }

    @Test("runtimeOption prefers selected downloaded option")
    func runtimeOptionPrefersSelectedDownloadedOption() {
        let downloadedIDs: Set<String> = [
            PostProcessorOption.s1Mini.id,
            PostProcessorOption.qwen35_0_8b.id,
        ]
        #expect(PostProcessorOption.runtimeOption(
            id: PostProcessorOption.qwen35_0_8b.id,
            downloadedIDs: downloadedIDs,
            hasDevOverride: false
        ) == PostProcessorOption.qwen35_0_8b)
    }

    @Test("runtimeOption falls back to first downloaded option")
    func runtimeOptionFallsBackToFirstDownloadedOption() {
        let downloadedIDs: Set<String> = [PostProcessorOption.s1Mini.id]
        #expect(PostProcessorOption.runtimeOption(
            id: PostProcessorOption.finetunedV3.id,
            downloadedIDs: downloadedIDs,
            hasDevOverride: false
        ) == PostProcessorOption.s1Mini)
    }

    @Test("runtimeOption accepts configured option with dev override")
    func runtimeOptionAcceptsConfiguredOptionWithDevOverride() {
        #expect(PostProcessorOption.runtimeOption(
            id: PostProcessorOption.finetunedV3.id,
            downloadedIDs: [],
            hasDevOverride: true
        ) == PostProcessorOption.finetunedV4)
    }

    @Test("runtimeOption returns nil without a download or dev override")
    func runtimeOptionReturnsNilWithoutDownloadOrDevOverride() {
        #expect(PostProcessorOption.runtimeOption(
            id: PostProcessorOption.finetunedV3.id,
            downloadedIDs: [],
            hasDevOverride: false
        ) == nil)
    }

    @Test("firstDownloaded respects deletion exclusion")
    func firstDownloadedExcludingDeleted() {
        let downloadedIDs: Set<String> = [
            PostProcessorOption.finetunedV3.id,
            PostProcessorOption.s1Mini.id,
        ]
        #expect(PostProcessorOption.firstDownloaded(
            excluding: PostProcessorOption.finetunedV3.id,
            downloadedIDs: downloadedIDs
        ) == PostProcessorOption.s1Mini)
    }
}

@Suite("TranscriptCleanupBackendOption")
struct TranscriptCleanupBackendOptionTests {

    @Test("Gemma cleanup is unavailable only for Gemma dictation")
    func gemmaCleanupCompatibility() {
        #expect(!TranscriptCleanupBackendOption.gemma4LiteRT.isCompatible(with: .gemma4E2BLiteRT))
        #expect(!TranscriptCleanupBackendOption.gemma4LiteRT.isCompatible(with: .gemma4E4BLiteRT))

        for backend in BackendOption.all where backend.backend != "gemma4-litert" {
            #expect(TranscriptCleanupBackendOption.gemma4LiteRT.isCompatible(with: backend))
        }
    }

    @Test("Other cleanup backends remain available for Gemma dictation")
    func otherCleanupBackendsRemainCompatible() {
        for backend in TranscriptCleanupBackendOption.all where backend != .gemma4LiteRT {
            #expect(backend.isCompatible(with: .gemma4E2BLiteRT))
            #expect(backend.isCompatible(with: .gemma4E4BLiteRT))
        }
    }

    @Test("Available cleanup options exclude only conflicting Gemma cleanup")
    func availableOptionsExcludeGemmaConflict() {
        let available = TranscriptCleanupBackendOption.available(for: .gemma4E2BLiteRT)

        #expect(!available.contains(.gemma4LiteRT))
        #expect(available.count == TranscriptCleanupBackendOption.all.count - 1)
    }

    @Test("Gemma cleanup model selection round trips")
    func gemmaCleanupModelRoundTrip() throws {
        var config = AppConfig()
        config.postProcessorBackend = TranscriptCleanupBackendOption.gemma4LiteRT.backend
        config.postProcessorGemmaModel = Gemma4LiteRTModel.e4b.repoID

        let decoded = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))

        #expect(decoded.postProcessorGemmaModel == Gemma4LiteRTModel.e4b.repoID)
        #expect(TranscriptCleanupClient.configuredModel(for: .gemma4LiteRT, config: decoded) == Gemma4LiteRTModel.e4b.repoID)
    }

    @Test("On-device cleanup enablement falls back from missing Gemma to downloaded local model")
    func onDeviceCleanupFallbackGemmaToLocal() {
        let lfmID = PostProcessorOption.defaultOption.id
        let resolved = OnDeviceCleanupEnablementResolver.resolve(
            selectedCleanupBackend: .gemma4LiteRT,
            transcriptionBackend: .whisper,
            configuredLocalID: lfmID,
            configuredGemmaRepoID: Gemma4LiteRTModel.e2b.repoID,
            downloadedLocalIDs: { [lfmID] },
            hasLocalDevOverride: { false },
            isGemmaAvailable: { _ in false }
        )
        #expect(resolved == .local(PostProcessorOption.resolve(id: lfmID)))
    }

    @Test("On-device cleanup enablement falls back from missing local model to downloaded Gemma")
    func onDeviceCleanupFallbackLocalToGemma() {
        let resolved = OnDeviceCleanupEnablementResolver.resolve(
            selectedCleanupBackend: .local,
            transcriptionBackend: .whisper,
            configuredLocalID: PostProcessorOption.defaultOption.id,
            configuredGemmaRepoID: Gemma4LiteRTModel.e2b.repoID,
            downloadedLocalIDs: { [] },
            hasLocalDevOverride: { false },
            isGemmaAvailable: { $0 == .e2b }
        )
        #expect(resolved == .gemma4LiteRT(.e2b))
    }

    @Test("On-device cleanup enablement keeps configured Gemma without scanning local models")
    func onDeviceCleanupPrefersConfiguredGemmaWhenAvailable() {
        let lfmID = PostProcessorOption.defaultOption.id
        var scannedLocalModels = false
        let resolved = OnDeviceCleanupEnablementResolver.resolve(
            selectedCleanupBackend: .gemma4LiteRT,
            transcriptionBackend: .whisper,
            configuredLocalID: lfmID,
            configuredGemmaRepoID: Gemma4LiteRTModel.e4b.repoID,
            downloadedLocalIDs: {
                scannedLocalModels = true
                return [lfmID]
            },
            hasLocalDevOverride: {
                scannedLocalModels = true
                return false
            },
            isGemmaAvailable: { $0 == .e4b }
        )
        #expect(resolved == .gemma4LiteRT(.e4b))
        #expect(!scannedLocalModels)
    }

    @Test("On-device cleanup enablement respects Gemma dictation incompatibility and returns nil when none downloaded")
    func onDeviceCleanupRespectsIncompatibilityAndMissingModels() {
        let noneDownloaded = OnDeviceCleanupEnablementResolver.resolve(
            selectedCleanupBackend: .local,
            transcriptionBackend: .whisper,
            configuredLocalID: PostProcessorOption.defaultOption.id,
            configuredGemmaRepoID: Gemma4LiteRTModel.e2b.repoID,
            downloadedLocalIDs: { [] },
            hasLocalDevOverride: { false },
            isGemmaAvailable: { _ in false }
        )
        #expect(noneDownloaded == nil)

        // Gemma4 cleanup is incompatible with Gemma4 dictation, so local cannot fall back to Gemma4.
        let blockedGemmaFallback = OnDeviceCleanupEnablementResolver.resolve(
            selectedCleanupBackend: .local,
            transcriptionBackend: .gemma4E2BLiteRT,
            configuredLocalID: PostProcessorOption.defaultOption.id,
            configuredGemmaRepoID: Gemma4LiteRTModel.e2b.repoID,
            downloadedLocalIDs: { [] },
            hasLocalDevOverride: { false },
            isGemmaAvailable: { _ in true }
        )
        #expect(blockedGemmaFallback == nil)
    }
}

@Suite("SummaryModelPreset")
struct SummaryModelPresetTests {

    @Test("OpenAI presets have valid model IDs")
    func openAIModels() {
        #expect(!SummaryModelPreset.openAIModels.isEmpty)
        #expect(SummaryModelPreset.openAIModels.first?.id == "gpt-6.2-sol")
        #expect(SummaryModelPreset.openAIModels.contains { $0.id == "gpt-6-astra" })
        #expect(SummaryModelPreset.openAIModels.contains { $0.id == "gpt-6-sol" })
        #expect(SummaryModelPreset.openAIModels.contains { $0.id == "gpt-6-luna" })
        #expect(!SummaryModelPreset.openAIModels.contains { $0.id.hasPrefix("gpt-5.") })
        #expect(SummaryModelPreset.openAIModels.contains { $0.id == "chat-latest" })
        for preset in SummaryModelPreset.openAIModels {
            #expect(!preset.id.isEmpty)
            #expect(!preset.label.isEmpty)
        }
    }

    @Test("ChatGPT presets include supported fast options")
    func chatGPTModels() {
        #expect(!SummaryModelPreset.chatGPTModels.isEmpty)
        #expect(SummaryModelPreset.chatGPTModels.first?.id == "gpt-6.2-sol")
        #expect(SummaryModelPreset.chatGPTModels.contains { $0.id == "gpt-6-astra" })
        #expect(SummaryModelPreset.chatGPTModels.contains { $0.id == "gpt-6-sol" })
        #expect(SummaryModelPreset.chatGPTModels.contains { $0.id == "gpt-6-luna" })
        #expect(!SummaryModelPreset.chatGPTModels.contains { $0.id.hasPrefix("gpt-5.") })
        #expect(!SummaryModelPreset.chatGPTModels.contains { $0.id == "chat-latest" })
        #expect(!SummaryModelPreset.chatGPTModels.contains { $0.id == "gpt-5.4" })
        #expect(!SummaryModelPreset.chatGPTModels.contains { $0.id == "gpt-5.2" })
        #expect(!SummaryModelPreset.chatGPTModels.contains { $0.id == "gpt-4o" })
        for preset in SummaryModelPreset.chatGPTModels {
            #expect(!preset.id.isEmpty)
            #expect(!preset.label.isEmpty)
        }
    }

    @Test("ChatGPT transcript cleanup uses GPT-6 Luna by default")
    func chatGPTTranscriptCleanupModels() {
        let presets = SummaryModelPreset.chatGPTTranscriptCleanupModels
        #expect(presets.first?.id == "gpt-6-luna")
        #expect(presets.first?.label.contains("default") == true)
        #expect(Set(presets.map(\.id)) == Set([
            "gpt-6.3-astra",
            "gpt-6.2-sol",
            "gpt-6.2-astra",
            "gpt-6.1-terra",
            "gpt-6.1-sol",
            "gpt-6-astra",
            "gpt-6-sol",
            "gpt-6-luna",
        ]))

        let backend = TranscriptCleanupBackendOption.hosted(.chatGPT)
        #expect(TranscriptCleanupClient.defaultModel(for: backend) == "gpt-6-luna")
        #expect(TranscriptCleanupClient.configuredModel(for: backend, config: AppConfig()) == "gpt-6-luna")
    }

    @Test("Current GPT presets expose provider-specific context and supported reasoning")
    func currentGPTModelCapabilities() throws {
        for (id, accountContext) in [("gpt-6.3-astra", 272_000), ("gpt-6.2-sol", 500_000), ("gpt-6.2-astra", 272_000), ("gpt-6.1-terra", 500_000)] {
            let api = try #require(SummaryModelPreset.openAIModels.first { $0.id == id })
            #expect(api.contextWindowTokens == 1_050_000)
            #expect(api.maximumInputTokens == 922_000)
            let account = try #require(SummaryModelPreset.chatGPTModels.first { $0.id == id })
            #expect(account.contextWindowTokens == accountContext)
            #expect(SummaryModelPreset.computerUsePlannerModels.contains { $0.id == id })
            let shared: [ReasoningEffort] = [.low, .medium, .high, .xhigh, .max]
            let apiEfforts = id == "gpt-6.1-terra" ? [.off] + shared : shared
            #expect(ReasoningEffortPolicy.openAI.selectableEfforts(for: id) == apiEfforts)
            #expect(ReasoningEffortPolicy.chatGPT.selectableEfforts(for: id) == shared)
            for effort in apiEfforts {
                #expect(ReasoningEffortPolicy.openAI.apiValue(for: id, preferred: effort) == effort.rawValue)
            }
            #expect(ReasoningEffortPolicy.chatGPT.apiValue(for: id, preferred: .off) == "medium")
            #expect(ReasoningEffortPolicy.openAI.apiValue(for: id) == "medium")
        }
    }

    @Test("Saved OpenAI model choices survive a catalog update")
    func savedOpenAIModels() throws {
        var config = AppConfig()
        config.openAIModel = "gpt-6.1-sol"
        config.chatGPTModel = "gpt-6-astra"
        config.postProcessorOpenAIModel = "gpt-6-sol"
        config.postProcessorChatGPTModel = "gpt-6.1-sol"
        config.computerUsePlannerModel = "gpt-6-luna"
        var saved = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))

        saved.meetingSummaryBackend = "openai"
        #expect(MeetingTextGenerationClient.model(saved) == "gpt-6.1-sol")
        saved.meetingSummaryBackend = "chatgpt"
        #expect(MeetingTextGenerationClient.model(saved) == "gpt-6-astra")
        #expect(TranscriptCleanupClient.configuredModel(for: .hosted(.openAI), config: saved) == "gpt-6-sol")
        #expect(TranscriptCleanupClient.configuredModel(for: .hosted(.chatGPT), config: saved) == "gpt-6.1-sol")
        #expect(ComputerUsePlannerClient.plannerModel(for: saved) == "gpt-6-luna")
    }

    @Test("Anthropic presets use current Claude API IDs")
    func anthropicModels() {
        #expect(SummaryModelPreset.anthropicModels.first?.id == "claude-sonnet-5-5")
        #expect(SummaryModelPreset.anthropicModels.contains { $0.id == "claude-opus-5-5" })
        #expect(SummaryModelPreset.anthropicModels.contains { $0.id == "claude-fable-5-1" })
        #expect(SummaryModelPreset.anthropicModels.contains { $0.id == "claude-haiku-4-5-20251001" })
        let backend = TranscriptCleanupBackendOption.hosted(.anthropic)
        #expect(TranscriptCleanupClient.defaultModel(for: backend) == "claude-sonnet-5-5")
    }

    @Test("OpenRouter presets default to the provider-managed free router")
    func openRouterModels() {
        #expect(!SummaryModelPreset.openRouterModels.isEmpty)
        #expect(SummaryModelPreset.openRouterModels.first?.id == "openrouter/free")

        for preset in SummaryModelPreset.openRouterModels {
            #expect(!preset.id.isEmpty)
            #expect(!preset.label.isEmpty)
        }

        let backend = TranscriptCleanupBackendOption.hosted(.openRouter)
        #expect(TranscriptCleanupClient.defaultModel(for: backend) == "openrouter/free")
        #expect(TranscriptCleanupClient.configuredModel(for: backend, config: AppConfig()) == "openrouter/free")
    }

    @Test("Computer use planner presets use GPT-6.2 Sol by default")
    func computerUsePlannerModels() {
        #expect(SummaryModelPreset.computerUsePlannerModels.first?.id == "gpt-6.2-sol")
        #expect(SummaryModelPreset.computerUsePlannerModels.contains { $0.id == "gpt-6-astra" })
        #expect(SummaryModelPreset.computerUsePlannerModels.contains { $0.id == "gpt-6-sol" })
        #expect(SummaryModelPreset.computerUsePlannerModels.contains { $0.id == "gpt-6-luna" })
        #expect(!SummaryModelPreset.computerUsePlannerModels.contains { $0.id.hasPrefix("gpt-5.") })
        for preset in SummaryModelPreset.computerUsePlannerModels {
            #expect(!preset.id.isEmpty)
            #expect(!preset.label.isEmpty)
        }
    }

    @Test("reasoning models expose only their supported efforts")
    func reasoningEffort() {
        #expect(ReasoningEffortPolicy.openAI.apiValue(for: "gpt-6-astra") == "high")
        #expect(ReasoningEffortPolicy.openAI.apiValue(for: "gpt-6.1-sol") == "medium")
        #expect(ReasoningEffortPolicy.openAI.apiValue(for: "gpt-6-sol") == "medium")
        #expect(ReasoningEffortPolicy.openAI.apiValue(for: "gpt-6-luna") == "medium")
        #expect(ReasoningEffortPolicy.openAI.apiValue(for: "gpt-5.6-sol") == "high")
        #expect(ReasoningEffortPolicy.openAI.apiValue(for: "gpt-5.6-terra") == "high")
        #expect(ReasoningEffortPolicy.openAI.apiValue(for: "gpt-5.6-luna") == "high")
        #expect(ReasoningEffortPolicy.openAI.apiValue(for: "gpt-5.4-mini") == "none")
        #expect(ReasoningEffortPolicy.openAI.apiValue(for: "gpt-5.4") == "none")
        #expect(ReasoningEffortPolicy.openAI.apiValue(for: "gpt-5.4-pro") == "medium")
        #expect(ReasoningEffortPolicy.openAI.apiValue(for: "gpt-5-mini") == "medium")
        #expect(ReasoningEffortPolicy.openAI.apiValue(for: "gpt-5.5") == nil)
        #expect(
            ReasoningEffortPolicy.openAI.apiValue(for: "gpt-6-astra", preferred: .xhigh)
                == "xhigh"
        )
        #expect(
            ReasoningEffortPolicy.openAI.selectableEfforts(for: "gpt-6-astra")
                == [.low, .medium, .high, .xhigh, .max]
        )
        #expect(
            ReasoningEffortPolicy.openAI.selectableEfforts(for: "gpt-5.4-mini")
                == [.off, .low, .medium, .high, .xhigh]
        )
        #expect(
            ReasoningEffortPolicy.openAI.selectableEfforts(for: "gpt-5.6-sol")
                == [.off, .low, .medium, .high, .xhigh, .max]
        )
        #expect(
            ReasoningEffortPolicy.openAI.selectableEfforts(for: "gpt-5-mini")
                == [.minimal, .low, .medium, .high]
        )
        #expect(ReasoningEffortPolicy.openAI.apiValue(for: "gpt-5.4-mini", preferred: .max) == "none")
        #expect(ReasoningEffortPolicy.openAI.apiValue(for: "gpt-6-astra", preferred: .off) == "high")

        for policy in [ReasoningEffortPolicy.ollama, .lmStudio] {
            #expect(policy.selectableEfforts(for: "qwen4:35b-a3b") == [.off, .low, .medium, .high])
            #expect(policy.resolvedEffort(for: "qwen4:35b-a3b", preferred: nil) == .medium)
            #expect(policy.resolvedEffort(for: "qwen4:35b-a3b", preferred: nil, defaultEffortOverride: .off) == .off)
            #expect(policy.resolvedEffort(for: "qwen4:35b-a3b", preferred: .high, defaultEffortOverride: .off) == .high)
            #expect(policy.resolvedEffort(for: "qwen4:35b-a3b", preferred: .xhigh, defaultEffortOverride: .off) == .off)
        }
        #expect(ReasoningEffortPolicy.ollama.ollamaThinkValue(for: "qwen4:35b-a3b", preferred: .off) as? Bool == false)
        #expect(ReasoningEffortPolicy.ollama.ollamaThinkValue(for: "qwen4:35b-a3b", preferred: nil, defaultEffortOverride: .off) as? Bool == false)
        #expect(ReasoningEffortPolicy.ollama.ollamaThinkValue(for: "qwen4:35b-a3b", preferred: nil) as? String == "medium")
        #expect(ReasoningEffortPolicy.ollama.ollamaThinkValue(for: "qwen4:35b-a3b", preferred: .high) as? String == "high")
        #expect(ReasoningEffortPolicy.lmStudio.apiValue(for: "qwen/qwen4-35b-a3b", preferred: .off) == "none")
        #expect(ReasoningEffortPolicy.lmStudio.apiValue(for: "qwen/qwen4-35b-a3b", preferred: nil) == "medium")
        #expect(ReasoningEffortPolicy.isUnsupportedOllamaThinkError(statusCode: 400, data: Data(#"{"error":"\"llama3.2\" does not support thinking"}"#.utf8)))
        #expect(ReasoningEffortPolicy.isUnsupportedOllamaThinkError(statusCode: 400, data: Data(#"{"error":"think value \"medium\" is not supported for this model"}"#.utf8)))
        #expect(ReasoningEffortPolicy.isUnsupportedOllamaThinkError(statusCode: 400, data: Data(#"{"error":"json: cannot unmarshal string into Go struct field ChatRequest.think of type bool"}"#.utf8)))
        #expect(!ReasoningEffortPolicy.isUnsupportedOllamaThinkError(statusCode: 500, data: Data(#"{"error":"think value \"medium\" is not supported for this model"}"#.utf8)))
        #expect(!ReasoningEffortPolicy.isUnsupportedOllamaThinkError(statusCode: 400, data: Data(#"{"error":"invalid request body"}"#.utf8)))
        #expect(!ReasoningEffortPolicy.isUnsupportedOllamaThinkError(statusCode: 400, data: Data(#"{"error":"model not found"}"#.utf8)))
        #expect(ReasoningEffortPolicy.isUnsupportedReasoningEffortError(statusCode: 400, data: Data(#"{"error":{"message":"Unsupported parameter: reasoning_effort"}}"#.utf8)))
        #expect(!ReasoningEffortPolicy.isUnsupportedReasoningEffortError(statusCode: 500, data: Data(#"{"error":{"message":"Unsupported parameter: reasoning_effort"}}"#.utf8)))
    }

    @Test("model menu includes custom configured model")
    func modelMenuIncludesCustomConfiguredModel() {
        let customModel = "anthropic/claude-sonnet-4.5"
        let menuPresets = SummaryModelPreset.menuPresets(
            SummaryModelPreset.openRouterModels,
            currentModel: customModel
        )

        #expect(menuPresets.last?.id == customModel)
        #expect(menuPresets.last?.label == "Custom: \(customModel)")
    }

    @Test("model menu does not duplicate known models")
    func modelMenuDoesNotDuplicateKnownModels() {
        let knownModel = SummaryModelPreset.openRouterModels[0].id
        let menuPresets = SummaryModelPreset.menuPresets(
            SummaryModelPreset.openRouterModels,
            currentModel: knownModel
        )

        #expect(menuPresets.count == SummaryModelPreset.openRouterModels.count)
    }

    @Test("OpenRouter catalog selections always persist their exact model ID")
    func openRouterCatalogSelectionPersistsModelID() {
        let dynamicFirstModel = "provider/dynamic-first-model:free"

        #expect(
            OpenRouterModelSelection.persistedModelID(for: dynamicFirstModel) == dynamicFirstModel
        )
        #expect(
            OpenRouterModelSelection.persistedModelID(for: "  \(dynamicFirstModel)  ") == dynamicFirstModel
        )
    }

    @Test("OpenRouter catalog filters free text generation models")
    func openRouterCatalogFiltersFreeTextModels() throws {
        let payload = """
        {
          "data": [
            {
              "id": "openrouter/free",
              "name": "Free Models Router",
              "context_length": 200000,
              "pricing": { "prompt": "0", "completion": "0", "request": "0" },
              "architecture": { "output_modalities": ["text"] }
            },
            {
              "id": "google/lyria-3-pro-preview",
              "name": "Google: Lyria 3 Pro Preview",
              "context_length": 1048576,
              "pricing": { "prompt": "0", "completion": "0" },
              "architecture": { "output_modalities": ["text", "audio"] }
            },
            {
              "id": "missing/architecture",
              "name": "Missing Architecture",
              "context_length": 200000,
              "pricing": { "prompt": "0", "completion": "0", "request": "0" }
            },
            {
              "id": "free/small-context",
              "name": "Free Small Context",
              "context_length": 99999,
              "pricing": { "prompt": "0", "completion": "0", "request": "0" },
              "architecture": { "output_modalities": ["text"] }
            },
            {
              "id": "paid/model",
              "name": "Paid Model",
              "context_length": 128000,
              "pricing": { "prompt": "0.000001", "completion": "0", "request": "0" },
              "architecture": { "output_modalities": ["text"] }
            },
            {
              "id": "unknown/pricing",
              "name": "Unknown Pricing",
              "context_length": 4096,
              "pricing": { "request": "0" },
              "architecture": { "output_modalities": ["text"] }
            },
            {
              "id": "free/image",
              "name": "Free Image",
              "context_length": 4096,
              "pricing": { "prompt": "0", "completion": "0", "request": "0" },
              "architecture": { "output_modalities": ["image"] }
            }
          ]
        }
        """.data(using: .utf8)!

        let catalog = try JSONDecoder().decode(OpenRouterModelCatalog.self, from: payload)
        let presets = OpenRouterModelCatalogFilter.freeTextSummaryPresets(from: catalog.data)

        #expect(presets.map(\.id) == ["openrouter/free"])
        #expect(presets[0].label == "Free Models Router (200k ctx)")
    }
}

@Suite("MeetingSummaryBackendOption")
struct MeetingSummaryBackendTests {

    @Test("all options listed")
    func allOptions() {
        #expect(MeetingSummaryBackendOption.all.count == 10)
        #expect(MeetingSummaryBackendOption.all.contains(.openAI))
        #expect(MeetingSummaryBackendOption.all.contains(.anthropic))
        #expect(MeetingSummaryBackendOption.all.contains(.gemini))
        #expect(MeetingSummaryBackendOption.all.contains(.claudeCode))
        #expect(MeetingSummaryBackendOption.all.contains(.openRouter))
        #expect(MeetingSummaryBackendOption.all.contains(.chatGPT))
        #expect(MeetingSummaryBackendOption.all.contains(.ollama))
        #expect(MeetingSummaryBackendOption.all.contains(.lmStudio))
        #expect(MeetingSummaryBackendOption.all.contains(.customLLM))
    }

    @Test("backend strings are lowercase")
    func backendStrings() {
        #expect(MeetingSummaryBackendOption.openAI.backend == "openai")
        #expect(MeetingSummaryBackendOption.anthropic.backend == "anthropic")
        #expect(MeetingSummaryBackendOption.gemini.backend == "gemini")
        #expect(MeetingSummaryBackendOption.claudeCode.backend == "claude_code")
        #expect(MeetingSummaryBackendOption.openRouter.backend == "openrouter")
        #expect(MeetingSummaryBackendOption.ollama.backend == "ollama")
        #expect(MeetingSummaryBackendOption.lmStudio.backend == "lmstudio")
        #expect(MeetingSummaryBackendOption.customLLM.backend == "custom_llm")
    }

    @Test("configured values resolve with ChatGPT fallback")
    func resolvedValues() {
        #expect(MeetingSummaryBackendOption.resolved("chatgpt") == .chatGPT)
        #expect(MeetingSummaryBackendOption.resolved("anthropic") == .anthropic)
        #expect(MeetingSummaryBackendOption.resolved("gemini") == .gemini)
        #expect(MeetingSummaryBackendOption.resolved("claude_code") == .claudeCode)
        #expect(MeetingSummaryBackendOption.resolved("openrouter") == .openRouter)
        #expect(MeetingSummaryBackendOption.resolved("ollama") == .ollama)
        #expect(MeetingSummaryBackendOption.resolved("lmstudio") == .lmStudio)
        #expect(MeetingSummaryBackendOption.resolved("custom_llm") == .customLLM)
        #expect(MeetingSummaryBackendOption.resolved("unknown") == .chatGPT)
        #expect(MeetingSummaryBackendOption.resolved(nil) == .chatGPT)
    }

    @Test("Claude Code is offered only when its executable is available")
    func claudeCodeVisibility() throws {
        var config = AppConfig()
        config.claudeCodeExecutablePath = "/missing/muesli-test-claude"
        #expect(MeetingSummaryBackendOption.selectable(config: config).contains(.anthropic))
        #expect(!MeetingSummaryBackendOption.selectable(config: config).contains(.claudeCode))
        #expect(MeetingSummaryBackendOption.selectable(config: config, selected: .claudeCode).contains(.claudeCode))

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-claude-visibility-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("claude")
        try "#!/bin/sh\nexit 0\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        config.claudeCodeExecutablePath = executable.path
        #expect(MeetingSummaryBackendOption.selectable(config: config).contains(.claudeCode))
    }

    @Test("Custom LLM format labels")
    func customLLMFormatLabels() {
        #expect(CustomLLMFormat.openAI.label == "OpenAI-compatible")
        #expect(CustomLLMFormat.anthropic.label == "Anthropic Messages")
    }
}

@Suite("AppConfig")
struct AppConfigTests {
    @Test func canaryLanguagePairDecodeAndRoundTrip() throws {
        let decoder = JSONDecoder()
        for (input, expected) in [("de-en", "de-en"), ("en-fr", "en-fr"), ("de-de", "de-de"),
                                  ("invalid", "en-en"), ("de-fr", "en-en"), ("en--de", "en-en"),
                                  ("en-xx-de", "en-en")] {
            let json = try JSONEncoder().encode(["canary_language_pair": input])
            let config = try decoder.decode(AppConfig.self, from: json)
            #expect(config.canaryPair == expected)
            #expect(try decoder.decode(AppConfig.self, from: JSONEncoder().encode(config)).canaryPair == expected)
        }
        for json in ["{}", #"{"canary_language_pair":2}"#] {
            #expect(try decoder.decode(AppConfig.self, from: Data(json.utf8)).canaryPair == "en-en")
        }
    }

    @Test func displayCaptureScopeDefaultsToFocusedAndRoundTrips() throws {
        let old = try JSONDecoder().decode(AppConfig.self, from: Data("{}".utf8))
        #expect(old.timeTurnerCaptureScope == "focused")
        #expect(old.timeTurnerSelectedDisplays.isEmpty)
        var config = old
        config.timeTurnerCaptureScope = "all_displays"
        let data = try JSONEncoder().encode(config)
        let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(fields["time_turner_capture_scope"] as? String == "all_displays")
        #expect(try JSONDecoder().decode(AppConfig.self, from: data).timeTurnerCaptureScope == "all_displays")
    }

    @Test func selectedDisplayIdentitiesSurviveRestart() throws {
        var config = AppConfig()
        config.timeTurnerCaptureScope = "selected_displays"
        config.timeTurnerSelectedDisplays = ["stable-a": "Studio Display", "stable-b": "Studio Display"]
        let decoded = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
        #expect(decoded.timeTurnerCaptureScope == "selected_displays")
        #expect(decoded.timeTurnerSelectedDisplays == config.timeTurnerSelectedDisplays)
        // Duplicate human-readable monitor names do not collapse physical identities.
        #expect(decoded.timeTurnerSelectedDisplays.count == 2)
    }


    @Test("Scrawl defaults off with Option-Shift-S and round-trips old configs")
    func feedbackCaptureDefaults() throws {
        for json in ["{}", #"{"feedback_capture":"invalid"}"#] {
            let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
            #expect(!config.enableFeedbackCapture)
            #expect(config.feedbackCaptureHotkey == .combination(modifiers: [.option, .shift], keyCode: 1))
        }
        var config = AppConfig()
        config.enableFeedbackCapture = true
        config.feedbackCaptureHotkey = .combination(modifiers: [.control, .shift], keyCode: 3)
        let restored = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
        #expect(restored.enableFeedbackCapture)
        #expect(restored.feedbackCaptureHotkey == config.feedbackCaptureHotkey)
    }

    @Test("Calendar meeting-link filter defaults on and preserves a saved opt-out")
    func calendarMeetingLinkFilterPersistence() throws {
        #expect(AppConfig().calendarMeetingLinksOnly)
        for json in ["{}", #"{"calendar_meeting_links_only":"invalid"}"#] {
            #expect(try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8)).calendarMeetingLinksOnly)
        }
        var config = AppConfig()
        config.calendarMeetingLinksOnly = false
        let data = try JSONEncoder().encode(config)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["calendar_meeting_links_only"] as? Bool == false)
        #expect(try JSONDecoder().decode(AppConfig.self, from: data).calendarMeetingLinksOnly == false)
    }

    @Test("default values")
    func defaults() {
        let config = AppConfig()
        #expect(config.sttBackend == BackendOption.parakeetUnified.backend)
        #expect(config.sttModel == BackendOption.parakeetUnified.model)
        #expect(config.meetingInputDeviceUID == nil)
        #expect(config.cohereLanguage == CohereTranscribeLanguage.defaultLanguage.rawValue)
        #expect(config.bodhanLanguage == BodhanLanguage.defaultLanguage.rawValue)
        #expect(config.whisperLanguage == WhisperKitLanguage.defaultLanguage.rawValue)
        #expect(config.appleSpeechLanguage == AppleSpeechLanguageOption.systemIdentifier)
        #expect(config.meetingTranscriptionBackend == BackendOption.whisper.backend)
        #expect(config.meetingTranscriptionModel == BackendOption.whisper.model)
        #expect(config.meetingSummaryBackend == "chatgpt")
        #expect(config.claudeCodeModel.isEmpty)
        #expect(config.claudeCodeExecutablePath.isEmpty)
        #expect(config.meetingSummaryReasoningEffort == nil)
        #expect(config.defaultMeetingTemplateID == MeetingTemplates.autoID)
        #expect(config.meetingRecordingSavePolicy == .never)
        #expect(config.showScheduledMeetingNotifications == true)
        #expect(config.scheduledMeetingNotificationLeadTime == .atStart)
        #expect(config.showMeetingDetectionNotification == true)
        #expect(config.mutedMeetingDetectionAppBundleIDs.isEmpty)
        #expect(config.openAIAPIKey.isEmpty)
        #expect(config.meetingRecordingFileFormat == MeetingRecordingFileFormat.m4a.rawValue)
        #expect(config.resolvedMeetingRecordingFileFormat == .m4a)
        #expect(config.openRouterAPIKey.isEmpty)
        #expect(!config.useVocabularyInMeetingTranscripts)
        #expect(config.meetingSummaryRetryCount == MeetingSummaryRetryPolicy.defaultRetryCount)
        #expect(config.ollamaURL == "http://localhost:11434")
        #expect(config.ollamaModel == "qwen3.5")
        #expect(config.lmStudioURL == "http://localhost:1234")
        #expect(config.lmStudioModel.isEmpty)
        #expect(config.customLLMURL.isEmpty)
        #expect(config.customLLMAPIKey.isEmpty)
        #expect(config.customLLMAPIKeyCommand.isEmpty)
        #expect(config.customLLMHeaders.isEmpty)
        #expect(config.customLLMModel.isEmpty)
        #expect(config.customLLMFormat == "openai")
        #expect(config.postProcessorBackend == TranscriptCleanupBackendOption.local.backend)
        #expect(config.postProcessorChatGPTModel.isEmpty)
        #expect(config.postProcessorOpenAIModel.isEmpty)
        #expect(config.transcriptCleanupReasoningEffort == nil)
        #expect(config.postProcessorOpenRouterModel.isEmpty)
        #expect(config.postProcessorOllamaModel.isEmpty)
        #expect(config.postProcessorLMStudioModel.isEmpty)
        #expect(config.postProcessorCustomLLMModel.isEmpty)
        #expect(config.activeTranscriptCleanupPromptId == TranscriptCleanupPrompts.defaultID)
        #expect(config.customTranscriptCleanupPrompts.isEmpty)
        #expect(config.enableScreenContext == false)
        #expect(config.enableDictationOCRContext == false)
        #expect(config.enableLiveStreamingPartials == false)
        #expect(config.resolvedMeetingLiveCaptionBackend == .parakeetRealtimeEOU)
        #expect(config.showMeetingTranscriptOnIndicatorHover == true)
        #expect(config.dictationHotkey == .default)
        #expect(config.computerUseHotkey == .computerUseDefault)
        #expect(config.enableComputerUseHotkey == false)
        #expect(config.computerUseHotkeyDefaultDisabledMigrationApplied == true)
        #expect(config.enableComputerUsePlanner == true)
        #expect(config.computerUsePlannerModel.isEmpty)
        #expect(config.computerUseReasoningEffort == nil)
        #expect(config.computerUseTimeoutSeconds == 120)
        #expect(config.hotkeyTriggerThresholdMS == HotkeyTriggerTiming.defaultThresholdMilliseconds)
        #expect(config.computerUseHotkeyTriggerThresholdMS == HotkeyTriggerTiming.defaultThresholdMilliseconds)
        #expect(config.meetingRecordingHotkeyTriggerThresholdMS == HotkeyTriggerTiming.defaultMeetingThresholdMilliseconds)
        #expect(config.showFloatingIndicator == true)
        #expect(config.indicatorAnchor == .midTrailing)
        #expect(config.hasCompletedOnboarding == false)
        #expect(config.resolvedOnboardingUseCase == .dictation)
        #expect(config.userName.isEmpty)
        #expect(config.customMeetingTemplates.isEmpty)
        #expect(config.meetingHookEnabled == false)
        #expect(config.diarizeMicrophoneAudio == false)
        #expect(config.meetingHookPath.isEmpty)
        #expect(config.meetingHookTimeoutSeconds == 30)
        #expect(config.autoExportMarkdownEnabled == false)
        #expect(config.autoExportMarkdownFolderPath.isEmpty)
        #expect(config.autoExportMarkdownContent == MeetingExportContent.notes.rawValue)
        #expect(config.resolvedAutoExportMarkdownContent == .notes)
        #expect(config.autoExportFileFormat == MeetingAutoExportFileFormat.markdown.rawValue)
        #expect(config.resolvedAutoExportFileFormat == .markdown)
        #expect(config.contributionPromptNextWordCount == nil)
        #expect(config.contributionPromptNextMeetingCount == nil)
        #expect(config.contributionGitHubStarClicked == false)
        #expect(config.contributionBuyMeCoffeeClicked == false)
        #expect(config.contributionTweetClicked == false)
        #expect(config.contributionLinkedInClicked == false)
        #expect(config.upcomingMeetingsDayCount == UpcomingMeetingsWindow.defaultDayCount)
        #expect(config.hiddenCalendarEventSourceHints.isEmpty)
    }

    @Test("Anthropic cleanup uses its dedicated key and model")
    func anthropicCleanupReadiness() {
        let backend = TranscriptCleanupBackendOption.hosted(.anthropic)
        var config = AppConfig()
        if ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"] == nil {
            #expect(!TranscriptCleanupClient.hasRequiredSettings(
                for: backend,
                config: config,
                isChatGPTAuthenticated: false
            ))
        }
        config.anthropicAPIKey = "test-key"
        config.postProcessorAnthropicModel = "claude-opus-5-5"
        #expect(TranscriptCleanupClient.hasRequiredSettings(
            for: backend,
            config: config,
            isChatGPTAuthenticated: false
        ))
        #expect(TranscriptCleanupClient.configuredModel(for: backend, config: config) == "claude-opus-5-5")
    }

    @Test("LM Studio cleanup readiness requires model and valid URL")
    func lmStudioCleanupReadinessRequiresModelAndValidURL() {
        let backend = TranscriptCleanupBackendOption.hosted(.lmStudio)
        var config = AppConfig()
        config.postProcessorLMStudioModel = "local-cleanup-model"
        config.lmStudioURL = "not a url"

        #expect(!TranscriptCleanupClient.hasRequiredSettings(
            for: backend,
            config: config,
            isChatGPTAuthenticated: false
        ))

        config.lmStudioURL = "http://localhost:1234"

        #expect(TranscriptCleanupClient.hasRequiredSettings(
            for: backend,
            config: config,
            isChatGPTAuthenticated: false
        ))
    }

    @Test("Ollama cleanup readiness requires valid URL")
    func ollamaCleanupReadinessRequiresValidURL() {
        let backend = TranscriptCleanupBackendOption.hosted(.ollama)
        var config = AppConfig()

        #expect(TranscriptCleanupClient.hasRequiredSettings(
            for: backend,
            config: config,
            isChatGPTAuthenticated: false
        ))

        config.ollamaURL = "not a url"

        #expect(!TranscriptCleanupClient.hasRequiredSettings(
            for: backend,
            config: config,
            isChatGPTAuthenticated: false
        ))

        config.ollamaURL = "http://localhost:11434"

        #expect(TranscriptCleanupClient.hasRequiredSettings(
            for: backend,
            config: config,
            isChatGPTAuthenticated: false
        ))
    }

    @Test("Custom LLM cleanup readiness requires model and explicit valid URL")
    func customLLMCleanupReadinessRequiresModelAndExplicitValidURL() {
        let backend = TranscriptCleanupBackendOption.hosted(.customLLM)
        var config = AppConfig()
        config.postProcessorCustomLLMModel = "cleanup-model"

        #expect(!TranscriptCleanupClient.hasRequiredSettings(
            for: backend,
            config: config,
            isChatGPTAuthenticated: false
        ))

        config.customLLMURL = "not a url"

        #expect(!TranscriptCleanupClient.hasRequiredSettings(
            for: backend,
            config: config,
            isChatGPTAuthenticated: false
        ))

        config.customLLMURL = "http://localhost:8080"

        #expect(TranscriptCleanupClient.hasRequiredSettings(
            for: backend,
            config: config,
            isChatGPTAuthenticated: false
        ))

        config.customLLMHeaders = [
            CustomLLMRequestHeader(name: "Authorization", value: "forbidden"),
        ]
        #expect(!TranscriptCleanupClient.hasRequiredSettings(
            for: backend,
            config: config,
            isChatGPTAuthenticated: false
        ))
        config.customLLMHeaders = []

        config.customLLMFormat = CustomLLMFormat.anthropic.rawValue
        config.customLLMAPIKey = ""

        #expect(!TranscriptCleanupClient.hasRequiredSettings(
            for: backend,
            config: config,
            isChatGPTAuthenticated: false
        ))

        config.customLLMAPIKey = "sk-ant-test"

        #expect(TranscriptCleanupClient.hasRequiredSettings(
            for: backend,
            config: config,
            isChatGPTAuthenticated: false
        ))
    }

    @Test("OpenRouter cleanup key uses environment, stored credential, then legacy config")
    func openRouterCleanupKeyPrecedence() throws {
        let supportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-openrouter-resolution-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let credentialStore = makeTestOpenRouterCredentialStore(supportDirectory: supportDirectory)
        var config = AppConfig()
        config.openRouterAPIKey = ""

        #expect(TranscriptCleanupClient.resolvedOpenRouterAPIKey(
            config: config,
            environment: ["OPENROUTER_API_KEY": "sk-or-env"],
            credentialStore: credentialStore
        ) == "sk-or-env")

        try credentialStore.save(OpenRouterCredential(apiKey: "sk-or-stored", userID: nil))
        config.openRouterAPIKey = " sk-or-config "

        #expect(TranscriptCleanupClient.resolvedOpenRouterAPIKey(
            config: config,
            environment: [:],
            credentialStore: credentialStore
        ) == "sk-or-stored")

        try credentialStore.delete()
        #expect(TranscriptCleanupClient.resolvedOpenRouterAPIKey(
            config: config,
            environment: [:],
            credentialStore: credentialStore
        ) == "sk-or-config")
    }

    @Test("JSON encode/decode round-trip")
    func jsonRoundTrip() throws {
        var config = AppConfig()
        config.openAIAPIKey = "sk-test-key-123"
        config.userName = "Test User"
        config.hasCompletedOnboarding = true
        config.onboardingUseCase = OnboardingUseCase.dictationAndMeetings.rawValue
        config.enablePushToTalk = false
        config.cohereLanguage = CohereTranscribeLanguage.german.rawValue
        config.bodhanLanguage = BodhanLanguage.tamil.rawValue
        config.appleSpeechLanguage = "en-GB"
        config.defaultMeetingTemplateID = "weekly-team-meeting"
        config.meetingRecordingSavePolicy = .always
        config.meetingRecordingFileFormat = MeetingRecordingFileFormat.wav.rawValue
        config.customMeetingTemplates = [
            CustomMeetingTemplate(
                id: "tmpl_123",
                name: "Customer Follow-Up",
                prompt: "## Summary",
                icon: "dollarsign.circle"
            )
        ]
        config.meetingHookEnabled = true
        config.diarizeMicrophoneAudio = true
        config.meetingHookPath = "/tmp/meeting-hook.sh"
        config.meetingHookTimeoutSeconds = 45
        config.autoExportMarkdownEnabled = true
        config.autoExportMarkdownFolderPath = "/tmp/muesli-auto-export"
        config.autoExportMarkdownContent = MeetingExportContent.fullMeeting.rawValue
        config.autoExportFileFormat = MeetingAutoExportFileFormat.markdownAndPDF.rawValue
        config.showScheduledMeetingNotifications = false
        config.scheduledMeetingNotificationLeadTime = .threeMinutes
        config.showMeetingDetectionNotification = false
        config.mutedMeetingDetectionAppBundleIDs = ["com.google.Chrome", "com.tinyspeck.slackmacgap"]
        config.computerUseHotkey = HotkeyConfig(keyCode: 62, label: "Right Ctrl")
        config.enableComputerUseHotkey = false
        config.enableComputerUsePlanner = false
        config.computerUsePlannerModel = "gpt-5.4"
        config.computerUseReasoningEffort = .medium
        config.computerUseTimeoutSeconds = 180
        config.hotkeyTriggerThresholdMS = 125
        config.computerUseHotkeyTriggerThresholdMS = 350
        config.meetingRecordingHotkeyTriggerThresholdMS = 900
        config.lmStudioURL = "http://localhost:1234"
        config.lmStudioModel = "local-model"
        config.customLLMURL = "https://example.com"
        config.customLLMAPIKey = "custom-key"
        config.customLLMAPIKeyCommand = "/usr/local/bin/credential-helper"
        config.customLLMHeaders = [
            CustomLLMRequestHeader(name: "source", value: "muesli"),
            CustomLLMRequestHeader(name: "org-id", value: "2"),
        ]
        config.customLLMModel = "custom-model"
        config.customLLMFormat = "anthropic"
        config.anthropicAPIKey = "anthropic-key"
        config.anthropicWorkspaceID = "wrkspc_test"
        config.anthropicModel = "claude-opus-5-5"
        config.claudeCodeModel = "opus"
        config.claudeCodeExecutablePath = "/custom/claude"
        config.meetingSummaryReasoningEffort = .xhigh
        config.useVocabularyInMeetingTranscripts = true
        config.meetingSummaryRetryCount = 5
        config.postProcessorBackend = TranscriptCleanupBackendOption.hosted(.openRouter).backend
        config.postProcessorChatGPTModel = "gpt-5.4-mini"
        config.postProcessorOpenAIModel = "gpt-5.4-mini"
        config.postProcessorAnthropicModel = "claude-fable-5-1"
        config.transcriptCleanupReasoningEffort = .low
        config.postProcessorOpenRouterModel = "openrouter/test-model"
        config.postProcessorOllamaModel = "qwen3.5"
        config.postProcessorLMStudioModel = "lmstudio-loaded"
        config.postProcessorCustomLLMModel = "custom-cleanup"
        config.activeTranscriptCleanupPromptId = "cleanup_custom_1"
        config.customTranscriptCleanupPrompts = [
            CustomTranscriptCleanupPrompt(
                id: "cleanup_custom_1",
                name: "Strict Dictation",
                prompt: "Preserve labels and quotes."
            )
        ]
        config.postProcessorSystemPrompt = "Preserve labels and quotes."
        config.enableScreenContext = true
        config.enableDictationOCRContext = true
        config.enableLiveStreamingPartials = true
        config.meetingInputDeviceUID = "meeting-mic"
        config.enableAutomaticDiagnosticIssuePrompts = true
        config.meetingLiveCaptionBackend = MeetingLiveCaptionBackend.nemotron35.rawValue
        config.showMeetingTranscriptOnIndicatorHover = false
        config.contributionPromptNextWordCount = 31_000
        config.contributionPromptNextMeetingCount = 75
        config.contributionGitHubStarClicked = true
        config.contributionBuyMeCoffeeClicked = false
        config.contributionTweetClicked = true
        config.contributionLinkedInClicked = false
        config.upcomingMeetingsDayCount = UpcomingMeetingsWindow.today.dayCount
        config.hiddenCalendarEventSourceHints = [
            "ek-event-1": UnifiedCalendarEvent.CalendarSource.eventKit.rawValue,
            "google-event-1": UnifiedCalendarEvent.CalendarSource.googleCalendar.rawValue,
        ]

        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)

        #expect(decoded.openAIAPIKey == "sk-test-key-123")
        #expect(decoded.userName == "Test User")
        #expect(decoded.hasCompletedOnboarding == true)
        #expect(decoded.resolvedOnboardingUseCase == .dictationAndMeetings)
        #expect(decoded.enablePushToTalk == false)
        #expect(decoded.cohereLanguage == CohereTranscribeLanguage.german.rawValue)
        #expect(decoded.bodhanLanguage == BodhanLanguage.tamil.rawValue)
        #expect(decoded.appleSpeechLanguage == "en-GB")
        #expect(decoded.defaultMeetingTemplateID == "weekly-team-meeting")
        #expect(decoded.meetingRecordingSavePolicy == .always)
        #expect(decoded.meetingRecordingFileFormat == MeetingRecordingFileFormat.wav.rawValue)
        #expect(decoded.resolvedMeetingRecordingFileFormat == .wav)
        #expect(decoded.customMeetingTemplates.count == 1)
        #expect(decoded.customMeetingTemplates.first?.name == "Customer Follow-Up")
        #expect(decoded.customMeetingTemplates.first?.icon == "dollarsign.circle")
        #expect(decoded.meetingHookEnabled == true)
        #expect(decoded.diarizeMicrophoneAudio == true)
        #expect(decoded.meetingHookPath == "/tmp/meeting-hook.sh")
        #expect(decoded.meetingHookTimeoutSeconds == 45)
        #expect(decoded.autoExportMarkdownEnabled == true)
        #expect(decoded.autoExportMarkdownFolderPath == "/tmp/muesli-auto-export")
        #expect(decoded.autoExportMarkdownContent == MeetingExportContent.fullMeeting.rawValue)
        #expect(decoded.resolvedAutoExportMarkdownContent == .fullMeeting)
        #expect(decoded.autoExportFileFormat == MeetingAutoExportFileFormat.markdownAndPDF.rawValue)
        #expect(decoded.resolvedAutoExportFileFormat == .markdownAndPDF)
        #expect(decoded.showScheduledMeetingNotifications == false)
        #expect(decoded.scheduledMeetingNotificationLeadTime == .threeMinutes)
        #expect(decoded.showMeetingDetectionNotification == false)
        #expect(decoded.mutedMeetingDetectionAppBundleIDs == ["com.google.Chrome", "com.tinyspeck.slackmacgap"])
        #expect(decoded.meetingTranscriptionBackend == config.meetingTranscriptionBackend)
        #expect(decoded.indicatorAnchor == config.indicatorAnchor)
        #expect(decoded.computerUseHotkey == HotkeyConfig(keyCode: 62, label: "Right Ctrl"))
        #expect(decoded.enableComputerUseHotkey == false)
        #expect(decoded.enableComputerUsePlanner == false)
        #expect(decoded.computerUsePlannerModel == "gpt-5.4")
        #expect(decoded.computerUseReasoningEffort == .medium)
        #expect(decoded.computerUseTimeoutSeconds == 180)
        #expect(decoded.hotkeyTriggerThresholdMS == 125)
        #expect(decoded.computerUseHotkeyTriggerThresholdMS == 350)
        #expect(decoded.meetingRecordingHotkeyTriggerThresholdMS == 900)
        #expect(decoded.lmStudioURL == "http://localhost:1234")
        #expect(decoded.lmStudioModel == "local-model")
        #expect(decoded.customLLMURL == "https://example.com")
        #expect(decoded.customLLMAPIKey == "custom-key")
        #expect(decoded.customLLMAPIKeyCommand == "/usr/local/bin/credential-helper")
        #expect(decoded.customLLMHeaders.map(\.name) == ["source", "org-id"])
        #expect(decoded.customLLMHeaders.map(\.value) == ["muesli", "2"])
        #expect(decoded.customLLMModel == "custom-model")
        #expect(decoded.customLLMFormat == "anthropic")
        #expect(decoded.anthropicAPIKey == "anthropic-key")
        #expect(decoded.anthropicWorkspaceID == "wrkspc_test")
        #expect(decoded.anthropicModel == "claude-opus-5-5")
        #expect(decoded.claudeCodeModel == "opus")
        #expect(decoded.claudeCodeExecutablePath == "/custom/claude")
        #expect(decoded.meetingSummaryReasoningEffort == .xhigh)
        #expect(decoded.useVocabularyInMeetingTranscripts)
        #expect(decoded.meetingSummaryRetryCount == 5)
        #expect(decoded.postProcessorBackend == "openrouter")
        #expect(decoded.postProcessorChatGPTModel == "gpt-5.4-mini")
        #expect(decoded.postProcessorOpenAIModel == "gpt-5.4-mini")
        #expect(decoded.postProcessorAnthropicModel == "claude-fable-5-1")
        #expect(decoded.transcriptCleanupReasoningEffort == .low)
        #expect(decoded.postProcessorOpenRouterModel == "openrouter/test-model")
        #expect(decoded.postProcessorOllamaModel == "qwen3.5")
        #expect(decoded.postProcessorLMStudioModel == "lmstudio-loaded")
        #expect(decoded.postProcessorCustomLLMModel == "custom-cleanup")
        #expect(decoded.activeTranscriptCleanupPromptId == "cleanup_custom_1")
        #expect(decoded.customTranscriptCleanupPrompts.count == 1)
        #expect(decoded.customTranscriptCleanupPrompts.first?.name == "Strict Dictation")
        #expect(decoded.postProcessorSystemPrompt == "Preserve labels and quotes.")
        #expect(decoded.enableScreenContext == true)
        #expect(decoded.enableDictationOCRContext == true)
        #expect(decoded.enableLiveStreamingPartials == true)
        #expect(decoded.meetingInputDeviceUID == "meeting-mic")
        #expect(decoded.enableAutomaticDiagnosticIssuePrompts == true)
        #expect(decoded.resolvedMeetingLiveCaptionBackend == .nemotron35)
        #expect(decoded.showMeetingTranscriptOnIndicatorHover == false)
        #expect(decoded.contributionPromptNextWordCount == 31_000)
        #expect(decoded.contributionPromptNextMeetingCount == 75)
        #expect(decoded.contributionGitHubStarClicked == true)
        #expect(decoded.contributionBuyMeCoffeeClicked == false)
        #expect(decoded.contributionTweetClicked == true)
        #expect(decoded.contributionLinkedInClicked == false)
        #expect(decoded.upcomingMeetingsDayCount == UpcomingMeetingsWindow.today.dayCount)
        #expect(decoded.hiddenCalendarEventSourceHints == config.hiddenCalendarEventSourceHints)
    }

    @Test("Automatic diagnostic issue prompts default off when absent")
    func automaticDiagnosticIssuePromptsDefaultOffWhenAbsent() throws {
        let decoded = try JSONDecoder().decode(AppConfig.self, from: Data("{}".utf8))

        #expect(decoded.enableAutomaticDiagnosticIssuePrompts == false)
    }

    @Test("Reasoning preferences use model defaults when absent or invalid")
    func reasoningPreferencesUseModelDefaults() throws {
        let missing = try JSONDecoder().decode(AppConfig.self, from: Data("{}".utf8))
        let invalid = try JSONDecoder().decode(
            AppConfig.self,
            from: Data("""
            {
              "computer_use_reasoning_effort": "unsupported",
              "meeting_summary_reasoning_effort": "unsupported",
              "transcript_cleanup_reasoning_effort": "unsupported"
            }
            """.utf8)
        )

        #expect(missing.computerUseReasoningEffort == nil)
        #expect(missing.meetingSummaryReasoningEffort == nil)
        #expect(missing.transcriptCleanupReasoningEffort == nil)
        #expect(invalid.computerUseReasoningEffort == nil)
        #expect(invalid.meetingSummaryReasoningEffort == nil)
        #expect(invalid.transcriptCleanupReasoningEffort == nil)
    }

    @Test("JSON coding keys use snake_case")
    func snakeCaseKeys() throws {
        var config = AppConfig()
        config.contributionPromptNextWordCount = 1_000
        config.contributionPromptNextMeetingCount = 25
        config.computerUseReasoningEffort = .medium
        config.meetingSummaryReasoningEffort = .off
        config.transcriptCleanupReasoningEffort = .low
        let data = try JSONEncoder().encode(config)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]

        #expect(json["stt_backend"] != nil)
        #expect(json["stt_model"] != nil)
        #expect(json["computer_use_hotkey"] != nil)
        #expect(json["enable_computer_use_hotkey"] != nil)
        #expect(json["computer_use_hotkey_default_disabled_migration_applied"] != nil)
        #expect(json["enable_computer_use_planner"] != nil)
        #expect(json["computer_use_planner_model"] != nil)
        #expect(json["computer_use_reasoning_effort"] != nil)
        #expect(json["computer_use_timeout_seconds"] != nil)
        #expect(json["hotkey_trigger_threshold_ms"] != nil)
        #expect(json["computer_use_hotkey_trigger_threshold_ms"] != nil)
        #expect(json["meeting_recording_hotkey_trigger_threshold_ms"] != nil)
        #expect(json["meeting_summary_reasoning_effort"] != nil)
        #expect(json["transcript_cleanup_reasoning_effort"] != nil)
        #expect(json["cohere_language"] != nil)
        #expect(json["indic_asr_language"] != nil)
        #expect(json["whisper_language"] != nil)
        #expect(json["meeting_transcription_backend"] != nil)
        #expect(json["meeting_transcription_model"] != nil)
        #expect(json["indicator_anchor"] != nil)
        #expect(json["has_completed_onboarding"] != nil)
        #expect(json["onboarding_use_case"] != nil)
        #expect(json["enable_push_to_talk"] != nil)
        #expect(json["user_name"] != nil)
        #expect(json["default_meeting_template_id"] != nil)
        #expect(json["meeting_recording_save_policy"] != nil)
        #expect(json["meeting_recording_file_format"] != nil)
        #expect(json["show_scheduled_meeting_notifications"] != nil)
        #expect(json["show_meeting_detection_notification"] != nil)
        #expect(json["muted_meeting_detection_app_bundle_ids"] != nil)
        #expect(json["custom_meeting_templates"] != nil)
        #expect(json["meeting_hook_enabled"] != nil)
        #expect(json["diarize_microphone_audio"] != nil)
        #expect(json["meeting_hook_path"] != nil)
        #expect(json["meeting_hook_timeout_seconds"] != nil)
        #expect(json["auto_export_markdown_enabled"] != nil)
        #expect(json["auto_export_markdown_folder_path"] != nil)
        #expect(json["auto_export_markdown_content"] != nil)
        #expect(json["auto_export_file_format"] != nil)
        #expect(json["contribution_prompt_next_word_count"] != nil)
        #expect(json["contribution_prompt_next_meeting_count"] != nil)
        #expect(json["contribution_github_star_clicked"] != nil)
        #expect(json["contribution_buy_me_coffee_clicked"] != nil)
        #expect(json["contribution_tweet_clicked"] != nil)
        #expect(json["contribution_linkedin_clicked"] != nil)
        #expect(json["lmstudio_url"] != nil)
        #expect(json["lmstudio_model"] != nil)
        #expect(json["custom_llm_url"] != nil)
        #expect(json["custom_llm_api_key"] != nil)
        #expect(json["custom_llm_model"] != nil)
        #expect(json["custom_llm_format"] != nil)
        #expect(json["meeting_summary_retry_count"] != nil)
        #expect(json["post_processor_backend"] != nil)
        #expect(json["post_processor_chatgpt_model"] != nil)
        #expect(json["post_processor_openai_model"] != nil)
        #expect(json["post_processor_openrouter_model"] != nil)
        #expect(json["post_processor_ollama_model"] != nil)
        #expect(json["post_processor_lmstudio_model"] != nil)
        #expect(json["post_processor_custom_llm_model"] != nil)
        #expect(json["active_transcript_cleanup_prompt_id"] != nil)
        #expect(json["custom_transcript_cleanup_prompts"] != nil)
        #expect(json["enable_screen_context"] != nil)
        #expect(json["enable_dictation_ocr_context"] != nil)
        #expect(json["enable_live_streaming_partials"] != nil)
        #expect(json["show_meeting_transcript_on_indicator_hover"] != nil)
        #expect(json["live_transcript_order"] != nil)
    }

    @Test("live transcript order defaults to oldest first and reads only known values")
    func liveTranscriptOrderCoding() throws {
        var config = AppConfig()
        #expect(config.liveTranscriptOrder == .oldestFirst)
        config.liveTranscriptOrder = .newestFirst
        #expect(try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config)).liveTranscriptOrder == .newestFirst)
        for (json, expected) in [("{}", LiveTranscriptOrder.oldestFirst),
                                 (#"{"live_transcript_order":"newest_first"}"#, .newestFirst),
                                 (#"{"live_transcript_order":"oldest_first"}"#, .oldestFirst),
                                 (#"{"live_transcript_order":"sideways"}"#, .oldestFirst)] {
            #expect(try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8)).liveTranscriptOrder == expected)
        }
    }

    @Test("decodes screen context flags from snake_case")
    func decodesScreenContextFlagsFromSnakeCase() throws {
        let json = """
        {
            "enable_screen_context": true,
            "enable_dictation_ocr_context": true
        }
        """
        let data = json.data(using: .utf8)!
        let config = try JSONDecoder().decode(AppConfig.self, from: data)

        #expect(config.enableScreenContext == true)
        #expect(config.enableDictationOCRContext == true)
    }

    @Test("decodes with missing fields using defaults")
    func missingFieldsUseDefaults() throws {
        let json = "{\"stt_backend\": \"whisper\"}"
        let data = json.data(using: .utf8)!
        let config = try JSONDecoder().decode(AppConfig.self, from: data)

        #expect(config.openAIAPIKey.isEmpty)
        #expect(config.showFloatingIndicator == true)
        #expect(config.resolvedCohereLanguage == .auto)
        #expect(config.resolvedBodhanLanguage == .defaultLanguage)
        #expect(config.resolvedWhisperLanguage == .auto)
        #expect(config.resolvedAppleSpeechLanguage == AppleSpeechLanguageOption.systemIdentifier)
        #expect(config.hasCompletedOnboarding == false)
        #expect(config.resolvedOnboardingUseCase == .dictation)
        #expect(config.defaultMeetingTemplateID == MeetingTemplates.autoID)
        #expect(config.upcomingMeetingsDayCount == UpcomingMeetingsWindow.threeDays.dayCount)
        #expect(config.hiddenCalendarEventSourceHints.isEmpty)
        #expect(config.meetingRecordingSavePolicy == .never)
        #expect(config.meetingRecordingFileFormat == MeetingRecordingFileFormat.m4a.rawValue)
        #expect(config.resolvedMeetingRecordingFileFormat == .m4a)
        #expect(config.showScheduledMeetingNotifications == true)
        #expect(config.showMeetingDetectionNotification == true)
        #expect(config.mutedMeetingDetectionAppBundleIDs.isEmpty)
        #expect(config.customMeetingTemplates.isEmpty)
        #expect(config.computerUseHotkey == .computerUseDefault)
        #expect(config.enableComputerUseHotkey == false)
        #expect(config.computerUseHotkeyDefaultDisabledMigrationApplied == true)
        #expect(config.enableComputerUsePlanner == true)
        #expect(config.computerUsePlannerModel.isEmpty)
        #expect(config.computerUseTimeoutSeconds == 120)
        #expect(config.hotkeyTriggerThresholdMS == HotkeyTriggerTiming.defaultThresholdMilliseconds)
        #expect(config.computerUseHotkeyTriggerThresholdMS == HotkeyTriggerTiming.defaultThresholdMilliseconds)
        #expect(config.meetingRecordingHotkeyTriggerThresholdMS == HotkeyTriggerTiming.defaultMeetingThresholdMilliseconds)
        #expect(config.meetingHookEnabled == false)
        #expect(config.meetingHookPath.isEmpty)
        #expect(config.meetingHookTimeoutSeconds == 30)
        #expect(config.autoExportMarkdownEnabled == false)
        #expect(config.autoExportMarkdownFolderPath.isEmpty)
        #expect(config.autoExportMarkdownContent == MeetingExportContent.notes.rawValue)
        #expect(config.resolvedAutoExportMarkdownContent == .notes)
        #expect(config.autoExportFileFormat == MeetingAutoExportFileFormat.markdown.rawValue)
        #expect(config.resolvedAutoExportFileFormat == .markdown)
        #expect(config.lmStudioURL == "http://localhost:1234")
        #expect(config.lmStudioModel.isEmpty)
        #expect(config.customLLMURL.isEmpty)
        #expect(config.customLLMAPIKey.isEmpty)
        #expect(config.customLLMAPIKeyCommand.isEmpty)
        #expect(config.customLLMHeaders.isEmpty)
        #expect(config.customLLMModel.isEmpty)
        #expect(config.customLLMFormat == "openai")
        #expect(!config.useVocabularyInMeetingTranscripts)
        #expect(config.meetingSummaryRetryCount == MeetingSummaryRetryPolicy.defaultRetryCount)
        #expect(config.postProcessorBackend == TranscriptCleanupBackendOption.local.backend)
        #expect(config.activeTranscriptCleanupPromptId == TranscriptCleanupPrompts.defaultID)
        #expect(config.customTranscriptCleanupPrompts.isEmpty)
        #expect(config.enableScreenContext == false)
        #expect(config.enableDictationOCRContext == false)
        #expect(config.enableLiveStreamingPartials == false)
        #expect(config.resolvedMeetingLiveCaptionBackend == .parakeetRealtimeEOU)
        #expect(config.showMeetingTranscriptOnIndicatorHover == true)
    }

    @Test("legacy meeting config preserves its transcription model and leaves streaming off")
    func legacyMeetingConfigPreservesTranscriptionModel() throws {
        let json = """
        {
          "stt_backend": "fluidaudio",
          "stt_model": "FluidInference/parakeet-tdt-0.6b-v3-coreml",
          "has_completed_onboarding": true,
          "onboarding_use_case": "meetings"
        }
        """
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

        #expect(config.sttBackend == BackendOption.parakeetMultilingual.backend)
        #expect(config.sttModel == BackendOption.parakeetMultilingual.model)
        #expect(config.meetingTranscriptionBackend == BackendOption.parakeetMultilingual.backend)
        #expect(config.meetingTranscriptionModel == BackendOption.parakeetMultilingual.model)
        #expect(config.enableLiveStreamingPartials == false)
    }

    @Test("meeting summary retry count is clamped on decode")
    func meetingSummaryRetryCountIsClampedOnDecode() throws {
        let negativeConfig = try JSONDecoder().decode(
            AppConfig.self,
            from: Data(#"{"meeting_summary_retry_count": -3}"#.utf8)
        )
        let excessiveConfig = try JSONDecoder().decode(
            AppConfig.self,
            from: Data(#"{"meeting_summary_retry_count": 99}"#.utf8)
        )

        #expect(negativeConfig.meetingSummaryRetryCount == 0)
        #expect(excessiveConfig.meetingSummaryRetryCount == MeetingSummaryRetryPolicy.maximumRetryCount)
    }

    @Test("unknown cleanup backend resolves to local")
    func unknownCleanupBackendResolvesToLocal() throws {
        let json = """
        {
          "post_processor_backend": "future_provider"
        }
        """
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

        #expect(config.postProcessorBackend == TranscriptCleanupBackendOption.local.backend)
        #expect(TranscriptCleanupBackendOption.resolved(config.postProcessorBackend) == .local)
    }

    @Test("missing cleanup prompt preset falls back to built-in default")
    func missingCleanupPromptPresetFallsBackToDefault() throws {
        let json = """
        {
          "active_transcript_cleanup_prompt_id": "deleted-preset",
          "post_processor_system_prompt": "Legacy user-edited cleanup prompt"
        }
        """
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

        #expect(config.activeTranscriptCleanupPromptId == TranscriptCleanupPrompts.defaultID)
        #expect(config.postProcessorSystemPrompt == PostProcessorOption.defaultSystemPrompt)
        #expect(
            TranscriptCleanupPrompts
                .resolve(id: config.activeTranscriptCleanupPromptId, custom: config.customTranscriptCleanupPrompts)
                .prompt == PostProcessorOption.defaultSystemPrompt
        )
    }

    @Test("default cleanup prompt explains app context")
    func defaultCleanupPromptExplainsAppContext() {
        #expect(PostProcessorOption.defaultSystemPrompt.contains("<APP-CONTEXT>"))
        #expect(PostProcessorOption.defaultSystemPrompt.contains("OCR screen text"))
        #expect(PostProcessorOption.defaultSystemPrompt.contains("Never copy app context into the output"))
    }

    @Test("dictation app context prompt includes OCR text")
    func dictationAppContextPromptIncludesOCRText() {
        let ocrText = String(repeating: "a", count: 3_200) + "tail"
        let context = DictationContext(
            appName: "Notes",
            bundleID: "com.apple.Notes",
            documentContext: "Project Apollo",
            selectedText: "Mercury",
            url: "https://example.com",
            documentIdentifier: "Project Apollo",
            ocrText: ocrText
        )
        let prompt = DictationContextCapture.formatForPrompt(context)

        #expect(prompt.contains("App: Notes (https://example.com)"))
        #expect(prompt.contains("Document context: Project Apollo"))
        #expect(prompt.contains("Selected text: Mercury"))
        #expect(prompt.contains("OCR screen text: "))
        #expect(prompt.contains("tail"))
    }

    @Test("Quill context requires the original app and document identity")
    func quilContextRequiresBoundDocumentIdentity() {
        let matching = DictationContext(
            appName: "Chrome",
            bundleID: "com.google.Chrome",
            documentContext: "Draft",
            selectedText: "Selection",
            url: nil,
            documentIdentifier: "https://docs.google.com/document/d/original",
            ocrText: ""
        )
        let unidentified = DictationContext(
            appName: matching.appName,
            bundleID: matching.bundleID,
            documentContext: matching.documentContext,
            selectedText: matching.selectedText,
            url: matching.url,
            documentIdentifier: nil,
            ocrText: matching.ocrText
        )
        let otherDocument = DictationContext(
            appName: matching.appName,
            bundleID: matching.bundleID,
            documentContext: matching.documentContext,
            selectedText: matching.selectedText,
            url: matching.url,
            documentIdentifier: "https://docs.google.com/document/d/other",
            ocrText: matching.ocrText
        )
        let emptyIdentity = DictationContext(
            appName: matching.appName,
            bundleID: "",
            documentContext: matching.documentContext,
            selectedText: matching.selectedText,
            url: matching.url,
            documentIdentifier: "",
            ocrText: matching.ocrText
        )

        #expect(DictationContextCapture.matchesQuilSelection(
            matching,
            bundleID: "com.google.Chrome",
            documentIdentifier: "https://docs.google.com/document/d/original"
        ))
        #expect(!DictationContextCapture.matchesQuilSelection(
            unidentified,
            bundleID: "com.google.Chrome",
            documentIdentifier: "https://docs.google.com/document/d/original"
        ))
        #expect(!DictationContextCapture.matchesQuilSelection(
            otherDocument,
            bundleID: "com.google.Chrome",
            documentIdentifier: "https://docs.google.com/document/d/original"
        ))
        #expect(!DictationContextCapture.matchesQuilSelection(
            matching,
            bundleID: "com.apple.Safari",
            documentIdentifier: "https://docs.google.com/document/d/original"
        ))
        #expect(!DictationContextCapture.matchesQuilSelection(
            emptyIdentity,
            bundleID: "",
            documentIdentifier: ""
        ))
        #expect(!DictationContextCapture.matchesQuilSelection(
            matching,
            bundleID: "   ",
            documentIdentifier: "https://docs.google.com/document/d/original"
        ))
    }

    @Test("screen OCR binds to the focused accessibility window")
    func screenOCRBindsToFocusedAccessibilityWindow() {
        let focusedFrame = CGRect(x: 500, y: 80, width: 900, height: 700)
        let candidates = [
            ScreenContextCapture.WindowCandidate(
                id: 41,
                frame: CGRect(x: 20, y: 80, width: 900, height: 700),
                title: "Unrelated document"
            ),
            ScreenContextCapture.WindowCandidate(
                id: 42,
                frame: focusedFrame,
                title: "Focused document"
            ),
        ]

        #expect(ScreenContextCapture.focusedWindowID(
            from: candidates,
            focusedFrame: focusedFrame,
            focusedTitle: "Focused document",
            requiresTitleMatch: true
        ) == 42)
        #expect(ScreenContextCapture.focusedWindowID(
            from: candidates,
            focusedFrame: CGRect(x: 1_500, y: 80, width: 900, height: 700),
            focusedTitle: "Missing document"
        ) == nil)

        let ambiguous = [
            ScreenContextCapture.WindowCandidate(id: 51, frame: focusedFrame, title: ""),
            ScreenContextCapture.WindowCandidate(id: 52, frame: focusedFrame, title: ""),
        ]
        #expect(ScreenContextCapture.focusedWindowID(
            from: ambiguous,
            focusedFrame: focusedFrame,
            focusedTitle: ""
        ) == nil)

        let titleDisambiguated = [
            ScreenContextCapture.WindowCandidate(id: 61, frame: focusedFrame, title: "Other document"),
            ScreenContextCapture.WindowCandidate(id: 62, frame: focusedFrame, title: "Focused document"),
        ]
        #expect(ScreenContextCapture.focusedWindowID(
            from: titleDisambiguated,
            focusedFrame: focusedFrame,
            focusedTitle: "focused document"
        ) == 62)

        let frameOnlyCandidate = [
            ScreenContextCapture.WindowCandidate(
                id: 71,
                frame: focusedFrame,
                title: "Private payroll"
            ),
        ]
        #expect(ScreenContextCapture.focusedWindowID(
            from: frameOnlyCandidate,
            focusedFrame: focusedFrame,
            focusedTitle: "Focused document",
            requiresTitleMatch: true
        ) == nil)
        #expect(ScreenContextCapture.focusedWindowID(
            from: frameOnlyCandidate,
            focusedFrame: focusedFrame,
            focusedTitle: "",
            requiresTitleMatch: true
        ) == nil)
        #expect(ScreenContextCapture.focusedWindowID(
            from: frameOnlyCandidate,
            focusedFrame: focusedFrame,
            focusedTitle: "Focused document"
        ) == 71)
    }

    @Test("post processor input caps app context")
    func postProcessorInputCapsAppContext() {
        let prompt = Qwen3PostProcessorConfig.formatInput(
            "hello",
            appContext: String(repeating: "a", count: 20),
            maxAppContextCharacters: 5
        )

        #expect(prompt.contains("<APP-CONTEXT>\naaaaa\n</APP-CONTEXT>"))
        #expect(prompt.contains("<USER-INPUT>\nhello\n</USER-INPUT>"))
    }

    @Test("S1-mini input uses its exact trained control line")
    func s1MiniInputUsesTrainedControlLine() {
        #expect(
            Qwen3PostProcessorConfig.formatS1MiniInput("um send it friday") ==
                "[Styling: semi-formal] [Structure: prose] [Context: general]\num send it friday"
        )
    }

    @Test("hosted cleanup augments custom prompts when app context is present")
    func hostedCleanupAugmentsCustomPromptsWhenAppContextIsPresent() {
        let prompt = TranscriptCleanupClient.systemPromptWithAppContextGuidance(
            "Preserve the user's words.",
            appContext: "App: Notes"
        )

        #expect(prompt.contains("Preserve the user's words."))
        #expect(prompt.contains("<APP-CONTEXT>"))
        #expect(prompt.contains("OCR screen text"))
    }

    @Test("hosted cleanup does not duplicate app context guidance")
    func hostedCleanupDoesNotDuplicateAppContextGuidance() {
        let prompt = TranscriptCleanupClient.systemPromptWithAppContextGuidance(
            PostProcessorOption.defaultSystemPrompt,
            appContext: "App: Notes"
        )

        #expect(prompt == PostProcessorOption.defaultSystemPrompt)
    }

    @Test("unsupported ChatGPT model selections fall back to default")
    func unsupportedChatGPTModelSelectionsFallBackToDefault() throws {
        let json = """
        {
          "chatgpt_model": "chat-latest",
          "post_processor_chatgpt_model": "gpt-5.4-nano"
        }
        """
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

        #expect(config.chatGPTModel.isEmpty)
        #expect(config.postProcessorChatGPTModel.isEmpty)
    }

    @Test("stored GPT-5.5 selections migrate to GPT-5.6 Sol")
    func storedGPT55SelectionsMigrateToSol() throws {
        let json = """
        {
          "computer_use_planner_model": "gpt-5.5",
          "openai_model": "gpt-5.5",
          "chatgpt_model": "gpt-5.5",
          "post_processor_openai_model": "gpt-5.5",
          "post_processor_chatgpt_model": "gpt-5.5"
        }
        """
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

        #expect(config.computerUsePlannerModel == "gpt-5.6-sol")
        #expect(config.openAIModel == "gpt-5.6-sol")
        #expect(config.chatGPTModel == "gpt-5.6-sol")
        #expect(config.postProcessorOpenAIModel == "gpt-5.6-sol")
        #expect(config.postProcessorChatGPTModel == "gpt-5.6-sol")
    }

    @Test("legacy completed onboarding enables meetings when use case is missing")
    func legacyCompletedOnboardingEnablesMeetingsWhenUseCaseMissing() throws {
        let json = """
        {
          "has_completed_onboarding": true,
          "stt_backend": "fluidaudio",
          "stt_model": "FluidInference/parakeet-tdt-0.6b-v3-coreml"
        }
        """

        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

        #expect(config.hasCompletedOnboarding)
        #expect(config.resolvedOnboardingUseCase == .dictationAndMeetings)
        #expect(config.resolvedOnboardingUseCase.includesMeetings)
    }

    @Test("legacy completed onboarding enables meetings when use case is malformed")
    func legacyCompletedOnboardingEnablesMeetingsWhenUseCaseMalformed() throws {
        let jsonCases = [
            """
            {
              "has_completed_onboarding": true,
              "onboarding_use_case": null
            }
            """,
            """
            {
              "has_completed_onboarding": true,
              "onboarding_use_case": 7
            }
            """,
            """
            {
              "has_completed_onboarding": true,
              "onboarding_use_case": "future-meeting-mode"
            }
            """
        ]

        for json in jsonCases {
            let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

            #expect(config.hasCompletedOnboarding)
            #expect(config.resolvedOnboardingUseCase == .dictationAndMeetings)
            #expect(config.resolvedOnboardingUseCase.includesMeetings)
        }
    }

    @Test("incomplete onboarding defaults malformed use case to dictation")
    func incompleteOnboardingDefaultsMalformedUseCaseToDictation() throws {
        let jsonCases = [
            """
            {
              "has_completed_onboarding": false
            }
            """,
            """
            {
              "has_completed_onboarding": false,
              "onboarding_use_case": null
            }
            """,
            """
            {
              "has_completed_onboarding": false,
              "onboarding_use_case": "future-meeting-mode"
            }
            """
        ]

        for json in jsonCases {
            let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

            #expect(!config.hasCompletedOnboarding)
            #expect(config.resolvedOnboardingUseCase == .dictation)
            #expect(!config.resolvedOnboardingUseCase.includesMeetings)
        }
    }

    @Test("explicit completed dictation-only onboarding remains dictation-only")
    func explicitCompletedDictationOnlyOnboardingRemainsDictationOnly() throws {
        let json = """
        {
          "has_completed_onboarding": true,
          "onboarding_use_case": "dictation"
        }
        """

        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

        #expect(config.hasCompletedOnboarding)
        #expect(config.resolvedOnboardingUseCase == .dictation)
        #expect(!config.resolvedOnboardingUseCase.includesMeetings)
    }

    @Test("computer use default avoids existing right command dictation hotkey")
    func computerUseDefaultAvoidsExistingRightCommandDictationHotkey() throws {
        let json = """
        {
          "dictation_hotkey": {
            "keyCode": 54,
            "label": "Right Cmd"
          }
        }
        """

        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

        #expect(config.dictationHotkey == HotkeyConfig(keyCode: 54, label: "Right Cmd"))
        #expect(config.computerUseHotkey == .unassigned)
        #expect(config.enableComputerUseHotkey == false)
    }

    @Test("legacy computer use hotkey enabled config is disabled once")
    func legacyComputerUseHotkeyEnabledConfigIsDisabledOnce() throws {
        let json = """
        {
          "enable_computer_use_hotkey": true,
          "enable_computer_use_planner": true
        }
        """

        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

        #expect(config.enableComputerUseHotkey == false)
        #expect(config.computerUseHotkeyDefaultDisabledMigrationApplied == true)
        #expect(config.enableComputerUsePlanner == true)
    }

    @Test("computer use hotkey remains enabled after migration is applied")
    func computerUseHotkeyRemainsEnabledAfterMigrationIsApplied() throws {
        let json = """
        {
          "enable_computer_use_hotkey": true,
          "computer_use_hotkey_default_disabled_migration_applied": true
        }
        """

        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

        #expect(config.enableComputerUseHotkey == true)
        #expect(config.computerUseHotkeyDefaultDisabledMigrationApplied == true)
    }

    @Test("unsupported onboarding use case falls back to dictation")
    func unsupportedOnboardingUseCaseFallsBackToDictation() throws {
        let json = """
        {
          "onboarding_use_case": "unknown"
        }
        """

        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

        #expect(config.resolvedOnboardingUseCase == .dictation)
    }

    @Test("voice notes use push-to-talk without paste dictation")
    func voiceNotesUsePushToTalkWithoutPasteDictation() {
        #expect(OnboardingUseCase.voiceNotes.includesVoiceNotes)
        #expect(OnboardingUseCase.voiceNotes.includesPushToTalk)
        #expect(!OnboardingUseCase.voiceNotes.includesDictation)
        #expect(!OnboardingUseCase.voiceNotes.includesMeetings)
    }

    @Test("voice notes escape hatch is available for every dictation selection")
    func voiceNotesEscapeHatchPreservesOtherCapabilities() {
        #expect(OnboardingUseCase.dictation.canSwitchToVoiceNotesOnly)
        #expect(OnboardingUseCase.dictationAndMeetings.canSwitchToVoiceNotesOnly)
        #expect(!OnboardingUseCase.meetings.canSwitchToVoiceNotesOnly)
        #expect(!OnboardingUseCase.voiceNotes.canSwitchToVoiceNotesOnly)
        #expect(OnboardingUseCase.dictationAndMeetings.replacingDictationWithVoiceNotes == .voiceNotesAndMeetings)
    }

    @Test("onboarding use cases preserve the union of selected capabilities")
    func onboardingUseCaseCapabilityUnion() {
        let voiceAndMeetings = OnboardingUseCase.voiceNotes.toggling(.meetings)
        #expect(voiceAndMeetings == .voiceNotesAndMeetings)
        #expect(voiceAndMeetings.includesVoiceNotes)
        #expect(!voiceAndMeetings.includesDictation)
        #expect(voiceAndMeetings.includesMeetings)

        let legacy = voiceAndMeetings.toggling(.dictation)
        #expect(legacy == OnboardingUseCase.resolved("everything"))
        #expect(!legacy.includesTimeTurner)
        let everything = legacy.toggling(.timeTurner)
        #expect(everything == .everything)
        #expect(everything.capabilities == OnboardingUseCase.allCapabilities)

        #expect(legacy.toggling(.voiceNotes) == .dictationAndMeetings)
        #expect(OnboardingUseCase.dictation.toggling(.dictation) == .dictation)
    }

    @Test("legacy Push to Talk state migrates from the onboarding use case")
    func legacyPushToTalkStateMigratesFromOnboardingUseCase() throws {
        let meetings = try JSONDecoder().decode(
            AppConfig.self,
            from: Data(#"{"has_completed_onboarding":true,"onboarding_use_case":"meetings"}"#.utf8)
        )
        let dictation = try JSONDecoder().decode(
            AppConfig.self,
            from: Data(#"{"has_completed_onboarding":true,"onboarding_use_case":"dictation"}"#.utf8)
        )

        #expect(!meetings.enablePushToTalk)
        #expect(dictation.enablePushToTalk)
    }

    @Test("explicit Push to Talk state is independent from onboarding intent")
    func explicitPushToTalkStateIsIndependentFromOnboardingIntent() throws {
        let config = try JSONDecoder().decode(
            AppConfig.self,
            from: Data(
                #"{"has_completed_onboarding":true,"onboarding_use_case":"meetings","enable_push_to_talk":true}"#.utf8
            )
        )

        #expect(config.resolvedOnboardingUseCase == .meetings)
        #expect(config.enablePushToTalk)
    }

    @Test("scheduled meeting notifications inherit legacy detection opt-out")
    func scheduledMeetingNotificationsInheritLegacyDetectionOptOut() throws {
        let json = """
        {
          "show_meeting_detection_notification": false
        }
        """
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

        #expect(config.showScheduledMeetingNotifications == false)
        #expect(config.showMeetingDetectionNotification == false)
    }

    @Test("explicit scheduled meeting notification setting overrides legacy detection setting")
    func explicitScheduledMeetingNotificationSettingOverridesLegacyDetectionSetting() throws {
        let json = """
        {
          "show_scheduled_meeting_notifications": true,
          "show_meeting_detection_notification": false
        }
        """
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

        #expect(config.showScheduledMeetingNotifications == true)
        #expect(config.showMeetingDetectionNotification == false)
    }

    @Test("unsupported cohere language falls back to auto")
    func unsupportedCohereLanguageFallsBackToAuto() throws {
        let json = """
        {
          "cohere_language": "xx"
        }
        """
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

        #expect(config.cohereLanguage == CohereTranscribeLanguage.auto.rawValue)
        #expect(config.resolvedCohereLanguage == .auto)
    }

    @Test("cohere language codes are normalized case-insensitively")
    func cohereLanguageCodesNormalizeCaseInsensitively() throws {
        let json = """
        {
          "cohere_language": " Fr "
        }
        """
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

        #expect(config.cohereLanguage == CohereTranscribeLanguage.french.rawValue)
        #expect(config.resolvedCohereLanguage == .french)
    }

    @Test("meeting transcription falls back to dictation model when missing")
    func meetingTranscriptionFallsBackToDictationModel() throws {
        let json = """
        {
          "stt_backend": "whisper",
          "stt_model": "ggml-medium.en"
        }
        """
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

        #expect(config.meetingTranscriptionBackend == "whisper")
        #expect(config.meetingTranscriptionModel == "ggml-medium.en")
    }

    @Test("English-only Whisper selections keep their exact model identities")
    func englishOnlyWhisperSelectionsKeepExactModels() throws {
        let json = """
        {
          "stt_backend": "whisper",
          "stt_model": "tiny.en",
          "meeting_transcription_backend": "whisper",
          "meeting_transcription_model": "small.en",
          "whisper_model": "medium.en"
        }
        """
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

        #expect(config.sttModel == BackendOption.whisperTinyEnglish.model)
        #expect(config.meetingTranscriptionModel == BackendOption.whisperSmallEnglish.model)
        #expect(config.whisperModel == BackendOption.whisperMediumEnglish.model)
    }

    @Test("indicator anchor falls back to custom when legacy origin exists")
    func indicatorAnchorFallsBackToCustomForLegacyOrigin() throws {
        let json = """
        {
          "indicator_origin": [640, 320]
        }
        """
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))

        #expect(config.indicatorAnchor == .custom)
        #expect(config.indicatorOrigin?.x == 640)
        #expect(config.indicatorOrigin?.y == 320)
    }

    @Test("custom words decode missing threshold with default")
    func customWordsDecodeMissingThresholdWithDefault() throws {
        let json = """
        {
          "custom_words": [
            {
              "id": "67A2A4E9-E707-4A65-B690-124AFA4F0C18",
              "word": "muesli",
              "replacement": "Muesli"
            }
          ]
        }
        """
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(config.customWords.count == 1)
        #expect(config.customWords[0].matchingThreshold == 0.85)
    }

    @Test("custom words clamp thresholds into the supported UI range")
    func customWordsClampThresholdsIntoSupportedRange() throws {
        let json = """
        {
          "custom_words": [
            {
              "word": "aggressive",
              "matching_threshold": 0.1
            },
            {
              "word": "strict",
              "matching_threshold": 1.4
            }
          ]
        }
        """
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(config.customWords.count == 2)
        #expect(config.customWords[0].matchingThreshold == 0.70)
        #expect(config.customWords[1].matchingThreshold == 0.95)
    }

    @Test("custom templates decode missing icon with fallback")
    func customTemplateMissingIconUsesFallback() throws {
        let json = """
        {
          "custom_meeting_templates": [
            {
              "id": "tmpl_123",
              "name": "Customer Follow-Up",
              "prompt": "## Summary"
            }
          ]
        }
        """
        let data = json.data(using: .utf8)!
        let config = try JSONDecoder().decode(AppConfig.self, from: data)

        #expect(config.customMeetingTemplates.count == 1)
        #expect(config.customMeetingTemplates.first?.icon == MeetingTemplates.customIconFallback)
    }

    @Test("custom templates normalize invalid icons")
    func customTemplateInvalidIconUsesFallback() {
        let template = CustomMeetingTemplate(
            id: "tmpl_invalid",
            name: "Test",
            prompt: "Prompt",
            icon: "invalid.icon"
        )

        #expect(template.icon == MeetingTemplates.customIconFallback)
        #expect(MeetingTemplates.customDefinition(from: template).icon == MeetingTemplates.customIconFallback)
    }
}

@Suite("HotkeyMonitor")
struct HotkeyMonitorTests {

    @Test("a bare Escape with no hotkey press or session is offered to the owner, once")
    @MainActor
    func escapeWithoutSessionIsOffered() throws {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor()
        monitor.targetKeyCode = 61
        var offered = 0
        var cancels = 0
        monitor.onEscapeWithoutSession = { offered += 1 }
        monitor.onCancel = { cancels += 1 }
        func escape(_ flags: NSEvent.ModifierFlags = [], isRepeat: Bool = false) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: 0, context: nil, characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}", isARepeat: isRepeat, keyCode: 53))
            _ = monitor.handleEventForTests(event)
        }
        try escape()
        #expect(offered == 1)
        try escape([.command])
        try escape([.function])
        try escape(isRepeat: true)
        #expect(offered == 1, "Only a bare, fresh Escape: no ⌘, no Fn, no repeat")
        try escape([.capsLock])
        #expect(offered == 2, "Caps Lock is incidental")
        // While the hotkey holds a press, Escape is the hotkey's own cancel.
        monitor.handleFlagsChanged(keyCode: 61, flags: .option)
        scheduler.advance(by: 0.3)
        try escape()
        #expect(offered == 2)
        #expect(cancels == 1)
    }

    @Test("modifier changes do not inspect key-repeat state")
    func flagsChangedEventDoesNotReadRepeatState() throws {
        let monitor = HotkeyMonitor()
        monitor.feedbackReleaseToggle = true
        monitor.configure(.feedbackCaptureDefault)
        let event = try #require(NSEvent.keyEvent(with: .flagsChanged, location: .zero,
            modifierFlags: .option, timestamp: 0, windowNumber: 0, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 58))
        var starts = 0
        monitor.onToggleStart = { starts += 1 }

        #expect(!monitor.handleEventForTests(event))
        #expect(starts == 0)
    }

    @Test("a standalone F20 press toggles dictation and its release cannot retrigger")
    func standaloneFunctionKeyToggle() {
        let monitor = HotkeyMonitor()
        monitor.combinationActivation = .toggle
        monitor.combinationToggleRequiresHold = false
        monitor.configure(.combination(modifiers: [], keyCode: 90))
        var starts = 0
        var stops = 0
        monitor.onToggleStart = { starts += 1 }
        monitor.onToggleStop = { stops += 1 }

        monitor.handleCombinationForTests(type: .keyDown, keyCode: 90, flags: [], isRepeat: false)
        #expect(starts == 1)
        #expect(monitor.isToggleRecording)
        monitor.handleCombinationForTests(type: .keyUp, keyCode: 90, flags: [])

        monitor.handleCombinationForTests(type: .keyDown, keyCode: 90, flags: [], isRepeat: false)
        #expect(stops == 1)
        #expect(!monitor.isToggleRecording)
        monitor.handleCombinationForTests(type: .keyUp, keyCode: 90, flags: [])
        #expect(starts == 1 && stops == 1)
    }

    @Test("feedback starts only after every chord key releases in either Carbon/event order")
    func feedbackReleaseOrder() {
        for carbon in [false, true] {
            for keyFirst in [false, true] {
                var now = Date(timeIntervalSinceReferenceDate: 0)
                let monitor = HotkeyMonitor(now: { now })
                monitor.feedbackReleaseToggle = true
                monitor.configure(.feedbackCaptureDefault)
                var starts = 0, stops = 0
                monitor.onToggleStart = { starts += 1 }
                monitor.onToggleStop = { stops += 1 }
                if !carbon {
                    #expect(!monitor.handleCombinationForTests(type: .flagsChanged, keyCode: 55, flags: .command), "Unowned modifier changes must pass through the local fallback")
                }
                func press() {
                    if carbon { monitor.handleRegisteredHotKeyPressForTests() }
                    else { monitor.handleCombinationForTests(type: .keyDown, keyCode: 1, flags: [.option, .shift]) }
                }
                press(); press()
                #expect(starts == 0)
                if keyFirst {
                    if carbon { monitor.handleRegisteredHotKeyReleaseForTests(flags: [.option, .shift]) }
                    else { monitor.handleCombinationForTests(type: .keyUp, keyCode: 1, flags: [.option, .shift]) }
                    #expect(starts == 0)
                    monitor.handleCombinationForTests(type: .flagsChanged, keyCode: 58, flags: .shift)
                    #expect(starts == 0)
                    monitor.handleCombinationForTests(type: .flagsChanged, keyCode: 56, flags: [])
                } else {
                    if carbon { monitor.handleRegisteredHotKeyReleaseForTests(flags: .shift, keyStillDown: true) }
                    monitor.handleCombinationForTests(type: .flagsChanged, keyCode: 58, flags: .shift)
                    monitor.handleCombinationForTests(type: .flagsChanged, keyCode: 56, flags: [])
                    #expect(starts == 0)
                    monitor.handleCombinationForTests(type: .keyUp, keyCode: 1, flags: [])
                }
                #expect(starts == 1 && monitor.isToggleRecording)
                monitor.handleCombinationForTests(type: .keyDown, keyCode: 53, flags: [])
                #expect(monitor.isToggleRecording)
                now = now.addingTimeInterval(0.399)
                press()
                monitor.handleCombinationForTests(type: .keyUp, keyCode: 1, flags: [])
                #expect(stops == 0)
                now = Date(timeIntervalSinceReferenceDate: 0.4)
                press()
                #expect(stops == 1 && !monitor.isToggleRecording)
                monitor.handleCombinationForTests(type: .keyUp, keyCode: 1, flags: [])
                #expect(starts == 1) // stopping release cannot restart
                if !carbon { #expect(!monitor.handleCombinationForTests(type: .flagsChanged, keyCode: 55, flags: [])) }
            }
        }
    }
    @Test("feedback rejects repeats and resets synchronously after failed admission")
    func feedbackAdmissionReset() {
        let monitor = HotkeyMonitor()
        monitor.feedbackReleaseToggle = true; monitor.configure(.feedbackCaptureDefault)
        var starts = 0
        monitor.onToggleStart = { starts += 1; monitor.cancelToggleMode() }
        for _ in 0..<2 {
            monitor.handleCombinationForTests(type: .keyDown, keyCode: 1, flags: [.option, .shift], isRepeat: true)
            monitor.handleCombinationForTests(type: .keyUp, keyCode: 1, flags: [])
            #expect(!monitor.isToggleRecording)
            monitor.handleCombinationForTests(type: .keyDown, keyCode: 1, flags: [.option, .shift])
            monitor.handleCombinationForTests(type: .keyUp, keyCode: 1, flags: [])
            #expect(!monitor.isToggleRecording)
        }
        #expect(starts == 2)
    }
    @Test("Follow-ups started by the button submit on the next hotkey press", arguments: [false, true])
    @MainActor
    func conversationalToggle(combination: Bool) {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor()
        monitor.doubleTapEnabled = false
        monitor.combinationActivation = .pushToTalk
        monitor.combinationModifiers = [.command, .shift]
        monitor.combinationKeyCode = 15
        var events: [String] = []
        monitor.onToggleStart = { events.append("start") }
        monitor.onToggleStop = { events.append("submit") }
        monitor.onPrepare = { events.append("unexpected prepare") }
        monitor.onStart = { events.append("unexpected hold") }
        monitor.onStop = { events.append("unexpected release") }
        monitor.onCancel = { events.append("unexpected cancel") }
        func press(_ down: Bool) {
            if combination {
                monitor.handleCombinationForTests(type: down ? .keyDown : .keyUp,
                    keyCode: 15, flags: [.command, .shift])
            } else {
                monitor.handleFlagsChanged(keyCode: 55, flags: down ? .command : [])
            }
        }
        monitor.startToggleMode()
        #expect(monitor.isToggleRecording)
        monitor.startToggleMode() // Repeated UI clicks cannot start another take.
        scheduler.advance(by: 1)
        #expect(events == ["start"])
        press(true)
        press(false)
        scheduler.advance(by: 1)
        #expect(!monitor.isToggleRecording)
        #expect(events == ["start", "submit"])
        #expect(!monitor.hasPendingOrActiveSession)
    }

    @Test("Quill hotkey holds submit on release across repeated conversation turns", arguments: [false, true])
    @MainActor
    func conversationalHoldAndRelease(combination: Bool) {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor()
        monitor.targetKeyCode = 63 // Fn
        monitor.doubleTapEnabled = true
        monitor.combinationActivation = .pushToTalk
        monitor.combinationModifiers = [.command, .shift]
        monitor.combinationKeyCode = 15
        var events: [String] = []
        monitor.onPrepare = { events.append("prepare") }
        monitor.onStart = { events.append("start") }
        monitor.onStop = { events.append("submit") }
        monitor.onToggleStart = { events.append("unexpected toggle") }
        monitor.onCancel = { events.append("unexpected cancel") }
        for _ in 0..<2 {
            if combination {
                monitor.handleCombinationForTests(type: .keyDown, keyCode: 15, flags: [.command, .shift])
            } else {
                monitor.handleFlagsChanged(keyCode: 63, flags: .function)
            }
            scheduler.advance(by: 0.30)
            #expect(!monitor.isToggleRecording)
            if combination {
                monitor.handleCombinationForTests(type: .keyUp, keyCode: 15, flags: [.command, .shift])
            } else {
                monitor.handleFlagsChanged(keyCode: 63, flags: [])
            }
            #expect(!monitor.hasPendingOrActiveSession)
            scheduler.advance(by: 1)
        }
        #expect(events == ["prepare", "start", "submit", "prepare", "start", "submit"])
    }

    final class ManualHotkeyScheduler {
        private struct ScheduledItem {
            let deadline: TimeInterval
            let order: Int
            let item: DispatchWorkItem
        }

        private static let referenceDate = Date(timeIntervalSinceReferenceDate: 0)

        private var now: TimeInterval = 0
        private var nextOrder = 0
        private var scheduled: [ScheduledItem] = []
        /// The system-wide key, click and scroll counts the monitor reads, in
        /// `HotkeyMonitor.shortTapInterruptions` order. Tests bump them.
        var inputEventCounts = [UInt32](repeating: 0, count: HotkeyMonitor.shortTapInterruptions.count)

        func countInput(_ type: CGEventType) {
            guard let index = HotkeyMonitor.shortTapInterruptions.firstIndex(of: type) else { return }
            inputEventCounts[index] &+= 1
        }

        func schedule(after delay: TimeInterval, item: DispatchWorkItem) {
            scheduled.append(ScheduledItem(deadline: now + delay, order: nextOrder, item: item))
            nextOrder += 1
        }

        func currentDate() -> Date {
            Date(timeInterval: now, since: Self.referenceDate)
        }

        func advance(by interval: TimeInterval) {
            now += interval
            while let next = scheduled
                .filter({ $0.deadline <= now })
                .min(by: { lhs, rhs in
                    lhs.deadline == rhs.deadline ? lhs.order < rhs.order : lhs.deadline < rhs.deadline
                }) {
                scheduled.removeAll { $0.order == next.order }
                if !next.item.isCancelled {
                    next.item.perform()
                }
            }
        }

        func makeMonitor(
            prepareDelay: TimeInterval = 0.15,
            startDelay: TimeInterval = 0.25,
            doubleTapWindow: TimeInterval = 0.35
        ) -> HotkeyMonitor {
            HotkeyMonitor(
                prepareDelay: prepareDelay,
                startDelay: startDelay,
                doubleTapWindow: doubleTapWindow,
                scheduleAfter: { self.schedule(after: $0, item: $1) },
                now: currentDate,
                inputEventCounts: { self.inputEventCounts }
            )
        }
    }

    @Test("Paired feedback and bare Option monitors arbitrate modifier order without changing bare holds")
    func pairedFeedbackAndBareModifierAdmission() {
        for option: UInt16 in [58, 61] {
            for shiftFirst in [false, true] {
                for delay in [0.05, 0.30] {
                    let scheduler = ManualHotkeyScheduler()
                    let bare = scheduler.makeMonitor(); bare.configure(keyCode: 61)
                    let feedback = scheduler.makeMonitor()
                    feedback.feedbackReleaseToggle = true; feedback.configure(.feedbackCaptureDefault)
                    var bareStarts = 0, feedbackStarts = 0, feedbackStops = 0
                    bare.onStart = { bareStarts += 1 }
                    feedback.onToggleStart = { feedbackStarts += 1 }
                    feedback.onToggleStop = { feedbackStops += 1 }
                    func flags(_ key: UInt16, _ modifiers: NSEvent.ModifierFlags) {
                        bare.handleFlagsChanged(keyCode: key, flags: modifiers.union(.capsLock))
                        feedback.handleCombinationForTests(type: .flagsChanged, keyCode: key, flags: modifiers.union(.capsLock))
                    }
                    flags(shiftFirst ? 56 : option, shiftFirst ? .shift : .option)
                    scheduler.advance(by: delay)
                    flags(shiftFirst ? option : 56, [.option, .shift])
                    scheduler.advance(by: 0.30) // Exceed the bare hold timer before S.
                    let expectedBare = option == 61 && !shiftFirst && delay > 0.25 ? 1 : 0
                    #expect(bareStarts == expectedBare, "Shift-first must not admit bare dictation; a genuine bare hold still starts")
                    bare.handleKeyDown(keyCode: 1)
                    feedback.handleCombinationForTests(type: .keyDown, keyCode: 1, flags: [.option, .shift])
                    feedback.handleCombinationForTests(type: .keyUp, keyCode: 1, flags: [.option, .shift])
                    #expect(feedbackStarts == 0)
                    flags(option, .shift); flags(56, [])
                    #expect(feedbackStarts == 1)
                    scheduler.advance(by: 0.4)
                    feedback.handleCombinationForTests(type: .keyDown, keyCode: 1, flags: [.option, .shift])
                    #expect(feedbackStops == 1)
                    feedback.handleCombinationForTests(type: .keyUp, keyCode: 1, flags: [])
                    #expect(feedbackStarts == 1)
                }
            }
        }

        let scheduler = ManualHotkeyScheduler()
        let bare = scheduler.makeMonitor(); bare.configure(keyCode: 61)
        var arms = 0, cancels = 0, toggles = 0, stops = 0
        bare.onArm = { arms += 1 }; bare.onCancel = { cancels += 1 }
        bare.onToggleStart = { toggles += 1 }; bare.onToggleStop = { stops += 1 }
        bare.handleFlagsChanged(keyCode: 61, flags: .option)
        bare.handleFlagsChanged(keyCode: 61, flags: []) // Cleanup owed by this first tap.
        bare.handleFlagsChanged(keyCode: 56, flags: .shift)
        bare.handleFlagsChanged(keyCode: 61, flags: [.option, .shift])
        bare.handleFlagsChanged(keyCode: 61, flags: .shift)
        bare.handleFlagsChanged(keyCode: 56, flags: [])
        #expect(arms == 1 && cancels == 1 && toggles == 0, "Rejected presses must preserve cleanup without completing a double-tap")
        bare.handleFlagsChanged(keyCode: 61, flags: [.option, .capsLock])
        #expect(arms == 2 && toggles == 0, "Rejected presses must not seed the next double-tap; Caps Lock is incidental")
        bare.handleFlagsChanged(keyCode: 61, flags: .capsLock)
        bare.handleFlagsChanged(keyCode: 61, flags: [.option, .capsLock])
        #expect(toggles == 1)
        bare.handleFlagsChanged(keyCode: 61, flags: .capsLock)
        bare.handleFlagsChanged(keyCode: 56, flags: [.shift, .capsLock])
        bare.handleFlagsChanged(keyCode: 61, flags: [.option, .shift, .capsLock])
        #expect(stops == 1, "Stopping an active toggle precedes fresh admission checks")
        bare.cancelCurrentSession(); scheduler.advance(by: 1)
        #expect(!bare.hasPendingOrActiveSession)
    }

    @Test("external cancellation invalidates armed, prepared and active holds", arguments: [0.0, 0.20, 0.30])
    @MainActor
    func externalCancellationResetsHold(elapsed: Double) {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor()
        var events: [String] = []
        monitor.onPrepare = { events.append("prepare") }
        monitor.onStart = { events.append("start") }
        monitor.onStop = { events.append("stop") }
        monitor.onCancel = { events.append("cancel") }
        monitor.onToggleStart = { events.append("toggle") }
        monitor.handleFlagsChanged(keyCode: 55, flags: .command)
        scheduler.advance(by: elapsed)
        monitor.cancelCurrentSession()
        monitor.cancelCurrentSession() // Idempotent, with no duplicate callbacks.
        let cancelledEvents = events
        scheduler.advance(by: 1)
        monitor.handleFlagsChanged(keyCode: 55, flags: [])
        scheduler.advance(by: 1)
        #expect(events == cancelledEvents)

        // A new press remains usable and cannot inherit double-tap history.
        monitor.handleFlagsChanged(keyCode: 55, flags: .command)
        scheduler.advance(by: 0.30)
        monitor.handleFlagsChanged(keyCode: 55, flags: [])
        #expect(Array(events.dropFirst(cancelledEvents.count)) == ["prepare", "start", "stop"])
    }

    @Test("external cancellation resets pending and active combinations", arguments: [false, true], [0.0, 0.20, 0.30])
    @MainActor
    func externalCancellationResetsCombination(toggle: Bool, elapsed: Double) {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor()
        monitor.combinationModifiers = [.command, .shift]
        monitor.combinationKeyCode = 15
        monitor.combinationActivation = toggle ? .toggle : .pushToTalk
        var events: [String] = []
        monitor.onPrepare = { events.append("prepare") }
        monitor.onStart = { events.append("start") }
        monitor.onStop = { events.append("stop") }
        monitor.onCancel = { events.append("cancel") }
        monitor.onToggleStart = { events.append("toggleStart") }
        monitor.onToggleStop = { events.append("toggleStop") }
        monitor.handleCombinationForTests(type: .keyDown, keyCode: 15, flags: [.command, .shift])
        scheduler.advance(by: elapsed)
        monitor.cancelCurrentSession()
        let cancelledEvents = events
        scheduler.advance(by: 1)
        monitor.handleCombinationForTests(type: .keyUp, keyCode: 15, flags: [.command, .shift])
        #expect(events == cancelledEvents)
        #expect(!monitor.isToggleRecording)
        monitor.handleCombinationForTests(type: .keyDown, keyCode: 15, flags: [.command, .shift])
        scheduler.advance(by: 0.30)
        #expect(events.count > cancelledEvents.count)
        monitor.cancelCurrentSession()
    }

    @Test("cancelling preparation prevents start even inside the start callback")
    @MainActor
    func preparationCanCancelReentrantly() {
        let scheduler = ManualHotkeyScheduler()
        // Make start execute before the separate prepare item, exercising its
        // synchronous onPrepare call rather than relying on timer cancellation.
        let monitor = scheduler.makeMonitor(prepareDelay: 0.5, startDelay: 0.25)
        monitor.doubleTapEnabled = false
        var starts = 0
        monitor.onPrepare = { monitor.cancelCurrentSession() }
        monitor.onStart = { starts += 1 }
        monitor.handleFlagsChanged(keyCode: 55, flags: .command)
        scheduler.advance(by: 1)
        monitor.handleFlagsChanged(keyCode: 55, flags: [])
        #expect(starts == 0)
    }

    @Test("cancellation clears short-tap history and deferred cancellation")
    @MainActor
    func cancellationClearsDoubleTapHistory() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor()
        var toggles = 0
        var cancels = 0
        monitor.onToggleStart = { toggles += 1 }
        monitor.onCancel = { cancels += 1 }
        monitor.handleFlagsChanged(keyCode: 55, flags: .command)
        monitor.handleFlagsChanged(keyCode: 55, flags: [])
        monitor.cancelCurrentSession()
        monitor.handleFlagsChanged(keyCode: 55, flags: .command)
        #expect(toggles == 0)
        monitor.cancelCurrentSession()
        scheduler.advance(by: 1)
        #expect(cancels == 0)
    }

    @Test("external cancellation resets active double-tap without stop callback")
    @MainActor
    func externalCancellationResetsDoubleTap() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor()
        var stops = 0
        monitor.onToggleStop = { stops += 1 }
        monitor.handleFlagsChanged(keyCode: 55, flags: .command)
        monitor.handleFlagsChanged(keyCode: 55, flags: [])
        monitor.handleFlagsChanged(keyCode: 55, flags: .command)
        #expect(monitor.isToggleRecording)
        monitor.cancelCurrentSession()
        monitor.handleFlagsChanged(keyCode: 55, flags: [])
        scheduler.advance(by: 1)
        #expect(!monitor.isToggleRecording)
        #expect(stops == 0)
    }

    @Test("cancellation inside arming schedules no further work")
    @MainActor
    func armingCanCancelReentrantly() {
        var scheduled = 0
        let monitor = HotkeyMonitor(scheduleAfter: { _, _ in scheduled += 1 })
        monitor.onArm = { monitor.cancelCurrentSession() }
        monitor.handleFlagsChanged(keyCode: 55, flags: .command)
        #expect(scheduled == 0)
        monitor.handleFlagsChanged(keyCode: 55, flags: [])
        #expect(scheduled == 0)
    }

    @Test("escape still cancels active hold dictation immediately")
    func escapeCancelsActiveHoldDictation() async throws {
        let monitor = HotkeyMonitor(
            prepareDelay: 0.01,
            startDelay: 0.02,
            doubleTapWindow: 0.03
        )
        var cancelCount = 0
        monitor.onCancel = {
            cancelCount += 1
        }

        monitor.setHoldRecordingActiveForTests()
        monitor.handleKeyDown(keyCode: 53)

        #expect(cancelCount == 1)
    }

    @Test("local monitor skips fresh hotkey starts while editing text")
    @MainActor
    func localMonitorSkipsFreshHotkeyStartsWhileEditingText() async throws {
        let monitor = HotkeyMonitor()
        let textView = NSTextView()

        #expect(
            monitor.shouldHandleLocalEventForTests(
                type: .flagsChanged,
                keyCode: 55,
                firstResponder: textView
            ) == false
        )
    }

    @Test("dictation can start and stop with an own-app text editor focused")
    @MainActor
    func dictationStartsWhileEditingOwnText() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(prepareDelay: 0.02, startDelay: 0.05)
        monitor.allowsStartsWhileEditingText = true
        monitor.configure(keyCode: 63)
        monitor.doubleTapEnabled = false // Test the hold lifecycle without the double-tap guard delay.
        let editor = NSTextView()
        var events: [String] = []
        monitor.onPrepare = { events.append("prepare") }
        monitor.onStart = { events.append("start") }
        monitor.onStop = { events.append("stop") }

        let acceptsStart = monitor.shouldHandleLocalEventForTests(
            type: .flagsChanged, keyCode: 63, firstResponder: editor
        )
        #expect(acceptsStart)
        if acceptsStart { monitor.handleFlagsChanged(keyCode: 63, flags: .function) }
        scheduler.advance(by: 0.06)
        let acceptsRelease = monitor.shouldHandleLocalEventForTests(
            type: .flagsChanged, keyCode: 63, firstResponder: editor
        )
        #expect(acceptsRelease)
        if acceptsRelease { monitor.handleFlagsChanged(keyCode: 63, flags: []) }
        #expect(events == ["prepare", "start", "stop"])
        #expect(monitor.shouldHandleLocalEventForTests(
            type: .flagsChanged, keyCode: 63, firstResponder: NSTextField()
        ))
    }

    @Test("dictation combination fallback starts in an own-app editor")
    @MainActor
    func dictationCombinationFallbackStartsWhileEditing() {
        let monitor = HotkeyMonitor()
        monitor.allowsStartsWhileEditingText = true
        monitor.configure(.combination(modifiers: [.control, .option], keyCode: 49))
        monitor.combinationToggleRequiresHold = false
        let editor = NSTextView()
        var events: [String] = []
        monitor.onToggleStart = { events.append("start") }
        monitor.onToggleStop = { events.append("stop") }
        for _ in 0..<2 {
            // The event-monitor fallback used when Carbon registration fails
            // must reach the same combination state machine from our own fields.
            let acceptsPress = monitor.shouldHandleLocalEventForTests(
                type: .keyDown, keyCode: 49, firstResponder: editor
            )
            #expect(acceptsPress)
            if acceptsPress {
                #expect(monitor.handleCombinationForTests(
                    type: .keyDown, keyCode: 49, flags: [.control, .option]
                ))
            }
            #expect(monitor.shouldHandleLocalEventForTests(
                type: .keyUp, keyCode: 49, firstResponder: editor
            ))
            #expect(monitor.handleCombinationForTests(
                type: .keyUp, keyCode: 49, flags: [.control, .option]
            ))
        }
        #expect(events == ["start", "stop"])
        #expect(!monitor.hasPendingOrActiveSession)
    }

    @Test("ordinary editing shortcuts still cancel an armed dictation start")
    @MainActor
    func editingShortcutDoesNotStartDictation() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(prepareDelay: 0.02, startDelay: 0.05)
        monitor.allowsStartsWhileEditingText = true
        monitor.configure(keyCode: 55)
        monitor.doubleTapEnabled = false
        var starts = 0
        monitor.onStart = { starts += 1 }
        monitor.handleFlagsChanged(keyCode: 55, flags: .command)
        monitor.handleKeyDown(keyCode: 8) // Cmd+C still belongs to the text editor.
        scheduler.advance(by: 0.1)
        monitor.handleFlagsChanged(keyCode: 55, flags: [])
        #expect(starts == 0)
    }

    @Test("local monitor preserves key-up cleanup after hotkey session is armed")
    @MainActor
    func localMonitorPreservesKeyUpCleanupAfterHotkeySessionIsArmed() async throws {
        let monitor = HotkeyMonitor()
        let textView = NSTextView()
        var stopCount = 0
        monitor.onStop = {
            stopCount += 1
        }

        monitor.setHoldRecordingActiveForTests()

        #expect(
            monitor.shouldHandleLocalEventForTests(
                type: .flagsChanged,
                keyCode: 55,
                firstResponder: textView
            ) == true
        )

        monitor.handleFlagsChanged(keyCode: 55, flags: [])

        #expect(stopCount == 1)
    }

    @Test("local monitor still lets escape cancel active hold dictation while editing text")
    @MainActor
    func localMonitorLetsEscapeCancelActiveHoldDictationWhileEditingText() async throws {
        let monitor = HotkeyMonitor()
        let textView = NSTextView()

        monitor.setHoldRecordingActiveForTests()

        #expect(
            monitor.shouldHandleLocalEventForTests(
                type: .keyDown,
                keyCode: 53,
                firstResponder: textView
            ) == true
        )
    }

    @Test("trigger threshold derives prepare and start delays")
    func triggerThresholdTiming() {
        #expect(HotkeyTriggerTiming.clampedMilliseconds(10) == HotkeyTriggerTiming.minThresholdMilliseconds)
        #expect(HotkeyTriggerTiming.clampedMilliseconds(2_000) == HotkeyTriggerTiming.maxThresholdMilliseconds)
        #expect(HotkeyTriggerTiming.clampedMilliseconds(2_500) == HotkeyTriggerTiming.maxThresholdMilliseconds)
        #expect(HotkeyTriggerTiming.startDelay(forThresholdMilliseconds: 250) == 0.25)
        #expect(HotkeyTriggerTiming.prepareDelay(forThresholdMilliseconds: 250) == 0.15)
        #expect(HotkeyTriggerTiming.prepareDelay(forThresholdMilliseconds: 100) == 0)
    }

    @Test("low trigger threshold still allows double-tap toggle")
    @MainActor
    func lowTriggerThresholdStillAllowsDoubleTapToggle() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(doubleTapWindow: 0.35)
        monitor.configureTriggerThreshold(milliseconds: 75)
        var prepareCount = 0
        var toggleStartCount = 0
        monitor.onPrepare = {
            prepareCount += 1
        }
        monitor.onToggleStart = {
            toggleStartCount += 1
        }

        monitor.handleFlagsChanged(keyCode: 55, flags: .command)
        scheduler.advance(by: 0.10)
        monitor.handleFlagsChanged(keyCode: 55, flags: [])
        scheduler.advance(by: 0.10)
        monitor.handleFlagsChanged(keyCode: 55, flags: .command)

        #expect(prepareCount == 0)
        #expect(toggleStartCount == 1)
    }

    @Test("Fn double-tap reuses hands-free start and tap-to-stop lifecycle")
    @MainActor
    func fnDoubleTapHandsFreeLifecycle() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(doubleTapWindow: 0.35)
        monitor.configureTriggerThreshold(milliseconds: 250)
        monitor.configure(keyCode: 63)
        var toggleStartCount = 0
        var toggleStopCount = 0
        monitor.onToggleStart = {
            toggleStartCount += 1
        }
        monitor.onToggleStop = {
            toggleStopCount += 1
        }

        monitor.handleFlagsChanged(keyCode: 63, flags: .function)
        monitor.handleFlagsChanged(keyCode: 63, flags: [])
        scheduler.advance(by: 0.10)
        monitor.handleFlagsChanged(keyCode: 63, flags: .function)

        #expect(monitor.isToggleRecording)
        #expect(toggleStartCount == 1)

        // Editing another shortcut reapplies the current dictation threshold.
        monitor.configureTriggerThreshold(milliseconds: 250)
        #expect(monitor.isToggleRecording)
        #expect(toggleStopCount == 0)

        monitor.handleFlagsChanged(keyCode: 63, flags: [])
        monitor.handleFlagsChanged(keyCode: 63, flags: .function)

        #expect(!monitor.isToggleRecording)
        #expect(toggleStopCount == 1)
    }

    @Test("double-tap outside window arms instead of toggling")
    @MainActor
    func doubleTapOutsideWindowArmsInsteadOfToggling() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(doubleTapWindow: 0.35)
        monitor.configureTriggerThreshold(milliseconds: 75)
        var toggleStartCount = 0
        var armCount = 0
        monitor.onToggleStart = {
            toggleStartCount += 1
        }
        monitor.onArm = {
            armCount += 1
        }

        monitor.handleFlagsChanged(keyCode: 55, flags: .command)
        monitor.handleFlagsChanged(keyCode: 55, flags: [])
        scheduler.advance(by: 0.40)
        monitor.handleFlagsChanged(keyCode: 55, flags: .command)

        #expect(toggleStartCount == 0)
        #expect(armCount == 2)
    }

    @Test("low trigger threshold arms immediately but defers audio while double-tap is possible")
    @MainActor
    func lowTriggerThresholdArmsImmediatelyButDefersAudio() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(doubleTapWindow: 0.35)
        monitor.configureTriggerThreshold(milliseconds: 75)
        var armCount = 0
        var prepareCount = 0
        var startCount = 0
        monitor.onArm = {
            armCount += 1
        }
        monitor.onPrepare = {
            prepareCount += 1
        }
        monitor.onStart = {
            startCount += 1
        }

        monitor.handleFlagsChanged(keyCode: 55, flags: .command)
        #expect(armCount == 1)
        scheduler.advance(by: 0.10)
        #expect(prepareCount == 0)
        #expect(startCount == 0)
        monitor.handleFlagsChanged(keyCode: 55, flags: [])
    }

    @Test("quick armed tap cancels after double-tap window")
    @MainActor
    func quickArmedTapCancelsAfterDoubleTapWindow() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(doubleTapWindow: 0.05)
        monitor.configureTriggerThreshold(milliseconds: 75)
        var cancelCount = 0
        monitor.onArm = {}
        monitor.onCancel = {
            cancelCount += 1
        }

        monitor.handleFlagsChanged(keyCode: 55, flags: .command)
        monitor.handleFlagsChanged(keyCode: 55, flags: [])
        #expect(cancelCount == 0)

        scheduler.advance(by: 0.08)
        #expect(cancelCount == 1)
    }

    /// The dictation monitor's wiring: arm on press, Right Option by default.
    @MainActor
    private func makeShortTapMonitor(_ scheduler: ManualHotkeyScheduler,
                                     doubleTap: Bool = true) -> (HotkeyMonitor, () -> [String]) {
        let monitor = scheduler.makeMonitor()
        monitor.configure(keyCode: 61)
        monitor.doubleTapEnabled = doubleTap
        var events: [String] = []
        monitor.onArm = { events.append("arm") }
        monitor.onPrepare = { events.append("prepare") }
        monitor.onStart = { events.append("start") }
        monitor.onStop = { events.append("stop") }
        monitor.onCancel = { events.append("cancel") }
        monitor.onToggleStart = { events.append("toggleStart") }
        monitor.onToggleStop = { events.append("toggleStop") }
        monitor.onShortTap = { events.append("shortTap") }
        return (monitor, { events })
    }

    @Test("a clean quick tap reports once, after the double-tap window or at once without it",
          arguments: [0.1, 0.2], [true, false])
    @MainActor
    func shortTapReportsOnce(release: Double, doubleTap: Bool) {
        let scheduler = ManualHotkeyScheduler()
        let (monitor, events) = makeShortTapMonitor(scheduler, doubleTap: doubleTap)
        monitor.handleFlagsChanged(keyCode: 61, flags: .option)
        scheduler.advance(by: release)
        monitor.handleFlagsChanged(keyCode: 61, flags: [])
        if doubleTap {
            #expect(!events().contains("shortTap"), "A second tap could still follow")
        }
        scheduler.advance(by: 0.35)
        scheduler.advance(by: 1)
        #expect(events().filter { $0 == "shortTap" }.count == 1)
        #expect(!events().contains("start"))
        #expect(events().filter { $0 == "cancel" }.count == 1)
        // A tap released after preparation has already cancelled; otherwise the
        // report comes just before the press's cancel.
        if !(doubleTap && release > 0.18) {
            #expect(Array(events().suffix(2)) == ["shortTap", "cancel"])
        }
    }

    @Test("a clean quick tap of a hold-to-talk combination reports once, before its cancel")
    @MainActor
    func combinationShortTapReports() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor()
        monitor.combinationActivation = .pushToTalk
        monitor.combinationModifiers = [.control, .option]
        monitor.combinationKeyCode = 49 // Space
        var events: [String] = []
        monitor.onPrepare = { events.append("prepare") }
        monitor.onStart = { events.append("start") }
        monitor.onStop = { events.append("stop") }
        monitor.onCancel = { events.append("cancel") }
        monitor.onShortTap = { events.append("shortTap") }
        func press() { monitor.handleCombinationForTests(type: .keyDown, keyCode: 49, flags: [.control, .option]) }
        func release() { monitor.handleCombinationForTests(type: .keyUp, keyCode: 49, flags: [.control, .option]) }

        // Released before and after preparation.
        for hold in [0.1, 0.2] {
            press()
            scheduler.advance(by: hold)
            release()
            scheduler.advance(by: 1)
        }
        #expect(events == ["shortTap", "prepare", "shortTap", "cancel"])

        // Letting go of a modifier first still ends the tap.
        events.removeAll()
        press()
        scheduler.advance(by: 0.1)
        monitor.handleCombinationForTests(type: .flagsChanged, keyCode: 59, flags: .option)
        scheduler.advance(by: 1)
        #expect(events == ["shortTap"])
    }

    @Test("a combination tap with other input, a hold, or the press that ends hands-free never reports a short tap")
    @MainActor
    func combinationShortTapStaysQuiet() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor()
        monitor.combinationActivation = .pushToTalk
        monitor.combinationModifiers = [.control, .option]
        monitor.combinationKeyCode = 49
        var events: [String] = []
        monitor.onStart = { events.append("start") }
        monitor.onStop = { events.append("stop") }
        monitor.onToggleStart = { events.append("toggleStart") }
        monitor.onToggleStop = { events.append("toggleStop") }
        monitor.onShortTap = { events.append("shortTap") }
        func press() { monitor.handleCombinationForTests(type: .keyDown, keyCode: 49, flags: [.control, .option]) }
        func release() { monitor.handleCombinationForTests(type: .keyUp, keyCode: 49, flags: [.control, .option]) }

        // Another key, click or scroll during the tap.
        for interruption in HotkeyMonitor.shortTapInterruptions {
            press()
            scheduler.countInput(interruption)
            scheduler.advance(by: 0.1)
            release()
            scheduler.advance(by: 1)
        }
        // Another modifier joins the chord before recording starts.
        for hold in [0.05, 0.2] {
            press()
            scheduler.advance(by: hold)
            monitor.handleCombinationForTests(type: .flagsChanged, keyCode: 56, flags: [.control, .option, .shift])
            scheduler.advance(by: 1)
        }
        // A hold that records.
        press()
        scheduler.advance(by: 0.3)
        release()
        scheduler.advance(by: 1)
        // A hands-free session stopped by a quick press of the combination.
        monitor.startToggleMode()
        press()
        scheduler.advance(by: 0.05)
        release()
        scheduler.advance(by: 1)
        #expect(!events.contains("shortTap"))
        #expect(events.contains("start") && events.contains("stop") && events.contains("toggleStart"))
    }

    @Test("a hold that starts recording never reports a short tap", arguments: [true, false])
    @MainActor
    func holdDoesNotReportShortTap(doubleTap: Bool) {
        let scheduler = ManualHotkeyScheduler()
        let (monitor, events) = makeShortTapMonitor(scheduler, doubleTap: doubleTap)
        monitor.handleFlagsChanged(keyCode: 61, flags: .option)
        scheduler.advance(by: 0.3)
        monitor.handleFlagsChanged(keyCode: 61, flags: [])
        scheduler.advance(by: 1)
        #expect(events().contains("start") && events().contains("stop"))
        #expect(!events().contains("shortTap"))
    }

    @Test("a double-tap and the tap that ends it never report a short tap")
    @MainActor
    func doubleTapDoesNotReportShortTap() {
        let scheduler = ManualHotkeyScheduler()
        let (monitor, events) = makeShortTapMonitor(scheduler)
        monitor.handleFlagsChanged(keyCode: 61, flags: .option)
        scheduler.advance(by: 0.05)
        monitor.handleFlagsChanged(keyCode: 61, flags: [])
        scheduler.advance(by: 0.1)
        monitor.handleFlagsChanged(keyCode: 61, flags: .option)
        #expect(monitor.isToggleRecording)
        monitor.handleFlagsChanged(keyCode: 61, flags: [])
        scheduler.advance(by: 1)
        monitor.handleFlagsChanged(keyCode: 61, flags: .option)
        monitor.handleFlagsChanged(keyCode: 61, flags: [])
        scheduler.advance(by: 1)
        #expect(events() == ["arm", "toggleStart", "toggleStop"])
    }

    @Test("an Option shortcut, such as typing a special character, never reports a short tap")
    @MainActor
    func optionShortcutDoesNotReportShortTap() {
        let scheduler = ManualHotkeyScheduler()
        let (monitor, events) = makeShortTapMonitor(scheduler)
        // ⌥ held while typing a letter, as for ø.
        monitor.handleFlagsChanged(keyCode: 61, flags: .option)
        scheduler.advance(by: 0.05)
        monitor.handleKeyDown(keyCode: 31)
        monitor.handleFlagsChanged(keyCode: 61, flags: [])
        scheduler.advance(by: 1)
        // ⌥ with a second modifier, as for ⇧⌥ shortcuts.
        monitor.handleFlagsChanged(keyCode: 61, flags: .option)
        monitor.handleFlagsChanged(keyCode: 56, flags: [.option, .shift])
        monitor.handleFlagsChanged(keyCode: 56, flags: .option)
        monitor.handleFlagsChanged(keyCode: 61, flags: [])
        scheduler.advance(by: 1)
        #expect(events().contains("cancel"))
        #expect(!events().contains("shortTap"))
    }

    @Test("Escape right after a quick tap withdraws its report", arguments: [0.05, 0.2])
    @MainActor
    func escapeWithdrawsShortTap(release: Double) {
        let scheduler = ManualHotkeyScheduler()
        let (monitor, events) = makeShortTapMonitor(scheduler)
        monitor.handleFlagsChanged(keyCode: 61, flags: .option)
        scheduler.advance(by: release)
        monitor.handleFlagsChanged(keyCode: 61, flags: [])
        monitor.handleKeyDown(keyCode: 53)
        scheduler.advance(by: 1)
        #expect(events().filter { $0 == "cancel" }.count == 1)
        #expect(!events().contains("shortTap"))
    }

    /// Review finding: the monitor never sees clicks or scrolls, and misses keys
    /// where its event tap is blind, so a tap with any of them in between was
    /// reported. The system's own counts withdraw the report.
    @Test("a click, scroll or unseen key during a quick tap withdraws its report",
          arguments: [0.1, 0.2], ["keyDown", "leftMouseDown", "rightMouseDown", "otherMouseDown", "scrollWheel"])
    @MainActor
    func interruptedTapDoesNotReport(release: Double, input: String) {
        let types: [String: CGEventType] = [
            "keyDown": .keyDown, "leftMouseDown": .leftMouseDown, "rightMouseDown": .rightMouseDown,
            "otherMouseDown": .otherMouseDown, "scrollWheel": .scrollWheel,
        ]
        for doubleTap in [true, false] {
            let scheduler = ManualHotkeyScheduler()
            let (monitor, events) = makeShortTapMonitor(scheduler, doubleTap: doubleTap)
            monitor.handleFlagsChanged(keyCode: 61, flags: .option)
            scheduler.advance(by: release / 2)
            // Counted by the system; the monitor's own handlers never hear of it.
            scheduler.countInput(types[input]!)
            scheduler.advance(by: release / 2)
            monitor.handleFlagsChanged(keyCode: 61, flags: [])
            scheduler.advance(by: 1)
            #expect(!events().contains("shortTap"), "\(input), double-tap \(doubleTap)")
            #expect(events().filter { $0 == "cancel" }.count == 1)
        }
    }

    @Test("a clean tap still reports when input came before the press or after the report",
          arguments: [0.1, 0.2], [true, false])
    @MainActor
    func cleanTapReportsDespiteInputAround(release: Double, doubleTap: Bool) {
        let scheduler = ManualHotkeyScheduler()
        let (monitor, events) = makeShortTapMonitor(scheduler, doubleTap: doubleTap)
        scheduler.countInput(.keyDown)
        scheduler.countInput(.leftMouseDown)
        monitor.handleFlagsChanged(keyCode: 61, flags: .option)
        scheduler.advance(by: release)
        monitor.handleFlagsChanged(keyCode: 61, flags: [])
        scheduler.advance(by: 1)
        #expect(events().filter { $0 == "shortTap" }.count == 1)
        scheduler.countInput(.scrollWheel)
        scheduler.advance(by: 1)
        #expect(events().filter { $0 == "shortTap" }.count == 1)
    }

    @Test("a click after a quick tap, before its delayed report, withdraws the report")
    @MainActor
    func clickBeforeDelayedReportWithdrawsIt() {
        for release in [0.1, 0.2] {
            let scheduler = ManualHotkeyScheduler()
            let (monitor, events) = makeShortTapMonitor(scheduler)
            monitor.handleFlagsChanged(keyCode: 61, flags: .option)
            scheduler.advance(by: release)
            monitor.handleFlagsChanged(keyCode: 61, flags: [])
            #expect(!events().contains("shortTap"), "The report waits out the double-tap window")
            scheduler.countInput(.leftMouseDown)
            scheduler.advance(by: 1)
            #expect(!events().contains("shortTap"))
            #expect(events().filter { $0 == "cancel" }.count == 1)
        }
    }

    @Test("another modifier pressed after a quick tap withdraws its delayed report")
    @MainActor
    func modifierBeforeDelayedReportWithdrawsIt() {
        for release in [0.1, 0.2] {
            let scheduler = ManualHotkeyScheduler()
            let (monitor, events) = makeShortTapMonitor(scheduler)
            monitor.handleFlagsChanged(keyCode: 61, flags: .option)
            scheduler.advance(by: release)
            monitor.handleFlagsChanged(keyCode: 61, flags: [])
            #expect(!events().contains("shortTap"))
            // Left Shift pressed right after Right Option released.
            monitor.handleFlagsChanged(keyCode: 56, flags: .shift)
            scheduler.advance(by: 1)
            #expect(!events().contains("shortTap"))
            #expect(events().filter { $0 == "cancel" }.count == 1)
        }
    }

    @Test("low trigger threshold starts quickly when double-tap is disabled")
    @MainActor
    func lowTriggerThresholdStartsQuicklyWhenDoubleTapDisabled() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(doubleTapWindow: 0.35)
        monitor.configureTriggerThreshold(milliseconds: 75)
        monitor.doubleTapEnabled = false
        var startCount = 0
        monitor.onStart = {
            startCount += 1
        }

        monitor.handleFlagsChanged(keyCode: 55, flags: .command)
        scheduler.advance(by: 0.10)
        monitor.handleFlagsChanged(keyCode: 55, flags: [])

        #expect(startCount == 1)
    }

    @Test("reconfiguring hotkey during active recording stops cleanly")
    func configureKeyCodeDuringActiveRecordingStopsCleanly() {
        let monitor = HotkeyMonitor()
        var stopCount = 0
        var cancelCount = 0
        monitor.onStop = {
            stopCount += 1
        }
        monitor.onCancel = {
            cancelCount += 1
        }

        monitor.setHoldRecordingActiveForTests()
        monitor.configure(keyCode: 56)

        #expect(stopCount == 1)
        #expect(cancelCount == 0)
        #expect(monitor.targetKeyCode == 56)
    }

    @Test("reconfiguring hotkey during pending double tap cancel cancels cleanly")
    @MainActor
    func configureKeyCodeDuringPendingDoubleTapCancelCancelsCleanly() async throws {
        let monitor = HotkeyMonitor(doubleTapWindow: 0.35)
        monitor.configureTriggerThreshold(milliseconds: 75)
        var cancelCount = 0
        monitor.onArm = {}
        monitor.onCancel = {
            cancelCount += 1
        }

        monitor.handleFlagsChanged(keyCode: 55, flags: .command)
        monitor.handleFlagsChanged(keyCode: 55, flags: [])
        monitor.configure(keyCode: 56)
        try await Task.sleep(for: .milliseconds(380))

        #expect(cancelCount == 1)
        #expect(monitor.targetKeyCode == 56)
    }

    @Test("changing trigger threshold during pending double tap cancel preserves cleanup")
    @MainActor
    func configureTriggerThresholdDuringPendingDoubleTapCancelPreservesCleanup() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(doubleTapWindow: 0.05)
        monitor.configureTriggerThreshold(milliseconds: 75)
        var cancelCount = 0
        monitor.onArm = {}
        monitor.onCancel = {
            cancelCount += 1
        }

        monitor.handleFlagsChanged(keyCode: 55, flags: .command)
        monitor.handleFlagsChanged(keyCode: 55, flags: [])
        monitor.configureTriggerThreshold(milliseconds: 125)
        scheduler.advance(by: 0.08)

        #expect(cancelCount == 1)
    }

    @Test("combination shortcut requires hold threshold before toggling")
    @MainActor
    func combinationShortcutRequiresHoldThresholdBeforeToggling() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(startDelay: 0.05)
        monitor.configure(HotkeyConfig.combination(modifiers: [.command, .shift], keyCode: 15))
        var toggleStartCount = 0
        monitor.onToggleStart = {
            toggleStartCount += 1
        }

        monitor.handleCombinationForTests(type: .keyDown, keyCode: 15, flags: [.command, .shift])
        scheduler.advance(by: 0.02)
        monitor.handleCombinationForTests(type: .keyUp, keyCode: 15, flags: [.command, .shift])
        scheduler.advance(by: 0.05)

        #expect(toggleStartCount == 0)
    }

    @Test("combination shortcut toggles after hold threshold")
    @MainActor
    func combinationShortcutTogglesAfterHoldThreshold() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(startDelay: 0.03)
        monitor.configure(HotkeyConfig.combination(modifiers: [.command, .shift], keyCode: 15))
        var toggleStartCount = 0
        monitor.onToggleStart = {
            toggleStartCount += 1
        }

        monitor.handleCombinationForTests(type: .keyDown, keyCode: 15, flags: [.command, .shift])
        scheduler.advance(by: 0.05)

        #expect(toggleStartCount == 1)
    }

    @Test("combination toggle cancellation resets without firing stop")
    @MainActor
    func combinationToggleCancellationResetsWithoutFiringStop() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(startDelay: 0.03)
        monitor.configure(HotkeyConfig.combination(modifiers: [.command, .shift], keyCode: 15))
        var toggleStartCount = 0
        var toggleStopCount = 0
        monitor.onToggleStart = {
            toggleStartCount += 1
        }
        monitor.onToggleStop = {
            toggleStopCount += 1
        }

        monitor.handleCombinationForTests(type: .keyDown, keyCode: 15, flags: [.command, .shift])
        scheduler.advance(by: 0.05)
        #expect(monitor.isToggleRecording)

        monitor.cancelToggleMode()

        #expect(!monitor.isToggleRecording)
        #expect(toggleStartCount == 1)
        #expect(toggleStopCount == 0)
    }

    @Test("combination shortcut cancels when modifiers release before threshold")
    @MainActor
    func combinationShortcutCancelsWhenModifiersReleaseBeforeThreshold() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(startDelay: 0.05)
        monitor.configure(HotkeyConfig.combination(modifiers: [.command, .shift], keyCode: 15))
        var toggleStartCount = 0
        monitor.onToggleStart = {
            toggleStartCount += 1
        }

        monitor.handleCombinationForTests(type: .keyDown, keyCode: 15, flags: [.command, .shift])
        scheduler.advance(by: 0.02)
        monitor.handleCombinationForTests(type: .flagsChanged, keyCode: 56, flags: .command)
        scheduler.advance(by: 0.05)

        #expect(toggleStartCount == 0)
    }

    @Test("combination shortcut can reuse push-to-talk lifecycle")
    @MainActor
    func combinationShortcutPushToTalkLifecycle() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(prepareDelay: 0.02, startDelay: 0.05)
        monitor.configure(HotkeyConfig.combination(modifiers: [.control], keyCode: 12))
        monitor.combinationActivation = .pushToTalk
        monitor.doubleTapEnabled = false
        var events: [String] = []
        monitor.onPrepare = { events.append("prepare") }
        monitor.onStart = { events.append("start") }
        monitor.onStop = { events.append("stop") }

        monitor.handleCombinationForTests(type: .keyDown, keyCode: 12, flags: .control)
        scheduler.advance(by: 0.06)
        monitor.handleCombinationForTests(type: .keyUp, keyCode: 12, flags: .control)

        #expect(events == ["prepare", "start", "stop"])
    }

    @Test("escape cancels a Carbon-style registered combination session")
    @MainActor
    func escapeCancelsRegisteredCombinationSession() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor()
        monitor.configure(HotkeyConfig.combination(modifiers: [.control], keyCode: 12))
        monitor.combinationActivation = .pushToTalk
        var cancelCount = 0
        monitor.onCancel = { cancelCount += 1 }

        monitor.handleRegisteredHotKeyPressForTests()
        scheduler.advance(by: 0.30)
        let consumed = monitor.handleCombinationForTests(
            type: .keyDown,
            keyCode: 53,
            flags: []
        )

        #expect(consumed)
        #expect(cancelCount == 1)
    }

    @Test("Muesli synthetic copy does not cancel an active Fn hold")
    @MainActor
    func syntheticCopyDoesNotCancelFnHold() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(prepareDelay: 0.02, startDelay: 0.05)
        monitor.configure(keyCode: 63)
        monitor.doubleTapEnabled = false
        var events: [String] = []
        monitor.onPrepare = { events.append("prepare") }
        monitor.onStart = { events.append("start") }
        monitor.onStop = { events.append("stop") }
        monitor.onCancel = { events.append("cancel") }

        monitor.handleFlagsChanged(keyCode: 63, flags: .function)
        scheduler.advance(by: 0.03)

        guard let source = CGEventSource(stateID: .combinedSessionState),
              let copyKeyDown = CGEvent(
                keyboardEventSource: source,
                virtualKey: 8,
                keyDown: true
              ),
              let copyEvent = NSEvent(cgEvent: copyKeyDown) else {
            // Headless CI sessions may not be able to construct synthetic events.
            return
        }
        MuesliSyntheticKeyboardEvent.mark(copyKeyDown)
        monitor.handleEventForTests(copyEvent)

        scheduler.advance(by: 0.03)
        monitor.handleFlagsChanged(keyCode: 63, flags: [])

        #expect(events == ["prepare", "start", "stop"])
    }

    @Test("registered chord ignores repeated presses and stays idle after Escape until released")
    @MainActor
    func registeredChordIgnoresRepeatsAndEscapeUntilRelease() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(prepareDelay: 0.02, startDelay: 0.05)
        monitor.configure(HotkeyConfig.combination(modifiers: [.control, .option], keyCode: 49))
        monitor.combinationActivation = .pushToTalk
        monitor.doubleTapEnabled = false
        var events: [String] = []
        monitor.onPrepare = { events.append("prepare") }
        monitor.onStart = { events.append("start") }
        monitor.onStop = { events.append("stop") }
        monitor.onCancel = { events.append("cancel") }

        monitor.handleRegisteredHotKeyPressForTests()
        scheduler.advance(by: 0.06)
        monitor.handleRegisteredHotKeyPressForTests()
        #expect(events == ["prepare", "start"])

        monitor.handleCombinationForTests(type: .keyDown, keyCode: 53, flags: [.control, .option])
        monitor.handleRegisteredHotKeyPressForTests()
        scheduler.advance(by: 0.06)
        #expect(events == ["prepare", "start", "cancel"])
        #expect(!monitor.hasPendingOrActiveSession)

        monitor.handleRegisteredHotKeyReleaseForTests()
        #expect(events == ["prepare", "start", "cancel"])

        monitor.handleRegisteredHotKeyPressForTests()
        scheduler.advance(by: 0.06)
        monitor.handleRegisteredHotKeyReleaseForTests()
        #expect(events == ["prepare", "start", "cancel", "prepare", "start", "stop"])
    }

    @Test("dictation toggle starts on press, ignores repeats, and stops on the next press")
    @MainActor
    func immediateDictationToggleLifecycle() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(startDelay: 0.5)
        monitor.configure(.combination(modifiers: [.control, .option], keyCode: 49))
        monitor.combinationToggleRequiresHold = false
        var events: [String] = []
        monitor.onToggleStart = { events.append("start") }
        monitor.onToggleStop = { events.append("stop") }
        monitor.onCancel = { events.append("cancel") }

        monitor.handleRegisteredHotKeyPressForTests()
        #expect(events == ["start"])
        monitor.handleRegisteredHotKeyPressForTests()
        scheduler.advance(by: 1)
        monitor.handleRegisteredHotKeyReleaseForTests()
        #expect(events == ["start"])
        #expect(monitor.isToggleRecording)

        monitor.handleRegisteredHotKeyPressForTests()
        #expect(events == ["start", "stop"])
        monitor.handleRegisteredHotKeyPressForTests()
        monitor.handleRegisteredHotKeyReleaseForTests()
        #expect(!monitor.hasPendingOrActiveSession)

        monitor.handleRegisteredHotKeyPressForTests()
        monitor.handleCombinationForTests(type: .keyDown, keyCode: 53, flags: [])
        monitor.handleRegisteredHotKeyPressForTests()
        #expect(events == ["start", "stop", "start", "cancel"])
        monitor.handleRegisteredHotKeyReleaseForTests()
        #expect(!monitor.hasPendingOrActiveSession)
    }

    @Test("rejected immediate toggle does not cancel other work or retry until release")
    @MainActor
    func rejectedImmediateToggleWaitsForRelease() {
        let monitor = HotkeyMonitor()
        monitor.configure(.combination(modifiers: .control, keyCode: 49))
        monitor.combinationToggleRequiresHold = false
        var starts = 0
        var cancels = 0
        monitor.onToggleStart = {
            starts += 1
            monitor.cancelToggleMode()
        }
        monitor.onCancel = { cancels += 1 }
        monitor.handleRegisteredHotKeyPressForTests()
        monitor.handleRegisteredHotKeyPressForTests()
        monitor.handleCombinationForTests(type: .keyDown, keyCode: 53, flags: .control)
        #expect(starts == 1)
        #expect(cancels == 0)
        #expect(!monitor.isToggleRecording)
        monitor.handleRegisteredHotKeyReleaseForTests()
        monitor.handleRegisteredHotKeyPressForTests()
        #expect(starts == 2)
        #expect(cancels == 0)
        monitor.handleRegisteredHotKeyReleaseForTests()
    }

    @Test("immediate toggle requires the exact chord and a new key press")
    @MainActor
    func immediateToggleExactChord() {
        let monitor = HotkeyMonitor()
        monitor.configure(.combination(modifiers: .control, keyCode: 49))
        monitor.combinationToggleRequiresHold = false
        var events: [String] = []
        monitor.onToggleStart = { events.append("start") }
        monitor.onToggleStop = { events.append("stop") }
        monitor.handleCombinationForTests(type: .keyDown, keyCode: 49, flags: [])
        monitor.handleCombinationForTests(type: .keyDown, keyCode: 49, flags: [.control, .shift])
        #expect(events.isEmpty)
        monitor.handleCombinationForTests(type: .keyDown, keyCode: 49, flags: .control)
        monitor.handleCombinationForTests(type: .keyDown, keyCode: 49, flags: .control)
        #expect(events == ["start"])
        monitor.handleCombinationForTests(type: .keyUp, keyCode: 49, flags: .control)
        monitor.handleCombinationForTests(type: .keyDown, keyCode: 49, flags: .control)
        #expect(events == ["start", "stop"])
        monitor.handleCombinationForTests(type: .keyUp, keyCode: 49, flags: .control)
    }

    @Test("immediate combination policy does not turn modifier taps into toggle")
    @MainActor
    func immediatePolicyPreservesModifierHold() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(prepareDelay: 0.1, startDelay: 0.25)
        monitor.configure(.default)
        monitor.combinationToggleRequiresHold = false
        monitor.doubleTapEnabled = false
        var events: [String] = []
        monitor.onToggleStart = { events.append("toggle") }
        monitor.onStart = { events.append("start") }
        monitor.onStop = { events.append("stop") }
        monitor.handleFlagsChanged(keyCode: HotkeyConfig.default.keyCode, flags: .option)
        monitor.handleFlagsChanged(keyCode: HotkeyConfig.default.keyCode, flags: [])
        scheduler.advance(by: 1)
        #expect(events.isEmpty)
        monitor.handleFlagsChanged(keyCode: HotkeyConfig.default.keyCode, flags: .option)
        scheduler.advance(by: 0.3)
        monitor.handleFlagsChanged(keyCode: HotkeyConfig.default.keyCode, flags: [])
        #expect(events == ["start", "stop"])
    }

    @Test("registered toggle chord starts and stops only after the hold threshold")
    @MainActor
    func registeredToggleChordLifecycle() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(startDelay: 0.05)
        monitor.configure(HotkeyConfig.combination(modifiers: [.command, .shift], keyCode: 49))
        var events: [String] = []
        monitor.onToggleStart = { events.append("toggle-start") }
        monitor.onToggleStop = { events.append("toggle-stop") }
        monitor.onCancel = { events.append("cancel") }

        // A brief press neither starts nor reports a cancellation.
        monitor.handleRegisteredHotKeyPressForTests()
        scheduler.advance(by: 0.02)
        monitor.handleRegisteredHotKeyReleaseForTests()
        scheduler.advance(by: 0.10)
        #expect(events.isEmpty)

        monitor.handleRegisteredHotKeyPressForTests()
        scheduler.advance(by: 0.06)
        monitor.handleRegisteredHotKeyPressForTests()
        scheduler.advance(by: 0.06)
        monitor.handleRegisteredHotKeyReleaseForTests()
        #expect(events == ["toggle-start"])
        #expect(monitor.isToggleRecording)

        monitor.handleRegisteredHotKeyPressForTests()
        scheduler.advance(by: 0.06)
        monitor.handleRegisteredHotKeyReleaseForTests()
        #expect(events == ["toggle-start", "toggle-stop"])
        #expect(!monitor.hasPendingOrActiveSession)

        monitor.handleRegisteredHotKeyPressForTests()
        scheduler.advance(by: 0.06)
        monitor.handleRegisteredHotKeyReleaseForTests()
        #expect(monitor.handleCombinationForTests(type: .keyDown, keyCode: 53, flags: []))
        #expect(events == ["toggle-start", "toggle-stop", "toggle-start", "cancel"])
        #expect(!monitor.isToggleRecording)
    }

    @MainActor
    private func makeMeetingStyleChordMonitor(
        _ scheduler: ManualHotkeyScheduler,
        events: @escaping (String) -> Void
    ) -> HotkeyMonitor {
        let monitor = scheduler.makeMonitor(startDelay: 0.05)
        monitor.configure(HotkeyConfig.combination(modifiers: [.command, .shift], keyCode: 15))
        monitor.doubleTapEnabled = false
        monitor.escapeCancelsToggleSession = false
        monitor.onToggleStart = { events("toggle-start") }
        monitor.onToggleStop = { events("toggle-stop") }
        monitor.onCancel = { events("cancel") }
        return monitor
    }

    @Test("Escape passes through an established toggle when the monitor opts out")
    @MainActor
    func escapeKeepsOptedOutToggleSession() {
        let scheduler = ManualHotkeyScheduler()
        var events: [String] = []
        let monitor = makeMeetingStyleChordMonitor(scheduler) { events.append($0) }

        monitor.handleCombinationForTests(type: .keyDown, keyCode: 15, flags: [.command, .shift])
        scheduler.advance(by: 0.06)
        monitor.handleCombinationForTests(type: .keyUp, keyCode: 15, flags: [.command, .shift])
        #expect(events == ["toggle-start"])

        let consumed = monitor.handleCombinationForTests(type: .keyDown, keyCode: 53, flags: [])
        #expect(!consumed)
        #expect(events == ["toggle-start"])
        #expect(monitor.isToggleRecording)

        // The next full press still ends the session.
        monitor.handleCombinationForTests(type: .keyDown, keyCode: 15, flags: [.command, .shift])
        scheduler.advance(by: 0.06)
        monitor.handleCombinationForTests(type: .keyUp, keyCode: 15, flags: [.command, .shift])
        #expect(events == ["toggle-start", "toggle-stop"])
        #expect(!monitor.isToggleRecording)
    }

    @Test("opt-out leaves Escape on a pending first press unchanged")
    @MainActor
    func optOutKeepsPendingFirstPressEscape() {
        let scheduler = ManualHotkeyScheduler()
        var events: [String] = []
        let monitor = makeMeetingStyleChordMonitor(scheduler) { events.append($0) }

        monitor.handleCombinationForTests(type: .keyDown, keyCode: 15, flags: [.command, .shift])
        scheduler.advance(by: 0.02)
        monitor.handleCombinationForTests(type: .keyDown, keyCode: 53, flags: [.command, .shift])
        scheduler.advance(by: 1)

        // The monitor still reports the abandoned gesture through onCancel; the
        // meeting controller leaves onCancel unset, so it is silent there.
        #expect(events == ["cancel"])
        #expect(!monitor.isToggleRecording)
        #expect(!monitor.hasPendingOrActiveSession)
    }

    @Test("Escape cancels a pending second press but keeps the opted-out toggle")
    @MainActor
    func escapeCancelsPendingStopPressButKeepsToggle() {
        let scheduler = ManualHotkeyScheduler()
        var events: [String] = []
        let monitor = makeMeetingStyleChordMonitor(scheduler) { events.append($0) }

        monitor.handleCombinationForTests(type: .keyDown, keyCode: 15, flags: [.command, .shift])
        scheduler.advance(by: 0.06)
        monitor.handleCombinationForTests(type: .keyUp, keyCode: 15, flags: [.command, .shift])

        // Start pressing the chord to stop, then back out with Escape before the hold fires.
        monitor.handleCombinationForTests(type: .keyDown, keyCode: 15, flags: [.command, .shift])
        scheduler.advance(by: 0.02)
        let consumed = monitor.handleCombinationForTests(type: .keyDown, keyCode: 53, flags: [.command, .shift])
        scheduler.advance(by: 1)
        monitor.handleCombinationForTests(type: .keyUp, keyCode: 15, flags: [.command, .shift])

        #expect(!consumed)
        #expect(events == ["toggle-start"])
        #expect(monitor.isToggleRecording)

        monitor.handleCombinationForTests(type: .keyDown, keyCode: 15, flags: [.command, .shift])
        scheduler.advance(by: 0.06)
        #expect(events == ["toggle-start", "toggle-stop"])
    }

    @Test("Escape leaves the toggle-start chord held without stopping the toggle")
    @MainActor
    func escapeKeepsHeldToggleStartChordActive() {
        let scheduler = ManualHotkeyScheduler()
        var events: [String] = []
        let monitor = makeMeetingStyleChordMonitor(scheduler) { events.append($0) }

        monitor.handleCombinationForTests(type: .keyDown, keyCode: 15, flags: [.command, .shift])
        scheduler.advance(by: 0.06)
        #expect(events == ["toggle-start"])

        let consumed = monitor.handleCombinationForTests(type: .keyDown, keyCode: 53, flags: [.command, .shift])
        #expect(!consumed)
        #expect(events == ["toggle-start"])
        #expect(monitor.isToggleRecording)

        scheduler.advance(by: 1)
        #expect(events == ["toggle-start"])
        monitor.handleCombinationForTests(type: .keyUp, keyCode: 15, flags: [.command, .shift])

        monitor.handleCombinationForTests(type: .keyDown, keyCode: 15, flags: [.command, .shift])
        scheduler.advance(by: 0.06)
        monitor.handleCombinationForTests(type: .keyUp, keyCode: 15, flags: [.command, .shift])
        #expect(events == ["toggle-start", "toggle-stop"])
        #expect(!monitor.isToggleRecording)
    }

    @Test("registered chord ends when one of its modifiers is released")
    @MainActor
    func registeredChordEndsOnModifierRelease() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(prepareDelay: 0.02, startDelay: 0.05)
        monitor.configure(HotkeyConfig.combination(modifiers: [.command, .shift], keyCode: 49))
        monitor.combinationActivation = .pushToTalk
        monitor.doubleTapEnabled = false
        var events: [String] = []
        monitor.onPrepare = { events.append("prepare") }
        monitor.onStart = { events.append("start") }
        monitor.onStop = { events.append("stop") }

        monitor.handleRegisteredHotKeyPressForTests()
        scheduler.advance(by: 0.06)
        monitor.handleCombinationForTests(type: .flagsChanged, keyCode: 56, flags: .command)
        #expect(events == ["prepare", "start", "stop"])
        #expect(!monitor.hasPendingOrActiveSession)

        monitor.handleRegisteredHotKeyReleaseForTests()
        #expect(events == ["prepare", "start", "stop"])

        // A toggle start in progress is abandoned the same way.
        monitor.combinationActivation = .toggle
        monitor.onToggleStart = { events.append("toggle-start") }
        monitor.handleRegisteredHotKeyPressForTests()
        monitor.handleCombinationForTests(type: .flagsChanged, keyCode: 56, flags: .command)
        scheduler.advance(by: 0.06)
        monitor.handleRegisteredHotKeyReleaseForTests()
        #expect(events == ["prepare", "start", "stop"])
    }

    @Test("registered hold-to-talk chord keeps thresholds below the double-tap guard")
    @MainActor
    func registeredChordIgnoresDoubleTapGuard() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(prepareDelay: 0.02, startDelay: 0.05)
        monitor.configure(HotkeyConfig.combination(modifiers: [.control, .option], keyCode: 49))
        monitor.combinationActivation = .pushToTalk
        monitor.doubleTapEnabled = true
        var events: [String] = []
        monitor.onPrepare = { events.append("prepare") }
        monitor.onStart = { events.append("start") }

        monitor.handleRegisteredHotKeyPressForTests()
        scheduler.advance(by: 0.06)

        #expect(HotkeyTriggerTiming.doubleTapTapGuardDelay > 0.06)
        #expect(events == ["prepare", "start"])
    }

    @Test("registered hotkey handlers only claim their own chord")
    @MainActor
    func registeredHotkeyHandlersOnlyClaimTheirOwnChord() {
        let dictation = HotkeyMonitor()
        let quill = HotkeyMonitor()

        #expect(dictation.ownsRegisteredHotKeyForTests(dictation.registeredHotKeyIDForTests))
        #expect(!dictation.ownsRegisteredHotKeyForTests(quill.registeredHotKeyIDForTests))
        #expect(!quill.ownsRegisteredHotKeyForTests(dictation.registeredHotKeyIDForTests))
    }

    @Test("held combination ends on modifier release and ignores key repeat")
    @MainActor
    func heldCombinationEndsOnModifierReleaseAndIgnoresRepeat() {
        let scheduler = ManualHotkeyScheduler()
        let monitor = scheduler.makeMonitor(prepareDelay: 0.02, startDelay: 0.05)
        monitor.configure(HotkeyConfig.combination(modifiers: [.command, .shift], keyCode: 2))
        monitor.combinationActivation = .pushToTalk
        monitor.doubleTapEnabled = false
        var events: [String] = []
        monitor.onPrepare = { events.append("prepare") }
        monitor.onStart = { events.append("start") }
        monitor.onStop = { events.append("stop") }
        monitor.onCancel = { events.append("cancel") }

        monitor.handleCombinationForTests(type: .keyDown, keyCode: 2, flags: [.command, .shift, .capsLock])
        scheduler.advance(by: 0.06)
        monitor.handleCombinationForTests(type: .keyDown, keyCode: 2, flags: [.command, .shift], isRepeat: true)
        monitor.handleCombinationForTests(type: .flagsChanged, keyCode: 56, flags: .command)
        monitor.handleCombinationForTests(type: .keyUp, keyCode: 2, flags: .command)

        #expect(events == ["prepare", "start", "stop"])
        #expect(!monitor.hasPendingOrActiveSession)
    }
}

@Suite("MeetingResummarizationPolicy")
struct MeetingResummarizationPolicyTests {

    @Test("title generation never replaces a pending rename")
    func titleGenerationRespectsPendingRename() {
        #expect(MeetingResummarizationPolicy.titleToPersist(original: "Meeting", generated: "  Planning  ", hasPendingRename: false) == "Planning")
        #expect(MeetingResummarizationPolicy.titleToPersist(original: "Meeting", generated: "Planning", hasPendingRename: true) == "Meeting")
        #expect(MeetingResummarizationPolicy.titleToPersist(original: "Meeting", generated: "  ", hasPendingRename: false) == "Meeting")
    }

    @Test("only non-calendar placeholder titles are regenerated", arguments: [
        ("Meeting", Optional<String>.none, true),
        ("  ", nil, true),
        ("Planning", nil, false),
        ("Meeting", "calendar-event", false)
    ])
    func titleGenerationEligibility(title: String, calendarID: String?, expected: Bool) {
        #expect(MeetingResummarizationPolicy.shouldGenerateTitle(title: title, calendarEventID: calendarID) == expected)
    }

    @Test("resummarize preserves the existing meeting title")
    func preservesExistingMeetingTitle() {
        let meeting = MeetingRecord(
            id: 42,
            title: "Customer pilot follow-up",
            startTime: "2026-03-24T10:00:00Z",
            durationSeconds: 1800,
            rawTranscript: "Transcript",
            formattedNotes: "## Notes",
            wordCount: 123,
            folderID: nil,
            calendarEventID: nil,
            micAudioPath: nil,
            systemAudioPath: nil,
            selectedTemplateID: MeetingTemplates.autoID,
            selectedTemplateName: "Auto",
            selectedTemplateKind: .auto,
            selectedTemplatePrompt: ""
        )

        #expect(
            MeetingResummarizationPolicy.plan(for: meeting) ==
            MeetingResummarizationPlan(
                promptTitle: "Customer pilot follow-up",
                persistedTitle: "Customer pilot follow-up"
            )
        )
    }

    @Test("blank titles fall back to Meeting in prompts without overwriting storage")
    func blankMeetingTitlesFallback() {
        let meeting = MeetingRecord(
            id: 43,
            title: "   ",
            startTime: "2026-03-24T10:00:00Z",
            durationSeconds: 1800,
            rawTranscript: "Transcript",
            formattedNotes: "## Notes",
            wordCount: 123,
            folderID: nil,
            calendarEventID: nil,
            micAudioPath: nil,
            systemAudioPath: nil,
            selectedTemplateID: MeetingTemplates.autoID,
            selectedTemplateName: "Auto",
            selectedTemplateKind: .auto,
            selectedTemplatePrompt: ""
        )

        #expect(
            MeetingResummarizationPolicy.plan(for: meeting) ==
            MeetingResummarizationPlan(
                promptTitle: "Meeting",
                persistedTitle: "   "
            )
        )
    }
}

@Suite("Meeting template resolution")
struct MeetingTemplateResolutionTests {

    @Test("exact resolution returns nil for deleted custom templates")
    func exactResolutionReturnsNilForDeletedCustomTemplates() {
        let customTemplates = [
            CustomMeetingTemplate(
                id: "tmpl_existing",
                name: "Existing Template",
                prompt: "## Summary",
                icon: "person.2"
            )
        ]

        #expect(
            MeetingTemplates.resolveExactDefinition(
                id: "tmpl_deleted",
                customTemplates: customTemplates
            ) == nil
        )
    }

    @Test("exact resolution still supports auto and built-in templates")
    func exactResolutionSupportsDefaultTemplates() {
        let builtIn = MeetingTemplates.builtIns.first!

        #expect(
            MeetingTemplates.resolveExactDefinition(
                id: MeetingTemplates.autoID,
                customTemplates: []
            )?.id == MeetingTemplates.autoID
        )
        #expect(
            MeetingTemplates.resolveExactDefinition(
                id: builtIn.id,
                customTemplates: []
            )?.id == builtIn.id
        )
    }
}

@Suite("DictationState")
struct DictationStateTests {
    @Test("raw values")
    func rawValues() {
        #expect(DictationState.idle.rawValue == "idle")
        #expect(DictationState.preparing.rawValue == "preparing")
        #expect(DictationState.recording.rawValue == "recording")
        #expect(DictationState.transcribing.rawValue == "transcribing")
    }
}

@Suite("CGPointCodable")
struct CGPointCodableTests {

    @Test("keyed round-trip")
    func keyedRoundTrip() throws {
        let point = CGPointCodable(x: 100.5, y: 200.0)
        let data = try JSONEncoder().encode(point)
        let decoded = try JSONDecoder().decode(CGPointCodable.self, from: data)
        #expect(decoded.x == 100.5)
        #expect(decoded.y == 200.0)
    }

    @Test("decodes from array format")
    func arrayDecode() throws {
        let json = "[42.0, 84.0]"
        let data = json.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(CGPointCodable.self, from: data)
        #expect(decoded.x == 42.0)
        #expect(decoded.y == 84.0)
    }
}

@Suite("WordCount")
struct WordCountTests {

    @Test("basic counting")
    func basicCount() {
        #expect(DictationStore.countWords(in: "hello world") == 2)
        #expect(DictationStore.countWords(in: "one") == 1)
        #expect(DictationStore.countWords(in: "") == 0)
    }

    @Test("handles multiple whitespace")
    func multipleWhitespace() {
        #expect(DictationStore.countWords(in: "hello   world") == 2)
        #expect(DictationStore.countWords(in: "  leading and trailing  ") == 3)
    }
}

@Suite("HotkeyConfig")
struct HotkeyConfigTests {
    @Test("shortcut overlaps are symmetric and include modifier prefixes")
    func shortcutPrefixOverlaps() {
        let modifiers: [(UInt16, UInt16, NSEvent.ModifierFlags)] = [
            (55, 54, .command), (59, 62, .control), (58, 61, .option), (56, 60, .shift)
        ]
        for (left, right, flag) in modifiers {
            let chord = HotkeyConfig.combination(modifiers: [flag, .control], keyCode: 2)
            for key in [left, right] {
                let bare = HotkeyConfig(keyCode: key, label: "modifier")
                #expect(ShortcutHotkeyPolicy.hotkeysConflict(bare, chord))
                #expect(ShortcutHotkeyPolicy.hotkeysConflict(chord, bare))
            }
            #expect(!ShortcutHotkeyPolicy.hotkeysConflict(
                HotkeyConfig(keyCode: left, label: "left"), HotkeyConfig(keyCode: right, label: "right")))
        }
        let controlD = HotkeyConfig.combination(modifiers: .control, keyCode: 2)
        let controlShiftD = HotkeyConfig.combination(modifiers: [.control, .shift], keyCode: 2)
        #expect(ShortcutHotkeyPolicy.hotkeysConflict(controlD, controlShiftD))
        #expect(ShortcutHotkeyPolicy.hotkeysConflict(controlShiftD, controlD))
        #expect(!ShortcutHotkeyPolicy.hotkeysConflict(controlD, .combination(modifiers: .control, keyCode: 3)))
        #expect(!ShortcutHotkeyPolicy.hotkeysConflict(controlD, .combination(modifiers: .option, keyCode: 2)))
        #expect(!ShortcutHotkeyPolicy.hotkeysConflict(controlD, .quilDefault))
    }

    @Test("activation changes require idle dictation and no held shortcut or shortcut capture")
    func activationChangesRequireIdle() {
        for state in [DictationState.idle, .preparing, .recording, .transcribing] {
            for hasHotkeySession in [false, true] {
                for isCapturingShortcut in [false, true] {
                    let reason = ShortcutHotkeyPolicy.dictationActivationUnavailableReason(
                        state: state, hasHotkeySession: hasHotkeySession,
                        isCapturingShortcut: isCapturingShortcut
                    )
                    #expect((reason == nil) == (state == .idle && !hasHotkeySession && !isCapturingShortcut))
                }
            }
        }
    }


    @Test("default is Right Option")
    func defaultConfig() {
        let config = HotkeyConfig.default
        #expect(config.keyCode == 61)
        #expect(config.label == "Right Option")
    }

    @Test("computer use default is Right Cmd")
    func computerUseDefaultConfig() {
        let config = HotkeyConfig.computerUseDefault
        #expect(config.keyCode == 54)
        #expect(config.label == "Right Cmd")
    }

    @Test("Conflicting Computer Use defaults stay unassigned across restarts")
    func unassignedComputerUseShortcut() throws {
        let commandChord = HotkeyConfig.combination(modifiers: [.command, .shift], keyCode: 111)
        for dictation in [HotkeyConfig.computerUseDefault, commandChord] {
            var config = AppConfig()
            config.dictationHotkey = dictation
            // Older builds could persist Right Command next to a conflicting dictation shortcut.
            let migrated = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
            #expect(migrated.computerUseHotkey == .unassigned)
            config = migrated
            config.dictationHotkey = .default
            config.enableComputerUseHotkey = true
            let restored = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
            #expect(restored.computerUseHotkey == .unassigned)
            #expect(!restored.enableComputerUseHotkey)
            #expect(ShortcutAssignment.value(for: restored.computerUseHotkey) == "none")
        }
        var config = AppConfig()
        config.reconcileOptionalShortcuts()
        #expect(config.computerUseHotkey == .computerUseDefault)
        config.enableMeetingRecordingHotkey = true
        config.reconcileOptionalShortcuts()
        #expect(config.computerUseHotkey == .unassigned)
    }

    @Test("Optional defaults yield to active owners and keep explicit alternatives across reloads")
    func optionalShortcutDefaults() throws {
        for shortcut in OptionalShortcut.all {
            for owner in OptionalShortcut.all where owner.target != shortcut.target {
                var config = AppConfig()
                config[keyPath: owner.target.keyPath] = shortcut.defaultKey
                config[keyPath: owner.enabled] = true
                config.reconcileOptionalShortcuts()
                let overlaps = owner.target != .feedbackCapture && shortcut.target != .feedbackCapture
                    || shortcut.defaultKey.isCombination
                #expect(config[keyPath: shortcut.target.keyPath] == (overlaps ? .unassigned : shortcut.defaultKey))
                #expect(config[keyPath: owner.target.keyPath] == shortcut.defaultKey)
            }
            var config = AppConfig()
            let custom = HotkeyConfig.combination(modifiers: [.control, .option], keyCode: 40)
            config.dictationHotkey = custom
            config[keyPath: shortcut.target.keyPath] = custom
            let restored = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
            #expect(restored[keyPath: shortcut.target.keyPath] == custom)
            config.dictationHotkey = shortcut.defaultKey
            config[keyPath: shortcut.target.keyPath] = shortcut.defaultKey
            config.reconcileOptionalShortcuts()
            config.dictationHotkey = .default
            config[keyPath: shortcut.enabled] = true
            let unassigned = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
            #expect(unassigned[keyPath: shortcut.target.keyPath] == .unassigned)
            #expect(!unassigned[keyPath: shortcut.enabled])
        }
    }

    @Test("hotkey policy blocks active duplicate shortcuts")
    func hotkeyPolicyBlocksActiveDuplicateShortcuts() {
        #expect(ShortcutHotkeyPolicy.validateDictationHotkey(
            .computerUseDefault,
            computerUseHotkey: .computerUseDefault,
            isComputerUseEnabled: true
        ) == .conflict(message: ShortcutHotkeyPolicy.conflictMessage(with: "Computer Use Command", hotkey: .computerUseDefault)))

        #expect(ShortcutHotkeyPolicy.validateDictationHotkey(
            .computerUseDefault,
            computerUseHotkey: .computerUseDefault,
            isComputerUseEnabled: false
        ) == .updated)

        #expect(ShortcutHotkeyPolicy.validateComputerUseHotkey(
            .default,
            dictationHotkey: .default,
            isComputerUseEnabled: true
        ) == .conflict(message: ShortcutHotkeyPolicy.conflictMessage(with: "Dictation", hotkey: .default)))

        #expect(ShortcutHotkeyPolicy.validateComputerUseHotkey(
            .default,
            dictationHotkey: .default,
            isComputerUseEnabled: false
        ) == .conflict(message: ShortcutHotkeyPolicy.conflictMessage(with: "Dictation", hotkey: .default)))
    }

    @Test("hotkey policy preserves computer use key when rejecting a stale conflict")
    func hotkeyPolicyPreservesComputerUseKeyWhenEnablingWithStaleConflict() {
        let resolution = ShortcutHotkeyPolicy.resolvedComputerUseHotkeyWhenEnabling(
            currentHotkey: .default,
            dictationHotkey: .default
        )

        #expect(resolution.hotkey == .default)
        #expect(!resolution.result.didUpdate)
        #expect(resolution.result.message == ShortcutHotkeyPolicy.conflictMessage(with: "Dictation", hotkey: .default))
    }

    @Test("hotkey policy rejects computer use enable when fallback conflicts with meeting recording")
    func hotkeyPolicyRejectsComputerUseEnableWhenFallbackConflictsWithMeetingRecording() {
        let resolution = ShortcutHotkeyPolicy.resolvedComputerUseHotkeyWhenEnabling(
            currentHotkey: .default,
            dictationHotkey: .default,
            meetingRecordingHotkey: .computerUseDefault,
            isMeetingRecordingEnabled: true
        )

        #expect(resolution.hotkey == .default)
        #expect(resolution.result == .conflict(message: ShortcutHotkeyPolicy.conflictMessage(with: "Dictation", hotkey: .default)))
    }

    @Test("hotkey policy rejects computer use enable when current shortcut conflicts with meeting recording")
    func hotkeyPolicyRejectsComputerUseEnableWhenCurrentShortcutConflictsWithMeetingRecording() {
        let resolution = ShortcutHotkeyPolicy.resolvedComputerUseHotkeyWhenEnabling(
            currentHotkey: .computerUseDefault,
            dictationHotkey: .default,
            meetingRecordingHotkey: .computerUseDefault,
            isMeetingRecordingEnabled: true
        )

        #expect(resolution.hotkey == .computerUseDefault)
        #expect(resolution.result == .conflict(message: ShortcutHotkeyPolicy.conflictMessage(with: "Meeting Recording", hotkey: .computerUseDefault)))
    }

    @Test("combination conflicts ignore unsupported modifier flags")
    func combinationConflictsIgnoreUnsupportedModifierFlags() {
        let visible = HotkeyConfig.combination(modifiers: [.command, .shift], keyCode: 15)
        let withCapsLock = HotkeyConfig.combination(modifiers: [.command, .shift, .capsLock], keyCode: 15)

        #expect(visible.label == "⌘⇧R")
        #expect(withCapsLock.label == "⌘⇧R")
        #expect(visible.combinationModifiers == withCapsLock.combinationModifiers)
        #expect(ShortcutHotkeyPolicy.hotkeysConflict(visible, withCapsLock))
    }

    @Test("meeting recording warns for common global app shortcuts")
    func meetingRecordingWarnsForCommonGlobalAppShortcuts() {
        let result = ShortcutHotkeyPolicy.validateMeetingRecordingHotkey(
            .meetingRecordingDefault,
            dictationHotkey: .default,
            computerUseHotkey: .computerUseDefault,
            isComputerUseEnabled: false
        )

        #expect(result.didUpdate)
        #expect(result.message == ShortcutHotkeyPolicy.commonGlobalShortcutWarning)
    }

    @Test("meeting recording does not warn for uncommon global combinations")
    func meetingRecordingDoesNotWarnForUncommonGlobalCombinations() {
        let uncommon = HotkeyConfig.combination(modifiers: [.command, .option, .control], keyCode: 46)
        let result = ShortcutHotkeyPolicy.validateMeetingRecordingHotkey(
            uncommon,
            dictationHotkey: .quilDefault,
            computerUseHotkey: .computerUseDefault,
            isComputerUseEnabled: false
        )

        #expect(result == .updated)
    }

    @Test("label for known key codes")
    func knownKeyCodes() {
        #expect(HotkeyConfig.label(for: 55) == "Left Cmd")
        #expect(HotkeyConfig.label(for: 54) == "Right Cmd")
        #expect(HotkeyConfig.label(for: 63) == "Fn")
        #expect(HotkeyConfig.label(for: 59) == "Left Ctrl")
        #expect(HotkeyConfig.label(for: 62) == "Right Ctrl")
        #expect(HotkeyConfig.label(for: 58) == "Left Option")
        #expect(HotkeyConfig.label(for: 61) == "Right Option")
        #expect(HotkeyConfig.label(for: 56) == "Left Shift")
        #expect(HotkeyConfig.label(for: 60) == "Right Shift")
    }

    @Test("display label uses keyboard symbols")
    func displayLabelUsesKeyboardSymbols() {
        #expect(HotkeyConfig.default.displayLabel == "Right ⌥")
        #expect(HotkeyConfig.computerUseDefault.displayLabel == "Right ⌘")
        #expect(HotkeyConfig.meetingRecordingDefault.displayLabel == "⌘⇧R")
        #expect(HotkeyConfig(keyCode: 62, label: "Right Ctrl").displayLabel == "Right ⌃")
        #expect(HotkeyConfig(keyCode: 63, label: "Fn").displayLabel == "fn")
    }

    @Test("unknown key code returns nil")
    func unknownKeyCode() {
        #expect(HotkeyConfig.label(for: 0) == nil)
        #expect(HotkeyConfig.label(for: 100) == nil)
    }

    @Test("combination labels cover digits, Space, punctuation, arrows, and function keys")
    func combinationLabelsCoverNonLetterKeys() {
        #expect(HotkeyConfig.combination(modifiers: [.control, .option], keyCode: 49).label == "⌃⌥Space")
        #expect(HotkeyConfig.combination(modifiers: .command, keyCode: 18).label == "⌘1")
        #expect(HotkeyConfig.combination(modifiers: [.command, .shift], keyCode: 44).label == "⌘⇧/")
        #expect(HotkeyConfig.combination(modifiers: .control, keyCode: 126).label == "⌃↑")
        #expect(HotkeyConfig.combination(modifiers: [.option, .function, .numericPad], keyCode: 96).label == "⌥F5")
        #expect(HotkeyConfig.keyLabel(for: 53) == nil)
        #expect(HotkeyConfig.keyLabel(for: 36) == nil)
        #expect(HotkeyConfig.keyLabel(for: 55) == nil)
    }

    @Test("dictation accepts bare modifiers and chords, never Shift-only or unsupported keys")
    func dictationShortcutValidity() {
        #expect(HotkeyConfig.default.isValidVoiceShortcut)
        #expect(HotkeyConfig(keyCode: 63, label: "Fn").isValidVoiceShortcut)
        #expect(HotkeyConfig.combination(modifiers: [.control, .option], keyCode: 49).isValidVoiceShortcut)
        #expect(HotkeyConfig.combination(modifiers: [.command, .control, .option, .shift], keyCode: 2).isValidVoiceShortcut)
        #expect(HotkeyConfig.combination(modifiers: [.option, .shift], keyCode: 123).isValidVoiceShortcut)

        #expect(HotkeyConfig.combination(modifiers: [.command, .shift], keyCode: 9).isValidVoiceShortcut)

        // Dedicated keys are safe as single-key shortcuts for Stream Deck,
        // foot pedals, and remappers; ordinary function keys are not.
        for keyCode: UInt16 in [105, 107, 113, 106, 64, 79, 80, 90] {
            #expect(HotkeyConfig.combination(modifiers: [], keyCode: keyCode).isValidDictationShortcut)
        }
        #expect(!HotkeyConfig.combination(modifiers: [], keyCode: 122).isValidDictationShortcut)
        #expect(!HotkeyConfig.combination(modifiers: [], keyCode: 0).isValidDictationShortcut)

        #expect(!HotkeyConfig.combination(modifiers: .shift, keyCode: 2).isValidVoiceShortcut)
        // Automatic paste is Command plus whichever key types "v" in the current layout.
        #expect(!HotkeyConfig.combination(modifiers: .command, keyCode: 47).isValidVoiceShortcut)
        #expect(!HotkeyConfig.combination(modifiers: .command, keyCode: 2).isValidVoiceShortcut)
        for keyCode: UInt16 in [18, 49, 123, 122, 90] {
            #expect(HotkeyConfig.combination(modifiers: .command, keyCode: keyCode).isValidVoiceShortcut)
        }
        #expect(!HotkeyConfig.combination(modifiers: [.capsLock, .function], keyCode: 2).isValidVoiceShortcut)
        #expect(!HotkeyConfig.combination(modifiers: .command, keyCode: 36).isValidVoiceShortcut)
        #expect(!HotkeyConfig(keyCode: 0, label: "A").isValidVoiceShortcut)
        #expect(!HotkeyConfig(keyCode: UInt16.max, label: "⌘D", combinationModifiers: nil, combinationKeyCode: 2)
            .isValidVoiceShortcut)
    }

    @Test("dictation policy rejects invalid chords, conflicts, and warns about common app shortcuts")
    func dictationPolicyForCombinations() {
        let chord = HotkeyConfig.combination(modifiers: [.control, .option], keyCode: 49)
        #expect(ShortcutHotkeyPolicy.validateDictationHotkey(
            chord,
            computerUseHotkey: .computerUseDefault,
            isComputerUseEnabled: true
        ) == .updated)
        #expect(ShortcutHotkeyPolicy.validateDictationHotkey(
            HotkeyConfig.combination(modifiers: .shift, keyCode: 2),
            computerUseHotkey: .computerUseDefault,
            isComputerUseEnabled: false
        ) == .conflict(message: ShortcutHotkeyPolicy.voiceShortcutMessage))
        #expect(ShortcutHotkeyPolicy.validateDictationHotkey(
            .meetingRecordingDefault,
            computerUseHotkey: .computerUseDefault,
            isComputerUseEnabled: false,
            meetingRecordingHotkey: .meetingRecordingDefault,
            isMeetingRecordingEnabled: true
        ) == .conflict(message: ShortcutHotkeyPolicy.conflictMessage(with: "Meeting Recording", hotkey: .meetingRecordingDefault)))
        #expect(ShortcutHotkeyPolicy.validateDictationHotkey(
            .meetingRecordingDefault,
            computerUseHotkey: .computerUseDefault,
            isComputerUseEnabled: false
        ) == .updated(notice: ShortcutHotkeyPolicy.commonGlobalShortcutWarning))
        #expect(ShortcutHotkeyPolicy.validateMeetingRecordingHotkey(
            .meetingRecordingDefault,
            dictationHotkey: .meetingRecordingDefault,
            computerUseHotkey: .computerUseDefault,
            isComputerUseEnabled: false
        ) == .conflict(message: ShortcutHotkeyPolicy.conflictMessage(with: "Dictation", hotkey: .meetingRecordingDefault)))
        #expect(ShortcutHotkeyPolicy.validateQuilHotkey(
            HotkeyConfig.combination(modifiers: .control, keyCode: 12),
            dictationHotkey: HotkeyConfig.combination(modifiers: [.control, .capsLock], keyCode: 12),
            computerUseHotkey: .computerUseDefault,
            isComputerUseEnabled: false,
            meetingRecordingHotkey: .meetingRecordingDefault,
            isMeetingRecordingEnabled: false
        ) == .conflict(message: ShortcutHotkeyPolicy.conflictMessage(with: "Dictation", hotkey: .combination(modifiers: .control, keyCode: 12))))
    }

    @Test("combination dictation shortcuts round-trip and invalid saved shortcuts fall back")
    func dictationShortcutConfigRoundTrip() throws {
        var config = AppConfig()
        #expect(config.dictationCombinationActivation == .pushToTalk)
        config.dictationHotkey = HotkeyConfig.combination(modifiers: [.control, .option], keyCode: 49)
        config.dictationCombinationActivation = .toggle
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        #expect(decoded.dictationHotkey == config.dictationHotkey)
        #expect(decoded.dictationCombinationActivation == .toggle)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["dictation_combination_activation"] as? String == "toggle")

        let unknownActivation = try JSONDecoder().decode(
            AppConfig.self,
            from: Data(#"{"dictation_combination_activation": "double_tap"}"#.utf8)
        )
        #expect(unknownActivation.dictationCombinationActivation == .pushToTalk)

        let orphanedToggle = try JSONDecoder().decode(
            AppConfig.self, from: Data(#"{"dictation_combination_activation": "toggle"}"#.utf8)
        )
        #expect(orphanedToggle.dictationCombinationActivation == .pushToTalk)
        #expect(!orphanedToggle.isDictationCombinationToggle)
        #expect(orphanedToggle.dictationStartPrompt == "Hold \(HotkeyConfig.default.label) to dictate")
        #expect(decoded.isDictationCombinationToggle)
        #expect(decoded.dictationStartPrompt == "Press \(decoded.dictationHotkey.label) to dictate")

        for invalid in [
            #"{"keyCode": 65535, "label": "⇧A", "combinationModifiers": 131072, "combinationKeyCode": 0}"#,
            #"{"keyCode": 65535, "label": "⌘↩", "combinationModifiers": 1048576, "combinationKeyCode": 36}"#,
            #"{"keyCode": 65535, "label": "⌘?", "combinationModifiers": 1048576}"#,
        ] {
            let json = #"{"dictation_hotkey": "# + invalid + "}"
            let fallback = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
            #expect(fallback.dictationHotkey == .default)
        }
    }
}

@Suite("AppConfig — appearance fields")
struct AppConfigAppearanceTests {

    @Test("soundEnabled defaults to true")
    func soundEnabledDefault() {
        let config = AppConfig()
        #expect(config.soundEnabled == true)
    }

    @Test("Quill sounds default to enabled")
    func quilSoundEnabledDefault() {
        let config = AppConfig()
        #expect(config.quilSoundEnabled == true)
    }

    @Test("muteSystemAudioDuringDictation defaults to false")
    func muteSystemAudioDuringDictationDefault() {
        let config = AppConfig()
        #expect(config.muteSystemAudioDuringDictation == false)
    }

    @Test("pauseMediaDuringDictation defaults to false")
    func pauseMediaDuringDictationDefault() {
        let config = AppConfig()
        #expect(config.pauseMediaDuringDictation == false)
    }

    @Test("recordingColorHex defaults to Catppuccin Mocha base")
    func recordingColorHexDefault() {
        let config = AppConfig()
        #expect(config.recordingColorHex == "1e1e2e")
    }

    @Test("soundEnabled round-trips through JSON")
    func soundEnabledRoundTrip() throws {
        var config = AppConfig()
        config.soundEnabled = false
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        #expect(decoded.soundEnabled == false)
    }

    @Test("Quill sound preference round-trips independently from dictation sounds")
    func quilSoundEnabledRoundTrip() throws {
        var config = AppConfig()
        config.soundEnabled = true
        config.quilSoundEnabled = false
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        #expect(decoded.soundEnabled == true)
        #expect(decoded.quilSoundEnabled == false)
    }

    @Test("muteSystemAudioDuringDictation round-trips through JSON")
    func muteSystemAudioDuringDictationRoundTrip() throws {
        var config = AppConfig()
        config.muteSystemAudioDuringDictation = true
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        #expect(decoded.muteSystemAudioDuringDictation == true)
    }

    @Test("pauseMediaDuringDictation round-trips through JSON")
    func pauseMediaDuringDictationRoundTrip() throws {
        var config = AppConfig()
        config.pauseMediaDuringDictation = true
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        #expect(decoded.pauseMediaDuringDictation == true)
    }

    @Test("recordingColorHex round-trips through JSON")
    func recordingColorHexRoundTrip() throws {
        var config = AppConfig()
        config.recordingColorHex = "303446"
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        #expect(decoded.recordingColorHex == "303446")
    }

    @Test("unknown JSON keys are ignored — soundEnabled falls back to default")
    func soundEnabledFallsBackOnMissingKey() throws {
        let json = Data("{}".utf8)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: json)
        #expect(decoded.soundEnabled == true)
    }

    @Test("missing Quill sound preference falls back to enabled")
    func quilSoundEnabledFallsBackOnMissingKey() throws {
        let json = Data("{}".utf8)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: json)
        #expect(decoded.quilSoundEnabled == true)
    }

    @Test("unknown JSON keys are ignored — muteSystemAudioDuringDictation falls back to default")
    func muteSystemAudioDuringDictationFallsBackOnMissingKey() throws {
        let json = Data("{}".utf8)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: json)
        #expect(decoded.muteSystemAudioDuringDictation == false)
    }

    @Test("unknown JSON keys are ignored — pauseMediaDuringDictation falls back to default")
    func pauseMediaDuringDictationFallsBackOnMissingKey() throws {
        let json = Data("{}".utf8)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: json)
        #expect(decoded.pauseMediaDuringDictation == false)
    }

    @Test("unknown JSON keys are ignored — recordingColorHex falls back to default")
    func recordingColorHexFallsBackOnMissingKey() throws {
        let json = Data("{}".utf8)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: json)
        #expect(decoded.recordingColorHex == "1e1e2e")
    }

    @Test("soundEnabled CodingKey is sound_enabled")
    func soundEnabledCodingKey() throws {
        var config = AppConfig()
        config.soundEnabled = false
        let data = try JSONEncoder().encode(config)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(json?["sound_enabled"] as? Bool == false)
    }

    @Test("Quill sound CodingKey is quil_sound_enabled")
    func quilSoundEnabledCodingKey() throws {
        var config = AppConfig()
        config.quilSoundEnabled = false
        let data = try JSONEncoder().encode(config)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(json?["quil_sound_enabled"] as? Bool == false)
    }

    @Test("muteSystemAudioDuringDictation CodingKey is mute_system_audio_during_dictation")
    func muteSystemAudioDuringDictationCodingKey() throws {
        var config = AppConfig()
        config.muteSystemAudioDuringDictation = true
        let data = try JSONEncoder().encode(config)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(json?["mute_system_audio_during_dictation"] as? Bool == true)
    }

    @Test("pauseMediaDuringDictation CodingKey is pause_media_during_dictation")
    func pauseMediaDuringDictationCodingKey() throws {
        var config = AppConfig()
        config.pauseMediaDuringDictation = true
        let data = try JSONEncoder().encode(config)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(json?["pause_media_during_dictation"] as? Bool == true)
    }

    @Test("recordingColorHex CodingKey is recording_color_hex")
    func recordingColorHexCodingKey() throws {
        var config = AppConfig()
        config.recordingColorHex = "eff1f5"
        let data = try JSONEncoder().encode(config)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(json?["recording_color_hex"] as? String == "eff1f5")
    }
}

struct ParakeetUnifiedPlanTests {

    private func installPlan(in root: URL) throws -> ManagedASRModelPlan {
        let plan = ManagedASRModelPlans.parakeetUnified(modelsRoot: root)
        let installedPaths = [
            "parakeet_unified_encoder_int8.mlmodelc/coremldata.bin",
            "parakeet_unified_encoder_int8.mlmodelc/weights/weight.bin",
            "parakeet_unified_decoder.mlmodelc/coremldata.bin",
            "parakeet_unified_decoder.mlmodelc/weights/weight.bin",
            "parakeet_unified_joint_decision_single_step.mlmodelc/coremldata.bin",
            "parakeet_unified_joint_decision_single_step.mlmodelc/weights/weight.bin",
            "vocab.json",
            "metadata.json",
        ]
        let fm = FileManager.default
        for relativePath in installedPaths {
            let url = plan.cacheDirectory.appendingPathComponent(relativePath)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([0x01]).write(to: url)
        }
        let manifest = ModelDownloadManifest(
            id: plan.modelID,
            version: "test-install",
            files: installedPaths.map { relativePath in
                ModelDownloadFile(
                    relativePath: relativePath,
                    remoteURL: URL(string: "https://example.com/model")!,
                    expectedByteCount: 1
                )
            }
        )
        try plan.recordSuccessfulInstallation(manifest)
        return plan
    }

    @Test("Parakeet Unified plan detects a complete install")
    func completeInstallIsAvailable() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("pu-plan-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let plan = try installPlan(in: root)
        #expect(plan.isAvailableLocally(fileManager: fm))
    }

    @Test("Parakeet Unified plan rejects installs with a missing artifact")
    func missingArtifactIsNotAvailable() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("pu-plan-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let plan = try installPlan(in: root)
        try? fm.removeItem(at: plan.cacheDirectory.appendingPathComponent("vocab.json"))
        #expect(!plan.isAvailableLocally(fileManager: fm))
        try? fm.removeItem(at: plan.cacheDirectory.appendingPathComponent("parakeet_unified_decoder.mlmodelc"))
        #expect(!plan.isAvailableLocally(fileManager: fm))
    }

    @Test("Parakeet Unified plan rejects an incomplete mlmodelc bundle")
    func incompleteBundleIsNotAvailable() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("pu-plan-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let plan = try installPlan(in: root)
        try? fm.removeItem(
            at: plan.cacheDirectory
                .appendingPathComponent("parakeet_unified_encoder_int8.mlmodelc/weights/weight.bin")
        )
        #expect(!plan.isAvailableLocally(fileManager: fm))
    }
}

struct ParakeetLanguageTests {

    @Test("ParakeetLanguage resolves auto and pinned ISO codes")
    func resolvesAutoAndPinned() {
        #expect(ParakeetLanguage.resolved(nil) == .auto)
        #expect(ParakeetLanguage.resolved("") == .auto)
        #expect(ParakeetLanguage.resolved("auto") == .auto)
        #expect(ParakeetLanguage.resolved("en") == .english)
        #expect(ParakeetLanguage.resolved("EL") == .greek)
        #expect(ParakeetLanguage.resolved("bogus") == .auto)
    }

    @Test("ParakeetLanguage exposes labels and ISO codes")
    func exposesLabelsAndCodes() {
        #expect(ParakeetLanguage.auto.isoCode == nil)
        #expect(ParakeetLanguage.auto.label == "Auto-detect")
        #expect(ParakeetLanguage.english.isoCode == "en")
        #expect(ParakeetLanguage.english.label == "English")
        #expect(ParakeetLanguage.allCases.count == 29)
    }

    @Test("ParakeetLanguage selection survives config encode/decode round-trip")
    func persistenceRoundTrip() throws {
        var config = AppConfig()
        config.parakeetLanguage = ParakeetLanguage.german.rawValue

        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)

        #expect(decoded.resolvedParakeetLanguage == .german)
    }
}

@Suite("OpenAIDictationProvider")
struct OpenAIDictationProviderTests {
    @Test("DictationProvider resolves raw values")
    func providerResolution() {
        #expect(DictationProvider.resolved("local") == .local)
        #expect(DictationProvider.resolved("openAI") == .openAI)
        #expect(DictationProvider.resolved("gemini") == .gemini)
        #expect(DictationProvider.resolved("openRouter") == .openRouter)
        #expect(DictationProvider.resolved(nil) == .local)
        #expect(DictationProvider.resolved("bogus") == .local)
    }

    @Test("AppConfig persists provider settings")
    func configRoundTrip() throws {
        var config = AppConfig()
        config.dictationProvider = DictationProvider.openRouter.rawValue
        config.openaiDictationModel = "gpt-transcribe"
        config.openRouterDictationModel = "provider/transcribe"
        let data = try JSONEncoder().encode(config)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(json?["dictation_provider"] as? String == "openRouter")
        #expect(json?["openai_dictation_model"] as? String == "gpt-transcribe")
        #expect(json?["openrouter_dictation_model"] as? String == "provider/transcribe")

        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        #expect(decoded.resolvedDictationProvider == .openRouter)
        #expect(decoded.openaiDictationModel == "gpt-transcribe")
        #expect(decoded.openRouterDictationModel == "provider/transcribe")
    }

    @Test("AppConfig defaults provider settings when keys are missing or invalid")
    func configDefaultsForMissingProviderSettings() throws {
        let missing = try JSONDecoder().decode(AppConfig.self, from: Data("{}".utf8))
        #expect(missing.resolvedDictationProvider == .local)
        #expect(missing.openaiDictationModel == OpenAITranscriptionClient.defaultModel)
        #expect(missing.openRouterDictationModel.isEmpty)

        let invalidJSON = Data("{\"dictation_provider\":\"bogus\"}".utf8)
        let invalid = try JSONDecoder().decode(AppConfig.self, from: invalidJSON)
        #expect(invalid.resolvedDictationProvider == .local)
        #expect(invalid.openaiDictationModel == OpenAITranscriptionClient.defaultModel)
    }

    @Test("OpenAITranscriptionClient normalizes empty model")
    func normalizeModel() {
        #expect(OpenAITranscriptionClient.normalizeModel("") == OpenAITranscriptionClient.defaultModel)
        #expect(OpenAITranscriptionClient.normalizeModel("  gpt-transcribe  ") == "gpt-transcribe")
    }

    @Test("hosted model menus are hidden without provider credentials")
    func hostedModelVisibilityWithoutCredentials() {
        let visibility = HostedDictationModelVisibility.resolve(
            openAIAPIKey: "  ",
            openRouterAPIKey: "  "
        )

        #expect(visibility.visibleProviders.isEmpty)
        #expect(!visibility.shows(.openAI))
        #expect(!visibility.shows(.openRouter))
    }

    @Test("hosted model menus show only providers with credentials")
    func hostedModelVisibilityWithProviderCredentials() {
        let openAIOnly = HostedDictationModelVisibility.resolve(
            openAIAPIKey: " sk-openai ",
            openRouterAPIKey: ""
        )
        #expect(openAIOnly.visibleProviders == [.openAI])

        let openRouterOnly = HostedDictationModelVisibility.resolve(
            openAIAPIKey: "",
            openRouterAPIKey: " sk-or-legacy "
        )
        #expect(openRouterOnly.visibleProviders == [.openRouter])

        let both = HostedDictationModelVisibility.resolve(
            openAIAPIKey: "sk-openai",
            openRouterAPIKey: "sk-or-oauth"
        )
        #expect(both.visibleProviders == [.openAI, .openRouter])
    }

    @Test("Realtime session update uses current transcription schema")
    func realtimeSessionUpdate() throws {
        let data = try #require(OpenAIRealtimeProtocol.sessionUpdate(model: "gpt-live-transcribe").data(using: .utf8))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["type"] as? String == "session.update")
        let session = try #require(json["session"] as? [String: Any])
        #expect(session["type"] as? String == "transcription")
        let audio = try #require(session["audio"] as? [String: Any])
        let input = try #require(audio["input"] as? [String: Any])
        let format = try #require(input["format"] as? [String: Any])
        #expect(format["type"] as? String == "audio/pcm")
        #expect(format["rate"] as? Int == 24_000)
        let transcription = try #require(input["transcription"] as? [String: Any])
        #expect(transcription["model"] as? String == "gpt-live-transcribe")
        #expect(input["turn_detection"] is NSNull)
    }

    @Test("Realtime PCM encoder resamples and clips")
    func realtimePCMEncoder() {
        var encoder = OpenAIRealtimePCMEncoder()
        let first = encoder.encode([-2, 0, 2])
        let second = encoder.encode([0, 0])
        #expect(!first.isEmpty)
        #expect(!second.isEmpty)
        #expect(first.count.isMultiple(of: 2))
        let firstPCM = first.withUnsafeBytes { $0.loadUnaligned(as: Int16.self) }
        #expect(Int16(littleEndian: firstPCM) == Int16.min)

        let samples = (0..<257).map { index in
            Float(sin(Double(index) * 0.07))
        }
        var oneShotEncoder = OpenAIRealtimePCMEncoder()
        let oneShot = oneShotEncoder.encode(samples)
        var chunkedEncoder = OpenAIRealtimePCMEncoder()
        var chunked = Data()
        chunked.append(chunkedEncoder.encode(Array(samples[..<79])))
        chunked.append(chunkedEncoder.encode(Array(samples[79..<181])))
        chunked.append(chunkedEncoder.encode(Array(samples[181...])))
        #expect(chunked == oneShot)
    }
}
