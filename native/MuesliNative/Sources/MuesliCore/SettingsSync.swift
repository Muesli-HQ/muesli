import CryptoKit
import Foundation

/// The kinds of user settings that sync between muesli for Mac and iPhone.
/// See `docs/icloud-settings-sync.md`; the iOS app pins the same literals.
public enum SyncSettingsItemType: String, Codable, Sendable, CaseIterable {
    case vocabulary
    case template
}

/// One synced settings item as it is stored in the local outbox and in CloudKit.
/// `payload` is canonical JSON (sorted keys) and is nil for tombstones.
public struct SyncSettingsItem: Equatable, Sendable {
    public var itemType: SyncSettingsItemType
    public var itemID: String
    public var payload: Data?
    public var createdAt: Date
    public var updatedAt: Date
    public var isDeleted: Bool
    public var cloudChangeTag: String?
    public var cloudSystemFields: Data?

    public init(
        itemType: SyncSettingsItemType,
        itemID: String,
        payload: Data?,
        createdAt: Date,
        updatedAt: Date,
        isDeleted: Bool,
        cloudChangeTag: String? = nil,
        cloudSystemFields: Data? = nil
    ) {
        self.itemType = itemType
        self.itemID = itemID
        self.payload = isDeleted ? nil : payload
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.isDeleted = isDeleted
        self.cloudChangeTag = cloudChangeTag
        self.cloudSystemFields = cloudSystemFields
    }

    public var recordName: String {
        SettingsSyncContract.recordName(itemType: itemType, itemID: itemID)
    }
}

/// Literal names and payload rules shared with the iOS app. Changing anything here
/// requires the same change in muesli-ios and, for CloudKit fields, a schema deploy.
public enum SettingsSyncContract {
    public static let recordType = "MuesliSettingsItem"
    public static let schemaVersion = 1
    /// Stored next to the CKSyncEngine state. Its presence means this build has
    /// already replayed the sync zone once to pick up items older builds skipped.
    public static let replayMarkerKey = "cksyncengine.settingsItems.replay.v1"

    public enum Field {
        public static let itemType = "itemType"
        public static let payload = "payload"
        public static let schemaVersion = "schemaVersion"
        public static let createdAt = "createdAt"
        public static let updatedAt = "updatedAt"
        public static let isDeleted = "isDeleted"
    }

    public static func recordName(itemType: SyncSettingsItemType, itemID: String) -> String {
        "\(itemType.rawValue)-\(itemID)"
    }

    public static func vocabularyItemID(_ id: UUID) -> String {
        id.uuidString.lowercased()
    }

    // MARK: Payload encoding

    /// Overlays the keys this build understands on the last known payload, so keys
    /// written by a newer app survive an edit made here.
    public static func payload(known: [String: Any], base: Data?) -> Data {
        var object = base.flatMap(payloadObject) ?? [:]
        for (key, value) in known { object[key] = value }
        return canonicalJSON(object)
    }

    public static func payloadObject(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Sorted keys, and fractional numbers written in their shortest form, so
    /// decoding and re-encoding a payload gives identical bytes on every device.
    /// Without this, `0.85` re-encodes as `0.84999999999999998` and two devices
    /// would keep re-uploading the same item to each other.
    public static func canonicalJSON(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(
            withJSONObject: normalizedJSONValue(object),
            options: [.sortedKeys, .withoutEscapingSlashes]
        )) ?? Data("{}".utf8)
    }

    private static func normalizedJSONValue(_ value: Any) -> Any {
        switch value {
        case let dictionary as [String: Any]:
            return dictionary.mapValues(normalizedJSONValue)
        case let array as [Any]:
            return array.map(normalizedJSONValue)
        case let decimal as NSDecimalNumber:
            return NSDecimalNumber(string: "\(decimal.doubleValue)")
        case let number as NSNumber:
            guard CFGetTypeID(number) != CFBooleanGetTypeID(), CFNumberIsFloatType(number) else {
                return number
            }
            return NSDecimalNumber(string: "\(number.doubleValue)")
        default:
            return value
        }
    }

    // MARK: Vocabulary

    public static func vocabularyFields(_ word: CustomWord) -> [String: Any] {
        [
            "id": word.id.uuidString,
            "kind": word.kind.rawValue,
            "word": word.word,
            "aliases": word.aliases,
            "replacement": word.replacement.map { $0 as Any } ?? NSNull(),
            // Rounded to two decimals; canonicalJSON writes it as "0.85".
            "matching_threshold": (word.matchingThreshold * 100).rounded() / 100,
            "is_enabled": word.isEnabled,
        ]
    }

    /// Decodes a vocabulary payload. `importSource` is local-only provenance and is
    /// carried over from the existing local entry by the caller.
    public static func customWord(fromPayload data: Data, importSource: String? = nil) -> CustomWord? {
        guard let object = payloadObject(data),
              let idString = object["id"] as? String,
              let id = UUID(uuidString: idString),
              let word = object["word"] as? String else {
            return nil
        }
        let kind = (object["kind"] as? String).flatMap(CustomWord.Kind.init(rawValue:))
        var entry = CustomWord(
            id: id,
            word: word,
            replacement: object["replacement"] as? String,
            matchingThreshold: (object["matching_threshold"] as? NSNumber)?.doubleValue ?? 0.85,
            aliases: (object["aliases"] as? [String]) ?? [],
            kind: kind,
            importSource: importSource
        )
        entry.isEnabled = (object["is_enabled"] as? Bool) ?? true
        return entry
    }

    /// Two live vocabulary items with the same key are one entry (contract rule 4).
    public static func vocabularyMergeKey(kind: CustomWord.Kind, word: String) -> String {
        let collapsed = word
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return "\(kind.rawValue)|\(collapsed)"
    }

