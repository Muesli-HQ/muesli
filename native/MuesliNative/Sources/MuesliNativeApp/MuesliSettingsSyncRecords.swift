import CloudKit
import Foundation
import MuesliCore

/// CloudKit mapping for `MuesliSettingsItem` (see docs/icloud-settings-sync.md).
extension MuesliICloudSyncEngine {
    static func isSettingsRecordName(_ recordName: String) -> Bool {
        SyncSettingsItemType.allCases.contains { recordName.hasPrefix($0.rawValue + "-") }
    }

    static func settingsCloudRecord(from item: SyncSettingsItem, baseRecord: CKRecord? = nil) -> CKRecord {
        let recordID = CKRecord.ID(recordName: item.recordName, zoneID: Schema.syncZoneID)
        let persisted: CKRecord? = item.cloudSystemFields
            .flatMap(Self.record(fromSystemFields:))
            .flatMap { persisted -> CKRecord? in
                guard persisted.recordID == recordID,
                      persisted.recordType == SettingsSyncContract.recordType else { return nil }
                return persisted
            }
        let cloud = baseRecord ?? persisted
            ?? CKRecord(recordType: SettingsSyncContract.recordType, recordID: recordID)
        typealias Field = SettingsSyncContract.Field
        cloud[Field.itemType] = item.itemType.rawValue as NSString
        cloud[Field.schemaVersion] = SettingsSyncContract.schemaVersion as NSNumber
        cloud[Field.createdAt] = item.createdAt as NSDate
        cloud[Field.updatedAt] = item.updatedAt as NSDate
        cloud[Field.isDeleted] = (item.isDeleted ? 1 : 0) as NSNumber
        if item.isDeleted {
            cloud[Field.payload] = nil as NSString?
        } else {
            cloud[Field.payload] = item.payload.flatMap { String(data: $0, encoding: .utf8) } as NSString?
        }
        return cloud
    }

    /// Returns nil for records this build cannot interpret, including unknown item
    /// types from newer apps and malformed payloads.
    static func syncSettingsItem(from record: CKRecord) -> SyncSettingsItem? {
        typealias Field = SettingsSyncContract.Field
        guard record.recordType == SettingsSyncContract.recordType,
              let rawType = record[Field.itemType] as? String,
              let type = SyncSettingsItemType(rawValue: rawType),
              let createdAt = record[Field.createdAt] as? Date,
              let updatedAt = record[Field.updatedAt] as? Date else {
            return nil
        }
        let prefix = type.rawValue + "-"
        let recordName = record.recordID.recordName
        guard recordName.hasPrefix(prefix), recordName.count > prefix.count else { return nil }
        let itemID = String(recordName.dropFirst(prefix.count))
        let isDeleted = ((record[Field.isDeleted] as? NSNumber)?.intValue ?? 0) != 0
        var payload: Data?
        if !isDeleted {
            guard let text = record[Field.payload] as? String,
                  let data = text.data(using: .utf8),
                  let object = SettingsSyncContract.payloadObject(data) else {
                return nil
            }
            // Normalize to canonical bytes so equal content compares equal locally.
            payload = SettingsSyncContract.canonicalJSON(object)
        }
        return SyncSettingsItem(
            itemType: type,
            itemID: itemID,
            payload: payload,
            createdAt: createdAt,
            updatedAt: updatedAt,
            isDeleted: isDeleted,
            cloudChangeTag: record.recordChangeTag,
            cloudSystemFields: encodedSystemFields(for: record)
        )
    }
}
