import Contacts
import Foundation
import MuesliCore
import os

/// A normalized candidate person entry assembled from calendar attendees,
/// Muesli's local People Rolodex, and (when already authorized) Apple Contacts.
struct ContactRosterEntry: Equatable, Hashable, Sendable {
    let displayName: String
    let email: String?
    let personID: String?
    let source: String
    let isSelf: Bool

    init(
        displayName: String,
        email: String? = nil,
        personID: String? = nil,
        source: String,
        isSelf: Bool = false
    ) {
        self.displayName = displayName
        self.email = email
        self.personID = personID
        self.source = source
        self.isSelf = isSelf
    }
}

/// Minimal value snapshot of an Apple Contact fetched off-main for roster matching.
struct AuthorizedContactRecord: Equatable, Sendable {
    let identifier: String
    let displayName: String
    let nickname: String?
    let emails: [String]

    init(
        identifier: String = UUID().uuidString,
        displayName: String,
        nickname: String? = nil,
        emails: [String] = []
    ) {
        self.identifier = identifier
        self.displayName = displayName
        self.nickname = nickname
        self.emails = emails
    }
}

/// Strictly read-only, non-prompting Contacts directory interface.
/// Implementations MUST never trigger a TCC Contacts permission dialog.
protocol AuthorizedContactsDirectoryReading: Sendable {
    func authorizationStatus() -> CNAuthorizationStatus
    func enumerateAuthorizedContacts(maxCount: Int) throws -> [AuthorizedContactRecord]
}

/// Default `CNContactStore`-backed reader that enumerates contacts ONLY when
/// `CNContactStore.authorizationStatus(for: .contacts) == .authorized`.
final class SystemAuthorizedContactsReader: AuthorizedContactsDirectoryReading, @unchecked Sendable {
    private static let fetchKeys: [CNKeyDescriptor] = [
        CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
        CNContactGivenNameKey as CNKeyDescriptor,
        CNContactFamilyNameKey as CNKeyDescriptor,
        CNContactNicknameKey as CNKeyDescriptor,
        CNContactEmailAddressesKey as CNKeyDescriptor,
    ]

    func authorizationStatus() -> CNAuthorizationStatus {
        CNContactStore.authorizationStatus(for: .contacts)
    }

    func enumerateAuthorizedContacts(maxCount: Int) throws -> [AuthorizedContactRecord] {
        // Never prompt mid-call: bail out immediately for .notDetermined, .denied, .restricted.
        guard authorizationStatus() == .authorized, maxCount > 0 else {
            return []
        }

        let store = CNContactStore()
        let request = CNContactFetchRequest(keysToFetch: Self.fetchKeys)
        var records: [AuthorizedContactRecord] = []
        records.reserveCapacity(min(maxCount, 512))

        try store.enumerateContacts(with: request) { contact, stop in
            if records.count >= maxCount {
                stop.pointee = true
                return
            }
            let displayName = MeetingContactIdentity.displayName(for: contact)
            guard displayName != MeetingContactIdentity.unnamedFallback else { return }

            let nickname: String? = contact.isKeyAvailable(CNContactNicknameKey)
                ? {
                    let trimmed = contact.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : trimmed
                }()
                : nil

            let emails: [String] = contact.isKeyAvailable(CNContactEmailAddressesKey)
                ? contact.emailAddresses.compactMap { entry in
                    let normalized = (entry.value as String)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    return normalized.isEmpty ? nil : normalized
                }
                : []

            records.append(AuthorizedContactRecord(
                identifier: contact.identifier,
                displayName: displayName,
                nickname: nickname,
                emails: emails
            ))
        }

        return records
    }
}

