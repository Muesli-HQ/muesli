import CryptoKit
import Foundation
import MuesliCore
import Testing
@testable import MuesliNativeApp

@Suite("DictationModelUpdates")
struct DictationModelUpdateTests {
    private func sampleRelease(
        slot: String = DictationModelSlot.cohereNanoID,
        sequence: Int = 2,
        repo: String = "Muesli-HQ/cohere-transcribe-2.0-nano-metal-q8q4",
        revision: String = String(repeating: "a", count: 40),
        minimumAppVersion: String? = "0.8.7",
        minimumMacOSVersion: Int? = 26,
        weightsSize: Int64 = 128,
        weightsSHA: String = String(repeating: "1", count: 64)
    ) -> DictationModelRelease {
        DictationModelRelease(
            slot: slot,
            version: "Cohere Transcribe 2 Nano",
            sequence: sequence,
            runtime: .cohereMetal4,
            notes: "Faster Metal 4 quantization",
            minimumAppVersion: minimumAppVersion,
            minimumMacOSVersion: minimumMacOSVersion,
            repo,
            revision,
            [
                ("weights.bin", weightsSize, weightsSHA),
                ("index.json", 16, String(repeating: "2", count: 64)),
                ("vocab.json", 16, String(repeating: "3", count: 64)),
                ("alignment.json", 16, String(repeating: "4", count: 64)),
            ]
        )
    }

    @Test("verifies Sparkle Ed25519 signature and rejects tampered or unsigned catalogs")
    func signatureVerification() throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let publicKeyB64 = privateKey.publicKey.rawRepresentation.base64EncodedString()
        let release = sampleRelease(sequence: 3, minimumAppVersion: "0.8.10")
        let data = try JSONEncoder().encode(DictationModelCatalog.Document(schema: 1, releases: [release]))
        let sig = try privateKey.signature(for: data).base64EncodedString().data(using: .utf8)!

        let latest = try DictationModelCatalog.latestReleases(
            catalog: data,
            signature: sig,
            publicKey: publicKeyB64,
            appVersion: "0.8.10",
            macOSMajorVersion: 26
        )
        #expect(latest[DictationModelSlot.cohereNanoID]?.sequence == 3)

