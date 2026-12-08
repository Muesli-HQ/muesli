import Foundation

/// A local, versioned acknowledgement shared by the app and CLI. It is separate
/// from downloaded weights so deleting a model does not silently revoke terms.
public typealias MedASRLicense = HealthAIModelLicense

public struct HealthAIModelLicense: Sendable {
    public enum Model: String, Sendable {
        case medASR = "MedASR"
        case medGemma = "MedGemma 2"

        var recordName: String { self == .medASR ? "medasr.json" : "medgemma2.json" }
    }

    public static let shared = Self(model: .medASR)
    public static let medGemma = Self(model: .medGemma)
    public let model: Model
    public static let version = "hai-def-2024-11-15-policy-2024-11-14-v1"
    public static let termsURL = URL(string: "https://developers.google.com/health-ai-developer-foundations/terms")!
    public static let policyURL = URL(string: "https://developers.google.com/health-ai-developer-foundations/prohibited-use-policy")!
    public let recordURL: URL

    public init(model: Model = .medASR, recordURL: URL? = nil) {
        self.model = model
        self.recordURL = recordURL ?? MuesliPaths.defaultSupportDirectoryURL()
            .appendingPathComponent("ModelLicenses").appendingPathComponent(model.recordName)
    }

    private struct Acceptance: Codable {
        let version: String
        let acceptedAt: Date
    }

    public var isAccepted: Bool {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: recordURL),
              let acceptance = try? decoder.decode(Acceptance.self, from: data)
        else { return false }
        return acceptance.version == Self.version
    }

    public func requireAcceptance() throws {
        guard isAccepted else { throw model == .medASR ? MedASRLicenseError.acceptanceRequired : .medGemmaAcceptanceRequired }
    }

    /// Only explicit manual UI acceptance or the CLI's --accept action calls this.
    public func accept() throws {
        _ = try Self.agreementText(for: model) // Fail closed if the distributed copy is missing.
        let fm = FileManager.default
        try fm.createDirectory(at: recordURL.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(Acceptance(version: Self.version, acceptedAt: Date()))
        try data.write(to: recordURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: recordURL.path)
    }

    public static func agreementText(for model: Model = .medASR) throws -> String {
        guard let licenseURL = Bundle.module.url(forResource: "LICENSE", withExtension: "txt", subdirectory: "MedASR"),
              let policyURL = Bundle.module.url(forResource: "PROHIBITED_USE_POLICY", withExtension: "txt", subdirectory: "MedASR")
        else { throw MedASRLicenseError.missingAgreement }
        let license = try String(contentsOf: licenseURL, encoding: .utf8)
        let policy = try String(contentsOf: policyURL, encoding: .utf8)
        return """
        \(model.rawValue) model terms

        By accepting, you agree that your use and redistribution of \(model.rawValue) are governed by Google's HAI-DEF Terms of Use below. Section 3.2 and the Prohibited Use Policy are incorporated as binding restrictions on your use and redistribution. muesli's MIT license does not replace these model terms. No Google endorsement is implied.

        \(license)

        HAI-DEF Prohibited Use Policy

        \(policy)
        """
    }
}

public enum MedASRLicenseError: LocalizedError, Sendable {
    case acceptanceRequired
    case medGemmaAcceptanceRequired
    case missingAgreement

    public var errorDescription: String? {
        switch self {
        case .acceptanceRequired:
            "Review and accept MedASR's terms in Models, or run muesli-cli model-terms medasr, then repeat with --accept."
        case .medGemmaAcceptanceRequired:
            "Review and accept MedGemma’s terms in Models before using it."
        case .missingAgreement:
            "Google's model terms are missing from this installation. Reinstall muesli before using this model."
        }
    }
}
