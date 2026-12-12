import CryptoKit
import Foundation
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
        let release = sampleRelease(sequence: 2)
        let data = try JSONEncoder().encode(DictationModelCatalog.Document(schema: 1, releases: [release]))
        let sig = try privateKey.signature(for: data).base64EncodedString().data(using: .utf8)!

        let latest = try DictationModelCatalog.latestReleases(
            catalog: data,
            signature: sig,
            publicKey: publicKeyB64,
            appVersion: "0.8.7",
            macOSMajorVersion: 26
        )
        #expect(latest[DictationModelSlot.cohereNanoID]?.sequence == 2)

        // Unsigned catalog is rejected unless allowUnsigned is explicitly set.
        #expect(throws: DictationModelCatalog.CatalogError.self) {
            _ = try DictationModelCatalog.latestReleases(
                catalog: data,
                signature: nil,
                publicKey: publicKeyB64,
                appVersion: "0.8.7",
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
                appVersion: "0.8.7",
                macOSMajorVersion: 26
            )
        }
    }

    @Test("gates Metal 4 releases strictly to macOS 26+ and honors minimum_app_version")
    func osAndAppVersionGating() throws {
        let release = sampleRelease(sequence: 2, minimumAppVersion: "0.8.8", minimumMacOSVersion: 26)
        let data = try JSONEncoder().encode(DictationModelCatalog.Document(schema: 1, releases: [release]))

        // macOS 15 skips Metal 4 releases completely (both bundled and catalog).
        let onMacOS15 = try DictationModelCatalog.latestReleases(
            catalog: data,
            signature: nil,
            publicKey: "",
            appVersion: "0.8.8",
            macOSMajorVersion: 15,
            allowUnsigned: true
        )
        #expect(onMacOS15.isEmpty)

        // macOS 26 on app 0.8.7 skips sequence 2 (requires 0.8.8), keeping bundled sequence 1.
        let onOldApp = try DictationModelCatalog.latestReleases(
            catalog: data,
            signature: nil,
            publicKey: "",
            appVersion: "0.8.7",
            macOSMajorVersion: 26,
            allowUnsigned: true
        )
        #expect(onOldApp[DictationModelSlot.cohereNanoID]?.sequence == 1)

        // macOS 26 on app 0.8.8 accepts sequence 2.
        let onNewApp = try DictationModelCatalog.latestReleases(
            catalog: data,
            signature: nil,
            publicKey: "",
            appVersion: "0.8.8",
            macOSMajorVersion: 26,
            allowUnsigned: true
        )
        #expect(onNewApp[DictationModelSlot.cohereNanoID]?.sequence == 2)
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
}