    public static func vocabularyMergeKey(payload: Data) -> String? {
        guard let entry = customWord(fromPayload: payload) else { return nil }
        return vocabularyMergeKey(kind: entry.kind, word: entry.word)
    }

    // MARK: Templates

    package static func templateFields(_ template: CustomMeetingTemplate) -> [String: Any] {
        [
            "id": template.id,
            "name": template.name,
            "prompt": template.prompt,
            "icon": template.icon,
        ]
    }

    package static func template(fromPayload data: Data) -> CustomMeetingTemplate? {
        guard let object = payloadObject(data),
              let id = object["id"] as? String, !id.isEmpty,
              let name = object["name"] as? String,
              let prompt = object["prompt"] as? String else {
            return nil
        }
        return CustomMeetingTemplate(
            id: id,
            name: name,
            prompt: prompt,
            icon: (object["icon"] as? String) ?? MeetingTemplates.customIconFallback
        )
    }

    // MARK: Stable fallback identity

    /// A content-derived UUID for entries saved without an id, so repeated loads of
    /// the same file keep one identity instead of looking like delete + insert.
    public static func derivedUUID(_ parts: [String]) -> UUID {
        let digest = SHA256.hash(data: Data(parts.joined(separator: "\u{1F}").utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50 // version 5 style
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // RFC 4122 variant
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

/// Deterministic duplicate resolution for vocabulary (contract rule 4). Both apps
/// run the same rule, so they converge without coordinating.
public enum SettingsSyncDuplicateResolver {
    public struct Candidate: Equatable, Sendable {
        public var recordName: String
        public var payload: Data
        public var updatedAt: Date

        public init(recordName: String, payload: Data, updatedAt: Date) {
            self.recordName = recordName
            self.payload = payload
            self.updatedAt = updatedAt
        }
    }

    public struct Resolution: Equatable, Sendable {
        /// The surviving record and the payload it should carry.
        public var survivorRecordName: String
        public var survivorPayload: Data
        /// True when the survivor's content changed and must be uploaded.
        public var survivorChanged: Bool
        public var tombstonedRecordNames: [String]
    }

    /// Resolves a whole group of duplicates in one step, so the result never
    /// depends on the order rows were read in. Returns nil for fewer than two records.
    public static func resolve(_ group: [Candidate]) -> Resolution? {
        var seenRecords = Set<String>()
        let candidates = group.filter { seenRecords.insert($0.recordName).inserted }
        guard candidates.count > 1,
              let survivor = candidates.min(by: { $0.recordName < $1.recordName }) else { return nil }
        // Newest edit first. Equal times prefer the smaller record name, so the survivor.
        let byRecency = candidates.sorted {
            $0.updatedAt != $1.updatedAt ? $0.updatedAt > $1.updatedAt : $0.recordName < $1.recordName
        }
        let survivorObject = SettingsSyncContract.payloadObject(survivor.payload) ?? [:]
        var object = SettingsSyncContract.payloadObject(byRecency[0].payload) ?? [:]
        // Keep the survivor's id inside its payload; only content moves across.
        if let survivorID = survivorObject["id"] {
            object["id"] = survivorID
        }
        // A word keeps every "heard as" spelling any copy had, newest first.
        if object["kind"] as? String == CustomWord.Kind.vocabulary.rawValue {
            var seenAliases: Set<String> = [(object["word"] as? String ?? "").lowercased()]
            var aliases: [String] = []
            for candidate in byRecency {
                let candidateAliases = SettingsSyncContract.payloadObject(candidate.payload)?["aliases"] as? [String] ?? []
                for alias in candidateAliases where seenAliases.insert(alias.lowercased()).inserted {
                    aliases.append(alias)
                }
            }
            object["aliases"] = aliases
        }
        let unchanged = (object as NSDictionary).isEqual(to: survivorObject)
        let payload = unchanged ? survivor.payload : SettingsSyncContract.canonicalJSON(object)
        return Resolution(
            survivorRecordName: survivor.recordName,
            survivorPayload: payload,
            survivorChanged: !unchanged,
            tombstonedRecordNames: candidates.map(\.recordName).filter { $0 != survivor.recordName }
        )
    }
}

/// Applies synced items to the app's in-memory settings lists, keeping local order
/// and local-only fields such as `importSource`.
package enum SettingsSyncProjection {
    package static func applying(_ items: [SyncSettingsItem], to words: [CustomWord]) -> [CustomWord] {
        var result = words
        for item in items where item.itemType == .vocabulary {
            guard let id = UUID(uuidString: item.itemID) else { continue }
            let index = result.firstIndex { $0.id == id }
            if item.isDeleted {
                if let index { result.remove(at: index) }
                continue
            }
            guard let payload = item.payload,
                  let entry = SettingsSyncContract.customWord(
                      fromPayload: payload,
                      importSource: index.flatMap { result[$0].importSource }
                  ), entry.id == id else { continue }
            if let index { result[index] = entry } else { result.append(entry) }
        }
        return result
    }

    package static func applying(
        _ items: [SyncSettingsItem],
        to templates: [CustomMeetingTemplate]
    ) -> [CustomMeetingTemplate] {
        var result = templates
        for item in items where item.itemType == .template {
            let index = result.firstIndex { $0.id == item.itemID }
            if item.isDeleted {
                if let index { result.remove(at: index) }
                continue
            }
            guard let payload = item.payload,
                  let template = SettingsSyncContract.template(fromPayload: payload),
                  template.id == item.itemID else { continue }
            if let index { result[index] = template } else { result.append(template) }
        }
        return result
    }
}