        // Unsigned catalog is rejected unless allowUnsigned is explicitly set.
        #expect(throws: DictationModelCatalog.CatalogError.self) {
            _ = try DictationModelCatalog.latestReleases(
                catalog: data,
                signature: nil,
                publicKey: publicKeyB64,
                appVersion: "0.8.10",
                macOSMajorVersion: 26,
                allowUnsigned: false
            )
        }

        // Tampered payload fails Ed25519 verification.
        var tampered = data
        tampered.append(UInt8(ascii: " "))
        #expect(throws: DictationModelCatalog.CatalogError.self) {
            _ = try DictationModelCatalog.latestReleases(
                catalog: tampered,
                signature: sig,
                publicKey: publicKeyB64,
                appVersion: "0.8.10",
                macOSMajorVersion: 26
            )
        }
    }

    @Test("gates Metal 4 releases strictly to macOS 26+ and honors minimum_app_version")
    func osAndAppVersionGating() throws {
        let release = sampleRelease(sequence: 3, minimumAppVersion: "0.8.11", minimumMacOSVersion: 26)
        let data = try JSONEncoder().encode(DictationModelCatalog.Document(schema: 1, releases: [release]))

        // macOS 15 skips Metal 4 releases completely (both bundled and catalog).
        let onMacOS15 = try DictationModelCatalog.latestReleases(
            catalog: data,
            signature: nil,
            publicKey: "",
            appVersion: "0.8.11",
            macOSMajorVersion: 15,
            allowUnsigned: true
        )
        #expect(onMacOS15.isEmpty)

        // macOS 26 on app 0.8.10 skips sequence 3 (requires 0.8.11), keeping bundled sequence 2.
        let onOldApp = try DictationModelCatalog.latestReleases(
            catalog: data,
            signature: nil,
            publicKey: "",
            appVersion: "0.8.10",
            macOSMajorVersion: 26,
            allowUnsigned: true
        )
        #expect(onOldApp[DictationModelSlot.cohereNanoID]?.sequence == 2)

        // macOS 26 on app 0.8.11 accepts sequence 3.
        let onNewApp = try DictationModelCatalog.latestReleases(
            catalog: data,
            signature: nil,
            publicKey: "",
            appVersion: "0.8.11",
            macOSMajorVersion: 26,
            allowUnsigned: true
        )
        #expect(onNewApp[DictationModelSlot.cohereNanoID]?.sequence == 3)

        // Bundled Cohere DFlash v2 releases require app 0.8.10+ so 0.8.7-0.8.9 builds ignore them.
        let stdSlot = try #require(DictationModelSlot.slot(id: DictationModelSlot.cohereStandardID))
        let nanoSlot = try #require(DictationModelSlot.slot(id: DictationModelSlot.cohereNanoID))
        #expect(DictationModelRelease.cohereStandardMetalV2.validationFailure(for: stdSlot, appVersion: "0.8.9", macOSMajorVersion: 26) != nil)
        #expect(DictationModelRelease.cohereNanoMetalV2.validationFailure(for: nanoSlot, appVersion: "0.8.9", macOSMajorVersion: 26) != nil)
        #expect(DictationModelRelease.cohereStandardMetalV2.validationFailure(for: stdSlot, appVersion: "0.8.10", macOSMajorVersion: 26) == nil)
        #expect(DictationModelRelease.cohereNanoMetalV2.validationFailure(for: nanoSlot, appVersion: "0.8.10", macOSMajorVersion: 26) == nil)
        #expect(DictationModelRelease.cohereStandardMetalV1.validationFailure(for: stdSlot, appVersion: "0.8.7", macOSMajorVersion: 26) == nil)
        #expect(DictationModelRelease.cohereNanoMetalV1.validationFailure(for: nanoSlot, appVersion: "0.8.7", macOSMajorVersion: 26) == nil)
    }

    @Test("skips unknown future runtimes while keeping valid releases")
    func forwardCompatibleDecoding() throws {
        let json = """
        {
          "schema": 1,
          "releases": [
            {
              "slot": "future-slot",
              "version": "Future ASR",
              "sequence": 9,
              "runtime": "future-ane-v9",
              "repo": "Muesli-HQ/future",
              "revision": "\(String(repeating: "f", count: 40))",
              "files": []
            },
            {
              "slot": "\(DictationModelSlot.cohereNanoID)",
              "version": "Cohere Transcribe 2 Nano",
              "sequence": 3,
              "runtime": "cohere-metal4",
              "repo": "Muesli-HQ/cohere-transcribe-2.0-nano-metal-q8q4",
              "revision": "\(String(repeating: "b", count: 40))",
              "minimum_macos_version": 26,
              "files": [
                {"path": "weights.bin", "size": 100, "sha256": "\(String(repeating: "1", count: 64))"},
                {"path": "index.json", "size": 10, "sha256": "\(String(repeating: "2", count: 64))"},
                {"path": "vocab.json", "size": 10, "sha256": "\(String(repeating: "3", count: 64))"},
                {"path": "alignment.json", "size": 10, "sha256": "\(String(repeating: "4", count: 64))"}
              ]
            }
          ]
        }
        """
        let latest = try DictationModelCatalog.latestReleases(
            catalog: Data(json.utf8),
            signature: nil,
            publicKey: "",
            appVersion: "0.8.7",
            macOSMajorVersion: 26,
            allowUnsigned: true
        )
        #expect(latest[DictationModelSlot.cohereNanoID]?.sequence == 3)
    }

    @Test("rejects untrusted repo, path traversal, and missing required files")
    func validationRejectsUnsafeEntries() {
        let slot = DictationModelSlot.slot(id: DictationModelSlot.cohereNanoID)!

        let foreign = sampleRelease(repo: "EvilOrg/cohere-metal")
        #expect(foreign.validationFailure(for: slot, appVersion: "0.8.7", macOSMajorVersion: 26) != nil)

        let traversal = DictationModelRelease(
            slot: slot.id,
            version: "Bad",
            sequence: 2,
            runtime: .cohereMetal4,
            "Muesli-HQ/cohere-transcribe-2.0-nano-metal-q8q4",
            String(repeating: "a", count: 40),
            [
                ("../weights.bin", 10, String(repeating: "1", count: 64)),
                ("index.json", 10, String(repeating: "2", count: 64)),
                ("vocab.json", 10, String(repeating: "3", count: 64)),
                ("alignment.json", 10, String(repeating: "4", count: 64)),
            ]
        )
        #expect(traversal.validationFailure(for: slot, appVersion: "0.8.7", macOSMajorVersion: 26) != nil)

        let incomplete = DictationModelRelease(
            slot: slot.id,
            version: "Incomplete",
            sequence: 2,
            runtime: .cohereMetal4,
            "Muesli-HQ/cohere-transcribe-2.0-nano-metal-q8q4",
            String(repeating: "a", count: 40),
            [("weights.bin", 10, String(repeating: "1", count: 64))]
        )
        #expect(incomplete.validationFailure(for: slot, appVersion: "0.8.7", macOSMajorVersion: 26) != nil)
    }

    @Test("stages with delta reuse, commits atomically, and recovers interrupted swaps")
    func stagingCommitAndRecovery() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let slot = DictationModelSlot.slot(id: DictationModelSlot.cohereNanoID)!
        let live = slot.liveDirectory(modelsRoot: root)
        let v1 = sampleRelease(sequence: 1, revision: String(repeating: "1", count: 40), weightsSize: 64, weightsSHA: String(repeating: "a", count: 64))
        let v2 = sampleRelease(sequence: 2, revision: String(repeating: "2", count: 40), weightsSize: 128, weightsSHA: String(repeating: "b", count: 64))

        // Delta byte count skips unchanged index/vocab/alignment (48 bytes reused).
        #expect(v2.downloadByteCount(replacing: v1) == 128)

        // Install v1.
        let stage1 = try DictationModelInstallation.prepareStaging(for: v1, liveDirectory: live, installed: nil)
        for file in v1.files {
            try Data(repeating: 1, count: Int(file.size)).write(to: stage1.appendingPathComponent(file.path))
        }
        try DictationModelInstallation.commit(v1, staging: stage1, liveDirectory: live)
        #expect(DictationModelInstallation.installedRelease(for: slot, in: live)?.sequence == 1)

        // Stage v2: unchanged files (index.json, vocab.json, alignment.json) are reused automatically.
        let stage2 = try DictationModelInstallation.prepareStaging(for: v2, liveDirectory: live, installed: v1)
        #expect(FileManager.default.fileExists(atPath: stage2.appendingPathComponent("vocab.json").path))
        #expect(!FileManager.default.fileExists(atPath: stage2.appendingPathComponent("weights.bin").path))
        try Data(repeating: 2, count: Int(v2.files[0].size)).write(to: stage2.appendingPathComponent("weights.bin"))
        try DictationModelInstallation.commit(v2, staging: stage2, liveDirectory: live)
        #expect(DictationModelInstallation.installedRelease(for: slot, in: live)?.sequence == 2)

        // Simulate an interrupted swap: move live aside to .retired-* and verify recovery restores it.
        let retired = root.appendingPathComponent(live.lastPathComponent + ".retired-test", isDirectory: true)
        try FileManager.default.moveItem(at: live, to: retired)
        #expect(!FileManager.default.fileExists(atPath: live.path))
        let restored = DictationModelInstallation.recoverInterruptedSwap(for: slot, liveDirectory: live)
        #expect(restored)
        #expect(DictationModelInstallation.installedRelease(for: slot, in: live)?.sequence == 2)
    }

    @Test("recognizes legacy MLX installs as sequence 0 for opt-in Metal 4 upgrade without fooling swap recovery")
    func legacyMLXUpgradeDetection() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let proSlot = DictationModelSlot.slot(id: DictationModelSlot.muesliProID)!
        let proLive = proSlot.liveDirectory(modelsRoot: root)

        // Populate legacy MLX Pro decoder WITHOUT encoder: not yet a complete install.
        let mlxProDir = MuesliProASRModel.pro.mlxDecoderPlan(modelsRoot: root).cacheDirectory
        try FileManager.default.createDirectory(at: mlxProDir, withIntermediateDirectories: true)
        for f in ["config.json", "model.safetensors", "tokenizer.json", "LICENSE"] {
            try Data([0x01]).write(to: mlxProDir.appendingPathComponent(f))
        }
        #expect(DictationModelInstallation.installedRelease(for: proSlot, in: proLive, includeLegacyMLX: true) == nil)

        // Add the shared CoreML encoder: now legacy MLX Pro is recognized as sequence 0.
        let encDir = MuesliProASRModel.encoderPlan(modelsRoot: root).cacheDirectory
        for rel in [
            "coreml/AudioEncoder-fp16.mlmodelc/coremldata.bin",
            "coreml/AudioEncoder-fp16.mlmodelc/metadata.json",
            "coreml/AudioEncoder-fp16.mlmodelc/model.mil",
            "coreml/AudioEncoder-fp16.mlmodelc/weights/weight.bin",
            "assets/config.json",
        ] {
            let url = encDir.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([0x01]).write(to: url)
        }
        let detected = DictationModelInstallation.installedRelease(for: proSlot, in: proLive, includeLegacyMLX: true)
        #expect(detected?.sequence == 0)
        #expect(proSlot.bundled.sequence > (detected?.sequence ?? 0))
        // Full Metal bundle bytes must be downloaded when upgrading from legacy MLX (zero reused files).
        let expectedBytes = proSlot.bundled.files.reduce(Int64(0)) { $0 + $1.size }
        #expect(proSlot.bundled.downloadByteCount(replacing: detected) == expectedBytes)

        // With includeLegacyMLX == false (used by recoverInterruptedSwap), missing Metal dir returns nil.
        #expect(DictationModelInstallation.installedRelease(for: proSlot, in: proLive, includeLegacyMLX: false) == nil)

        // Cohere Nano legacy MLX is also recognized as sequence 0.
        let nanoSlot = DictationModelSlot.slot(id: DictationModelSlot.cohereNanoID)!
        let nanoLive = nanoSlot.liveDirectory(modelsRoot: root)
        let mlxNanoDir = CohereTranscribeModel.nano.mlxPlan(modelsRoot: root).cacheDirectory
        try FileManager.default.createDirectory(at: mlxNanoDir, withIntermediateDirectories: true)
        for f in [
            "config.json",
            "model.safetensors",
            "tokenizer.json",
            "alignment_tokenizer.json",
            "cohere_mel_filterbank.bin",
            "cohere_mel_window.bin",
            "LICENSE",
        ] {
            try Data([0x01]).write(to: mlxNanoDir.appendingPathComponent(f))
        }
        #expect(DictationModelInstallation.installedRelease(for: nanoSlot, in: nanoLive, includeLegacyMLX: true)?.sequence == 0)
        #expect(DictationModelInstallation.installedRelease(for: nanoSlot, in: nanoLive, includeLegacyMLX: false) == nil)
    }

    @Test("muesliProMetal4 slot validates required files and honors macOS 26+ gating")
    func muesliProMetalSlotValidation() throws {
        let proSlot = DictationModelSlot.slot(id: DictationModelSlot.muesliProID)!
        let liteSlot = DictationModelSlot.slot(id: DictationModelSlot.muesliLiteID)!
        #expect(proSlot.bundled.validationFailure(for: proSlot, appVersion: "0.8.7", macOSMajorVersion: 26) == nil)
        #expect(liteSlot.bundled.validationFailure(for: liteSlot, appVersion: "0.8.7", macOSMajorVersion: 26) == nil)
        #expect(proSlot.bundled.validationFailure(for: proSlot, appVersion: "0.8.7", macOSMajorVersion: 15) != nil)
        #expect(liteSlot.bundled.validationFailure(for: liteSlot, appVersion: "0.8.7", macOSMajorVersion: 15) != nil)

        let missingTokenizer = DictationModelRelease(
            slot: proSlot.id,
            version: "Bad Pro",
            sequence: 2,
            runtime: .muesliProMetal4,
            "Muesli-HQ/muesli-pro-asr-v1-metal-q8",
            String(repeating: "c", count: 40),
            [
                ("weights.bin", 10, String(repeating: "1", count: 64)),
                ("index.json", 10, String(repeating: "2", count: 64)),
                ("LICENSE", 10, String(repeating: "3", count: 64)),
            ]
        )
        #expect(missingTokenizer.validationFailure(for: proSlot, appVersion: "0.8.7", macOSMajorVersion: 26) != nil)
    }

    private func createSparseFile(at url: URL, byteCount: Int64) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(byteCount))
    }

    @Test("published dictation catalog verifies signature and matches bundled releases")
    func publishedCatalogMatchesBundledReleases() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/models/dictation-models.json")
        let sigURL = url.appendingPathExtension("sig")
        let data = try Data(contentsOf: url)
        let sigData = try Data(contentsOf: sigURL)
        let latestOn0810 = try DictationModelCatalog.latestReleases(
            catalog: data,
            signature: sigData,
            publicKey: DictationModelCatalog.productionPublicKey,
            appVersion: "0.8.10",
            macOSMajorVersion: 26
        )
        let document = try JSONDecoder().decode(DictationModelCatalog.Document.self, from: data)
        var matchedBundledSlots = Set<String>()
        for release in document.releases {
            let slot = try #require(DictationModelSlot.slot(id: release.slot))
            let floor = release.minimumAppVersion ?? "0.8.7"
            #expect(release.validationFailure(for: slot, appVersion: floor, macOSMajorVersion: 26) == nil)
            if release.sequence == slot.bundled.sequence {
                matchedBundledSlots.insert(slot.id)
                #expect(release.revision == slot.bundled.revision)
                #expect(release.repo == slot.bundled.repo)
                #expect(release.minimumAppVersion == slot.bundled.minimumAppVersion)
                #expect(release.files.sorted(by: { $0.path < $1.path }) == slot.bundled.files.sorted(by: { $0.path < $1.path }))
                #expect(latestOn0810[slot.id] == slot.bundled)
            }
        }
        #expect(matchedBundledSlots == Set(DictationModelSlot.all.map(\.id)))

        // Shipped 0.8.9 apps must only accept Cohere sequence 1 from the published catalog (never v2 DFlash).
        for cohereSlotID in [DictationModelSlot.cohereStandardID, DictationModelSlot.cohereNanoID] {
            let slot = try #require(DictationModelSlot.slot(id: cohereSlotID))
            let validFor089 = document.releases.filter {
                $0.slot == cohereSlotID && $0.validationFailure(for: slot, appVersion: "0.8.9", macOSMajorVersion: 26) == nil
            }
            #expect(validFor089.map(\.sequence) == [1])
            let validFor0810 = document.releases.filter {
                $0.slot == cohereSlotID && $0.validationFailure(for: slot, appVersion: "0.8.10", macOSMajorVersion: 26) == nil
            }
            #expect(validFor0810.map(\.sequence).sorted() == [1, 2])
        }
    }

    @MainActor
    @Test("unmarked Cohere v1 installs stay usable offline and offer 30 MB DFlash v2 delta update")
    func unmarkedCohereV1OffersDFlashV2Delta() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cohere-dflash-v1-v2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let nanoSlot = try #require(DictationModelSlot.slot(id: DictationModelSlot.cohereNanoID))
        let stdSlot = try #require(DictationModelSlot.slot(id: DictationModelSlot.cohereStandardID))
        let nanoLive = nanoSlot.liveDirectory(modelsRoot: root)

        // Populate unmarked 0.8.9 v1 Cohere Nano install (4 base files, no draft.bin).
        for file in DictationModelRelease.cohereNanoMetalV1.files {
            try createSparseFile(at: nanoLive.appendingPathComponent(file.path), byteCount: file.size)
        }
        let v1Marker: [String: Any] = [
            "modelID": nanoSlot.cacheFolderName,
            "revision": DictationModelRelease.cohereNanoMetalV1.revision,
            "manifestVersion": DictationModelRelease.cohereNanoMetalV1.revision,
            "files": DictationModelRelease.cohereNanoMetalV1.files.map {
                ["relativePath": $0.path, "expectedByteCount": $0.size]
            },
        ]
        try JSONSerialization.data(withJSONObject: v1Marker)
            .write(to: nanoLive.appendingPathComponent(".muesli-managed-model-complete.json"), options: .atomic)

        // Unmarked v1 must resolve to sequence 1, remain locally available offline, and offer v2 delta.
        let detectedV1 = DictationModelInstallation.installedRelease(for: nanoSlot, in: nanoLive, includeLegacyMLX: false)
        #expect(detectedV1 == .cohereNanoMetalV1)
        #expect(CohereTranscribeModel.nano.isMetalAvailableLocally(modelsRoot: root))
        if CohereTranscribeModel.prefersMetal4Runtime {
            #expect(CohereTranscribeModelStore.isAvailableLocally(model: .nano, modelsRoot: root))
            let resolved = try await ManagedASRModelDownloader.$localOnly.withValue(true) {
                try await CohereTranscribeModelStore.resolvedDirectory(for: .nano, modelsRoot: root, allowDownload: false)
            }
            #expect(resolved == nanoLive)
        }

        let library = ModelLibraryState()
        library.latestDictationReleases[nanoSlot.id] = .cohereNanoMetalV2
        library.installedDictationReleases[nanoSlot.id] = detectedV1
        #expect(library.dictationModelUpdates[nanoSlot.id] == .cohereNanoMetalV2)

        // Delta byte count downloads ONLY draft.bin + draft_index.json (~30 MB), APFS-cloning weights.bin.
        #expect(DictationModelRelease.cohereNanoMetalV2.downloadByteCount(replacing: .cohereNanoMetalV1) == 31_424_512 + 9_675)
        #expect(DictationModelRelease.cohereStandardMetalV2.downloadByteCount(replacing: .cohereStandardMetalV1) == 32_079_872 + 9_939)

        // Staging v2 from v1 reuses all 4 unchanged base files and leaves only draft files to fetch.
        let staging = try DictationModelInstallation.prepareStaging(
            for: .cohereNanoMetalV2,
            liveDirectory: nanoLive,
            installed: detectedV1
        )
        for base in ["weights.bin", "index.json", "vocab.json", "alignment.json"] {
            #expect(FileManager.default.fileExists(atPath: staging.appendingPathComponent(base).path))
        }
        #expect(!FileManager.default.fileExists(atPath: staging.appendingPathComponent("draft.bin").path))
        #expect(!FileManager.default.fileExists(atPath: staging.appendingPathComponent("draft_index.json").path))
        try createSparseFile(at: staging.appendingPathComponent("draft.bin"), byteCount: 31_424_512)
        try createSparseFile(at: staging.appendingPathComponent("draft_index.json"), byteCount: 9_675)
        try DictationModelInstallation.commit(.cohereNanoMetalV2, staging: staging, liveDirectory: nanoLive)

        let detectedV2 = DictationModelInstallation.installedRelease(for: nanoSlot, in: nanoLive, includeLegacyMLX: false)
        #expect(detectedV2 == .cohereNanoMetalV2)
        library.installedDictationReleases[nanoSlot.id] = detectedV2
        #expect(library.dictationModelUpdates[nanoSlot.id] == nil)

        // Interrupted download state must prevent unmarked availability on Standard too.
        let stdLive = stdSlot.liveDirectory(modelsRoot: root)
        for file in DictationModelRelease.cohereStandardMetalV1.files {
            try createSparseFile(at: stdLive.appendingPathComponent(file.path), byteCount: file.size)
        }
        try Data("{}".utf8).write(to: stdLive.appendingPathComponent(".muesli-download-state.json"))
        #expect(!CohereTranscribeModel.standard.isMetalAvailableLocally(modelsRoot: root))

        // Overlapping fresh Metal commits succeed cleanly and skip redundant staging once installed.
        let freshRoot = root.appendingPathComponent("fresh", isDirectory: true)
        try FileManager.default.createDirectory(at: freshRoot, withIntermediateDirectories: true)
        let freshLive = nanoSlot.liveDirectory(modelsRoot: freshRoot)
        let freshStaging = try #require(
            try CohereTranscribeModelStore.prepareFreshMetalStagingIfNeeded(
                for: .nano,
                release: .cohereNanoMetalV2,
                slot: nanoSlot,
                modelsRoot: freshRoot
            )
        )
        for file in DictationModelRelease.cohereNanoMetalV2.files {
            try createSparseFile(at: freshStaging.appendingPathComponent(file.path), byteCount: file.size)
        }
        try CohereTranscribeModelStore.commitMetalReleaseIfNeeded(
            .cohereNanoMetalV2,
            slot: nanoSlot,
            staging: freshStaging,
            liveDirectory: freshLive
        )
        try CohereTranscribeModelStore.commitMetalReleaseIfNeeded(
            .cohereNanoMetalV2,
            slot: nanoSlot,
            staging: freshStaging,
            liveDirectory: freshLive
        )
        #expect(DictationModelInstallation.installedRelease(for: nanoSlot, in: freshLive, includeLegacyMLX: false) == .cohereNanoMetalV2)
        #expect(
            try CohereTranscribeModelStore.prepareFreshMetalStagingIfNeeded(
                for: .nano,
                release: .cohereNanoMetalV2,
                slot: nanoSlot,
                modelsRoot: freshRoot
            ) == nil
        )
    }

    @MainActor
    @Test("unmarked v1 installs stay usable, offer v2 delta update, and preserve shared encoder")
    func unmarkedV1InstallOffersV2AndFreshV2IsUpToDate() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dictation-v1-v2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let proSlot = DictationModelSlot.slot(id: DictationModelSlot.muesliProID)!
        let liteSlot = DictationModelSlot.slot(id: DictationModelSlot.muesliLiteID)!
        let proLive = proSlot.liveDirectory(modelsRoot: root)
        let liteLive = liteSlot.liveDirectory(modelsRoot: root)

        // Populate shared encoder + unmarked 0.8.8 v1 Pro install with exact sparse sizes.
        let encDir = MuesliProASRModel.encoderPlan(modelsRoot: root).cacheDirectory
        for rel in [
            "coreml/AudioEncoder-fp16.mlmodelc/coremldata.bin",
            "coreml/AudioEncoder-fp16.mlmodelc/metadata.json",
            "coreml/AudioEncoder-fp16.mlmodelc/model.mil",
            "coreml/AudioEncoder-fp16.mlmodelc/weights/weight.bin",
            "assets/config.json",
        ] {
            let fileURL = encDir.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([0x01]).write(to: fileURL)
        }
        for file in DictationModelRelease.muesliProMetalV1.files {
            try createSparseFile(at: proLive.appendingPathComponent(file.path), byteCount: file.size)
        }
        let v1Marker: [String: Any] = [
            "modelID": proSlot.cacheFolderName,
            "revision": DictationModelRelease.muesliProMetalV1.revision,
            "manifestVersion": DictationModelRelease.muesliProMetalV1.revision,
            "files": DictationModelRelease.muesliProMetalV1.files.map {
                ["relativePath": $0.path, "expectedByteCount": $0.size]
            },
        ]
        try JSONSerialization.data(withJSONObject: v1Marker)
            .write(to: proLive.appendingPathComponent(".muesli-managed-model-complete.json"), options: .atomic)

        // Unmarked v1 must resolve to sequence 1 (not bundled v2), remain usable, and offer v2 weights-only delta.
        let detectedV1 = DictationModelInstallation.installedRelease(for: proSlot, in: proLive, includeLegacyMLX: false)
        #expect(detectedV1 == .muesliProMetalV1)
        #expect(detectedV1?.sequence == 1)
        #expect(MuesliProASRModel.pro.isMetalAvailableLocally(modelsRoot: root))

        let library = ModelLibraryState()
        library.latestDictationReleases[proSlot.id] = .muesliProMetalV2
        library.installedDictationReleases[proSlot.id] = detectedV1
        #expect(library.dictationModelUpdates[proSlot.id] == .muesliProMetalV2)
        #expect(DictationModelRelease.muesliProMetalV2.downloadByteCount(replacing: detectedV1)
                == DictationModelRelease.muesliProMetalV2.files[0].size)

        if MuesliProASRModel.prefersMetal4Runtime {
            try await ManagedASRModelDownloader.$localOnly.withValue(true) {
                try await MuesliProASRModel.pro.ensureDownloaded(modelsRoot: root)
            }
        }

        // Deleting sibling Lite with only unmarked v1 Pro present must keep the shared encoder.
        for file in DictationModelRelease.muesliLiteMetalV2.files {
            try createSparseFile(at: liteLive.appendingPathComponent(file.path), byteCount: file.size)
        }
        try JSONEncoder().encode(DictationModelRelease.muesliLiteMetalV2)
            .write(to: liteLive.appendingPathComponent(DictationModelInstallation.markerFilename), options: .atomic)
        try MuesliProASRModel.lite.deleteOwnedArtifacts(modelsRoot: root)
        #expect(FileManager.default.fileExists(atPath: encDir.path))
        #expect(MuesliProASRModel.pro.isMetalAvailableLocally(modelsRoot: root))

        // Interrupted download state must block unmarkedLegacy recognition.
        let interruptedLive = root.appendingPathComponent("interrupted-pro", isDirectory: true)
        for file in DictationModelRelease.muesliProMetalV1.files {
            try createSparseFile(at: interruptedLive.appendingPathComponent(file.path), byteCount: file.size)
        }
        try Data("{}".utf8).write(to: interruptedLive.appendingPathComponent(".muesli-download-state.json"))
        #expect(DictationModelInstallation.installedRelease(for: proSlot, in: interruptedLive, includeLegacyMLX: false) == nil)

        // Fresh v2 commit (marker only, no managed completion marker) resolves as sequence 2 with no update.
        let freshLive = root.appendingPathComponent("fresh-pro", isDirectory: true)
        for file in DictationModelRelease.muesliProMetalV2.files {
            try createSparseFile(at: freshLive.appendingPathComponent(file.path), byteCount: file.size)
        }
        try JSONEncoder().encode(DictationModelRelease.muesliProMetalV2)
            .write(to: freshLive.appendingPathComponent(DictationModelInstallation.markerFilename), options: .atomic)
        let detectedV2 = DictationModelInstallation.installedRelease(for: proSlot, in: freshLive, includeLegacyMLX: false)
        #expect(detectedV2 == .muesliProMetalV2)
        #expect(detectedV2?.sequence == 2)
        library.installedDictationReleases[proSlot.id] = detectedV2
        #expect(library.dictationModelUpdates[proSlot.id] == nil)
    }

    @Test("interrupted download state prevents MuesliProASRModel from treating unmarked folder as installed")
    func interruptedDownloadNotAvailableLocally() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dictation-interrupted-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let proSlot = DictationModelSlot.slot(id: DictationModelSlot.muesliProID)!
        let proLive = proSlot.liveDirectory(modelsRoot: root)
        for file in DictationModelRelease.muesliProMetalV1.files {
            try createSparseFile(at: proLive.appendingPathComponent(file.path), byteCount: file.size)
        }
        try Data("{}".utf8).write(to: proLive.appendingPathComponent(".muesli-download-state.json"))
        #expect(!MuesliProASRModel.pro.isMetalAvailableLocally(modelsRoot: root))
    }

    @Test("prepareASR preserves unmarked 0.8.8 v1 install offline without requesting v2")
    func prepareASRPreservesInstalledV1Offline() async throws {
        guard #available(macOS 15, *), MuesliProASRModel.prefersMetal4Runtime else { return }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dictation-prepare-v1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let proSlot = DictationModelSlot.slot(id: DictationModelSlot.muesliProID)!
        let proLive = proSlot.liveDirectory(modelsRoot: root)
        let encDir = MuesliProASRModel.encoderPlan(modelsRoot: root).cacheDirectory
        for rel in [
            "coreml/AudioEncoder-fp16.mlmodelc/coremldata.bin",
            "coreml/AudioEncoder-fp16.mlmodelc/metadata.json",
            "coreml/AudioEncoder-fp16.mlmodelc/model.mil",
            "coreml/AudioEncoder-fp16.mlmodelc/weights/weight.bin",
            "assets/config.json",
        ] {
            let fileURL = encDir.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([0x01]).write(to: fileURL)
        }
        for file in DictationModelRelease.muesliProMetalV1.files {
            try createSparseFile(at: proLive.appendingPathComponent(file.path), byteCount: file.size)
        }
        let v1Marker: [String: Any] = [
            "modelID": proSlot.cacheFolderName,
            "revision": DictationModelRelease.muesliProMetalV1.revision,
            "manifestVersion": DictationModelRelease.muesliProMetalV1.revision,
            "files": DictationModelRelease.muesliProMetalV1.files.map {
                ["relativePath": $0.path, "expectedByteCount": $0.size]
            },
        ]
        let markerURL = proLive.appendingPathComponent(".muesli-managed-model-complete.json")
        let originalMarker = try JSONSerialization.data(withJSONObject: v1Marker)
        try originalMarker.write(to: markerURL, options: .atomic)

        actor PreparedBox {
            var models: [MuesliProASRModel] = []
            func append(_ model: MuesliProASRModel) { models.append(model) }
        }
        let box = PreparedBox()
        let coordinator = TranscriptionCoordinator(
            muesliProASRModelsRoot: root,
            muesliProASRPrepare: { model, _ in await box.append(model) }
        )

        try await ManagedASRModelDownloader.$localOnly.withValue(true) {
            try await coordinator.preloadRequired(backend: .muesliProASR, includeMeetingHelpers: false)
        }

        #expect(await box.models == [.pro])
        #expect(DictationModelInstallation.installedRelease(for: proSlot, in: proLive, includeLegacyMLX: false) == .muesliProMetalV1)
        #expect(try Data(contentsOf: markerURL) == originalMarker)
        #expect(!FileManager.default.fileExists(atPath: proLive.appendingPathComponent(DictationModelInstallation.markerFilename).path))
    }

    @Test("overlapping Metal commits succeed cleanly and skip redundant staging once installed")
    func overlappingMetalCommitsSucceed() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dictation-commit-race-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let proSlot = DictationModelSlot.slot(id: DictationModelSlot.muesliProID)!
        let live = proSlot.liveDirectory(modelsRoot: root)
        let release = DictationModelRelease.muesliProMetalV2

        let maybeStaging = try MuesliProASRModel.prepareFreshMetalStagingIfNeeded(
            for: .pro,
            release: release,
            slot: proSlot,
            modelsRoot: root
        )
        let staging = try #require(maybeStaging)
        for file in release.files {
            try createSparseFile(at: staging.appendingPathComponent(file.path), byteCount: file.size)
        }

        // First caller moves staging into live; second caller sees it already installed and succeeds.
        try MuesliProASRModel.commitMetalReleaseIfNeeded(release, slot: proSlot, staging: staging, liveDirectory: live)
        try MuesliProASRModel.commitMetalReleaseIfNeeded(release, slot: proSlot, staging: staging, liveDirectory: live)

        #expect(DictationModelInstallation.installedRelease(for: proSlot, in: live, includeLegacyMLX: false) == release)
        #expect(
            try MuesliProASRModel.prepareFreshMetalStagingIfNeeded(
                for: .pro,
                release: release,
                slot: proSlot,
                modelsRoot: root
            ) == nil
        )
    }
}
