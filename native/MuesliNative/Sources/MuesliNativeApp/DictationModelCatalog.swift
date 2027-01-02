import CryptoKit
import Foundation

/// Signed list of the newest dictation model releases, published next to the
/// Sparkle appcast so dictation weights can be updated without shipping a new app.
///
/// `dictation-models.json` is accepted only with a detached Ed25519 signature
/// (`dictation-models.json.sig`, base64) made by the same Sparkle key as app
/// updates (`sign_update`). Each entry is checked against the slot it targets,
/// the app version, and the host macOS version (so Metal 4 updates are only
/// offered on macOS 26+); anything unsigned, malformed, or incompatible leaves
/// the bundled releases in force.
enum DictationModelCatalog {
    static let defaultURL = URL(string: "https://muesli-hq.github.io/muesli/models/dictation-models.json")!
    static let catalogURLEnvVar = "MUESLI_DICTATION_MODEL_CATALOG_URL"
    /// Development only: accept an unsigned catalog in non-production builds.
    static let allowUnsignedEnvVar = "MUESLI_DICTATION_MODEL_CATALOG_ALLOW_UNSIGNED"
    /// The production Sparkle Ed25519 public key, shared with `CleanupModelCatalog`.
    static var productionPublicKey: String { CleanupModelCatalog.productionPublicKey }

    struct Document: Codable {
        let schema: Int
        let releases: [DictationModelRelease]

        init(schema: Int, releases: [DictationModelRelease]) {
            self.schema = schema
            self.releases = releases
        }

        /// Entries this build cannot decode (a runtime added later, say) are skipped
        /// so older apps keep receiving the releases they can run.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            schema = try container.decode(Int.self, forKey: .schema)
            var list = try container.nestedUnkeyedContainer(forKey: .releases)
            var releases: [DictationModelRelease] = []
            while !list.isAtEnd {
                if let release = try? list.decode(DictationModelRelease.self) {
                    releases.append(release)
                } else {
                    _ = try list.decode(SkippedEntry.self)
                }
            }
            self.releases = releases
        }

        private struct SkippedEntry: Decodable {
            init(from decoder: Decoder) throws {}
        }
    }

    enum CatalogError: LocalizedError {
        case badSignature
        case unsupportedSchema(Int)

        var errorDescription: String? {
            switch self {
            case .badSignature: "Dictation model catalog signature is invalid"
            case .unsupportedSchema(let schema): "Unsupported dictation model catalog schema \(schema)"
            }
        }
    }

    /// Newest release per runnable slot this build knows about without the network.
    static var bundledLatest: [String: DictationModelRelease] {
        Dictionary(uniqueKeysWithValues: DictationModelSlot.supported.map { ($0.id, $0.bundled) })
    }

    /// Verifies and filters a downloaded catalog, merged over the bundled releases.
    static func latestReleases(
        catalog data: Data,
        signature: Data?,
        publicKey: String,
        appVersion: String,
        macOSMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
        allowUnsigned: Bool = false
    ) throws -> [String: DictationModelRelease] {
        if let signature {
            guard let keyData = Data(base64Encoded: publicKey),
                  let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
                  let signatureData = Data(
                      base64Encoded: String(decoding: signature, as: UTF8.self)
                          .trimmingCharacters(in: .whitespacesAndNewlines)
                  ),
                  key.isValidSignature(signatureData, for: data) else {
                throw CatalogError.badSignature
            }
        } else if !allowUnsigned {
            throw CatalogError.badSignature
        }
        let document = try JSONDecoder().decode(Document.self, from: data)
        guard document.schema == 1 else { throw CatalogError.unsupportedSchema(document.schema) }

        // This build always supports its own bundled releases whenever the host macOS
        // version meets their floor; `minimumAppVersion` gates remote catalog entries
        // for older app builds (and dev builds whose marketingVersion hasn't bumped yet).
        var latest = Dictionary(
            uniqueKeysWithValues: DictationModelSlot.all
                .filter { ($0.bundled.minimumMacOSVersion ?? 0) <= macOSMajorVersion }
                .map { ($0.id, $0.bundled) }
        )
        for release in document.releases {
            guard let slot = DictationModelSlot.slot(id: release.slot) else { continue }
            if let failure = release.validationFailure(
                for: slot,
                appVersion: appVersion,
                macOSMajorVersion: macOSMajorVersion
            ) {
                fputs("[muesli-native] dictation catalog skipped \(release.slot) \(release.version): \(failure)\n", stderr)
                continue
            }
            if release.sequence > latest[slot.id]?.sequence ?? 0 {
                latest[slot.id] = release
            }
        }
        return latest
    }

    /// Fetches the catalog. Returns nil if the network or signature fails, so the
    /// caller keeps what it last verified.
    static func fetchLatest(
        session: URLSession = .shared,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundle: Bundle = .main
    ) async -> [String: DictationModelRelease]? {
        guard !DictationModelSlot.supported.isEmpty else { return [:] }
        let url = environment[catalogURLEnvVar].flatMap { $0.isEmpty ? nil : URL(string: $0) } ?? defaultURL
        let isProduction = bundle.bundleIdentifier == "com.muesli.app"
        let allowUnsigned = !isProduction && environment[allowUnsignedEnvVar] == "1"
        let publicKey = (bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? productionPublicKey
        do {
            let data = try await fetch(url, session: session)
            let signature = try? await fetch(url.appendingPathExtension("sig"), session: session)
            return try latestReleases(
                catalog: data,
                signature: signature,
                publicKey: publicKey,
                appVersion: AppIdentity.marketingVersion,
                allowUnsigned: allowUnsigned
            )
        } catch {
            fputs("[muesli-native] dictation model catalog unavailable: \(error.localizedDescription)\n", stderr)
            return nil
        }
    }

    private static func fetch(_ url: URL, session: URLSession) async throws -> Data {
        if url.isFileURL { return try Data(contentsOf: url) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}
