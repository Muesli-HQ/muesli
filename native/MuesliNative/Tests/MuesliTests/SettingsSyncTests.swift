import CloudKit
import Foundation
import MuesliCore
import Testing
@testable import MuesliNativeApp

private final class SettingsPendingState: MuesliCKSyncPendingState, @unchecked Sendable {
    private(set) var pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange] = []

    func add(pendingRecordZoneChanges changes: [CKSyncEngine.PendingRecordZoneChange]) {
        for change in changes where !pendingRecordZoneChanges.contains(change) {
            pendingRecordZoneChanges.append(change)
        }
    }

    func remove(pendingRecordZoneChanges changes: [CKSyncEngine.PendingRecordZoneChange]) {
        pendingRecordZoneChanges.removeAll { changes.contains($0) }
    }
}

@Suite("iCloud settings sync", .serialized)
struct SettingsSyncTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeStore() throws -> DictationStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-settings-sync-test-\(UUID().uuidString).db")
        let store = DictationStore(databaseURL: url)
        try store.migrateIfNeeded()
        return store
    }

    private func localWord(_ word: CustomWord) -> LocalSettingsItem {
        LocalSettingsItem(
            itemID: SettingsSyncContract.vocabularyItemID(word.id),
            fields: SettingsSyncContract.vocabularyFields(word)
        )
    }

    private func remoteWord(_ word: CustomWord, updatedAt: Date, deleted: Bool = false) -> SyncSettingsItem {
        SyncSettingsItem(
            itemType: .vocabulary,
            itemID: SettingsSyncContract.vocabularyItemID(word.id),
            payload: SettingsSyncContract.payload(known: SettingsSyncContract.vocabularyFields(word), base: nil),
            createdAt: t0,
            updatedAt: updatedAt,
            isDeleted: deleted
        )
    }

    // MARK: Contract

    @Test func contractLiteralsMatchTheIOSApp() {
        // Pinned on both platforms. Changing one requires the same change in muesli-ios.
        #expect(SettingsSyncContract.recordType == "MuesliSettingsItem")
        #expect(SettingsSyncContract.Field.itemType == "itemType")
        #expect(SettingsSyncContract.Field.payload == "payload")
        #expect(SettingsSyncContract.Field.schemaVersion == "schemaVersion")
        #expect(SettingsSyncContract.Field.createdAt == "createdAt")
        #expect(SettingsSyncContract.Field.updatedAt == "updatedAt")
        #expect(SettingsSyncContract.Field.isDeleted == "isDeleted")
        #expect(SettingsSyncContract.replayMarkerKey == "cksyncengine.settingsItems.replay.v1")
        #expect(SyncSettingsItemType.vocabulary.rawValue == "vocabulary")
        #expect(SyncSettingsItemType.template.rawValue == "template")
        let id = UUID(uuidString: "6F1C2E3A-0000-4000-8000-00000000ABCD")!
        #expect(SettingsSyncContract.recordName(
            itemType: .vocabulary,
            itemID: SettingsSyncContract.vocabularyItemID(id)
        ) == "vocabulary-6f1c2e3a-0000-4000-8000-00000000abcd")
        let payload = SettingsSyncContract.payload(
            known: SettingsSyncContract.vocabularyFields(CustomWord(id: id, word: "muesli")),
            base: nil
        )
        #expect(String(data: payload, encoding: .utf8) == #"{"aliases":[],"id":"6F1C2E3A-0000-4000-8000-00000000ABCD","is_enabled":true,"kind":"vocabulary","matching_threshold":0.85,"replacement":null,"word":"muesli"}"#)
    }

    @Test func payloadKeepsKeysWrittenByANewerApp() throws {
        let base = Data(#"{"future_flag":true,"word":"old"}"#.utf8)
        let merged = SettingsSyncContract.payload(known: ["word": "new"], base: base)
        let object = try #require(SettingsSyncContract.payloadObject(merged))
        #expect(object["future_flag"] as? Bool == true)
        #expect(object["word"] as? String == "new")
    }

    @Test func entriesSavedWithoutAnIDKeepOneIdentityAcrossLoads() throws {
        let json = Data(#"[{"word":"Kubernetes"},{"word":"brb","replacement":"be right back","kind":"shortcut"}]"#.utf8)
        let first = try JSONDecoder().decode([CustomWord].self, from: json)
        let second = try JSONDecoder().decode([CustomWord].self, from: json)
        #expect(first.map(\.id) == second.map(\.id))
        #expect(first[0].id != first[1].id)

        let templateJSON = Data(#"[{"name":"Board","prompt":"Summarize"}]"#.utf8)
        let decoder = JSONDecoder()
        let a = try decoder.decode([MuesliCore.CustomMeetingTemplate].self, from: templateJSON)
        let b = try decoder.decode([MuesliCore.CustomMeetingTemplate].self, from: templateJSON)
        let firstID: String = a[0].id
        let secondID: String = b[0].id
        #expect(firstID == secondID)
    }

    @Test func disabledEntriesRoundTripAndAreNotMatched() throws {
        var word = CustomWord(word: "Kubernetes")
        word.isEnabled = false
        let decoded = try JSONDecoder().decode(CustomWord.self, from: JSONEncoder().encode(word))
        #expect(decoded.isEnabled == false)
        #expect(CustomWordMatcher.apply(text: "kubernetes", customWords: [decoded]) == "kubernetes")
        #expect(CustomWordMatcher.apply(text: "kubernetes", customWords: [CustomWord(word: "Kubernetes")]) == "Kubernetes")
    }

    // MARK: Outbox

    @Test func reconcileRecordsAddsEditsAndRemovals() throws {
        let store = try makeStore()
        var word = CustomWord(word: "Kubernetes")

        #expect(try store.reconcileLocalSettingsItems(type: .vocabulary, items: [localWord(word)], now: t0) == 1)
        #expect(try store.reconcileLocalSettingsItems(type: .vocabulary, items: [localWord(word)], now: t0 + 1) == 0)
        #expect(try store.settingsItemsNeedingSync().map(\.updatedAt) == [t0])

        word.aliases = ["cube ernetes"]
        #expect(try store.reconcileLocalSettingsItems(type: .vocabulary, items: [localWord(word)], now: t0 + 2) == 1)

        #expect(try store.reconcileLocalSettingsItems(type: .vocabulary, items: [], now: t0 + 3) == 1)
        let dirtyItems = try store.settingsItemsNeedingSync()
        let tombstone = try #require(dirtyItems.first)
        #expect(tombstone.isDeleted)
        #expect(tombstone.payload == nil)
        #expect(tombstone.updatedAt == t0 + 3)
    }

    @Test func acknowledgingAnOlderUploadKeepsANewerEditDirty() throws {
        let store = try makeStore()
        var word = CustomWord(word: "Kubernetes")
        try store.reconcileLocalSettingsItems(type: .vocabulary, items: [localWord(word)], now: t0)
        let firstDirty = try store.settingsItemsNeedingSync()
        let recordName = try #require(firstDirty.first).recordName
        word.word = "Kubernetes!"
        try store.reconcileLocalSettingsItems(type: .vocabulary, items: [localWord(word)], now: t0 + 5)

        #expect(try store.markSettingsItemSynced(recordName: recordName, changeTag: "a", systemFields: nil, recordUpdatedAt: t0) == false)
        #expect(try store.hasSettingsItemsNeedingSync())
        #expect(try store.markSettingsItemSynced(recordName: recordName, changeTag: "b", systemFields: nil, recordUpdatedAt: t0 + 5))
        #expect(try store.hasSettingsItemsNeedingSync() == false)
    }

    // MARK: Incoming

    @Test func newerRemoteWinsAndOlderRemoteLoses() throws {
        let store = try makeStore()
        var word = CustomWord(word: "Kubernetes")
        try store.reconcileLocalSettingsItems(type: .vocabulary, items: [localWord(word)], now: t0 + 10)

        word.aliases = ["older"]
        #expect(try store.upsertSyncedSettingsItems([remoteWord(word, updatedAt: t0 + 5)]).isEmpty)

        word.aliases = ["newer"]
        let applied = try store.upsertSyncedSettingsItems([remoteWord(word, updatedAt: t0 + 20)])
        #expect(applied.count == 1)
        let projected = try store.settingsItemsNeedingProjection(type: .vocabulary)
        #expect(projected.count == 1)
        #expect(try store.hasSettingsItemsNeedingSync() == false)
    }

    @Test func aTieKeepsAnUnsentLocalEdit() throws {
        let store = try makeStore()
        let word = CustomWord(word: "Kubernetes")
        try store.reconcileLocalSettingsItems(type: .vocabulary, items: [localWord(word)], now: t0)
        #expect(try store.upsertSyncedSettingsItems([remoteWord(word, updatedAt: t0)]).isEmpty)
    }

    @Test func itemsWaitingToBeAppliedAreNotMistakenForLocalDeletes() throws {
        let store = try makeStore()
        let remote = CustomWord(word: "Kubernetes")
        try store.upsertSyncedSettingsItems([remoteWord(remote, updatedAt: t0)])

        // The app has not applied the remote word yet, so its list lacks it.
        #expect(try store.reconcileLocalSettingsItems(type: .vocabulary, items: [], now: t0 + 1) == 0)
        let pending = try store.settingsItemsNeedingProjection(type: .vocabulary)
        #expect(pending.count == 1)
        #expect(pending[0].isDeleted == false)

        try store.markSettingsItemsProjected(pending)
        #expect(try store.settingsItemsNeedingProjection(type: .vocabulary).isEmpty)
    }

    @Test func theSameWordOnBothDevicesMergesIntoOneEntry() throws {
        let store = try makeStore()
        let local = CustomWord(word: "Muesli")
        let remote = CustomWord(word: "muesli ", aliases: ["mew sli"])
        try store.reconcileLocalSettingsItems(type: .vocabulary, items: [localWord(local)], now: t0)
        try store.upsertSyncedSettingsItems([remoteWord(remote, updatedAt: t0 + 1)], now: t0 + 2)

        let names = [local, remote].map {
            SettingsSyncContract.recordName(itemType: .vocabulary, itemID: SettingsSyncContract.vocabularyItemID($0.id))
        }
        let items = try store.settingsItemsForSync(recordNames: names)
        let survivorName = names.min()!
        let loserName = names.max()!
        #expect(items[loserName]?.isDeleted == true)
        let survivor = try #require(items[survivorName])
        #expect(survivor.isDeleted == false)
        // The newer content (the remote alias) survives under the surviving id.
        let survivorPayload = try #require(survivor.payload)
        let entry = try #require(SettingsSyncContract.customWord(fromPayload: survivorPayload))
        #expect(entry.aliases == ["mew sli"])
        #expect(SettingsSyncContract.vocabularyItemID(entry.id) == survivor.itemID)
        // Both outcomes must reach the other device.
        #expect(Set(try store.settingsItemsNeedingSync().map(\.recordName)).contains(loserName))
    }

    private func duplicate(_ recordName: String, _ word: CustomWord, at offset: TimeInterval) -> SettingsSyncDuplicateResolver.Candidate {
        .init(recordName: recordName,
              payload: SettingsSyncContract.payload(known: SettingsSyncContract.vocabularyFields(word), base: nil),
              updatedAt: t0 + offset)
    }

    @Test func threeCopiesOfAWordKeepTheNewestContentAndEveryHeardAsInAnyOrder() throws {
        let oldest = CustomWord(word: "Thiruvallikeni", aliases: ["Tirwalikeni"])
        let middle = CustomWord(word: "thiruvallikeni", aliases: ["thiruvallu kenya"])
        let newest = CustomWord(word: "Thiruvallikeni", matchingThreshold: 0.9, aliases: ["Trollic Kenny", "TIRWALIKENI"])
        let group = [duplicate("vocabulary-a", oldest, at: 1), duplicate("vocabulary-b", middle, at: 2), duplicate("vocabulary-c", newest, at: 3)]

        let results = [group, group.reversed(), [group[1], group[0], group[2]]].map { SettingsSyncDuplicateResolver.resolve($0) }
        #expect(Set(results.map { $0?.survivorPayload }).count == 1, "read order must not matter")
        let resolution = try #require(results[0])
        #expect(resolution.survivorRecordName == "vocabulary-a")
        #expect(Set(resolution.tombstonedRecordNames) == ["vocabulary-b", "vocabulary-c"])
        let merged = try #require(SettingsSyncContract.customWord(fromPayload: resolution.survivorPayload))
        #expect(merged.id == oldest.id)
        #expect(abs(merged.matchingThreshold - 0.9) < 0.001)
        #expect(merged.aliases == ["Trollic Kenny", "TIRWALIKENI", "thiruvallu kenya"])
    }

    @Test func duplicateShortcutsKeepOnlyTheNewestExpansion() throws {
        let older = CustomWord(word: "my email", replacement: "a@example.org", aliases: ["mail me"], kind: .shortcut)
        let newer = CustomWord(word: "My Email", replacement: "b@example.org", kind: .shortcut)
        let resolution = try #require(SettingsSyncDuplicateResolver.resolve(
            [duplicate("vocabulary-a", older, at: 1), duplicate("vocabulary-b", newer, at: 2)]
        ))
        let merged = try #require(SettingsSyncContract.customWord(fromPayload: resolution.survivorPayload))
        #expect(merged.replacement == "b@example.org")
        #expect(merged.aliases.isEmpty)
        #expect(resolution.tombstonedRecordNames == ["vocabulary-b"])
    }

    @Test func rebuildingTheSyncZoneUploadsSettingsAgain() throws {
        let store = try makeStore()
        try store.reconcileLocalSettingsItems(type: .vocabulary, items: [localWord(CustomWord(word: "Kubernetes"))], now: t0)
        let item = try #require(try store.settingsItemsNeedingSync().first)
        #expect(try store.markSettingsItemSynced(recordName: item.recordName, changeTag: "a", systemFields: nil, recordUpdatedAt: t0))
        #expect(try store.hasSettingsItemsNeedingSync() == false)

        try store.resetTextRecordCloudMetadataForZoneRecreation()
        #expect(try store.settingsItemsNeedingSync().map(\.recordName) == [item.recordName])
    }

    @Test func projectionAppliesRemoteChangesAndKeepsLocalImportSource() throws {
        let existing = CustomWord(word: "Kubernetes", importSource: "wispr")
        let removed = CustomWord(word: "gone")
        var updated = existing
        updated.aliases = ["cube"]
        let added = CustomWord(word: "Muesli")
        let items = [
            remoteWord(updated, updatedAt: t0),
            remoteWord(removed, updatedAt: t0, deleted: true),
            remoteWord(added, updatedAt: t0),
        ]
        let result = SettingsSyncProjection.applying(items, to: [existing, removed])
        #expect(result.map(\.word) == ["Kubernetes", "Muesli"])
        #expect(result[0].aliases == ["cube"])
        #expect(result[0].importSource == "wispr")
    }

    @Test func templateProjectionReplacesAndRemoves() {
        let kept = CustomMeetingTemplate(id: "A", name: "Board", prompt: "Old")
        let removed = CustomMeetingTemplate(id: "B", name: "Retro", prompt: "x")
        var edited = kept
        edited.prompt = "New"
        let items = [
            SyncSettingsItem(itemType: .template, itemID: "A",
                             payload: SettingsSyncContract.payload(known: SettingsSyncContract.templateFields(edited), base: nil),
                             createdAt: t0, updatedAt: t0, isDeleted: false),
            SyncSettingsItem(itemType: .template, itemID: "B", payload: nil, createdAt: t0, updatedAt: t0, isDeleted: true),
        ]
        let result = SettingsSyncProjection.applying(items, to: [kept, removed])
        #expect(result == [edited])
    }

    // MARK: CloudKit mapping

    @Test func cloudRecordRoundTripsAndTombstonesClearThePayload() throws {
        let word = CustomWord(word: "brb", replacement: "be right back\n", kind: .shortcut)
        let item = remoteWord(word, updatedAt: t0 + 1)
        let record = MuesliICloudSyncEngine.settingsCloudRecord(from: item)
        #expect(record.recordType == "MuesliSettingsItem")
        #expect(record.recordID.zoneID.zoneName == "MuesliSyncZone")
        let decoded = try #require(MuesliICloudSyncEngine.syncSettingsItem(from: record))
        #expect(decoded.itemID == item.itemID)
        #expect(decoded.payload == item.payload)
        let decodedPayload = try #require(decoded.payload)
        let roundTripped = try #require(SettingsSyncContract.customWord(fromPayload: decodedPayload))
        #expect(roundTripped.replacement == "be right back\n")
        #expect(roundTripped.kind == .shortcut)

        var tombstone = item
        tombstone.isDeleted = true
        tombstone.payload = nil
        let deletedRecord = MuesliICloudSyncEngine.settingsCloudRecord(from: tombstone)
        #expect(deletedRecord["payload"] == nil)
        #expect(MuesliICloudSyncEngine.syncSettingsItem(from: deletedRecord)?.isDeleted == true)
    }

    @Test func unknownItemTypesFromNewerAppsAreIgnored() {
        let record = CKRecord(
            recordType: "MuesliSettingsItem",
            recordID: CKRecord.ID(recordName: "snippet-1", zoneID: MuesliICloudSyncEngine.Schema.syncZoneID)
        )
        record["itemType"] = "snippet" as NSString
        record["createdAt"] = Date() as NSDate
        record["updatedAt"] = Date() as NSDate
        record["payload"] = "{}" as NSString
        #expect(MuesliICloudSyncEngine.syncSettingsItem(from: record) == nil)
    }

    // MARK: Engine

    @Test func engineUploadsSettingsAlongsideTextAndAppliesFetches() async throws {
        let store = try makeStore()
        let word = CustomWord(word: "Kubernetes")
        try store.reconcileLocalSettingsItems(type: .vocabulary, items: [localWord(word)], now: t0)
        let dirty = try store.settingsItemsNeedingSync()
        let item = try #require(dirty.first)
        let coordinator = MuesliCKSyncEngine(store: store)

        let recordID = CKRecord.ID(recordName: item.recordName, zoneID: MuesliICloudSyncEngine.Schema.syncZoneID)
        let batch = await coordinator.makeRecordBatch(pendingChanges: [.saveRecord(recordID)])
        #expect(batch.recordsToSave.map(\.recordType) == ["MuesliSettingsItem"])
        #expect(batch.staleChanges.isEmpty)

        // A partial server reply (no fields) is still acknowledged from what was sent.
        let partial = CKRecord(recordType: "MuesliSettingsItem", recordID: recordID)
        let state = SettingsPendingState()
        try await coordinator.handleSentRecordChanges(savedRecords: [partial], failedRecordSaves: [], state: state)
        #expect(try store.hasSettingsItemsNeedingSync() == false)

        var edited = word
        edited.aliases = ["cube"]
        let fetched = MuesliICloudSyncEngine.settingsCloudRecord(from: remoteWord(edited, updatedAt: t0 + 60))
        try await coordinator.handleFetchedRecords([fetched], state: state)
        let projected = try store.settingsItemsNeedingProjection(type: .vocabulary)
        #expect(projected.count == 1)
    }
}