/// Builds and caches a deduplicated participant roster snapshot from:
/// 1. Current meeting's `DictationStore.listMeetingParticipants(meetingID:)` (calendar + manual)
/// 2. Historical people from `DictationStore.searchMeetingPeople(query:limit:)` (rolodex)
/// 3. `.authorized`-only Apple Contacts directory (TTL-bounded, invalidated on store changes, never prompts)
actor MeetingContactIndex {
    static let defaultMaxContacts = 5_000
    static let defaultRolodexLimit = 100
    static let defaultCacheMaxAge: TimeInterval = 300

    private final class ContactStoreChangeObserver: @unchecked Sendable {
        private let center: NotificationCenter
        private let token: NSObjectProtocol

        init(center: NotificationCenter, onChange: @escaping @Sendable () -> Void) {
            self.center = center
            self.token = center.addObserver(
                forName: .CNContactStoreDidChange,
                object: nil,
                queue: nil
            ) { _ in
                onChange()
            }
        }

        deinit {
            center.removeObserver(token)
        }
    }

    private let contactsReader: any AuthorizedContactsDirectoryReading
    private let selfFullNameProvider: @Sendable () -> String
    private let maxContacts: Int
    private let rolodexLimit: Int
    private let cacheMaxAge: TimeInterval
    private let nowProvider: @Sendable () -> Date
    private let externalInvalidationGeneration = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private let contactStoreObserver: ContactStoreChangeObserver
    private var cachedContacts: [AuthorizedContactRecord]?
    private var cachedContactsLoadedAt: Date?
    private var cachedExternalInvalidationGeneration: UInt64 = 0
    private var cacheGeneration: UInt64 = 0

    init(
        contactsReader: any AuthorizedContactsDirectoryReading = SystemAuthorizedContactsReader(),
        selfFullNameProvider: @escaping @Sendable () -> String = { NSFullUserName() },
        maxContacts: Int = MeetingContactIndex.defaultMaxContacts,
        rolodexLimit: Int = MeetingContactIndex.defaultRolodexLimit,
        cacheMaxAge: TimeInterval = MeetingContactIndex.defaultCacheMaxAge,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        notificationCenter: NotificationCenter = .default
    ) {
        self.contactsReader = contactsReader
        self.selfFullNameProvider = selfFullNameProvider
        self.maxContacts = maxContacts
        self.rolodexLimit = rolodexLimit
        self.cacheMaxAge = cacheMaxAge
        self.nowProvider = nowProvider
        let invalidationLock = self.externalInvalidationGeneration
        self.contactStoreObserver = ContactStoreChangeObserver(center: notificationCenter) {
            invalidationLock.withLock { $0 &+= 1 }
        }
    }

    /// Clears the in-memory Apple Contacts cache so a subsequent session reloads fresh contacts.
    func invalidateCache() {
        cachedContacts = nil
        cachedContactsLoadedAt = nil
        cacheGeneration &+= 1
    }

    /// Loads a deduplicated roster snapshot off the main actor.
    func loadRosterSnapshot(
        meetingID: Int64?,
        store: DictationStore?,
        selfNameHints: [String] = [],
        forceRefreshContacts: Bool = false
    ) async -> [ContactRosterEntry] {
        let selfMatcher = SelfIdentityMatcher(
            systemFullName: selfFullNameProvider(),
            hints: selfNameHints
        )

        // 1 & 2: Read current meeting participants and historical Rolodex off-main.
        let storeSnapshot = await loadStorePeople(meetingID: meetingID, store: store)

        // 3: Read Apple Contacts ONLY if already authorized (cached with TTL & change invalidation).
        let contacts = await loadAuthorizedContactsIfPermitted(forceRefresh: forceRefreshContacts)

        // Assemble and deduplicate in strict priority order:
        // meeting participants (calendar/manual) > historical rolodex > Apple Contacts.
        var builder = RosterBuilder(selfMatcher: selfMatcher)

        for participant in storeSnapshot.meetingParticipants {
            let source = Self.sourceLabel(for: participant.participantIdentifier)
            builder.add(
                displayName: participant.displayName,
                email: participant.emailAddress,
                personID: nil,
                source: source
            )
        }

        for person in storeSnapshot.rolodexPeople {
            builder.add(
                displayName: person.displayName,
                email: person.emailAddress ?? person.emailAddresses.first,
                personID: person.personID,
                source: "rolodex"
            )
        }

        for contact in contacts {
            builder.add(
                displayName: contact.displayName,
                email: contact.emails.first,
                personID: nil,
                source: "contacts"
            )
        }

        return builder.entries
    }

    // MARK: - Helpers

    private struct StorePeopleSnapshot: Sendable {
        let meetingParticipants: [MeetingParticipant]
        let rolodexPeople: [MeetingParticipantDraft]
    }

    private func loadStorePeople(
        meetingID: Int64?,
        store: DictationStore?
    ) async -> StorePeopleSnapshot {
        guard let store else {
            return StorePeopleSnapshot(meetingParticipants: [], rolodexPeople: [])
        }
        let limit = rolodexLimit
        return await Task.detached(priority: .utility) {
            let meetingParticipants: [MeetingParticipant] = meetingID.flatMap {
                try? store.listMeetingParticipants(meetingID: $0)
            } ?? []
            let rolodexPeople: [MeetingParticipantDraft] = (try? store.searchMeetingPeople(
                query: "",
                limit: limit
            )) ?? []
            return StorePeopleSnapshot(
                meetingParticipants: meetingParticipants,
                rolodexPeople: rolodexPeople
            )
        }.value
    }

    private func loadAuthorizedContactsIfPermitted(forceRefresh: Bool) async -> [AuthorizedContactRecord] {
        // Strict non-prompting check before touching cache or enumerating.
        guard contactsReader.authorizationStatus() == .authorized else {
            cachedContacts = nil
            cachedContactsLoadedAt = nil
            return []
        }

        let currentExternalGeneration = externalInvalidationGeneration.withLock { $0 }
        let now = nowProvider()
        if !forceRefresh,
           let cachedContacts,
           let loadedAt = cachedContactsLoadedAt,
           cachedExternalInvalidationGeneration == currentExternalGeneration,
           cacheMaxAge > 0 {
            let age = now.timeIntervalSince(loadedAt)
            if age >= 0 && age < cacheMaxAge {
                return cachedContacts
            }
        }

        let startCacheGeneration = cacheGeneration
        let reader = contactsReader
        let limit = maxContacts
        let result: Result<[AuthorizedContactRecord], Error> = await Task.detached(priority: .utility) {
            Result { try reader.enumerateAuthorizedContacts(maxCount: limit) }
        }.value

        switch result {
        case .success(let loaded):
            guard contactsReader.authorizationStatus() == .authorized else {
                cachedContacts = nil
                cachedContactsLoadedAt = nil
                return []
            }
            let latestExternalGeneration = externalInvalidationGeneration.withLock { $0 }
            if cacheGeneration == startCacheGeneration,
               latestExternalGeneration == currentExternalGeneration {
                cachedContacts = loaded
                cachedContactsLoadedAt = nowProvider()
                cachedExternalInvalidationGeneration = latestExternalGeneration
            }
            return loaded
        case .failure:
            // Never cache enumeration errors (including as `[]`); leave cache unpopulated so later loads retry.
            cachedContacts = nil
            cachedContactsLoadedAt = nil
            return []
        }
    }

    private static func sourceLabel(for participantIdentifier: String) -> String {
        if participantIdentifier.hasPrefix("ocr:") {
            return "ocr"
        }
        if participantIdentifier.hasPrefix("contact:") || participantIdentifier.hasPrefix("manual:") {
            return "manual"
        }
        return "calendar"
    }

    private struct SelfIdentityMatcher {
        private let normalizedNames: Set<String>
        private let normalizedEmails: Set<String>

        init(systemFullName: String, hints: [String]) {
            var names: Set<String> = ["you", "me"]
            var emails: Set<String> = []
            for raw in [systemFullName] + hints {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let normalized = Self.normalize(trimmed)
                if normalized.contains("@") {
                    emails.insert(normalized)
                } else {
                    names.insert(normalized)
                }
            }
            self.normalizedNames = names
            self.normalizedEmails = emails
        }

        func isSelf(displayName: String, email: String?) -> Bool {
            let normalizedName = Self.normalize(displayName)
            if normalizedNames.contains(normalizedName) {
                return true
            }
            if let email = email.map(Self.normalize), !email.isEmpty, normalizedEmails.contains(email) {
                return true
            }
            return false
        }

        static func normalize(_ value: String) -> String {
            value
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
        }
    }

    private struct RosterBuilder {
        let selfMatcher: SelfIdentityMatcher
        private(set) var entries: [ContactRosterEntry] = []
        private var indexByEmail: [String: Int] = [:]
        private var indexByPersonID: [String: Int] = [:]
        private var indicesByName: [String: [Int]] = [:]

        init(selfMatcher: SelfIdentityMatcher) {
            self.selfMatcher = selfMatcher
        }

        mutating func add(
            displayName: String,
            email: String?,
            personID: String?,
            source: String
        ) {
            let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty, trimmedName != MeetingContactIdentity.unnamedFallback else {
                return
            }

            let normalizedEmail: String? = email.flatMap { raw in
                var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if value.lowercased().hasPrefix("mailto:") {
                    value.removeFirst("mailto:".count)
                }
                value = value.lowercased()
                return value.contains("@") ? value : nil
            }
            let normalizedPersonID: String? = personID.flatMap { raw in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            let normalizedName = SelfIdentityMatcher.normalize(trimmedName)
            let isSelf = selfMatcher.isSelf(displayName: trimmedName, email: normalizedEmail)

            if let existingIndex = matchingIndex(
                normalizedEmail: normalizedEmail,
                normalizedPersonID: normalizedPersonID,
                normalizedName: normalizedName
            ) {
                let existing = entries[existingIndex]
                // Upgrade an email-only display name (e.g. from a calendar invite) when a
                // Rolodex or Apple Contact entry supplies a real human name for that email.
                let upgradedName: String
                if MeetingContactIdentity.isEmailFallback(existing.displayName),
                   !MeetingContactIdentity.isEmailFallback(trimmedName) {
                    upgradedName = trimmedName
                } else {
                    upgradedName = existing.displayName
                }
                let mergedEmail = existing.email ?? normalizedEmail
                let mergedPersonID = existing.personID ?? normalizedPersonID
                let mergedIsSelf = existing.isSelf || isSelf
                let merged = ContactRosterEntry(
                    displayName: upgradedName,
                    email: mergedEmail,
                    personID: mergedPersonID,
                    source: existing.source,
                    isSelf: mergedIsSelf
                )
                entries[existingIndex] = merged
                if let mergedEmail { indexByEmail[mergedEmail] = existingIndex }
                if let mergedPersonID { indexByPersonID[mergedPersonID] = existingIndex }
                appendNameIndex(existingIndex, for: SelfIdentityMatcher.normalize(upgradedName))
                return
            }

            let index = entries.count
            entries.append(ContactRosterEntry(
                displayName: trimmedName,
                email: normalizedEmail,
                personID: normalizedPersonID,
                source: source,
                isSelf: isSelf
            ))
            if let normalizedEmail { indexByEmail[normalizedEmail] = index }
            if let normalizedPersonID { indexByPersonID[normalizedPersonID] = index }
            appendNameIndex(index, for: normalizedName)
        }

        private mutating func appendNameIndex(_ index: Int, for normalizedName: String) {
            var bucket = indicesByName[normalizedName] ?? []
            if !bucket.contains(index) {
                bucket.append(index)
                indicesByName[normalizedName] = bucket
            }
        }

        private func matchingIndex(
            normalizedEmail: String?,
            normalizedPersonID: String?,
            normalizedName: String
        ) -> Int? {
            if let normalizedEmail,
               let index = indexByEmail[normalizedEmail],
               Self.canMerge(existing: entries[index], email: normalizedEmail, personID: normalizedPersonID) {
                return index
            }
            if let normalizedPersonID,
               let index = indexByPersonID[normalizedPersonID],
               Self.canMerge(existing: entries[index], email: normalizedEmail, personID: normalizedPersonID) {
                return index
            }
            if let candidates = indicesByName[normalizedName] {
                let compatible = candidates.filter {
                    Self.canMerge(existing: entries[$0], email: normalizedEmail, personID: normalizedPersonID)
                }
                if compatible.count == 1 {
                    return compatible[0]
                }
            }
            return nil
        }

        /// Never merge two entries whose known non-empty emails or `personID`s conflict.
        private static func canMerge(
            existing: ContactRosterEntry,
            email normalizedEmail: String?,
            personID normalizedPersonID: String?
        ) -> Bool {
            if let existingEmail = existing.email, !existingEmail.isEmpty,
               let incomingEmail = normalizedEmail, !incomingEmail.isEmpty,
               existingEmail != incomingEmail {
                return false
            }
            if let existingID = existing.personID, !existingID.isEmpty,
               let incomingID = normalizedPersonID, !incomingID.isEmpty,
               existingID != incomingID {
                return false
            }
            return true
        }
    }
}
