import Foundation
import SQLite3
import CryptoKit

public enum DictationStoreError: Error, LocalizedError {
    case dictationNotFound(id: Int64)
    case meetingNotFound(id: Int64)
    case invalidParticipantIdentifier
    case staleDictationTranscript
    case staleParticipantSuggestion
    case invalidPeopleMerge
    case peopleMergeUndoOrder
    case invalidSpeakerLabel
    case speakerLabelCollision

    public var errorDescription: String? {
        switch self {
        case .dictationNotFound(let id):
            return "Dictation \(id) no longer exists."
        case .meetingNotFound(let id):
            return "Meeting \(id) no longer exists."
        case .invalidParticipantIdentifier:
            return "That meeting participant could not be identified."
        case .invalidPeopleMerge:
            return "These people changed. Refresh the list and try again."
        case .peopleMergeUndoOrder:
            return "Undo newer merges involving these people first."
        case .staleDictationTranscript:
            return "This dictation changed or was deleted before retranscription finished."
        case .staleParticipantSuggestion:
            return "The meeting changed. Find participants again to review current evidence."
        case .invalidSpeakerLabel:
            return "Speaker name must be between 1 and \(SpeakerTranscriptRewriter.maxSpeakerLabelLength) characters and cannot be \"You\", start with \"[\", or be a URL or reserved heading."
        case .speakerLabelCollision:
            return "That speaker name is already used by another speaker in this transcript."
        }
    }
}

public struct MeetingThreadNavigation: Equatable, Sendable {
    public let predecessorID: Int64?
    public let successorIDs: [Int64]
    public let count: Int
}

public final class DictationStore {
    private static let targetApplicationBackfillMigration = "dictation_target_application_from_app_context_v1"
    private static let quillStatisticsBackfillMigration = "quill_statistics_spoken_instruction_v1"
    private static let wbcsMeasurementVersion: Int32 = 1
    public static let defaultTombstoneRetentionInterval: TimeInterval = 30 * 24 * 60 * 60

    private static let iso8601Formatter = ISO8601DateFormatter()
    private static let iso8601FormatterLock = NSLock()

    private let wordObserverLock = NSLock()
    private var wordObserver: (@Sendable (Int64, Int) -> Void)?
    /// Local successful normal inserts only; never sync imports or recovery retries.
    /// The observer must enqueue work without waiting for disk/network activity.
    public var onLocalDictationWords: (@Sendable (Int64, Int) -> Void)? {
        get { wordObserverLock.withLock { wordObserver } }
        set { wordObserverLock.withLock { wordObserver = newValue } }
    }

    private let databaseURL: URL
    private let readOnly: Bool
    private static let dictationColumns = """
    d.id, d.timestamp, d.duration_seconds, d.raw_text, d.app_context, d.word_count, d.source,
    d.target_app_name, d.target_app_bundle_id,
    t.id, t.final_status, t.final_message, t.trace_json, t.created_at
    """
    private func recordingColumns(db: OpaquePointer?) -> String {
        // A read-only history reader can open a profile before its app has migrated it.
        if readOnly, sqlite3_table_column_metadata(db, nil, "dictation_audio", "dictation_id",
                                                  nil, nil, nil, nil, nil) != SQLITE_OK {
            return "0, NULL"
        }
        let hasAudio = "EXISTS (SELECT 1 FROM dictation_audio WHERE dictation_id = d.id)"
        if readOnly, sqlite3_table_column_metadata(db, nil, "dictation_waveforms", "preview",
                                                  nil, nil, nil, nil, nil) != SQLITE_OK {
            return hasAudio + ", NULL"
        }
        return hasAudio + ", (SELECT preview FROM dictation_waveforms WHERE dictation_id = d.id)"
    }
    private static let meetingColumns = """
    id, title, start_time, duration_seconds, raw_transcript, formatted_notes, word_count, folder_id, calendar_event_id, mic_audio_path, system_audio_path, saved_recording_path, meeting_status, manual_notes, selected_template_id, selected_template_name, selected_template_kind, selected_template_prompt, source, follow_up_to_id, follow_up_to_record_name, calendar_occurrence_key, calendar_source, calendar_id, calendar_series_id, calendar_occurrence_start, visual_context, notes_layout_version, previous_notes, transcription_model_name
    """

    public init() {
        self.databaseURL = MuesliPaths.defaultDatabaseURL()
        self.readOnly = false
    }

    public init(databaseURL: URL, readOnly: Bool = false) {
        self.databaseURL = databaseURL
        self.readOnly = readOnly
    }

    public var resolvedDatabaseURL: URL {
        databaseURL
    }

    public var databaseExists: Bool {
        FileManager.default.fileExists(atPath: databaseURL.path)
    }

    public func migrateIfNeeded() throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        let createSQL = """
        CREATE TABLE IF NOT EXISTS dictations (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            timestamp TEXT NOT NULL,
            duration_seconds REAL,
            raw_text TEXT,
            app_context TEXT,
            word_count INTEGER NOT NULL DEFAULT 0,
            source TEXT NOT NULL DEFAULT 'dictation',
            target_app_name TEXT,
            target_app_bundle_id TEXT,
            started_at TEXT,
            ended_at TEXT,
            updated_at REAL NOT NULL DEFAULT 0,
            deleted_at REAL,
            cloud_record_name TEXT,
            cloud_change_tag TEXT,
            cloud_system_fields BLOB,
            last_synced_at REAL,
            sync_dirty INTEGER NOT NULL DEFAULT 1,
            created_at TEXT DEFAULT (datetime('now'))
        );
        CREATE INDEX IF NOT EXISTS idx_dictations_timestamp ON dictations(timestamp DESC);

        CREATE TABLE IF NOT EXISTS computer_use_traces (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            dictation_id INTEGER NOT NULL UNIQUE REFERENCES dictations(id) ON DELETE CASCADE,
            final_status TEXT NOT NULL,
            final_message TEXT NOT NULL,
            trace_json TEXT NOT NULL,
            created_at TEXT DEFAULT (datetime('now'))
        );
        CREATE INDEX IF NOT EXISTS idx_computer_use_traces_dictation_id ON computer_use_traces(dictation_id);

        CREATE TABLE IF NOT EXISTS meetings (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            title TEXT NOT NULL,
            calendar_event_id TEXT,
            calendar_occurrence_key TEXT,
            calendar_source TEXT,
            calendar_id TEXT,
            calendar_series_id TEXT,
            calendar_occurrence_start REAL,
            start_time TEXT NOT NULL,
            end_time TEXT,
            duration_seconds REAL,
            raw_transcript TEXT,
            formatted_notes TEXT,
            mic_audio_path TEXT,
            system_audio_path TEXT,
            saved_recording_path TEXT,
            meeting_status TEXT NOT NULL DEFAULT 'completed',
            manual_notes TEXT NOT NULL DEFAULT '',
            notes_layout_version INTEGER NOT NULL DEFAULT 0,
            previous_notes TEXT,
            word_count INTEGER NOT NULL DEFAULT 0,
            selected_template_id TEXT,
            selected_template_name TEXT,
            selected_template_kind TEXT,
            selected_template_prompt TEXT,
            source TEXT NOT NULL DEFAULT 'meeting',
            updated_at REAL NOT NULL DEFAULT 0,
            deleted_at REAL,
            cloud_record_name TEXT,
            cloud_change_tag TEXT,
            cloud_system_fields BLOB,
            cloud_transcript_record_name TEXT,
            last_synced_at REAL,
            sync_dirty INTEGER NOT NULL DEFAULT 1,
            follow_up_to_id INTEGER REFERENCES meetings(id) ON DELETE SET NULL,
            follow_up_to_record_name TEXT,
            visual_context TEXT,
            transcription_model_name TEXT,
            created_at TEXT DEFAULT (datetime('now'))
        );
        CREATE INDEX IF NOT EXISTS idx_meetings_start_time ON meetings(start_time DESC);
        CREATE INDEX IF NOT EXISTS idx_meetings_calendar_event_lookup ON meetings(calendar_event_id) WHERE calendar_event_id IS NOT NULL;

        -- Calendar attendee snapshots and manually selected people are device-local.
        -- Contacts identifiers are never sent through Muesli's sync layer.
        CREATE TABLE IF NOT EXISTS meeting_participants (
            meeting_id INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
            participant_identifier TEXT NOT NULL,
            display_name TEXT NOT NULL,
            email_address TEXT,
            insertion_order INTEGER NOT NULL,
            source TEXT NOT NULL DEFAULT 'manual',
            is_suppressed INTEGER NOT NULL DEFAULT 0,
            person_id TEXT,
            PRIMARY KEY (meeting_id, participant_identifier)
        );
        CREATE INDEX IF NOT EXISTS idx_meeting_participants_order
            ON meeting_participants(meeting_id, insertion_order);
        CREATE INDEX IF NOT EXISTS idx_meeting_participants_identity
            ON meeting_participants(participant_identifier, meeting_id);
        CREATE INDEX IF NOT EXISTS idx_meeting_participants_email
            ON meeting_participants(email_address COLLATE NOCASE, meeting_id);
        CREATE INDEX IF NOT EXISTS idx_meeting_participants_name
            ON meeting_participants(display_name COLLATE NOCASE, meeting_id);
        CREATE TABLE IF NOT EXISTS meeting_participant_suggestions (
            meeting_id INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
            fingerprint TEXT NOT NULL,
            name TEXT NOT NULL COLLATE NOCASE,
            source TEXT NOT NULL,
            excerpt TEXT NOT NULL,
            state TEXT NOT NULL DEFAULT 'pending',
            PRIMARY KEY(meeting_id, fingerprint, name)
        );

        CREATE TABLE IF NOT EXISTS meeting_transcript_checkpoints (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            meeting_id INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
            timestamp_label TEXT NOT NULL,
            speaker TEXT NOT NULL,
            start_seconds REAL NOT NULL,
            end_seconds REAL NOT NULL,
            text TEXT NOT NULL,
            created_at TEXT DEFAULT (datetime('now'))
        );
        CREATE INDEX IF NOT EXISTS idx_meeting_transcript_checkpoints_meeting
            ON meeting_transcript_checkpoints(meeting_id, start_seconds, id);

        CREATE TABLE IF NOT EXISTS cloud_sync_state (
            key TEXT PRIMARY KEY,
            value BLOB NOT NULL,
            updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS settings_sync_items (
            record_name TEXT PRIMARY KEY,
            item_type TEXT NOT NULL,
            item_id TEXT NOT NULL,
            payload BLOB,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            deleted_at REAL,
            sync_dirty INTEGER NOT NULL DEFAULT 1,
            needs_projection INTEGER NOT NULL DEFAULT 0,
            cloud_change_tag TEXT,
            cloud_system_fields BLOB,
            last_synced_at REAL
        );
        CREATE INDEX IF NOT EXISTS idx_settings_sync_items_dirty
            ON settings_sync_items(sync_dirty, updated_at);

        CREATE TABLE IF NOT EXISTS local_migrations (
            identifier TEXT PRIMARY KEY,
            completed_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS meeting_resume_snapshots (
            meeting_id INTEGER PRIMARY KEY REFERENCES meetings(id) ON DELETE CASCADE,
            raw_transcript TEXT NOT NULL DEFAULT '',
            formatted_notes TEXT,
            duration_seconds REAL NOT NULL DEFAULT 0,
            start_time TEXT NOT NULL,
            end_time TEXT,
            created_at TEXT DEFAULT (datetime('now'))
        );
        """
        try exec(createSQL, db: db)

        let foldersSQL = """
        CREATE TABLE IF NOT EXISTS meeting_folders (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL,
            sort_order INTEGER NOT NULL DEFAULT 0,
            parent_id INTEGER REFERENCES meeting_folders(id),
            created_at TEXT DEFAULT (datetime('now'))
        );
        """
        try exec(foldersSQL, db: db)

        if sqlite3_exec(db, "ALTER TABLE meetings ADD COLUMN folder_id INTEGER REFERENCES meeting_folders(id)", nil, nil, nil) != SQLITE_OK {
            // Column may already exist.
        }
        // These template columns are also present in CREATE TABLE for fresh databases.
        // The ALTER TABLE path upgrades pre-existing databases where meetings already exists.
        if sqlite3_exec(db, "ALTER TABLE meetings ADD COLUMN selected_template_id TEXT", nil, nil, nil) != SQLITE_OK {
            // Column may already exist.
        }
        if sqlite3_exec(db, "ALTER TABLE meetings ADD COLUMN selected_template_name TEXT", nil, nil, nil) != SQLITE_OK {
            // Column may already exist.
        }
        if sqlite3_exec(db, "ALTER TABLE meetings ADD COLUMN selected_template_kind TEXT", nil, nil, nil) != SQLITE_OK {
            // Column may already exist.
        }
        if sqlite3_exec(db, "ALTER TABLE meetings ADD COLUMN selected_template_prompt TEXT", nil, nil, nil) != SQLITE_OK {
            // Column may already exist.
        }
        if sqlite3_exec(db, "ALTER TABLE meetings ADD COLUMN saved_recording_path TEXT", nil, nil, nil) != SQLITE_OK {
            // Column may already exist.
        }
        if sqlite3_exec(db, "ALTER TABLE meetings ADD COLUMN meeting_status TEXT NOT NULL DEFAULT 'completed'", nil, nil, nil) != SQLITE_OK {
            // Column may already exist.
        }
        if sqlite3_exec(db, "ALTER TABLE meetings ADD COLUMN manual_notes TEXT NOT NULL DEFAULT ''", nil, nil, nil) != SQLITE_OK {
            // Column may already exist.
        }
        if sqlite3_exec(db, "ALTER TABLE meetings ADD COLUMN previous_notes TEXT", nil, nil, nil) != SQLITE_OK {
            // Column may already exist.
        }
        if sqlite3_exec(db, "ALTER TABLE meetings ADD COLUMN notes_layout_version INTEGER NOT NULL DEFAULT 0", nil, nil, nil) != SQLITE_OK {
            // Existing rows deliberately remain legacy; never rewrite their content.
        }
        if sqlite3_exec(db, "ALTER TABLE meetings ADD COLUMN source TEXT NOT NULL DEFAULT 'meeting'", nil, nil, nil) != SQLITE_OK {
            // Column may already exist.
        }
        if sqlite3_exec(db, "ALTER TABLE dictations ADD COLUMN source TEXT NOT NULL DEFAULT 'dictation'", nil, nil, nil) != SQLITE_OK {
            // Column may already exist.
        }
        for sql in [
            "ALTER TABLE dictations ADD COLUMN updated_at REAL NOT NULL DEFAULT 0",
            "ALTER TABLE dictations ADD COLUMN deleted_at REAL",
            "ALTER TABLE dictations ADD COLUMN cloud_record_name TEXT",
            "ALTER TABLE dictations ADD COLUMN cloud_change_tag TEXT",
            "ALTER TABLE dictations ADD COLUMN cloud_system_fields BLOB",
            "ALTER TABLE dictations ADD COLUMN last_synced_at REAL",
            "ALTER TABLE dictations ADD COLUMN sync_dirty INTEGER NOT NULL DEFAULT 1",
            "ALTER TABLE dictations ADD COLUMN transcription_backend TEXT",
            "ALTER TABLE dictations ADD COLUMN transcription_model TEXT",
            "ALTER TABLE dictations ADD COLUMN transcription_model_name TEXT",
            "ALTER TABLE dictations ADD COLUMN transcription_endpoint TEXT",
            "ALTER TABLE dictations ADD COLUMN target_app_name TEXT",
            "ALTER TABLE dictations ADD COLUMN target_app_bundle_id TEXT",
            "ALTER TABLE meetings ADD COLUMN updated_at REAL NOT NULL DEFAULT 0",
            "ALTER TABLE meetings ADD COLUMN deleted_at REAL",
            "ALTER TABLE meetings ADD COLUMN cloud_record_name TEXT",
            "ALTER TABLE meetings ADD COLUMN cloud_change_tag TEXT",
            "ALTER TABLE meetings ADD COLUMN cloud_system_fields BLOB",
            "ALTER TABLE meetings ADD COLUMN cloud_transcript_record_name TEXT",
            "ALTER TABLE meetings ADD COLUMN last_synced_at REAL",
            "ALTER TABLE meetings ADD COLUMN sync_dirty INTEGER NOT NULL DEFAULT 1",
            "ALTER TABLE meetings ADD COLUMN calendar_occurrence_key TEXT",
            "ALTER TABLE meetings ADD COLUMN calendar_source TEXT",
            "ALTER TABLE meetings ADD COLUMN calendar_id TEXT",
            "ALTER TABLE meetings ADD COLUMN calendar_series_id TEXT",
            "ALTER TABLE meetings ADD COLUMN calendar_occurrence_start REAL",
            "ALTER TABLE meeting_participants ADD COLUMN source TEXT NOT NULL DEFAULT 'manual'",
            "ALTER TABLE meeting_participants ADD COLUMN is_suppressed INTEGER NOT NULL DEFAULT 0",
            "ALTER TABLE meeting_participants ADD COLUMN person_id TEXT",
            "ALTER TABLE meetings ADD COLUMN visual_context TEXT",
            "ALTER TABLE meetings ADD COLUMN transcription_model_name TEXT"
        ] {
            guard sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK else { continue }
            // ADD COLUMN has no IF NOT EXISTS, so a duplicate column is the
            // normal result on an up-to-date database. Anything else means the
            // column is genuinely missing, and callers need to hear about it
            // rather than fail later on a "no such column" query.
            guard String(cString: sqlite3_errmsg(db)).contains("duplicate column name") else {
                throw lastError(db)
            }
        }
        try exec("""
            CREATE TABLE IF NOT EXISTS dictation_audio (
                dictation_id INTEGER PRIMARY KEY REFERENCES dictations(id) ON DELETE CASCADE,
                wav BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS dictation_waveforms (
                dictation_id INTEGER PRIMARY KEY REFERENCES dictation_audio(dictation_id) ON DELETE CASCADE,
                preview BLOB NOT NULL
            );
            CREATE TRIGGER IF NOT EXISTS dictation_audio_tombstone
            AFTER UPDATE OF deleted_at ON dictations WHEN NEW.deleted_at IS NOT NULL
            BEGIN DELETE FROM dictation_audio WHERE dictation_id = NEW.id; END;
            """, db: db)
        // Partial indexes keep the one-time legacy mobile-history check bounded.
        try exec("""
            CREATE INDEX IF NOT EXISTS idx_dictations_mobile_origin ON dictations(id)
                WHERE deleted_at IS NULL AND LOWER(TRIM(COALESCE(source,''))) = 'ios';
            CREATE INDEX IF NOT EXISTS idx_meetings_mobile_origin ON meetings(id)
                WHERE deleted_at IS NULL AND LOWER(TRIM(COALESCE(source,''))) = 'ios';
            """, db: db)
        try exec("""
            CREATE TRIGGER IF NOT EXISTS meeting_participant_suggestions_invalidate
            AFTER UPDATE OF raw_transcript, manual_notes, deleted_at ON meetings
            WHEN OLD.raw_transcript IS NOT NEW.raw_transcript OR OLD.manual_notes IS NOT NEW.manual_notes
              OR (OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL)
            BEGIN DELETE FROM meeting_participant_suggestions WHERE meeting_id=NEW.id; END;
            """, db: db)
        // A person is local and stable; source identifiers and email addresses are
        // provenance, not the identity itself. Backfill only exact source identities.
        try exec("""
            CREATE TABLE IF NOT EXISTS meeting_people (id TEXT PRIMARY KEY, display_name TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS idx_meeting_people_name ON meeting_people(display_name COLLATE NOCASE, id);
            CREATE TABLE IF NOT EXISTS meeting_person_identifiers (
                identifier TEXT PRIMARY KEY, person_id TEXT NOT NULL REFERENCES meeting_people(id));
            CREATE INDEX IF NOT EXISTS idx_meeting_person_identifiers_person
                ON meeting_person_identifiers(person_id, identifier);
            CREATE TABLE IF NOT EXISTS meeting_people_merges (
                id TEXT PRIMARY KEY, target_id TEXT NOT NULL, source_id TEXT NOT NULL,
                target_name TEXT NOT NULL, source_name TEXT NOT NULL, created_at REAL NOT NULL,
                undone INTEGER NOT NULL DEFAULT 0);
            CREATE INDEX IF NOT EXISTS idx_meeting_people_merges_active ON meeting_people_merges(undone,created_at);
            CREATE TABLE IF NOT EXISTS meeting_people_merge_identifiers (
                merge_id TEXT NOT NULL, identifier TEXT NOT NULL, PRIMARY KEY(merge_id,identifier));
            CREATE TABLE IF NOT EXISTS meeting_people_merge_emails (
                merge_id TEXT NOT NULL, email TEXT NOT NULL COLLATE NOCASE, source_identifier TEXT NOT NULL,
                target_had INTEGER NOT NULL, PRIMARY KEY(merge_id,email,source_identifier));
            CREATE TABLE IF NOT EXISTS meeting_people_merge_participants (
                merge_id TEXT NOT NULL, meeting_id INTEGER NOT NULL, identifier TEXT NOT NULL,
                PRIMARY KEY(merge_id,meeting_id,identifier));
            CREATE TABLE IF NOT EXISTS meeting_person_emails (
                person_id TEXT NOT NULL REFERENCES meeting_people(id), email TEXT NOT NULL COLLATE NOCASE,
                source_identifier TEXT NOT NULL, PRIMARY KEY(person_id, email, source_identifier));
            CREATE INDEX IF NOT EXISTS idx_meeting_person_emails_email ON meeting_person_emails(email, person_id);
            CREATE INDEX IF NOT EXISTS idx_meeting_person_emails_source ON meeting_person_emails(source_identifier, person_id);
            CREATE INDEX IF NOT EXISTS idx_meeting_participants_person ON meeting_participants(person_id, meeting_id);
            CREATE TABLE IF NOT EXISTS meeting_speaker_attributions (
                meeting_id INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
                speaker_key TEXT NOT NULL,
                display_name TEXT NOT NULL,
                source TEXT NOT NULL,
                confidence REAL NOT NULL DEFAULT 0,
                person_id TEXT REFERENCES meeting_people(id) ON DELETE SET NULL,
                rejected_names_json TEXT NOT NULL DEFAULT '[]',
                updated_at REAL NOT NULL,
                PRIMARY KEY (meeting_id, speaker_key)
            );
            CREATE INDEX IF NOT EXISTS idx_meeting_speaker_attributions_meeting
                ON meeting_speaker_attributions(meeting_id);
            CREATE TRIGGER IF NOT EXISTS meeting_speaker_attributions_tombstone
            AFTER UPDATE OF deleted_at ON meetings WHEN NEW.deleted_at IS NOT NULL
            BEGIN DELETE FROM meeting_speaker_attributions WHERE meeting_id = NEW.id; END;
            """, db: db)
        try MeetingChatSQL.transaction(db: db) {
            let migrated = try MeetingChatSQL.rows("SELECT 1 FROM local_migrations WHERE identifier='meeting_people_v1'", db: db) { _ in true }.first ?? false
            if !migrated {
                try backfillMeetingPeople(db: db)
                try MeetingChatSQL.execute("INSERT INTO local_migrations VALUES('meeting_people_v1',strftime('%s','now'))", db: db)
            }
        }
        try installMeetingPeopleSearch(db: db)
        // Migrate local development databases created by the superseded PR.
        _ = sqlite3_exec(
            db,
            "UPDATE meeting_participants SET source = 'calendar' WHERE participant_identifier LIKE 'calendar:%'",
            nil,
            nil,
            nil
        )
        _ = sqlite3_exec(
            db,
            """
            UPDATE meeting_participants
            SET is_suppressed = 1
            WHERE EXISTS (
                SELECT 1 FROM meeting_participant_suppressions
                WHERE meeting_participant_suppressions.meeting_id = meeting_participants.meeting_id
                  AND meeting_participant_suppressions.participant_identifier = meeting_participants.participant_identifier
            )
            """,
            nil,
            nil,
            nil
        )
        _ = sqlite3_exec(db, "DROP TABLE IF EXISTS meeting_participant_suppressions", nil, nil, nil)
        try backfillLegacyTargetApplicationsIfNeeded(db: db)
        // Calendar metadata is not a meeting identity: one occurrence may be
        // recorded more than once, and recurring providers may reuse ids.
        // Replace the legacy uniqueness constraint with lookup-only indexes.
        try exec(
            """
            DROP INDEX IF EXISTS idx_meetings_calendar_event_id;
            CREATE INDEX IF NOT EXISTS idx_meetings_calendar_event_lookup
                ON meetings(calendar_event_id)
                WHERE calendar_event_id IS NOT NULL;
            CREATE INDEX IF NOT EXISTS idx_meetings_calendar_occurrence_key
                ON meetings(calendar_occurrence_key)
                WHERE calendar_occurrence_key IS NOT NULL;
            """,
            db: db
        )
        if sqlite3_exec(db, "ALTER TABLE meeting_folders ADD COLUMN parent_id INTEGER REFERENCES meeting_folders(id)", nil, nil, nil) != SQLITE_OK {
            let msg = String(cString: sqlite3_errmsg(db))
            if !msg.localizedCaseInsensitiveContains("duplicate column") {
                throw lastError(db)
            }
        }
        let _ = sqlite3_exec(db, "CREATE INDEX IF NOT EXISTS idx_meeting_folders_parent ON meeting_folders(parent_id)", nil, nil, nil)
        let _ = sqlite3_exec(db, "CREATE INDEX IF NOT EXISTS idx_meetings_folder ON meetings(folder_id)", nil, nil, nil)
        try exec("""
            CREATE INDEX IF NOT EXISTS idx_meetings_live_chronological
                ON meetings(julianday(start_time) DESC, id DESC) WHERE deleted_at IS NULL;
            CREATE INDEX IF NOT EXISTS idx_meetings_folder_chronological
                ON meetings(folder_id, julianday(start_time) DESC, id DESC) WHERE deleted_at IS NULL;
            """, db: db)
        if sqlite3_exec(db, "ALTER TABLE meetings ADD COLUMN follow_up_to_id INTEGER REFERENCES meetings(id) ON DELETE SET NULL", nil, nil, nil) != SQLITE_OK {
            let msg = String(cString: sqlite3_errmsg(db))
            if !msg.localizedCaseInsensitiveContains("duplicate column") {
                throw lastError(db)
            }
        }
        if sqlite3_exec(db, "ALTER TABLE meetings ADD COLUMN follow_up_to_record_name TEXT", nil, nil, nil) != SQLITE_OK {
            let msg = String(cString: sqlite3_errmsg(db))
            if !msg.localizedCaseInsensitiveContains("duplicate column") {
                throw lastError(db)
            }
        }
        let _ = sqlite3_exec(db, "CREATE INDEX IF NOT EXISTS idx_meetings_follow_up ON meetings(follow_up_to_id)", nil, nil, nil)
        let _ = sqlite3_exec(db, "CREATE INDEX IF NOT EXISTS idx_meetings_follow_up_record_name ON meetings(follow_up_to_record_name)", nil, nil, nil)
        let _ = sqlite3_exec(db, "DROP INDEX IF EXISTS idx_meetings_live_follow_up_unique", nil, nil, nil)
        let _ = sqlite3_exec(db, "DROP INDEX IF EXISTS idx_dictations_cloud_record_name", nil, nil, nil)
        let _ = sqlite3_exec(db, "DROP INDEX IF EXISTS idx_meetings_cloud_record_name", nil, nil, nil)
        let _ = sqlite3_exec(db, "CREATE UNIQUE INDEX IF NOT EXISTS idx_dictations_cloud_record_name ON dictations(cloud_record_name)", nil, nil, nil)
        let _ = sqlite3_exec(db, "CREATE UNIQUE INDEX IF NOT EXISTS idx_meetings_cloud_record_name ON meetings(cloud_record_name)", nil, nil, nil)
        let _ = sqlite3_exec(db, "CREATE INDEX IF NOT EXISTS idx_dictations_sync_dirty ON dictations(updated_at DESC) WHERE sync_dirty = 1", nil, nil, nil)
        let _ = sqlite3_exec(db, "CREATE INDEX IF NOT EXISTS idx_meetings_sync_dirty ON meetings(updated_at DESC) WHERE sync_dirty = 1", nil, nil, nil)
        try migrateInsightsCache(db: db)
        try MeetingChatSQL.migrate(db: db)
        try MeetingVideoStore.migrate(db: db)
        try FeedbackCaptureStore.migrate(db: db)
        try migrateWordsBeforeCodeSwitchCache(db: db)
        try migrateAutoType(db: db)
        try migrateQuillHistory(db: db)
        try backfillQuillStatisticsIfNeeded(db: db)
        try repairLegacyMacOriginSources(db: db)
        try renameLegacyGranolaImportFolder(db: db)
        _ = try purgeSoftDeletedTextRecords(olderThan: Self.defaultTombstoneRetentionInterval, db: db)
        try removeOrphanedRecordings(db: db)
    }

    private func renameLegacyGranolaImportFolder(db: OpaquePointer?) throws {
        guard !(try localMigrationCompleted("granola_short_folder_name_v1", db: db)) else { return }
        try exec("BEGIN IMMEDIATE", db: db)
        var committed = false
        defer { if !committed { try? exec("ROLLBACK", db: db) } }
        try exec("""
            UPDATE meeting_folders SET name = 'Granola'
            WHERE name = 'Imported from Granola' AND parent_id IS NULL
              AND EXISTS (SELECT 1 FROM meetings
                          WHERE folder_id = meeting_folders.id AND source = 'granola_import')
              AND NOT EXISTS (SELECT 1 FROM local_migrations
                              WHERE identifier = 'granola_short_folder_name_v1');
            INSERT OR IGNORE INTO local_migrations (identifier, completed_at)
            VALUES ('granola_short_folder_name_v1', strftime('%s', 'now'));
            """, db: db)
        try exec("COMMIT", db: db)
        committed = true
    }

    private func migrateInsightsCache(db: OpaquePointer?) throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS insights_cache_meta (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS insights_tokens (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            token TEXT NOT NULL UNIQUE
        );
        CREATE TABLE IF NOT EXISTS insights_record_cache (
            kind TEXT NOT NULL,
            record_id INTEGER NOT NULL,
            source_updated_at REAL NOT NULL,
            activity_day TEXT NOT NULL,
            word_count INTEGER NOT NULL,
            duration_seconds REAL NOT NULL,
            dictation_sessions INTEGER NOT NULL,
            meeting_words INTEGER NOT NULL,
            meetings INTEGER NOT NULL,
            token_blob BLOB NOT NULL,
            PRIMARY KEY(kind, record_id)
        );
        CREATE INDEX IF NOT EXISTS idx_insights_record_updated
            ON insights_record_cache(source_updated_at);
        CREATE TABLE IF NOT EXISTS insights_daily_cache (
            day TEXT PRIMARY KEY,
            dictation_words INTEGER NOT NULL DEFAULT 0,
            dictation_sessions INTEGER NOT NULL DEFAULT 0,
            meeting_words INTEGER NOT NULL DEFAULT 0,
            meetings INTEGER NOT NULL DEFAULT 0,
            duration_seconds REAL NOT NULL DEFAULT 0
        );
        CREATE TABLE IF NOT EXISTS insights_token_totals (
            token_id INTEGER PRIMARY KEY REFERENCES insights_tokens(id) ON DELETE CASCADE,
            dictation_count INTEGER NOT NULL DEFAULT 0,
            meeting_count INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE IF NOT EXISTS insights_daily_tokens (
            day TEXT NOT NULL,
            token_id INTEGER NOT NULL REFERENCES insights_tokens(id) ON DELETE CASCADE,
            dictation_count INTEGER NOT NULL DEFAULT 0,
            meeting_count INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY(day, token_id)
        );
        CREATE INDEX IF NOT EXISTS idx_insights_daily_tokens_token
            ON insights_daily_tokens(token_id, day);
        """, db: db)
    }

    private func migrateWordsBeforeCodeSwitchCache(db: OpaquePointer?) throws {
        // Only new Bodhan dictations have the window labels needed for this
        // measurement. It describes original speech, so later text edits do
        // not invalidate it. The former transcript cache is not backfilled.
        try exec("""
        DROP TRIGGER IF EXISTS wbcs_cache_invalidate_update;
        DROP TRIGGER IF EXISTS wbcs_cache_invalidate_delete;
        DROP TRIGGER IF EXISTS bodhan_wbcs_invalidate_update;
        DROP TABLE IF EXISTS wbcs_record_cache;
        CREATE TABLE IF NOT EXISTS bodhan_wbcs_measurements (
            dictation_id INTEGER PRIMARY KEY REFERENCES dictations(id) ON DELETE CASCADE,
            version INTEGER NOT NULL,
            language_samples BLOB NOT NULL,
            run_lengths BLOB
        );
        CREATE TRIGGER IF NOT EXISTS bodhan_wbcs_invalidate_soft_delete
        AFTER UPDATE OF deleted_at ON dictations
        WHEN NEW.deleted_at IS NOT NULL
        BEGIN
            DELETE FROM bodhan_wbcs_measurements WHERE dictation_id = NEW.id;
        END;
        CREATE TRIGGER IF NOT EXISTS bodhan_wbcs_invalidate_delete
        AFTER DELETE ON dictations
        BEGIN
            DELETE FROM bodhan_wbcs_measurements WHERE dictation_id = OLD.id;
        END;
        """, db: db)
    }

    // MARK: - Quill conversations

    // Quill history is local-only. Deleted session identities remain as tombstones
    // so an in-flight preview or response cannot resurrect a deleted conversation.
    private func migrateQuillHistory(db: OpaquePointer?) throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS quill_conversations (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            session_id TEXT NOT NULL UNIQUE,
            timestamp TEXT NOT NULL,
            source TEXT NOT NULL DEFAULT 'quill',
            deleted_at REAL
        );
        CREATE TABLE IF NOT EXISTS quill_conversation_turns (
            seq INTEGER PRIMARY KEY AUTOINCREMENT,
            turn_id TEXT NOT NULL UNIQUE,
            conversation_id INTEGER NOT NULL REFERENCES quill_conversations(id) ON DELETE CASCADE,
            body TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_quill_turns_conversation ON quill_conversation_turns(conversation_id, seq);
        """, db: db)
    }

    public func appendQuillTurn(sessionID: UUID, turn: QuillHistoryTurn) throws {
        try ContentPrivacy.shared.beginWrite()
        defer { ContentPrivacy.shared.endWrite() }

        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE", db: db)
        do {
            try withStatement("INSERT OR IGNORE INTO quill_conversations(session_id, timestamp) VALUES (?, ?)", db: db, bind: {
                self.bindAutoTypeText(sessionID.uuidString, at: 1, statement: $0)
                self.bindAutoTypeText(turn.timestamp, at: 2, statement: $0)
            })
            let body = String(decoding: try JSONEncoder().encode(turn), as: UTF8.self)
            try withStatement("""
            INSERT OR IGNORE INTO quill_conversation_turns(turn_id, conversation_id, body)
            SELECT ?, id, ? FROM quill_conversations WHERE session_id = ? AND deleted_at IS NULL
            """, db: db, bind: {
                self.bindAutoTypeText(turn.id.uuidString, at: 1, statement: $0)
                self.bindAutoTypeText(body, at: 2, statement: $0)
                self.bindAutoTypeText(sessionID.uuidString, at: 3, statement: $0)
            })
            try exec("COMMIT", db: db)
        } catch { try? exec("ROLLBACK", db: db); throw error }
    }

    public func updateQuillQuestion(turnID: UUID, question: String) throws {
        try ContentPrivacy.shared.beginWrite()
        defer { ContentPrivacy.shared.endWrite() }

        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE", db: db)
        do {
            var body: String?
            try withStatement("""
            SELECT t.body FROM quill_conversation_turns t JOIN quill_conversations c ON c.id = t.conversation_id
            WHERE t.turn_id = ? AND c.deleted_at IS NULL
            """, db: db, bind: { self.bindAutoTypeText(turnID.uuidString, at: 1, statement: $0) }, row: {
                body = String(cString: sqlite3_column_text($0, 0))
            })
            if let body {
                var turn = try JSONDecoder().decode(QuillHistoryTurn.self, from: Data(body.utf8))
                turn.question = question
                let updated = String(decoding: try JSONEncoder().encode(turn), as: UTF8.self)
                try withStatement("UPDATE quill_conversation_turns SET body = ? WHERE turn_id = ?", db: db, bind: {
                    self.bindAutoTypeText(updated, at: 1, statement: $0)
                    self.bindAutoTypeText(turnID.uuidString, at: 2, statement: $0)
                })
            }
            try exec("COMMIT", db: db)
        } catch { try? exec("ROLLBACK", db: db); throw error }
    }

    public func deleteQuillConversation(id: Int64) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE", db: db)
        do {
            try withStatement("UPDATE quill_conversations SET deleted_at = ? WHERE id = ?", db: db, bind: {
                sqlite3_bind_double($0, 1, Date().timeIntervalSince1970)
                sqlite3_bind_int64($0, 2, id)
            })
            try withStatement("DELETE FROM quill_conversation_turns WHERE conversation_id = ?", db: db, bind: {
                sqlite3_bind_int64($0, 1, id)
            })
            try exec("COMMIT", db: db)
        } catch { try? exec("ROLLBACK", db: db); throw error }
    }

    public func quillConversation(id: Int64) throws -> QuillConversationRecord? {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        return try quillConversation(id: id, db: db)
    }

    private func quillConversation(id: Int64, db: OpaquePointer?, previewOnly: Bool = false) throws -> QuillConversationRecord? {
        var identity: (UUID, String)?
        try withStatement("SELECT session_id, timestamp FROM quill_conversations WHERE id = ? AND deleted_at IS NULL", db: db,
            bind: { sqlite3_bind_int64($0, 1, id) }, row: {
                if let uuid = UUID(uuidString: String(cString: sqlite3_column_text($0, 0))) {
                    identity = (uuid, String(cString: sqlite3_column_text($0, 1)))
                }
            })
        guard let identity else { return nil }
        var turnCount = 0
        try withStatement("SELECT COUNT(*) FROM quill_conversation_turns WHERE conversation_id = ?", db: db,
            bind: { sqlite3_bind_int64($0, 1, id) }, row: { turnCount = Int(sqlite3_column_int64($0, 0)) })
        // Decode only two bounded bodies during the shared synchronous Timeline refresh.
        // Full conversation materialization happens off the UI actor on expansion.
        let endpointFilter = previewOnly ? " AND (seq = (SELECT MIN(seq) FROM quill_conversation_turns WHERE conversation_id = ?1) OR seq = (SELECT MAX(seq) FROM quill_conversation_turns WHERE conversation_id = ?1))" : ""
        var bodies: [String] = []
        try withStatement("SELECT body FROM quill_conversation_turns WHERE conversation_id = ?1\(endpointFilter) ORDER BY seq", db: db,
            bind: { sqlite3_bind_int64($0, 1, id) }, row: { bodies.append(String(cString: sqlite3_column_text($0, 0))) })
        let turns = bodies.compactMap { try? JSONDecoder().decode(QuillHistoryTurn.self, from: Data($0.utf8)) }
        // Damaged endpoints must not hide potentially readable middle turns.
        guard !turns.isEmpty || (previewOnly && turnCount > 2) else { return nil }
        return QuillConversationRecord(id: id, sessionID: identity.0, timestamp: identity.1, turns: turns, turnCount: turnCount)
    }

    // MARK: - AutoType

    /// AutoType typeahead history, local only (see database-schema.md). `cotypist_suggestions` has
    /// one row per suggestion shown: the suggestion and what was accepted of it, plus the sentence
    /// it continued (`context_before`) for accepted suggestions only. `cotypist_sessions` groups
    /// accepted suggestions by app into runs for the timeline; its columns are named like the
    /// dictation ones so timeline filters apply to both.
    private func migrateAutoType(db: OpaquePointer?) throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS cotypist_sessions (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            timestamp TEXT NOT NULL,
            last_activity_at REAL NOT NULL,
            target_app_name TEXT NOT NULL DEFAULT '',
            target_app_bundle_id TEXT NOT NULL DEFAULT '',
            source TEXT NOT NULL DEFAULT 'cotypist',
            deleted_at REAL
        );
        CREATE INDEX IF NOT EXISTS idx_cotypist_sessions_app_activity
            ON cotypist_sessions(target_app_bundle_id, last_activity_at DESC);
        CREATE TABLE IF NOT EXISTS cotypist_suggestions (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            timestamp TEXT NOT NULL,
            session_id INTEGER REFERENCES cotypist_sessions(id) ON DELETE SET NULL,
            target_app_name TEXT NOT NULL DEFAULT '',
            target_app_bundle_id TEXT NOT NULL DEFAULT '',
            trigger TEXT NOT NULL,
            suggestion_text TEXT NOT NULL,
            accepted_text TEXT NOT NULL DEFAULT '',
            outcome TEXT NOT NULL,
            words_suggested INTEGER NOT NULL DEFAULT 0,
            words_accepted INTEGER NOT NULL DEFAULT 0,
            first_word_logprob REAL,
            first_ms INTEGER,
            full_ms INTEGER,
            context_source TEXT NOT NULL DEFAULT '',
            model TEXT NOT NULL DEFAULT '',
            context_before TEXT NOT NULL DEFAULT ''
        );
        CREATE INDEX IF NOT EXISTS idx_cotypist_suggestions_session ON cotypist_suggestions(session_id);
        CREATE INDEX IF NOT EXISTS idx_cotypist_suggestions_timestamp ON cotypist_suggestions(timestamp);
        """, db: db)
        // Databases from before `context_before` existed. A duplicate column is the normal result.
        if sqlite3_exec(db, "ALTER TABLE cotypist_suggestions ADD COLUMN context_before TEXT NOT NULL DEFAULT ''", nil, nil, nil) != SQLITE_OK,
           !String(cString: sqlite3_errmsg(db)).contains("duplicate column name") {
            throw lastError(db)
        }
        // Rows written before untaken suggestions stopped keeping their app.
        try exec("""
        UPDATE cotypist_suggestions SET target_app_name = '', target_app_bundle_id = ''
        WHERE outcome NOT IN ('accepted', 'partial') AND (target_app_name <> '' OR target_app_bundle_id <> '')
        """, db: db)
        // Early builds recorded the frontmost app in the keystroke fallback's source.
        try exec("UPDATE cotypist_suggestions SET context_source = 'keystrokes' WHERE context_source LIKE 'keystrokes(%'", db: db)
        // Early development builds kept the user's sentence for suggestions that weren't taken.
        try exec("UPDATE cotypist_suggestions SET context_before = '' WHERE accepted_text = '' AND context_before <> ''", db: db)
        // Retention holds even when no new suggestions arrive to trigger pruning.
        try pruneUnacceptedAutoTypeSuggestions(now: Date(), db: db)
    }

    /// Applies the retention for suggestions that weren't taken. Runs at startup, after each
    /// recorded suggestion and daily while AutoType is running.
    public func pruneAutoTypeHistory(now: Date = Date()) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try pruneUnacceptedAutoTypeSuggestions(now: now, db: db)
    }

    /// Suggestions that weren't taken are kept this long, and at most this many, for tuning;
    /// accepted ones live as long as their timeline session.
    public static let autoTypeUnacceptedRetention: TimeInterval = 90 * 24 * 60 * 60
    public static let autoTypeUnacceptedLimit = 5_000

    /// A quiet spell this long in an app ends its AutoType session.
    public static let autoTypeSessionGap: TimeInterval = 10 * 60

    /// Records a suggestion's outcome. An acceptance joins the app's open session or starts one;
    /// a suggestion that wasn't taken only counts toward an open session. Returns the session id.
    @discardableResult
    public func recordAutoTypeSuggestion(_ event: AutoTypeSuggestionEvent) throws -> Int64? {
        try ContentPrivacy.shared.beginWrite()
        defer { ContentPrivacy.shared.endWrite() }

        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE TRANSACTION", db: db)
        do {
            let accepted = event.outcome == .accepted || event.outcome == .partial
            var sessionID = try openAutoTypeSession(bundleID: event.appBundleID, at: event.date, db: db)
            if sessionID == nil && accepted {
                sessionID = try insertAutoTypeSession(event, db: db)
            }
            if let sessionID {
                try withStatement("UPDATE cotypist_sessions SET last_activity_at = ? WHERE id = ?", db: db, bind: { statement in
                    sqlite3_bind_double(statement, 1, event.date.timeIntervalSince1970)
                    sqlite3_bind_int64(statement, 2, sessionID)
                })
            }
            try withStatement("""
            INSERT INTO cotypist_suggestions
            (timestamp, session_id, target_app_name, target_app_bundle_id, trigger, suggestion_text, accepted_text,
             outcome, words_suggested, words_accepted, first_word_logprob, first_ms, full_ms, context_source, model,
             context_before)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, db: db, bind: { statement in
                bindAutoTypeText(formatISODate(event.date), at: 1, statement: statement)
                if let sessionID { sqlite3_bind_int64(statement, 2, sessionID) } else { sqlite3_bind_null(statement, 2) }
                // Which app the user typed in is kept only for suggestions they took.
                bindAutoTypeText(accepted ? event.appName : "", at: 3, statement: statement)
                bindAutoTypeText(accepted ? event.appBundleID : "", at: 4, statement: statement)
                bindAutoTypeText(event.trigger, at: 5, statement: statement)
                bindAutoTypeText(event.suggestionText, at: 6, statement: statement)
                bindAutoTypeText(event.acceptedText, at: 7, statement: statement)
                bindAutoTypeText(event.outcome.rawValue, at: 8, statement: statement)
                sqlite3_bind_int(statement, 9, Int32(Self.countWords(in: event.suggestionText)))
                sqlite3_bind_int(statement, 10, Int32(Self.countWords(in: event.acceptedText)))
                bindOptionalDouble(event.firstWordLogProb, at: 11, statement: statement)
                bindOptionalDouble(event.firstMs.map(Double.init), at: 12, statement: statement)
                bindOptionalDouble(event.fullMs.map(Double.init), at: 13, statement: statement)
                bindAutoTypeText(event.contextSource, at: 14, statement: statement)
                bindAutoTypeText(event.model, at: 15, statement: statement)
                // The user's own sentence is kept only where the timeline shows it.
                bindAutoTypeText(accepted ? event.contextBefore : "", at: 16, statement: statement)
            })
            try pruneUnacceptedAutoTypeSuggestions(now: event.date, db: db)
            try exec("COMMIT", db: db)
            return sessionID
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    public func autoTypeSession(id: Int64) throws -> AutoTypeSessionRecord? {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        return try autoTypeSession(id: id, db: db)
    }

    /// Removes a session and every suggestion recorded in it, text included. AutoType history is
    /// local-only with no sync tombstones, so removal is immediate.
    public func deleteAutoTypeSession(id: Int64) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE TRANSACTION", db: db)
        do {
            for sql in ["DELETE FROM cotypist_suggestions WHERE session_id = ?", "DELETE FROM cotypist_sessions WHERE id = ?"] {
                try withStatement(sql, db: db, bind: { sqlite3_bind_int64($0, 1, id) })
            }
            try exec("COMMIT", db: db)
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private func pruneUnacceptedAutoTypeSuggestions(now: Date, db: OpaquePointer?) throws {
        try withStatement("DELETE FROM cotypist_suggestions WHERE accepted_text = '' AND timestamp < ?", db: db, bind: {
            bindAutoTypeText(formatISODate(now.addingTimeInterval(-Self.autoTypeUnacceptedRetention)), at: 1, statement: $0)
        })
        try withStatement("""
        DELETE FROM cotypist_suggestions WHERE accepted_text = '' AND id NOT IN
            (SELECT id FROM cotypist_suggestions WHERE accepted_text = '' ORDER BY id DESC LIMIT ?)
        """, db: db, bind: { sqlite3_bind_int($0, 1, Int32(Self.autoTypeUnacceptedLimit)) })
    }

    private func openAutoTypeSession(bundleID: String, at date: Date, db: OpaquePointer?) throws -> Int64? {
        var sessionID: Int64?
        try withStatement("""
        SELECT id FROM cotypist_sessions
        WHERE target_app_bundle_id = ? AND deleted_at IS NULL AND last_activity_at >= ?
        ORDER BY last_activity_at DESC LIMIT 1
        """, db: db, bind: { statement in
            bindAutoTypeText(bundleID, at: 1, statement: statement)
            sqlite3_bind_double(statement, 2, date.timeIntervalSince1970 - Self.autoTypeSessionGap)
        }, row: { statement in
            sessionID = sqlite3_column_int64(statement, 0)
        })
        return sessionID
    }

    private func insertAutoTypeSession(_ event: AutoTypeSuggestionEvent, db: OpaquePointer?) throws -> Int64 {
        try withStatement("""
        INSERT INTO cotypist_sessions (timestamp, last_activity_at, target_app_name, target_app_bundle_id)
        VALUES (?, ?, ?, ?)
        """, db: db, bind: { statement in
            bindAutoTypeText(formatISODate(event.date), at: 1, statement: statement)
            sqlite3_bind_double(statement, 2, event.date.timeIntervalSince1970)
            bindAutoTypeText(event.appName, at: 3, statement: statement)
            bindAutoTypeText(event.appBundleID, at: 4, statement: statement)
        })
        return sqlite3_last_insert_rowid(db)
    }

    private func autoTypeSession(id: Int64, db: OpaquePointer?) throws -> AutoTypeSessionRecord? {
        var record: AutoTypeSessionRecord?
        try withStatement("""
        SELECT s.id, s.timestamp, s.last_activity_at, s.target_app_name, s.target_app_bundle_id,
               COUNT(e.id),
               COALESCE(SUM(CASE WHEN e.accepted_text <> '' THEN 1 ELSE 0 END), 0),
               COALESCE(SUM(e.words_accepted), 0)
        FROM cotypist_sessions s
        LEFT JOIN cotypist_suggestions e ON e.session_id = s.id
        WHERE s.id = ? AND s.deleted_at IS NULL
        GROUP BY s.id
        """, db: db, bind: { sqlite3_bind_int64($0, 1, id) }, row: { statement in
            record = AutoTypeSessionRecord(
                id: sqlite3_column_int64(statement, 0),
                timestamp: stringColumn(statement, index: 1),
                lastActivityAt: formatISODate(Date(timeIntervalSince1970: sqlite3_column_double(statement, 2))),
                targetAppName: stringColumn(statement, index: 3),
                targetAppBundleID: stringColumn(statement, index: 4),
                acceptances: [],
                wordsAccepted: Int(sqlite3_column_int(statement, 7)),
                suggestionsShown: Int(sqlite3_column_int(statement, 5)),
                suggestionsAccepted: Int(sqlite3_column_int(statement, 6))
            )
        })
        guard let base = record else { return nil }
        var acceptances: [AutoTypeAcceptance] = []
        try withStatement("""
        SELECT context_before, accepted_text FROM cotypist_suggestions
        WHERE session_id = ? AND accepted_text <> '' ORDER BY id
        """, db: db, bind: { sqlite3_bind_int64($0, 1, id) }, row: {
            acceptances.append(AutoTypeAcceptance(contextBefore: stringColumn($0, index: 0), text: stringColumn($0, index: 1)))
        })
        return AutoTypeSessionRecord(
            id: base.id, timestamp: base.timestamp, lastActivityAt: base.lastActivityAt,
            targetAppName: base.targetAppName, targetAppBundleID: base.targetAppBundleID, acceptances: acceptances,
            wordsAccepted: base.wordsAccepted, suggestionsShown: base.suggestionsShown,
            suggestionsAccepted: base.suggestionsAccepted
        )
    }

    /// Binds a copy: these values are temporaries, gone before the statement steps.
    private func bindAutoTypeText(_ value: String, at index: Int32, statement: OpaquePointer?) {
        sqlite3_bind_text(statement, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }

    /// Prepares, binds, steps through every row and finalizes one statement.
    private func withStatement(
        _ sql: String,
        db: OpaquePointer?,
        bind: (OpaquePointer?) -> Void = { _ in },
        row: (OpaquePointer?) -> Void = { _ in }
    ) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        bind(statement)
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: row(statement)
            case SQLITE_DONE: return
            default: throw lastError(db)
            }
        }
    }

    @discardableResult
    public func insertDictation(
        text: String,
        durationSeconds: Double,
        appContext: String = "",
        source: String = "dictation",
        targetAppName: String? = nil,
        targetAppBundleID: String? = nil,
        startedAt: Date,
        endedAt: Date,
        bodhanMeasurement: BodhanWBCSMeasurement? = nil,
        transcriptionModel: DictationModelIdentity? = nil
    ) throws -> Int64 {
        try ContentPrivacy.shared.beginWrite()
        defer { ContentPrivacy.shared.endWrite() }

        let db = try openDatabase()
        defer { sqlite3_close(db) }
        var savedWords = 0
        let id = try insertDictation(
            text: text,
            durationSeconds: durationSeconds,
            appContext: appContext,
            source: source,
            targetAppName: targetAppName,
            targetAppBundleID: targetAppBundleID,
            startedAt: startedAt,
            endedAt: endedAt,
            transcriptionModel: transcriptionModel,
            db: db,
            countedWords: { savedWords = $0 }
        )
        if let bodhanMeasurement {
            do {
                try insertBodhanWBCSMeasurement(bodhanMeasurement, dictationID: id, db: db)
            } catch {
                // WBCS is optional; a measurement failure must not discard
                // a completed dictation from history.
                fputs("[muesli-store] could not save Bodhan WBCS measurement: \(error)\n", stderr)
            }
        }
        if source == "dictation" { onLocalDictationWords?(id, savedWords) }
        return id
    }

    /// Attach only to a still-live row. In particular, a delayed audio write cannot
    /// restore a recording after a local clear or a deletion synced from another device.
    public func saveDictationAudio(_ data: Data, id: Int64) throws {
        try saveDictationAudio(id: id) { try data.write(to: $0, options: .atomic) }
    }

    public func saveDictationAudio(from source: URL, id: Int64) throws {
        try saveDictationAudio(id: id) { try FileManager.default.copyItem(at: source, to: $0) }
    }

    private var dictationRecordingDirectory: URL {
        databaseURL.deletingLastPathComponent().appendingPathComponent("\(databaseURL.lastPathComponent) Recordings", isDirectory: true)
    }

    private func recordingURL(id: Int64) -> URL {
        dictationRecordingDirectory.appendingPathComponent("Dictation-\(id).wav")
    }

    private func createRecordingDirectory() throws {
        try FileManager.default.createDirectory(at: dictationRecordingDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    private func saveDictationAudio(id: Int64, write: (URL) throws -> Void) throws {
        try ContentPrivacy.shared.beginWrite()
        defer { ContentPrivacy.shared.endWrite() }
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE", db: db)
        let url = recordingURL(id: id)
        var created = false
        do {
            try withStatement("INSERT INTO dictation_audio SELECT id, X'' FROM dictations WHERE id = ? AND deleted_at IS NULL",
                              db: db, bind: { sqlite3_bind_int64($0, 1, id) })
            guard sqlite3_changes(db) == 1 else { throw DictationStoreError.dictationNotFound(id: id) }
            try createRecordingDirectory()
            try write(url)
            created = true
            try exec("COMMIT", db: db)
        } catch {
            if created { try? FileManager.default.removeItem(at: url) }
            try? exec("ROLLBACK", db: db)
            throw error
        }
    }

    /// Resolve the original WAV, promoting an older inline recording once.
    public func dictationRecordingURL(id: Int64) throws -> URL {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE", db: db)
        defer { if sqlite3_get_autocommit(db) == 0 { try? exec("ROLLBACK", db: db) } }
        var length: Int64?
        try withStatement("SELECT length(wav) FROM dictation_audio WHERE dictation_id = ?", db: db,
                          bind: { sqlite3_bind_int64($0, 1, id) }, row: { length = sqlite3_column_int64($0, 0) })
        guard let length else { throw DictationStoreError.dictationNotFound(id: id) }
        let url = recordingURL(id: id)
        if length > 0 {
            var data: Data?
            try withStatement("SELECT wav FROM dictation_audio WHERE dictation_id = ?", db: db,
                              bind: { sqlite3_bind_int64($0, 1, id) }, row: { data = optionalDataColumn($0, index: 0) })
            guard let data else { throw CocoaError(.fileReadCorruptFile) }
            try createRecordingDirectory()
            try data.write(to: url, options: .atomic)
            try withStatement("UPDATE dictation_audio SET wav = X'' WHERE dictation_id = ?", db: db,
                              bind: { sqlite3_bind_int64($0, 1, id) })
        }
        guard FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileNoSuchFile) }
        try exec("COMMIT", db: db)
        return url
    }

    public func dictationAudio(id: Int64) throws -> Data {
        if readOnly {
            let db = try openDatabase()
            defer { sqlite3_close(db) }
            var present = false
            var inline: Data?
            try withStatement("SELECT wav FROM dictation_audio WHERE dictation_id = ?", db: db,
                              bind: { sqlite3_bind_int64($0, 1, id) }, row: {
                present = true
                inline = optionalDataColumn($0, index: 0)
            })
            guard present else { throw DictationStoreError.dictationNotFound(id: id) }
            if let inline, !inline.isEmpty { return inline }
            return try Data(contentsOf: recordingURL(id: id))
        }
        return try Data(contentsOf: dictationRecordingURL(id: id))
    }

    // Serialize reconciliation with attachment and legacy promotion. Also cleans
    // up an interrupted write or a deletion committed just before process exit.
    private func removeOrphanedRecordings(db: OpaquePointer?) throws {
        let files = FileManager.default
        guard files.fileExists(atPath: dictationRecordingDirectory.path) else { return }
        try exec("BEGIN IMMEDIATE", db: db)
        defer { if sqlite3_get_autocommit(db) == 0 { try? exec("ROLLBACK", db: db) } }
        var live = Set<Int64>()
        try withStatement("SELECT dictation_id FROM dictation_audio", db: db, row: { live.insert(sqlite3_column_int64($0, 0)) })
        for url in try files.contentsOfDirectory(at: dictationRecordingDirectory, includingPropertiesForKeys: nil) {
            let name = url.deletingPathExtension().lastPathComponent
            guard name.hasPrefix("Dictation-"), let id = Int64(name.dropFirst("Dictation-".count)),
                  url.lastPathComponent == recordingURL(id: id).lastPathComponent, !live.contains(id) else { continue }
            try files.removeItem(at: url)
        }
        try exec("COMMIT", db: db)
    }

    public func dictationWaveform(id: Int64) throws -> Data? {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT preview FROM dictation_waveforms WHERE dictation_id = ?", -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, id)
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return optionalDataColumn(statement, index: 0)
        case SQLITE_DONE: return nil
        default: throw lastError(db)
        }
    }

    public func saveDictationWaveform(_ preview: Data, id: Int64) throws {
        try ContentPrivacy.shared.beginWrite()
        defer { ContentPrivacy.shared.endWrite() }
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        let sql = "INSERT OR REPLACE INTO dictation_waveforms(dictation_id, preview) SELECT dictation_id, ? FROM dictation_audio WHERE dictation_id = ?"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        bindOptionalBlob(preview, at: 1, statement: statement)
        sqlite3_bind_int64(statement, 2, id)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw lastError(db) }
    }

    public func replaceDictationTranscript(id: Int64, originalText: String, text: String, model: DictationModelIdentity) throws {
        try ContentPrivacy.shared.beginWrite()
        defer { ContentPrivacy.shared.endWrite() }
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        let sql = """
            UPDATE dictations SET raw_text = ?, word_count = ?, transcription_backend = ?, transcription_model = ?,
                transcription_model_name = ?, transcription_endpoint = ?, updated_at = ?, sync_dirty = 1
            WHERE id = ? AND deleted_at IS NULL AND raw_text = ?
              AND EXISTS (SELECT 1 FROM dictation_audio WHERE dictation_id = dictations.id)
            """
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        bindOptionalText(text, at: 1, statement: statement)
        sqlite3_bind_int64(statement, 2, Int64(Self.countWords(in: text)))
        bindOptionalText(model.backend, at: 3, statement: statement)
        bindOptionalText(model.model, at: 4, statement: statement)
        bindOptionalText(model.name, at: 5, statement: statement)
        bindOptionalText(model.endpoint, at: 6, statement: statement)
        sqlite3_bind_double(statement, 7, Date().timeIntervalSince1970)
        sqlite3_bind_int64(statement, 8, id)
        bindOptionalText(originalText, at: 9, statement: statement)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else { throw lastError(db) }
        guard sqlite3_changes(db) == 1 else { throw DictationStoreError.staleDictationTranscript }
    }

    /// Recovery-only persistence: commit the history row and its local retry key
    /// together. A retry after archive cleanup fails returns the saved text,
    /// including after relaunch, instead of inserting another history row.
    public func insertRecoveredDictation(
        recoveryID: UUID,
        text: String,
        durationSeconds: Double,
        startedAt: Date,
        endedAt: Date,
        transcriptionModel: DictationModelIdentity? = nil
    ) throws -> String {
        try ContentPrivacy.shared.beginWrite()
        defer { ContentPrivacy.shared.endWrite() }

        let db = try openDatabase()
        defer { sqlite3_close(db) }
        // Lazy creation keeps normal dictation persistence/migrations unchanged.
        try exec("""
        CREATE TABLE IF NOT EXISTS dictation_recovery_history (
            recovery_id TEXT PRIMARY KEY,
            dictation_id INTEGER NOT NULL UNIQUE REFERENCES dictations(id) ON DELETE CASCADE
        )
        """, db: db)
        try exec("BEGIN IMMEDIATE", db: db)
        do {
            var existing: OpaquePointer?
            let lookup = """
            SELECT d.raw_text FROM dictation_recovery_history r
            JOIN dictations d ON d.id = r.dictation_id
            WHERE r.recovery_id = ? AND d.deleted_at IS NULL
            """
            guard sqlite3_prepare_v2(db, lookup, -1, &existing, nil) == SQLITE_OK else { throw lastError(db) }
            defer { sqlite3_finalize(existing) }
            sqlite3_bind_text(existing, 1, (recoveryID.uuidString as NSString).utf8String, -1, nil)
            let status = sqlite3_step(existing)
            guard status == SQLITE_ROW || status == SQLITE_DONE else { throw lastError(db) }
            if status == SQLITE_ROW {
                let savedText = stringColumn(existing, index: 0)
                if !savedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    try exec("COMMIT", db: db)
                    return savedText
                }
            }
            let id = try insertDictation(text: text, durationSeconds: durationSeconds,
                source: "dictation", targetAppName: nil, targetAppBundleID: nil,
                startedAt: startedAt, endedAt: endedAt,
                transcriptionModel: transcriptionModel, db: db)
            var link: OpaquePointer?
            guard sqlite3_prepare_v2(db,
                """
                INSERT INTO dictation_recovery_history (recovery_id, dictation_id) VALUES (?, ?)
                ON CONFLICT(recovery_id) DO UPDATE SET dictation_id = excluded.dictation_id
                """,
                -1, &link, nil) == SQLITE_OK else { throw lastError(db) }
            defer { sqlite3_finalize(link) }
            sqlite3_bind_text(link, 1, (recoveryID.uuidString as NSString).utf8String, -1, nil)
            sqlite3_bind_int64(link, 2, id)
            guard sqlite3_step(link) == SQLITE_DONE else { throw lastError(db) }
            try exec("COMMIT", db: db)
            return text
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private func insertBodhanWBCSMeasurement(
        _ measurement: BodhanWBCSMeasurement,
        dictationID: Int64,
        db: OpaquePointer?
    ) throws {
        let sql = """
        INSERT INTO bodhan_wbcs_measurements(dictation_id, version, language_samples, run_lengths)
        SELECT id, ?, ?, ? FROM dictations WHERE id = ? AND deleted_at IS NULL
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        let encoder = JSONEncoder()
        sqlite3_bind_int(statement, 1, Self.wbcsMeasurementVersion)
        bindOptionalBlob(try encoder.encode(measurement.languageSamples), at: 2, statement: statement)
        if let runLengths = measurement.runLengths {
            bindOptionalBlob(try encoder.encode(runLengths), at: 3, statement: statement)
        } else {
            sqlite3_bind_null(statement, 3)
        }
        sqlite3_bind_int64(statement, 4, dictationID)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else { throw lastError(db) }
    }

    @discardableResult
    public func insertQuilDictation(
        outputText: String,
        originalText: String,
        instruction: String,
        backend: String,
        model: String,
        durationSeconds: Double,
        targetAppName: String? = nil,
        targetAppBundleID: String? = nil,
        finalStatus: String = "done",
        finalMessage: String? = nil,
        additionalTraceEvents: [ComputerUseTraceEvent] = [],
        startedAt: Date,
        endedAt: Date
    ) throws -> Int64 {
        try ContentPrivacy.shared.beginWrite()
        defer { ContentPrivacy.shared.endWrite() }

        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE", db: db)
        do {
            let dictationID = try insertDictation(
                text: outputText,
                statisticsText: instruction,
                durationSeconds: durationSeconds,
                source: "quil",
                targetAppName: targetAppName,
                targetAppBundleID: targetAppBundleID,
                startedAt: startedAt,
                endedAt: endedAt,
                db: db
            )
            try insertComputerUseTrace(
                dictationID: dictationID,
                finalStatus: finalStatus,
                finalMessage: finalMessage ?? "\(backend) · \(model)",
                events: [
                    originalText.isEmpty
                        ? ComputerUseTraceEvent(
                            kind: "quil_mode",
                            title: "Input",
                            body: "No highlighted text — generated at cursor"
                        )
                        : ComputerUseTraceEvent(
                            kind: "quil_original",
                            title: "Original highlighted text",
                            body: originalText
                        ),
                    ComputerUseTraceEvent(
                        kind: "quil_instruction",
                        title: "Spoken instruction",
                        body: instruction
                    ),
                    ComputerUseTraceEvent(
                        kind: "quil_model",
                        title: "Model",
                        body: "\(backend) · \(model)"
                    ),
                ] + additionalTraceEvents,
                db: db
            )
            try exec("COMMIT", db: db)
            return dictationID
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private func insertDictation(
        text: String,
        statisticsText: String? = nil,
        durationSeconds: Double,
        appContext: String = "",
        source: String,
        targetAppName: String?,
        targetAppBundleID: String?,
        startedAt: Date,
        endedAt: Date,
        transcriptionModel: DictationModelIdentity? = nil,
        db: OpaquePointer?,
        countedWords: (Int) -> Void = { _ in }
    ) throws -> Int64 {

        let sql = """
        INSERT INTO dictations
        (timestamp, duration_seconds, raw_text, app_context, word_count, source,
         target_app_name, target_app_bundle_id, started_at, ended_at, updated_at, sync_dirty,
         transcription_backend, transcription_model, transcription_model_name, transcription_endpoint)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?, ?)
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }

        let timestamp = formatISODate(endedAt)
        let started = formatISODate(startedAt)
        let ended = formatISODate(endedAt)
        sqlite3_bind_text(statement, 1, (timestamp as NSString).utf8String, -1, nil)
        sqlite3_bind_double(statement, 2, durationSeconds)
        sqlite3_bind_text(statement, 3, (text as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 4, (appContext as NSString).utf8String, -1, nil)
        let words = Self.countWords(in: statisticsText ?? text)
        sqlite3_bind_int(statement, 5, Int32(words))
        sqlite3_bind_text(statement, 6, (source as NSString).utf8String, -1, nil)
        bindOptionalText(targetAppName, at: 7, statement: statement)
        bindOptionalText(targetAppBundleID, at: 8, statement: statement)
        sqlite3_bind_text(statement, 9, (started as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 10, (ended as NSString).utf8String, -1, nil)
        sqlite3_bind_double(statement, 11, Date().timeIntervalSince1970)

        bindOptionalText(transcriptionModel?.backend, at: 12, statement: statement)
        bindOptionalText(transcriptionModel?.model, at: 13, statement: statement)
        bindOptionalText(transcriptionModel?.name, at: 14, statement: statement)
        bindOptionalText(transcriptionModel?.endpoint, at: 15, statement: statement)

        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
        countedWords(words)
        return sqlite3_last_insert_rowid(db)
    }

    public func recentDictations(
        limit: Int = 10,
        offset: Int = 0,
        fromDate: String? = nil,
        toDate: String? = nil,
        origin: RecordOriginFilter = .all,
        targetApplication: DictationTargetApplication? = nil
    ) throws -> [DictationRecord] {
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        let filter = historyFilterConditions(
            alias: "d",
            dateColumn: "timestamp",
            fromDate: fromDate,
            toDate: toDate,
            origin: origin,
            targetApplication: targetApplication
        )
        let whereClause = "WHERE " + filter.conditions.joined(separator: " AND ")

        let sql = """
        SELECT \(Self.dictationColumns), \(recordingColumns(db: db))
        FROM dictations d
        LEFT JOIN computer_use_traces t ON t.dictation_id = d.id
        \(whereClause)
        ORDER BY d.timestamp DESC, d.id DESC
        LIMIT ? OFFSET ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        for (index, value) in filter.boundValues.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), (value as NSString).utf8String, -1, nil)
        }
        let limitIndex = Int32(filter.boundValues.count + 1)
        let offsetIndex = Int32(filter.boundValues.count + 2)
        sqlite3_bind_int(statement, limitIndex, Int32(limit))
        sqlite3_bind_int(statement, offsetIndex, Int32(offset))

        var rows: [DictationRecord] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append(makeDictationRecord(statement))
        }
        return rows
    }

    public func dictationTargetApplications() throws -> [DictationTargetApplication] {
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        let sql = """
        SELECT target_app_name, NULLIF(TRIM(target_app_bundle_id), '')
        FROM dictations
        WHERE deleted_at IS NULL
          AND TRIM(COALESCE(target_app_name, '')) <> ''
          AND id IN (
              SELECT MAX(id)
              FROM dictations
              WHERE deleted_at IS NULL
                AND TRIM(COALESCE(target_app_name, '')) <> ''
              GROUP BY COALESCE(
                  NULLIF(TRIM(target_app_bundle_id), ''),
                  'name:' || LOWER(TRIM(target_app_name))
              )
          )
        ORDER BY target_app_name COLLATE NOCASE ASC
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }

        var applications: [DictationTargetApplication] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            applications.append(DictationTargetApplication(
                name: stringColumn(statement, index: 0),
                bundleID: optionalStringColumn(statement, index: 1)
            ))
        }
        return applications
    }

    /// The timeline's application filter choices: apps with dictations or with AutoType sessions.
    public func timelineTargetApplications() throws -> [DictationTargetApplication] {
        var applications = try dictationTargetApplications()
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        let sql = """
        SELECT target_app_name, NULLIF(TRIM(target_app_bundle_id), '')
        FROM cotypist_sessions
        WHERE id IN (
            SELECT MAX(id)
            FROM cotypist_sessions
            WHERE deleted_at IS NULL
              AND TRIM(target_app_name) <> ''
            GROUP BY COALESCE(
                NULLIF(TRIM(target_app_bundle_id), ''),
                'name:' || LOWER(TRIM(target_app_name))
            )
        )
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }

        var seen = Set(applications.map(\.id))
        while sqlite3_step(statement) == SQLITE_ROW {
            let application = DictationTargetApplication(
                name: stringColumn(statement, index: 0),
                bundleID: optionalStringColumn(statement, index: 1)
            )
            if seen.insert(application.id).inserted { applications.append(application) }
        }
        return applications.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public func dictation(id: Int64) throws -> DictationRecord? {
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        return try dictation(id: id, db: db)
    }

    private func dictation(id: Int64, db: OpaquePointer?) throws -> DictationRecord? {

        let sql = """
        SELECT \(Self.dictationColumns), \(recordingColumns(db: db))
        FROM dictations d
        LEFT JOIN computer_use_traces t ON t.dictation_id = d.id
        WHERE d.id = ? AND d.deleted_at IS NULL
        LIMIT 1
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, id)

        let status = sqlite3_step(statement)
        if status == SQLITE_DONE { return nil }
        guard status == SQLITE_ROW else { throw lastError(db) }
        return makeDictationRecord(statement)
    }

    public func timelineEntries(
        limit: Int = 50,
        offset: Int = 0,
        fromDate: String? = nil,
        toDate: String? = nil,
        origin: RecordOriginFilter = .all,
        targetApplication: DictationTargetApplication? = nil,
        searchText: String = "",
        activity: String = "All activity"
    ) throws -> [TimelineEntry] {
        guard limit > 0 else { return [] }
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        let dictationFilter = historyFilterConditions(
            alias: "d",
            dateColumn: "timestamp",
            fromDate: fromDate,
            toDate: toDate,
            origin: origin,
            targetApplication: targetApplication
        )
        var meetingFilter = historyFilterConditions(
            alias: "m",
            dateColumn: "start_time",
            fromDate: fromDate,
            toDate: toDate,
            origin: origin
        )
        if targetApplication != nil {
            meetingFilter.conditions.append("0 = 1")
        }
        let autoTypeFilter = historyFilterConditions(
            alias: "c",
            dateColumn: "timestamp",
            fromDate: fromDate,
            toDate: toDate,
            origin: origin,
            targetApplication: targetApplication
        )
        var quillFilter = historyFilterConditions(alias: "q", dateColumn: "timestamp",
            fromDate: fromDate, toDate: toDate, origin: origin)
        if targetApplication != nil { quillFilter.conditions.append("0 = 1") }
        var captureConditions = ["1 = 1"]
        var captureValues: [String] = []
        if let fromDate { captureConditions.append("julianday(f.created_at, 'unixepoch') >= julianday(?)"); captureValues.append(fromDate) }
        if let toDate { captureConditions.append("julianday(f.created_at, 'unixepoch') <= julianday(?)"); captureValues.append(toDate) }
        if origin == .fromIPhone || targetApplication != nil { captureConditions.append("0 = 1") }
        let sql = """
        WITH timeline(kind, record_id, sort_time) AS (
            SELECT 0, d.id, d.timestamp
            FROM dictations d
            WHERE \(dictationFilter.conditions.joined(separator: " AND "))
            UNION ALL
            SELECT 1, m.id, m.start_time
            FROM meetings m
            WHERE \(meetingFilter.conditions.joined(separator: " AND "))
            UNION ALL
            SELECT 2, c.id, c.timestamp
            FROM cotypist_sessions c
            WHERE \(autoTypeFilter.conditions.joined(separator: " AND "))
            UNION ALL
            SELECT 3, q.id, q.timestamp FROM quill_conversations q
            WHERE \(quillFilter.conditions.joined(separator: " AND "))
            UNION ALL
            SELECT 4, f.id, strftime('%Y-%m-%dT%H:%M:%fZ', f.created_at, 'unixepoch')
            FROM vidshots f WHERE \(captureConditions.joined(separator: " AND "))
        )
        SELECT kind, record_id
        FROM timeline
        ORDER BY julianday(sort_time) DESC, sort_time DESC, kind ASC, record_id DESC
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }

        let boundValues = dictationFilter.boundValues + meetingFilter.boundValues + autoTypeFilter.boundValues + quillFilter.boundValues + captureValues
        for (index, value) in boundValues.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), (value as NSString).utf8String, -1, nil)
        }
        // Pagination counts readable entries, not SQL keys that may be omitted.
        var entries: [TimelineEntry] = []
        var remainingOffset = max(0, offset)
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        var captureStore: FeedbackCaptureStore?
        var captureRecords: [String: FeedbackCaptureRecord]?
        while sqlite3_step(statement) == SQLITE_ROW {
            try Task.checkCancellation()
            let kind = sqlite3_column_int(statement, 0)
            let id = sqlite3_column_int64(statement, 1)
            let labels = ["Dictations", "Meetings", "AutoType", "Quill", "Vidshots"]
            guard activity == "All activity" || (kind >= 0 && Int(kind) < labels.count && labels[Int(kind)] == activity) else { continue }
            let entry: TimelineEntry?
            switch kind {
            case 0: entry = try dictation(id: id, db: db).map(TimelineEntry.dictation)
            case 1: entry = try meeting(id: id, db: db).map(TimelineEntry.meeting)
            case 2: entry = try autoTypeSession(id: id, db: db).map(TimelineEntry.autoType)
            case 3: entry = try quillConversation(id: id, db: db, previewOnly: query.isEmpty).map(TimelineEntry.quill)
            case 4:
                guard let rawID = sqlite3_column_text(statement, 1) else { continue }
                let captureID = String(cString: rawID)
                if captureStore == nil {
                    let store = try FeedbackCaptureStore(databaseURL: databaseURL, support: databaseURL.deletingLastPathComponent())
                    captureRecords = try Dictionary(uniqueKeysWithValues: store.list().map { ($0.id, $0) })
                    captureStore = store
                }
                entry = captureRecords?[captureID].map(TimelineEntry.vidshot)
            default: entry = nil
            }
            guard let entry else { continue }
            if !query.isEmpty {
                let text: String
                switch entry {
                case .meeting(let record): text = [record.title, record.rawTranscript, record.formattedNotes, record.manualNotes].joined(separator: "\n")
                case .dictation(let record): text = record.rawText
                case .quill(let record): text = record.turns.map { ($0.question ?? "") + " " + $0.answer }.joined(separator: "\n")
                case .autoType(let record): text = record.acceptances.map { $0.contextBefore + $0.text }.joined(separator: "\n")
                case .vidshot(let record):
                    let transcript = try? captureStore?.manifest(id: record.id).transcript?.text
                    text = [record.title, transcript ?? ""].joined(separator: "\n")
                }
                guard text.localizedCaseInsensitiveContains(query) else { continue }
            }
            if remainingOffset > 0 { remainingOffset -= 1; continue }
            entries.append(entry)
            if entries.count == limit { break }
        }
        return entries
    }

    /// Local iOS-origin records are durable evidence that another device has synced,
    /// including databases predating companion-device discovery.
    public func hasMobileOriginHistory() throws -> Bool {
        let db = try openDatabase(); defer { sqlite3_close(db) }
        let rows = try MeetingChatSQL.rows("""
            SELECT EXISTS(SELECT 1 FROM dictations WHERE deleted_at IS NULL
                AND LOWER(TRIM(COALESCE(source,''))) = 'ios')
              OR EXISTS(SELECT 1 FROM meetings WHERE deleted_at IS NULL
                AND LOWER(TRIM(COALESCE(source,''))) = 'ios')
            """, db: db) { sqlite3_column_int($0, 0) != 0 }
        return rows.first ?? false
    }

    public func meetingCounts(
        origin: RecordOriginFilter = .all
    ) throws -> (total: Int, byFolder: [Int64: Int], directByFolder: [Int64: Int]) {
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        let originCondition: String
        switch origin {
        case .all:
            originCondition = ""
        case .thisMac:
            originCondition = " AND LOWER(TRIM(COALESCE(source, ''))) <> 'ios'"
        case .fromIPhone:
            originCondition = " AND LOWER(TRIM(COALESCE(source, ''))) = 'ios'"
        }

        var total = 0
        var stmt: OpaquePointer?
        let totalSQL = "SELECT COUNT(*) FROM meetings WHERE deleted_at IS NULL\(originCondition)"
        if sqlite3_prepare_v2(db, totalSQL, -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW { total = Int(sqlite3_column_int(stmt, 0)) }
            sqlite3_finalize(stmt)
        } else {
            fputs("[muesli-store] meetingCounts: failed to prepare total count query\n", stderr)
        }

        // Direct counts per folder.
        var directByFolder: [Int64: Int] = [:]
        var stmt2: OpaquePointer?
        let folderSQL = "SELECT folder_id, COUNT(*) FROM meetings WHERE folder_id IS NOT NULL AND deleted_at IS NULL\(originCondition) GROUP BY folder_id"
        if sqlite3_prepare_v2(db, folderSQL, -1, &stmt2, nil) == SQLITE_OK {
            while sqlite3_step(stmt2) == SQLITE_ROW {
                directByFolder[sqlite3_column_int64(stmt2, 0)] = Int(sqlite3_column_int(stmt2, 1))
            }
            sqlite3_finalize(stmt2)
        } else {
            fputs("[muesli-store] meetingCounts: failed to prepare folder count query\n", stderr)
        }

        // Load the folder tree to compute recursive counts.
        let allFolders = (try? listFoldersInternal(db: db)) ?? []
        var childrenMap: [Int64: [Int64]] = [:]
        for folder in allFolders {
            if let pid = folder.parentID {
                childrenMap[pid, default: []].append(folder.id)
            }
        }

        // Count each folder plus every reachable descendant exactly once.
        var byFolder: [Int64: Int] = [:]
        func recursiveCount(for id: Int64) -> Int {
            var reachable: Set<Int64> = [id]
            var queue: [Int64] = [id]
            while !queue.isEmpty {
                let current = queue.removeFirst()
                for childID in childrenMap[current] ?? [] {
                    if reachable.insert(childID).inserted {
                        queue.append(childID)
                    }
                }
            }
            let count = reachable.reduce(0) { $0 + (directByFolder[$1] ?? 0) }
            byFolder[id] = count
            return count
        }
        for folder in allFolders {
            _ = recursiveCount(for: folder.id)
        }

        return (total, byFolder, directByFolder)
    }

    private func listFoldersInternal(db: OpaquePointer?) throws -> [MeetingFolder] {
        let sql = "SELECT id, name, parent_id, created_at FROM meeting_folders ORDER BY id ASC"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        var rows: [MeetingFolder] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let parentID: Int64? = sqlite3_column_type(statement, 2) != SQLITE_NULL
                ? sqlite3_column_int64(statement, 2) : nil
            rows.append(MeetingFolder(
                id: sqlite3_column_int64(statement, 0),
                name: stringColumn(statement, index: 1),
                parentID: parentID,
                createdAt: stringColumn(statement, index: 3)
            ))
        }
        return rows
    }

    public func recentMeetings(
        limit: Int? = nil,
        folderID: Int64? = nil,
        origin: RecordOriginFilter = .all
    ) throws -> [MeetingRecord] {
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        let originCondition: String
        switch origin {
        case .all:
            originCondition = ""
        case .thisMac:
            originCondition = " AND LOWER(TRIM(COALESCE(source, ''))) <> 'ios'"
        case .fromIPhone:
            originCondition = " AND LOWER(TRIM(COALESCE(source, ''))) = 'ios'"
        }

        var sql: String
        if folderID != nil {
            // Each descendant contributes at most `limit` candidates via the folder/date
            // index. The final merge sorts only those candidates, not the folder's history.
            sql = """
                WITH RECURSIVE folder_tree(id) AS (
                    SELECT id FROM meeting_folders WHERE id = ?
                    UNION
                    SELECT mf.id FROM meeting_folders mf
                    JOIN folder_tree ft ON mf.parent_id = ft.id
                )
                SELECT \(Self.meetingColumns) FROM meetings
                WHERE id IN (
                    SELECT candidate.id FROM folder_tree f
                    JOIN meetings candidate ON candidate.id IN (
                        SELECT id FROM meetings
                        WHERE folder_id = f.id AND deleted_at IS NULL\(originCondition)
                        ORDER BY julianday(start_time) DESC, id DESC
                        LIMIT ?
                    )
                )
                ORDER BY julianday(start_time) DESC, id DESC
                """
        } else {
            sql = "SELECT \(Self.meetingColumns) FROM meetings WHERE deleted_at IS NULL\(originCondition) ORDER BY julianday(start_time) DESC, id DESC"
        }
        if limit != nil { sql += " LIMIT ?" }

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        var bindIndex: Int32 = 1
        if let folderID {
            sqlite3_bind_int64(statement, bindIndex, folderID)
            bindIndex += 1
            sqlite3_bind_int64(statement, bindIndex, Int64(limit ?? -1))
            bindIndex += 1
        }
        if let limit {
            sqlite3_bind_int(statement, bindIndex, Int32(limit))
        }

        var rows: [MeetingRecord] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append(makeMeetingRecord(statement))
        }
        return rows
    }

    public func staleLiveMeetings() throws -> [MeetingRecord] {
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        let sql = """
        SELECT \(Self.meetingColumns)
        FROM meetings
        WHERE meeting_status IN (?, ?) AND deleted_at IS NULL
        ORDER BY id DESC
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (MeetingStatus.recording.rawValue as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 2, (MeetingStatus.processing.rawValue as NSString).utf8String, -1, nil)

        var rows: [MeetingRecord] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append(makeMeetingRecord(statement))
        }
        return rows
    }

    public func meeting(id: Int64) throws -> MeetingRecord? {
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        return try meeting(id: id, db: db)
    }

    private func meeting(id: Int64, db: OpaquePointer?) throws -> MeetingRecord? {

        let sql = """
        SELECT \(Self.meetingColumns)
        FROM meetings
        WHERE id = ? AND deleted_at IS NULL
        LIMIT 1
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, id)

        let status = sqlite3_step(statement)
        if status == SQLITE_DONE { return nil }
        guard status == SQLITE_ROW else { throw lastError(db) }
        return makeMeetingRecord(statement)
    }

    private static func escapeLikePattern(_ query: String) -> String {
        let escaped = query
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        return "%\(escaped)%"
    }

    public func searchDictations(query: String, limit: Int = 50) throws -> [DictationRecord] {
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        let sql = """
        SELECT \(Self.dictationColumns), \(recordingColumns(db: db))
        FROM dictations d
        LEFT JOIN computer_use_traces t ON t.dictation_id = d.id
        WHERE d.deleted_at IS NULL AND (
            d.raw_text LIKE ? ESCAPE '\\'
            OR d.app_context LIKE ? ESCAPE '\\'
            OR t.final_message LIKE ? ESCAPE '\\'
            OR t.trace_json LIKE ? ESCAPE '\\'
        )
        ORDER BY d.id DESC
        LIMIT ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        let pattern = Self.escapeLikePattern(query) as NSString
        sqlite3_bind_text(statement, 1, pattern.utf8String, -1, nil)
        sqlite3_bind_text(statement, 2, pattern.utf8String, -1, nil)
        sqlite3_bind_text(statement, 3, pattern.utf8String, -1, nil)
        sqlite3_bind_text(statement, 4, pattern.utf8String, -1, nil)
        sqlite3_bind_int(statement, 5, Int32(limit))

        var rows: [DictationRecord] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append(makeDictationRecord(statement))
        }
        return rows
    }

    public func searchMeetings(query: String, limit: Int = 50) throws -> [MeetingRecord] {
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        let sql = """
        SELECT \(Self.meetingColumns)
        FROM meetings
        WHERE deleted_at IS NULL AND (
            title LIKE ? ESCAPE '\\'
            OR raw_transcript LIKE ? ESCAPE '\\'
            OR formatted_notes LIKE ? ESCAPE '\\'
            OR manual_notes LIKE ? ESCAPE '\\'
            OR EXISTS (
                SELECT 1
                FROM meeting_participants
                WHERE meeting_participants.meeting_id = meetings.id
                    AND meeting_participants.is_suppressed = 0
                    AND (
                        meeting_participants.display_name LIKE ? ESCAPE '\\'
                        OR meeting_participants.email_address LIKE ? ESCAPE '\\'
                    )
            )
        )
        ORDER BY id DESC
        LIMIT ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        let pattern = Self.escapeLikePattern(query) as NSString
        sqlite3_bind_text(statement, 1, pattern.utf8String, -1, nil)
        sqlite3_bind_text(statement, 2, pattern.utf8String, -1, nil)
        sqlite3_bind_text(statement, 3, pattern.utf8String, -1, nil)
        sqlite3_bind_text(statement, 4, pattern.utf8String, -1, nil)
        sqlite3_bind_text(statement, 5, pattern.utf8String, -1, nil)
        sqlite3_bind_text(statement, 6, pattern.utf8String, -1, nil)
        sqlite3_bind_int(statement, 7, Int32(limit))

        var rows: [MeetingRecord] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append(makeMeetingRecord(statement))
        }
        return rows
    }

    public func meetingByCalendarEventID(_ calendarEventID: String) throws -> MeetingRecord? {
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        let sql = """
        SELECT \(Self.meetingColumns)
        FROM meetings
        WHERE calendar_event_id = ? AND deleted_at IS NULL
        LIMIT 1
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (calendarEventID as NSString).utf8String, -1, nil)

        guard sqlite3_step(statement) == SQLITE_ROW else {
            return nil
        }
        return makeMeetingRecord(statement)
    }

    public func meetingByCalendarOccurrence(_ occurrence: CalendarOccurrenceReference) throws -> MeetingRecord? {
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        let legacyStartPredicate = occurrence.seriesID == nil
            ? ""
            : "AND ABS(strftime('%s', start_time) - ?) < 1"
        let sql = """
        SELECT \(Self.meetingColumns)
        FROM meetings
        WHERE deleted_at IS NULL
          AND (
            calendar_occurrence_key = ?
            OR (
              calendar_occurrence_key IS NULL
              AND calendar_event_id = ?
              \(legacyStartPredicate)
            )
          )
        ORDER BY id DESC
        LIMIT 1
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (occurrence.identityKey as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 2, (occurrence.eventID as NSString).utf8String, -1, nil)
        if occurrence.seriesID != nil {
            sqlite3_bind_double(statement, 3, occurrence.originalStartTime.timeIntervalSince1970)
        }

        guard sqlite3_step(statement) == SQLITE_ROW else {
            return nil
        }
        return makeMeetingRecord(statement)
    }

    @discardableResult
    public func insertMeeting(
        title: String,
        calendarEventID: String?,
        startTime: Date,
        endTime: Date,
        rawTranscript: String,
        formattedNotes: String,
        micAudioPath: String?,
        systemAudioPath: String?,
        savedRecordingPath: String? = nil,
        selectedTemplateID: String? = nil,
        selectedTemplateName: String? = nil,
        selectedTemplateKind: MeetingTemplateKind? = nil,
        selectedTemplatePrompt: String? = nil,
        source: MeetingSource = .meeting,
        calendarOccurrence: CalendarOccurrenceReference? = nil,
        visualContext: String? = nil,
        folderID: Int64? = nil,
        transcriptionModelName: String? = nil
    ) throws -> Int64 {
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        let sql = """
        INSERT INTO meetings
        (title, calendar_event_id, start_time, end_time, duration_seconds, raw_transcript, formatted_notes, mic_audio_path, system_audio_path, saved_recording_path, word_count, selected_template_id, selected_template_name, selected_template_kind, selected_template_prompt, source, updated_at, sync_dirty, calendar_occurrence_key, calendar_source, calendar_id, calendar_series_id, calendar_occurrence_start, visual_context, folder_id, notes_layout_version, transcription_model_name)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?, ?, ?, ?, (SELECT id FROM meeting_folders WHERE id = ?), 1, ?)
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }

        let startString = formatISODate(startTime)
        let endString = formatISODate(endTime)
        let durationSeconds = max(endTime.timeIntervalSince(startTime), 0)
        let wordCount = Self.countWords(in: rawTranscript)

        sqlite3_bind_text(statement, 1, (title as NSString).utf8String, -1, nil)
        bindOptionalText(calendarOccurrence?.eventID ?? calendarEventID, at: 2, statement: statement)
        sqlite3_bind_text(statement, 3, (startString as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 4, (endString as NSString).utf8String, -1, nil)
        sqlite3_bind_double(statement, 5, durationSeconds)
        sqlite3_bind_text(statement, 6, (rawTranscript as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 7, (formattedNotes as NSString).utf8String, -1, nil)
        bindOptionalText(micAudioPath, at: 8, statement: statement)
        bindOptionalText(systemAudioPath, at: 9, statement: statement)
        bindOptionalText(savedRecordingPath, at: 10, statement: statement)
        sqlite3_bind_int(statement, 11, Int32(wordCount))
        bindOptionalText(selectedTemplateID, at: 12, statement: statement)
        bindOptionalText(selectedTemplateName, at: 13, statement: statement)
        bindOptionalText(selectedTemplateKind?.rawValue, at: 14, statement: statement)
        bindOptionalText(selectedTemplatePrompt, at: 15, statement: statement)
        sqlite3_bind_text(statement, 16, (source.rawValue as NSString).utf8String, -1, nil)
        sqlite3_bind_double(statement, 17, Date().timeIntervalSince1970)
        bindOptionalText(calendarOccurrence?.identityKey, at: 18, statement: statement)
        bindOptionalText(calendarOccurrence?.provider.rawValue, at: 19, statement: statement)
        bindOptionalText(calendarOccurrence?.calendarID, at: 20, statement: statement)
        bindOptionalText(calendarOccurrence?.seriesID, at: 21, statement: statement)
        if let calendarOccurrence {
            sqlite3_bind_double(statement, 22, calendarOccurrence.originalStartTime.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(statement, 22)
        }
        bindOptionalText(visualContext, at: 23, statement: statement)
        // The destination may have been deleted while an audio import was running.
        if let folderID {
            sqlite3_bind_int64(statement, 24, folderID)
        } else {
            sqlite3_bind_null(statement, 24)
        }
        bindOptionalText(transcriptionModelName, at: 25, statement: statement)

        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
        return sqlite3_last_insert_rowid(db)
    }

    public static func participantEvidenceFingerprint(transcript: String, notes: String) -> String {
        let data = Data(("\(transcript.utf8.count):" + transcript + notes).utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public func saveParticipantSuggestions(meetingID: Int64, fingerprint: String, suggestions: [MeetingParticipantSuggestion]) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE", db: db)
        do {
            guard let meeting = try meeting(id: meetingID, db: db),
                  Self.participantEvidenceFingerprint(transcript: meeting.rawTranscript, notes: meeting.manualNotes) == fingerprint else {
                throw DictationStoreError.staleParticipantSuggestion
            }
            let sql = "INSERT OR IGNORE INTO meeting_participant_suggestions(meeting_id,fingerprint,name,source,excerpt) VALUES(?,?,?,?,?)"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
            defer { sqlite3_finalize(statement) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for suggestion in suggestions.prefix(20) {
                let name = suggestion.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let excerpt = suggestion.excerpt.trimmingCharacters(in: .whitespacesAndNewlines)
                let text = suggestion.source == "transcript" ? meeting.rawTranscript : suggestion.source == "notes" ? meeting.manualNotes : ""
                guard !name.isEmpty, name.count <= 200, excerpt.count >= 8, excerpt.count <= 500,
                      text.contains(excerpt), excerpt.range(of: name, options: [.caseInsensitive, .diacriticInsensitive]) != nil else { continue }
                sqlite3_reset(statement); sqlite3_clear_bindings(statement)
                sqlite3_bind_int64(statement, 1, meetingID)
                for (slot, value) in [(2, fingerprint), (3, name), (4, suggestion.source), (5, excerpt)] {
                    sqlite3_bind_text(statement, Int32(slot), value, -1, transient)
                }
                guard sqlite3_step(statement) == SQLITE_DONE else { throw lastError(db) }
            }
            try Task.checkCancellation()
            try exec("COMMIT", db: db)
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil); throw error
        }
    }

    public func participantSuggestions(meetingID: Int64) throws -> [MeetingParticipantSuggestion] {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        guard let meeting = try meeting(id: meetingID, db: db) else { return [] }
        let fingerprint = Self.participantEvidenceFingerprint(transcript: meeting.rawTranscript, notes: meeting.manualNotes)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT name,source,excerpt FROM meeting_participant_suggestions WHERE meeting_id=? AND fingerprint=? AND state='pending' ORDER BY name COLLATE NOCASE", -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 2, fingerprint, -1, transient)
        var result: [MeetingParticipantSuggestion] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                let name = stringColumn(statement, index: 0)
                result.append(.init(id: name, name: name, source: stringColumn(statement, index: 1), excerpt: stringColumn(statement, index: 2)))
            case SQLITE_DONE: return result
            default: throw lastError(db)
            }
        }
    }

    public func resolveParticipantSuggestion(meetingID: Int64, fingerprint: String, name: String, add: Bool, existingPerson: MeetingParticipantDraft? = nil) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE", db: db)
        do {
            guard let meeting = try meeting(id: meetingID, db: db),
                  Self.participantEvidenceFingerprint(transcript: meeting.rawTranscript, notes: meeting.manualNotes) == fingerprint else { throw DictationStoreError.staleParticipantSuggestion }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "UPDATE meeting_participant_suggestions SET state=? WHERE meeting_id=? AND fingerprint=? AND name=? COLLATE NOCASE AND state='pending'", -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
            defer { sqlite3_finalize(statement) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(statement, 1, add ? "accepted" : "dismissed", -1, transient)
            sqlite3_bind_int64(statement, 2, meetingID)
            sqlite3_bind_text(statement, 3, fingerprint, -1, transient)
            sqlite3_bind_text(statement, 4, name, -1, transient)
            guard sqlite3_step(statement) == SQLITE_DONE, sqlite3_changes(db) == 1 else { throw DictationStoreError.staleParticipantSuggestion }
            if add {
                let participant = existingPerson ?? .init(participantIdentifier: "manual:\(UUID().uuidString)", displayName: name)
                try upsertMeetingParticipants(meetingID: meetingID, participants: [participant], source: .manual, db: db)
            }
            try exec("COMMIT", db: db)
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil); throw error
        }
    }

    public func searchMeetingPeople(query: String, limit: Int = 50) throws -> [MeetingParticipantDraft] {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 512 else { return [] }
        if !text.isEmpty && !text.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) { return [] }
        let match = text.isEmpty ? "" : "JOIN meeting_people_fts ON meeting_people_fts.rowid=person.rowid"
        let predicate = text.isEmpty ? "" : "AND meeting_people_fts MATCH ?"
        let sql = """
        SELECT person.id, person.display_name,
          (SELECT email FROM meeting_person_emails e WHERE e.person_id=person.id ORDER BY email LIMIT 1)
        FROM meeting_people person \(match)
        WHERE EXISTS (SELECT 1 FROM meeting_participants p JOIN meetings m ON m.id=p.meeting_id
            WHERE p.person_id=person.id AND p.is_suppressed=0 AND m.deleted_at IS NULL)
          \(predicate)
        ORDER BY person.display_name COLLATE NOCASE, person.id LIMIT ?
        """
        var values: [MeetingChatSQL.Value] = []
        if !text.isEmpty { values.append(.text("\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"*")) }
        values.append(.integer(Int64(max(1, min(limit, 100)))))
        return try MeetingChatSQL.rows(sql, values, db: db) { statement in
            let id = MeetingChatSQL.text(statement, 0)
            return MeetingParticipantDraft(participantIdentifier: id, displayName: MeetingChatSQL.text(statement, 1),
                emailAddress: sqlite3_column_type(statement, 2) == SQLITE_NULL ? nil : MeetingChatSQL.text(statement, 2), personID: id)
        }
    }

    /// Exact indexed source evidence only; never consider names or infer attendance.
    public func duplicateMeetingPeople(limit: Int = 100) throws -> [DuplicateMeetingPeople] {
        let db = try openDatabase(); defer { sqlite3_close(db) }
        let sql = """
        WITH email_matches AS (
          SELECT DISTINCT a.person_id first_id, b.person_id second_id
          FROM meeting_person_emails a JOIN meeting_person_emails b
            ON a.email=b.email COLLATE NOCASE AND a.person_id<b.person_id
          WHERE EXISTS(SELECT 1 FROM meeting_participants p JOIN meetings m ON m.id=p.meeting_id WHERE p.person_id=a.person_id AND p.is_suppressed=0 AND m.deleted_at IS NULL)
            AND EXISTS(SELECT 1 FROM meeting_participants p JOIN meetings m ON m.id=p.meeting_id WHERE p.person_id=b.person_id AND p.is_suppressed=0 AND m.deleted_at IS NULL)
          LIMIT 100
        ), contact_matches AS (
          SELECT DISTINCT a.person_id first_id, b.person_id second_id
          FROM meeting_person_emails a JOIN meeting_person_emails b
            ON a.source_identifier=b.source_identifier AND a.person_id<b.person_id
          WHERE a.source_identifier LIKE 'contact:%'
            AND EXISTS(SELECT 1 FROM meeting_participants p JOIN meetings m ON m.id=p.meeting_id WHERE p.person_id=a.person_id AND p.is_suppressed=0 AND m.deleted_at IS NULL)
            AND EXISTS(SELECT 1 FROM meeting_participants p JOIN meetings m ON m.id=p.meeting_id WHERE p.person_id=b.person_id AND p.is_suppressed=0 AND m.deleted_at IS NULL)
          LIMIT 100
        ), candidates AS (
          SELECT * FROM email_matches UNION SELECT * FROM contact_matches
        )
        SELECT a.id,a.display_name,b.id,b.display_name,COALESCE(
          (SELECT x.email FROM meeting_person_emails x JOIN meeting_person_emails y
            ON x.email=y.email COLLATE NOCASE WHERE x.person_id=a.id AND y.person_id=b.id LIMIT 1),
          (SELECT x.source_identifier FROM meeting_person_emails x JOIN meeting_person_emails y
            ON x.source_identifier=y.source_identifier WHERE x.person_id=a.id AND y.person_id=b.id
              AND x.source_identifier LIKE 'contact:%' LIMIT 1))
        FROM candidates c JOIN meeting_people a ON a.id=c.first_id JOIN meeting_people b ON b.id=c.second_id
        WHERE EXISTS(SELECT 1 FROM meeting_participants p JOIN meetings m ON m.id=p.meeting_id WHERE p.person_id=a.id AND p.is_suppressed=0 AND m.deleted_at IS NULL)
          AND EXISTS(SELECT 1 FROM meeting_participants p JOIN meetings m ON m.id=p.meeting_id WHERE p.person_id=b.id AND p.is_suppressed=0 AND m.deleted_at IS NULL)
        GROUP BY a.id,b.id ORDER BY a.display_name COLLATE NOCASE,b.display_name COLLATE NOCASE,a.id,b.id LIMIT ?
        """
        return try MeetingChatSQL.rows(sql, [.integer(Int64(max(1,min(limit,100))))], db: db) { row in
            let a = MeetingChatSQL.text(row,0), b = MeetingChatSQL.text(row,2)
            return DuplicateMeetingPeople(first: .init(participantIdentifier:a,displayName:MeetingChatSQL.text(row,1),personID:a),
                second: .init(participantIdentifier:b,displayName:MeetingChatSQL.text(row,3),personID:b), evidence:MeetingChatSQL.text(row,4))
        }
    }

    /// Caller must present the candidate and obtain explicit user confirmation.
    public func mergeMeetingPeople(targetID: String, sourceID: String) throws {
        guard targetID != sourceID else { throw DictationStoreError.invalidPeopleMerge }
        let db = try openDatabase(); defer { sqlite3_close(db) }
        try MeetingChatSQL.transaction(db: db) {
            let names = try MeetingChatSQL.rows("SELECT id,display_name FROM meeting_people WHERE id IN (?,?)", [.text(targetID),.text(sourceID)], db: db) { (MeetingChatSQL.text($0,0),MeetingChatSQL.text($0,1)) }
            guard names.count == 2,
                  let targetName = names.first(where: { $0.0 == targetID })?.1,
                  let sourceName = names.first(where: { $0.0 == sourceID })?.1 else { throw DictationStoreError.invalidPeopleMerge }
            let evidence = try MeetingChatSQL.rows("""
              SELECT 1 FROM meeting_person_emails a JOIN meeting_person_emails b
                ON (a.email=b.email COLLATE NOCASE OR (a.source_identifier=b.source_identifier AND a.source_identifier LIKE 'contact:%'))
              WHERE a.person_id=? AND b.person_id=? LIMIT 1
              """, [.text(targetID),.text(sourceID)], db: db) { _ in true }.first ?? false
            let active = try MeetingChatSQL.rows("""
                SELECT count(DISTINCT p.person_id) FROM meeting_participants p JOIN meetings m ON m.id=p.meeting_id
                WHERE p.person_id IN (?,?) AND p.is_suppressed=0 AND m.deleted_at IS NULL
                """, [.text(targetID),.text(sourceID)], db: db) { sqlite3_column_int($0,0) }.first ?? 0
            guard evidence && active == 2 else { throw DictationStoreError.invalidPeopleMerge }
            let id = UUID().uuidString
            try MeetingChatSQL.execute("INSERT INTO meeting_people_merges(id,target_id,source_id,target_name,source_name,created_at) VALUES(?,?,?,?,?,?)", [.text(id),.text(targetID),.text(sourceID),.text(targetName),.text(sourceName),.real(Date().timeIntervalSince1970)], db: db)
            try MeetingChatSQL.execute("INSERT INTO meeting_people_merge_identifiers SELECT ?,identifier FROM meeting_person_identifiers WHERE person_id=?", [.text(id),.text(sourceID)], db: db)
            try MeetingChatSQL.execute("INSERT INTO meeting_people_merge_participants SELECT ?,meeting_id,participant_identifier FROM meeting_participants WHERE person_id=?", [.text(id),.text(sourceID)], db: db)
            try MeetingChatSQL.execute("""
              INSERT INTO meeting_people_merge_emails SELECT ?,s.email,s.source_identifier,
                EXISTS(SELECT 1 FROM meeting_person_emails t WHERE t.person_id=? AND t.email=s.email COLLATE NOCASE AND t.source_identifier=s.source_identifier)
              FROM meeting_person_emails s WHERE s.person_id=?
              """, [.text(id),.text(targetID),.text(sourceID)], db: db)
            try MeetingChatSQL.execute("UPDATE meeting_participants SET person_id=? WHERE person_id=?", [.text(targetID),.text(sourceID)], db: db)
            try MeetingChatSQL.execute("UPDATE meeting_person_identifiers SET person_id=? WHERE person_id=?", [.text(targetID),.text(sourceID)], db: db)
            try MeetingChatSQL.execute("INSERT OR IGNORE INTO meeting_person_emails SELECT ?,email,source_identifier FROM meeting_person_emails WHERE person_id=?", [.text(targetID),.text(sourceID)], db: db)
            try MeetingChatSQL.execute("DELETE FROM meeting_person_emails WHERE person_id=?", [.text(sourceID)], db: db)
        }
    }

    public func meetingPeopleMergeHistory(limit: Int = 100) throws -> [MeetingPeopleMerge] {
        let db = try openDatabase(); defer { sqlite3_close(db) }
        return try MeetingChatSQL.rows("SELECT id,target_name,source_name FROM meeting_people_merges WHERE undone=0 ORDER BY created_at DESC,rowid DESC LIMIT ?", [.integer(Int64(max(1,min(limit,100))))], db: db) {
            MeetingPeopleMerge(id:MeetingChatSQL.text($0,0),targetName:MeetingChatSQL.text($0,1),sourceName:MeetingChatSQL.text($0,2))
        }
    }

    public func undoMeetingPeopleMerge(id: String) throws {
        let db = try openDatabase(); defer { sqlite3_close(db) }
        try MeetingChatSQL.transaction(db: db) {
            let merges = try MeetingChatSQL.rows("SELECT target_id,source_id,rowid FROM meeting_people_merges WHERE id=? AND undone=0", [.text(id)], db: db) { (MeetingChatSQL.text($0,0),MeetingChatSQL.text($0,1),sqlite3_column_int64($0,2)) }
            guard let (target, source, sequence) = merges.first else { throw DictationStoreError.invalidPeopleMerge }
            let later = try MeetingChatSQL.rows("SELECT 1 FROM meeting_people_merges WHERE undone=0 AND id!=? AND rowid>? AND (target_id IN (?,?) OR source_id IN (?,?)) LIMIT 1", [.text(id),.integer(sequence),.text(target),.text(source),.text(target),.text(source)], db: db) { _ in true }.first ?? false
            guard !later else { throw DictationStoreError.peopleMergeUndoOrder }
            try MeetingChatSQL.execute("""
              UPDATE meeting_participants SET person_id=? WHERE person_id=? AND (
                participant_identifier IN (SELECT identifier FROM meeting_people_merge_identifiers WHERE merge_id=?)
                OR EXISTS(SELECT 1 FROM meeting_people_merge_participants x WHERE x.merge_id=? AND x.meeting_id=meeting_participants.meeting_id AND x.identifier=meeting_participants.participant_identifier))
              """, [.text(source),.text(target),.text(id),.text(id)], db: db)
            try MeetingChatSQL.execute("UPDATE meeting_person_identifiers SET person_id=? WHERE person_id=? AND identifier IN (SELECT identifier FROM meeting_people_merge_identifiers WHERE merge_id=?)", [.text(source),.text(target),.text(id)], db: db)
            try MeetingChatSQL.execute("""
              INSERT OR IGNORE INTO meeting_person_emails SELECT ?,e.email,e.source_identifier FROM meeting_people_merge_emails e
              WHERE e.merge_id=? AND EXISTS(SELECT 1 FROM meeting_person_emails t WHERE t.person_id=? AND t.email=e.email COLLATE NOCASE AND t.source_identifier=e.source_identifier)
              """, [.text(source),.text(id),.text(target)], db: db)
            try MeetingChatSQL.execute("""
              DELETE FROM meeting_person_emails WHERE person_id=? AND EXISTS(SELECT 1 FROM meeting_people_merge_emails e
                WHERE e.merge_id=? AND e.target_had=0 AND e.email=meeting_person_emails.email COLLATE NOCASE AND e.source_identifier=meeting_person_emails.source_identifier)
              """, [.text(target),.text(id)], db: db)
            // Addresses discovered after the merge inherit the ownership of
            // the moved source identifier, so undo does not strand them.
            try MeetingChatSQL.execute("""
              INSERT OR IGNORE INTO meeting_person_emails SELECT ?,t.email,t.source_identifier FROM meeting_person_emails t
              WHERE t.person_id=? AND t.source_identifier IN (SELECT identifier FROM meeting_people_merge_identifiers WHERE merge_id=?)
              """, [.text(source),.text(target),.text(id)], db: db)
            try MeetingChatSQL.execute("""
              DELETE FROM meeting_person_emails WHERE person_id=? AND source_identifier IN
                (SELECT identifier FROM meeting_people_merge_identifiers WHERE merge_id=?)
                AND NOT EXISTS (SELECT 1 FROM meeting_people_merge_emails e WHERE e.merge_id=? AND e.target_had=1
                  AND e.email=meeting_person_emails.email COLLATE NOCASE AND e.source_identifier=meeting_person_emails.source_identifier)
              """, [.text(target),.text(id),.text(id)], db: db)
            try MeetingChatSQL.execute("UPDATE meeting_people_merges SET undone=1 WHERE id=?", [.text(id)], db: db)
        }
    }

    /// Permanently deletes a local person from Muesli's People Rolodex (`meeting_people`),
    /// removing their identifiers, emails, merge journal entries, and manual participant links
    /// while preserving calendar suppression so deleted calendar attendees do not re-attach on sync.
    /// Does not modify transcripts or Apple Contacts.
    @discardableResult
    public func deleteMeetingPerson(id: String) throws -> Bool {
        let normalizedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedID.isEmpty else { return false }

        let db = try openDatabase()
        defer { sqlite3_close(db) }

        var deleted = false
        try MeetingChatSQL.transaction(db: db) {
            let exists = try MeetingChatSQL.rows(
                "SELECT 1 FROM meeting_people WHERE id = ? LIMIT 1",
                [.text(normalizedID)],
                db: db
            ) { _ in true }.first ?? false
            guard exists else { return }

            let affectedMerges = try MeetingChatSQL.rows(
                "SELECT id FROM meeting_people_merges WHERE target_id = ? OR source_id = ?",
                [.text(normalizedID), .text(normalizedID)],
                db: db
            ) { MeetingChatSQL.text($0, 0) }
            for mergeID in affectedMerges {
                try MeetingChatSQL.execute(
                    "DELETE FROM meeting_people_merge_identifiers WHERE merge_id = ?",
                    [.text(mergeID)],
                    db: db
                )
                try MeetingChatSQL.execute(
                    "DELETE FROM meeting_people_merge_emails WHERE merge_id = ?",
                    [.text(mergeID)],
                    db: db
                )
                try MeetingChatSQL.execute(
                    "DELETE FROM meeting_people_merge_participants WHERE merge_id = ?",
                    [.text(mergeID)],
                    db: db
                )
                try MeetingChatSQL.execute(
                    "DELETE FROM meeting_people_merges WHERE id = ?",
                    [.text(mergeID)],
                    db: db
                )
            }

            // Retain suppression for calendar-sourced and OCR-discovered rows so EventKit
            // refreshes and summary regeneration don't resurrect them; remove manual Contact rows outright.
            try MeetingChatSQL.execute(
                "UPDATE meeting_participants SET is_suppressed = 1, person_id = NULL WHERE person_id = ? AND (source = ? OR participant_identifier LIKE 'ocr:%')",
                [.text(normalizedID), .text(MeetingParticipantSource.calendar.rawValue)],
                db: db
            )
            try MeetingChatSQL.execute(
                "DELETE FROM meeting_participants WHERE person_id = ? AND source != ? AND participant_identifier NOT LIKE 'ocr:%'",
                [.text(normalizedID), .text(MeetingParticipantSource.calendar.rawValue)],
                db: db
            )
            try MeetingChatSQL.execute(
                "UPDATE meeting_speaker_attributions SET person_id = NULL WHERE person_id = ?",
                [.text(normalizedID)],
                db: db
            )
            try MeetingChatSQL.execute(
                "DELETE FROM meeting_person_emails WHERE person_id = ?",
                [.text(normalizedID)],
                db: db
            )
            try MeetingChatSQL.execute(
                "DELETE FROM meeting_person_identifiers WHERE person_id = ?",
                [.text(normalizedID)],
                db: db
            )
            try MeetingChatSQL.execute(
                "DELETE FROM meeting_people WHERE id = ?",
                [.text(normalizedID)],
                db: db
            )
            deleted = true
        }
        return deleted
    }

    public func relatedMeetings(meetingID: Int64, limit: Int = 20, offset: Int = 0) throws -> [RelatedMeeting] {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let sql = """
        WITH matches AS (
            SELECT DISTINCT p.meeting_id, own.person_id AS person, person.display_name
            FROM meeting_participants own
            JOIN meeting_participants p ON p.person_id = own.person_id
            JOIN meeting_people person ON person.id = own.person_id
            WHERE own.meeting_id = ?1 AND own.is_suppressed = 0 AND p.is_suppressed = 0 AND p.meeting_id != ?1
        )
        SELECT m.id, m.title, m.start_time, group_concat(matches.display_name, char(10))
        FROM matches JOIN meetings m ON m.id = matches.meeting_id
        WHERE m.deleted_at IS NULL
        GROUP BY m.id ORDER BY count(DISTINCT matches.person) DESC, julianday(m.start_time) DESC, m.id DESC
        LIMIT ?2 OFFSET ?3
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)
        sqlite3_bind_int(statement, 2, Int32(max(1, min(limit, 100))))
        sqlite3_bind_int(statement, 3, Int32(max(0, min(offset, Int(Int32.max)))))
        var result: [RelatedMeeting] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                result.append(RelatedMeeting(meetingID: sqlite3_column_int64(statement, 0),
                    title: stringColumn(statement, index: 1), startTime: stringColumn(statement, index: 2),
                    sharedNames: stringColumn(statement, index: 3).components(separatedBy: "\n")))
            case SQLITE_DONE: return result
            default: throw lastError(db)
            }
        }
    }

    public func listMeetingParticipants(meetingID: Int64) throws -> [MeetingParticipant] {
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        let sql = """
        SELECT meeting_id, participant_identifier, display_name, email_address, insertion_order, person_id
        FROM (
            SELECT p.*, ROW_NUMBER() OVER (
                PARTITION BY COALESCE(person_id, participant_identifier)
                ORDER BY CASE source WHEN 'manual' THEN 0 ELSE 1 END, insertion_order, participant_identifier
            ) AS person_rank
            FROM meeting_participants p WHERE meeting_id = ? AND is_suppressed = 0
        ) WHERE person_rank = 1
        ORDER BY insertion_order, participant_identifier
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)

        var participants: [MeetingParticipant] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                participants.append(MeetingParticipant(
                    meetingID: sqlite3_column_int64(statement, 0),
                    participantIdentifier: stringColumn(statement, index: 1),
                    displayName: stringColumn(statement, index: 2),
                    emailAddress: sqlite3_column_type(statement, 3) == SQLITE_NULL
                        ? nil
                        : stringColumn(statement, index: 3),
                    insertionOrder: Int(sqlite3_column_int64(statement, 4)),
                    personID: sqlite3_column_type(statement, 5) == SQLITE_NULL
                        ? nil
                        : stringColumn(statement, index: 5)
                ))
            case SQLITE_DONE:
                return participants
            default:
                throw lastError(db)
            }
        }
    }

    public func attachMeetingParticipant(
        meetingID: Int64,
        participant: MeetingParticipantDraft
    ) throws {
        try attachMeetingParticipants(
            meetingID: meetingID,
            participants: [participant],
            source: .manual
        )
    }

    /// Upserts an EventKit attendee snapshot batch through one connection and transaction.
    public func attachCalendarMeetingParticipants(
        meetingID: Int64,
        participants: [MeetingParticipantDraft]
    ) throws {
        try attachMeetingParticipants(
            meetingID: meetingID,
            participants: participants,
            source: .calendar
        )
    }

    /// Attaches newly OCR-discovered participants that are not already attached to
    /// (and not suppressed on) `meetingID`. Never overwrites calendar/manual rows
    /// and never un-suppresses a previously removed attendee.
    /// When `expectedRawTranscript` is provided, aborts without writing if the meeting
    /// was deleted or its `raw_transcript` changed concurrently.
    @discardableResult
    public func attachDiscoveredMeetingParticipants(
        meetingID: Int64,
        participants: [MeetingParticipantDraft],
        expectedRawTranscript: String? = nil
    ) throws -> Int {
        guard !participants.isEmpty else { return 0 }
        let normalizedParticipants = try Self.normalizedMeetingParticipants(participants)

        let db = try openDatabase()
        defer { sqlite3_close(db) }

        try exec("BEGIN IMMEDIATE TRANSACTION", db: db)
        do {
            if let expectedRawTranscript {
                guard let currentTranscript = try liveMeetingRawTranscript(id: meetingID, db: db),
                      currentTranscript == expectedRawTranscript else {
                    _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                    return 0
                }
            } else {
                guard try isLiveMeeting(id: meetingID, db: db) else {
                    _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                    return 0
                }
            }
            let existingRows = try MeetingChatSQL.rows(
                """
                SELECT participant_identifier, display_name, email_address, person_id
                FROM meeting_participants
                WHERE meeting_id = ?
                """,
                [.integer(meetingID)],
                db: db
            ) { statement in
                (
                    identifier: MeetingChatSQL.text(statement, 0),
                    displayName: MeetingChatSQL.text(statement, 1),
                    email: self.optionalStringColumn(statement, index: 2),
                    personID: self.optionalStringColumn(statement, index: 3)
                )
            }

            var blockedIdentifiers: Set<String> = []
            var blockedFoldedNames: Set<String> = []
            var blockedCompactNames: Set<String> = []
            var blockedEmails: Set<String> = []
            var blockedPersonIDs: Set<String> = []

            for row in existingRows {
                blockedIdentifiers.insert(row.identifier.lowercased())
                let folded = OCRNameplateParser.foldName(row.displayName)
                if !folded.isEmpty { blockedFoldedNames.insert(folded) }
                let compact = OCRNameplateParser.compactKey(row.displayName)
                if !compact.isEmpty { blockedCompactNames.insert(compact) }
                if let email = row.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !email.isEmpty {
                    blockedEmails.insert(email)
                }
                if let personID = row.personID?.trimmingCharacters(in: .whitespacesAndNewlines), !personID.isEmpty {
                    blockedPersonIDs.insert(personID)
                }
            }

            var toAttach: [MeetingParticipantDraft] = []
            for candidate in normalizedParticipants {
                let idKey = candidate.participantIdentifier.lowercased()
                let foldedName = OCRNameplateParser.foldName(candidate.displayName)
                let compactName = OCRNameplateParser.compactKey(candidate.displayName)
                let emailKey = candidate.emailAddress?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let personKey = candidate.personID?.trimmingCharacters(in: .whitespacesAndNewlines)

                if blockedIdentifiers.contains(idKey) { continue }
                if !foldedName.isEmpty, blockedFoldedNames.contains(foldedName) { continue }
                if !compactName.isEmpty, blockedCompactNames.contains(compactName) { continue }
                if let emailKey, !emailKey.isEmpty, blockedEmails.contains(emailKey) { continue }
                if let personKey, !personKey.isEmpty, blockedPersonIDs.contains(personKey) { continue }

                blockedIdentifiers.insert(idKey)
                if !foldedName.isEmpty { blockedFoldedNames.insert(foldedName) }
                if !compactName.isEmpty { blockedCompactNames.insert(compactName) }
                if let emailKey, !emailKey.isEmpty { blockedEmails.insert(emailKey) }
                if let personKey, !personKey.isEmpty { blockedPersonIDs.insert(personKey) }
                toAttach.append(candidate)
            }

            if !toAttach.isEmpty {
                try upsertMeetingParticipants(
                    meetingID: meetingID,
                    participants: toAttach,
                    source: .manual,
                    db: db
                )
            }
            try exec("COMMIT", db: db)
            return toAttach.count
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private enum MeetingParticipantSource: String {
        case calendar
        case manual
    }

    private func attachMeetingParticipants(
        meetingID: Int64,
        participants: [MeetingParticipantDraft],
        source: MeetingParticipantSource
    ) throws {
        guard !participants.isEmpty else { return }
        let normalizedParticipants = try Self.normalizedMeetingParticipants(participants)

        let db = try openDatabase()
        defer { sqlite3_close(db) }

        try exec("BEGIN IMMEDIATE TRANSACTION", db: db)
        do {
            try upsertMeetingParticipants(
                meetingID: meetingID,
                participants: normalizedParticipants,
                source: source,
                db: db
            )
            try exec("COMMIT", db: db)
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    /// Replaces only the calendar-owned portion of a meeting's local People
    /// snapshot. Manual Contacts remain untouched, and calendar identities the
    /// user explicitly removed remain suppressed.
    public func reconcileCalendarMeetingParticipants(
        meetingID: Int64,
        participants: [MeetingParticipantDraft]
    ) throws {
        let normalizedParticipants = try Self.normalizedMeetingParticipants(participants)
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        try exec("BEGIN IMMEDIATE TRANSACTION", db: db)
        do {
            let incomingIdentifiers = Set(normalizedParticipants.map(\.participantIdentifier))
            let storedIdentifiers = try calendarMeetingParticipantIdentifiers(
                meetingID: meetingID,
                db: db
            )
            for identifier in storedIdentifiers.subtracting(incomingIdentifiers) {
                try deleteMeetingParticipant(
                    meetingID: meetingID,
                    participantIdentifier: identifier,
                    db: db
                )
            }
            try upsertMeetingParticipants(
                meetingID: meetingID,
                participants: normalizedParticipants,
                source: .calendar,
                db: db
            )
            try exec("COMMIT", db: db)
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    public func removeMeetingParticipant(
        meetingID: Int64,
        participantIdentifier: String
    ) throws {
        let normalizedIdentifier = participantIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedIdentifier.isEmpty else {
            throw DictationStoreError.invalidParticipantIdentifier
        }

        let db = try openDatabase()
        defer { sqlite3_close(db) }

        try exec("BEGIN IMMEDIATE TRANSACTION", db: db)
        do {
            // A person may have multiple source snapshots in the same meeting.
            // Remove the association as a whole while retaining calendar suppression.
            let ids = try MeetingChatSQL.rows("""
                SELECT p.participant_identifier, p.source FROM meeting_participants p
                WHERE p.meeting_id=? AND p.person_id=(SELECT person_id FROM meeting_participants
                    WHERE meeting_id=? AND participant_identifier=?)
                """, [.integer(meetingID), .integer(meetingID), .text(normalizedIdentifier)], db: db) {
                    (MeetingChatSQL.text($0, 0), MeetingChatSQL.text($0, 1))
                }
            for (identifier, source) in ids {
                if source == MeetingParticipantSource.calendar.rawValue || identifier.hasPrefix("ocr:") {
                    try suppressMeetingParticipant(meetingID: meetingID, participantIdentifier: identifier, db: db)
                } else {
                    try deleteMeetingParticipant(meetingID: meetingID, participantIdentifier: identifier, db: db)
                }
            }
            try exec("COMMIT", db: db)
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private static func normalizedMeetingParticipants(
        _ participants: [MeetingParticipantDraft]
    ) throws -> [MeetingParticipantDraft] {
        try participants.map { participant in
            let participantIdentifier = participant.participantIdentifier
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = participant.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !participantIdentifier.isEmpty, !displayName.isEmpty else {
                throw DictationStoreError.invalidParticipantIdentifier
            }
            return MeetingParticipantDraft(
                participantIdentifier: participantIdentifier,
                displayName: displayName,
                emailAddress: participant.emailAddress,
                emailAddresses: participant.emailAddresses, personID: participant.personID
            )
        }
    }

    private func installMeetingPeopleSearch(db: OpaquePointer?) throws {
        try exec("""
        CREATE VIRTUAL TABLE IF NOT EXISTS meeting_people_fts USING fts5(name, emails, prefix='2 3 4');
        CREATE TRIGGER IF NOT EXISTS meeting_people_fts_insert AFTER INSERT ON meeting_people BEGIN
          INSERT INTO meeting_people_fts(rowid,name,emails) VALUES(new.rowid,new.display_name,'');
        END;
        CREATE TRIGGER IF NOT EXISTS meeting_people_fts_update AFTER UPDATE OF display_name ON meeting_people BEGIN
          UPDATE meeting_people_fts SET name=new.display_name WHERE rowid=new.rowid;
        END;
        CREATE TRIGGER IF NOT EXISTS meeting_people_fts_delete AFTER DELETE ON meeting_people BEGIN
          DELETE FROM meeting_people_fts WHERE rowid=old.rowid;
        END;
        CREATE TRIGGER IF NOT EXISTS meeting_people_fts_email_insert AFTER INSERT ON meeting_person_emails BEGIN
          UPDATE meeting_people_fts SET emails=COALESCE((SELECT group_concat(email,' ') FROM meeting_person_emails WHERE person_id=new.person_id),'')
          WHERE rowid=(SELECT rowid FROM meeting_people WHERE id=new.person_id);
        END;
        CREATE TRIGGER IF NOT EXISTS meeting_people_fts_email_delete AFTER DELETE ON meeting_person_emails BEGIN
          UPDATE meeting_people_fts SET emails=COALESCE((SELECT group_concat(email,' ') FROM meeting_person_emails WHERE person_id=old.person_id),'')
          WHERE rowid=(SELECT rowid FROM meeting_people WHERE id=old.person_id);
        END;
        """, db: db)
        try MeetingChatSQL.transaction(db: db) {
            let indexed = try MeetingChatSQL.rows("SELECT 1 FROM local_migrations WHERE identifier='meeting_people_fts_v1'", db: db) { _ in true }.first ?? false
            if !indexed {
                try exec("""
                  INSERT INTO meeting_people_fts(rowid,name,emails)
                    SELECT p.rowid,p.display_name,COALESCE((SELECT group_concat(e.email,' ') FROM meeting_person_emails e WHERE e.person_id=p.id),'') FROM meeting_people p;
                  INSERT INTO local_migrations VALUES('meeting_people_fts_v1',strftime('%s','now'));
                  """, db: db)
            }
        }
    }

    private func backfillMeetingPeople(db: OpaquePointer?) throws {
        let missing = try MeetingChatSQL.rows("SELECT participant_identifier, display_name FROM meeting_participants WHERE person_id IS NULL GROUP BY participant_identifier", db: db) { (MeetingChatSQL.text($0, 0), MeetingChatSQL.text($0, 1)) }
        for (identifier, name) in missing {
            let id = try resolveMeetingPerson(.init(participantIdentifier: identifier, displayName: name), db: db)
            try MeetingChatSQL.execute("UPDATE meeting_participants SET person_id=? WHERE participant_identifier=? AND person_id IS NULL", [.text(id), .text(identifier)], db: db)
        }
        try MeetingChatSQL.execute("""
            INSERT OR IGNORE INTO meeting_person_emails(person_id,email,source_identifier)
            SELECT person_id, lower(trim(email_address)), participant_identifier FROM meeting_participants
            WHERE person_id IS NOT NULL AND email_address IS NOT NULL AND trim(email_address) != ''
            """, db: db)
    }

    private func resolveMeetingPerson(_ participant: MeetingParticipantDraft, source: MeetingParticipantSource? = nil, db: OpaquePointer?) throws -> String {
        let identifier = participant.participantIdentifier
        let existing = try MeetingChatSQL.rows("SELECT person_id FROM meeting_person_identifiers WHERE identifier=?", [.text(identifier)], db: db) { MeetingChatSQL.text($0, 0) }.first
        let requested = participant.personID.flatMap { $0.isEmpty ? nil : $0 }
        let requestedExists = try requested.map { id in
            try !MeetingChatSQL.rows("SELECT id FROM meeting_people WHERE id=?", [.text(id)], db: db) { MeetingChatSQL.text($0, 0) }.isEmpty
        } ?? false
        let emails = Set((participant.emailAddresses + [participant.emailAddress].compactMap { $0 }).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        let isContact = identifier.hasPrefix("contact:")
        var id = existing ?? (requestedExists ? requested! : "")
        if id.isEmpty { id = "person:\(UUID().uuidString)" }
        try MeetingChatSQL.execute("INSERT OR IGNORE INTO meeting_people(id,display_name) VALUES(?,?)", [.text(id), .text(participant.displayName)], db: db)
        try MeetingChatSQL.execute("INSERT OR IGNORE INTO meeting_person_identifiers(identifier,person_id) VALUES(?,?)", [.text(identifier), .text(id)], db: db)
        if isContact {
            try MeetingChatSQL.execute("""
              UPDATE meeting_people SET display_name=? WHERE id=? AND NOT EXISTS (
                SELECT 1 FROM meeting_people_merges m JOIN meeting_people_merge_identifiers i ON i.merge_id=m.id
                WHERE m.undone=0 AND m.target_id=? AND i.identifier=?)
              """, [.text(participant.displayName), .text(id), .text(id), .text(identifier)], db: db)
            try MeetingChatSQL.execute("""
              UPDATE meeting_people SET display_name=? WHERE id=(
                SELECT m.source_id FROM meeting_people_merges m JOIN meeting_people_merge_identifiers i ON i.merge_id=m.id
                WHERE m.undone=0 AND i.identifier=? ORDER BY m.rowid LIMIT 1)
              """, [.text(participant.displayName), .text(identifier)], db: db)
        } else if source == .calendar {
            // Calendar-only identities can follow attendee edits. A contact or
            // a confirmed merge owns the canonical name and must not be overwritten.
            try MeetingChatSQL.execute("""
              UPDATE meeting_people SET display_name=? WHERE id=?
                AND NOT EXISTS (SELECT 1 FROM meeting_person_identifiers i
                                WHERE i.person_id=? AND i.identifier NOT LIKE 'calendar:%' AND i.identifier NOT LIKE 'email:%')
                AND NOT EXISTS (SELECT 1 FROM meeting_participants p
                                WHERE p.person_id=? AND p.source='manual' AND p.is_suppressed = 0)
                AND NOT EXISTS (SELECT 1 FROM meeting_people_merges m
                                WHERE m.undone=0 AND m.target_id=?)
              """, [.text(participant.displayName), .text(id), .text(id), .text(id), .text(id)], db: db)
        }
        for email in emails {
            try MeetingChatSQL.execute("INSERT OR IGNORE INTO meeting_person_emails(person_id,email,source_identifier) VALUES(?,?,?)", [.text(id), .text(email), .text(identifier)], db: db)
        }
        return id
    }

    private func upsertMeetingParticipants(
        meetingID: Int64,
        participants: [MeetingParticipantDraft],
        source: MeetingParticipantSource,
        db: OpaquePointer?
    ) throws {
        guard !participants.isEmpty else { return }

        let sql = """
        INSERT INTO meeting_participants
            (meeting_id, participant_identifier, display_name, email_address, insertion_order, source)
        VALUES (
            ?,
            ?,
            ?,
            ?,
            COALESCE(
                (SELECT MAX(insertion_order) + 1
                 FROM meeting_participants
                 WHERE meeting_id = ?),
                0
            ),
            ?
        )
        ON CONFLICT(meeting_id, participant_identifier)
        DO UPDATE SET
            display_name = CASE
                WHEN meeting_participants.source = 'manual' AND excluded.source = 'calendar'
                    THEN meeting_participants.display_name
                ELSE excluded.display_name
            END,
            email_address = CASE
                WHEN meeting_participants.source = 'manual' AND excluded.source = 'calendar'
                    THEN meeting_participants.email_address
                ELSE COALESCE(excluded.email_address, meeting_participants.email_address)
            END,
            source = CASE
                WHEN excluded.source = 'manual' THEN 'manual'
                ELSE meeting_participants.source
            END,
            is_suppressed = CASE
                WHEN excluded.source = 'manual' THEN 0
                ELSE meeting_participants.is_suppressed
            END
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }

        for participant in participants {
            let personID = try resolveMeetingPerson(participant, source: source, db: db)
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            sqlite3_bind_int64(statement, 1, meetingID)
            sqlite3_bind_text(
                statement,
                2,
                (participant.participantIdentifier as NSString).utf8String,
                -1,
                nil
            )
            sqlite3_bind_text(
                statement,
                3,
                (participant.displayName as NSString).utf8String,
                -1,
                nil
            )
            bindOptionalText(participant.emailAddress, at: 4, statement: statement)
            sqlite3_bind_int64(statement, 5, meetingID)
            sqlite3_bind_text(statement, 6, (source.rawValue as NSString).utf8String, -1, nil)
            guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
                throw lastError(db)
            }
            try MeetingChatSQL.execute("UPDATE meeting_participants SET person_id=? WHERE meeting_id=? AND participant_identifier=? AND person_id IS NOT ?", [.text(personID), .integer(meetingID), .text(participant.participantIdentifier), .text(personID)], db: db)
        }
    }

    private func calendarMeetingParticipantIdentifiers(
        meetingID: Int64,
        db: OpaquePointer?
    ) throws -> Set<String> {
        let sql = """
        SELECT participant_identifier
        FROM meeting_participants
        WHERE meeting_id = ?
            AND source = 'calendar'
            AND is_suppressed = 0
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)

        var identifiers = Set<String>()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                identifiers.insert(stringColumn(statement, index: 0))
            case SQLITE_DONE:
                return identifiers
            default:
                throw lastError(db)
            }
        }
    }

    private func meetingParticipantSource(
        meetingID: Int64,
        participantIdentifier: String,
        db: OpaquePointer?
    ) throws -> MeetingParticipantSource? {
        let sql = """
        SELECT source
        FROM meeting_participants
        WHERE meeting_id = ? AND participant_identifier = ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)
        sqlite3_bind_text(statement, 2, (participantIdentifier as NSString).utf8String, -1, nil)
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            return MeetingParticipantSource(rawValue: stringColumn(statement, index: 0))
        case SQLITE_DONE:
            return nil
        default:
            throw lastError(db)
        }
    }

    private func suppressMeetingParticipant(
        meetingID: Int64,
        participantIdentifier: String,
        db: OpaquePointer?
    ) throws {
        let sql = """
        UPDATE meeting_participants
        SET is_suppressed = 1
        WHERE meeting_id = ? AND participant_identifier = ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)
        sqlite3_bind_text(statement, 2, (participantIdentifier as NSString).utf8String, -1, nil)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    private func deleteMeetingParticipant(
        meetingID: Int64,
        participantIdentifier: String,
        db: OpaquePointer?
    ) throws {
        let sql = """
        DELETE FROM meeting_participants
        WHERE meeting_id = ? AND participant_identifier = ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)
        sqlite3_bind_text(statement, 2, (participantIdentifier as NSString).utf8String, -1, nil)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    @discardableResult
    public func createLiveMeeting(
        title: String,
        calendarEventID: String?,
        startTime: Date,
        selectedTemplateID: String? = nil,
        selectedTemplateName: String? = nil,
        selectedTemplateKind: MeetingTemplateKind? = nil,
        selectedTemplatePrompt: String? = nil,
        folderID: Int64? = nil,
        followUpToID: Int64? = nil,
        calendarOccurrence: CalendarOccurrenceReference? = nil
    ) throws -> Int64 {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let followUpRecordName = try followUpToID.flatMap { try meetingCloudRecordName(id: $0, db: db) }

        let sql = """
        INSERT INTO meetings
        (title, calendar_event_id, start_time, end_time, duration_seconds, raw_transcript, formatted_notes, mic_audio_path, system_audio_path, saved_recording_path, meeting_status, manual_notes, word_count, selected_template_id, selected_template_name, selected_template_kind, selected_template_prompt, source, updated_at, sync_dirty, folder_id, follow_up_to_id, follow_up_to_record_name, calendar_occurrence_key, calendar_source, calendar_id, calendar_series_id, calendar_occurrence_start, notes_layout_version)
        VALUES (?, ?, ?, NULL, 0, '', '', NULL, NULL, NULL, ?, '', 0, ?, ?, ?, ?, 'meeting', ?, 1, ?, ?, ?, ?, ?, ?, ?, ?, 1)
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }

        let startString = ISO8601DateFormatter().string(from: startTime)
        sqlite3_bind_text(statement, 1, (title as NSString).utf8String, -1, nil)
        bindOptionalText(calendarOccurrence?.eventID ?? calendarEventID, at: 2, statement: statement)
        sqlite3_bind_text(statement, 3, (startString as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 4, (MeetingStatus.recording.rawValue as NSString).utf8String, -1, nil)
        bindOptionalText(selectedTemplateID, at: 5, statement: statement)
        bindOptionalText(selectedTemplateName, at: 6, statement: statement)
        bindOptionalText(selectedTemplateKind?.rawValue, at: 7, statement: statement)
        bindOptionalText(selectedTemplatePrompt, at: 8, statement: statement)
        sqlite3_bind_double(statement, 9, Date().timeIntervalSince1970)
        if let folderID {
            sqlite3_bind_int64(statement, 10, folderID)
        } else {
            sqlite3_bind_null(statement, 10)
        }
        if let followUpToID {
            sqlite3_bind_int64(statement, 11, followUpToID)
        } else {
            sqlite3_bind_null(statement, 11)
        }
        bindOptionalText(followUpRecordName, at: 12, statement: statement)
        bindOptionalText(calendarOccurrence?.identityKey, at: 13, statement: statement)
        bindOptionalText(calendarOccurrence?.provider.rawValue, at: 14, statement: statement)
        bindOptionalText(calendarOccurrence?.calendarID, at: 15, statement: statement)
        bindOptionalText(calendarOccurrence?.seriesID, at: 16, statement: statement)
        if let calendarOccurrence {
            sqlite3_bind_double(statement, 17, calendarOccurrence.originalStartTime.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(statement, 17)
        }

        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
        return sqlite3_last_insert_rowid(db)
    }

    /// The meeting that `id` points to as its follow-up predecessor, if any.
    public func meetingPredecessorID(of id: Int64) throws -> Int64? {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        return try meetingPredecessorID(of: id, db: db)
    }

    private func meetingPredecessorID(of id: Int64, db: OpaquePointer?) throws -> Int64? {
        var statement: OpaquePointer?
        let sql = """
        SELECT predecessor.id
        FROM meetings AS child
        JOIN meetings AS predecessor
          ON predecessor.id = child.follow_up_to_id
         AND predecessor.deleted_at IS NULL
        WHERE child.id = ?
          AND child.deleted_at IS NULL
        LIMIT 1
        """
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, id)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(statement, 0)
    }

    /// The earliest meeting recorded as a follow-up to `id`, if any.
    /// A predecessor may have multiple follow-ups; callers that need the whole
    /// set should use `meetingThreadIDs(containing:)`.
    public func meetingSuccessorID(of id: Int64) throws -> Int64? {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        return try meetingSuccessorID(of: id, db: db)
    }

    private func meetingSuccessorID(of id: Int64, db: OpaquePointer?) throws -> Int64? {
        try meetingSuccessorIDs(of: id, db: db).first
    }

    private func meetingSuccessorIDs(of id: Int64, db: OpaquePointer?) throws -> [Int64] {
        var statement: OpaquePointer?
        let sql = """
        SELECT child.id
        FROM meetings AS predecessor
        JOIN meetings AS child
          ON child.follow_up_to_id = predecessor.id
         AND child.deleted_at IS NULL
        WHERE predecessor.id = ?
          AND predecessor.deleted_at IS NULL
        ORDER BY child.start_time ASC, child.id ASC
        """
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, id)

        var ids: [Int64] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            ids.append(sqlite3_column_int64(statement, 0))
        }
        return ids
    }

    /// Returns the latest chronological meeting in the follow-up tree that
    /// contains `id`. A predecessor can have multiple follow-ups.
    public func latestMeetingIDInThread(of id: Int64) throws -> Int64 {
        try meetingThreadIDs(containing: id).last ?? id
    }

    /// Parent, direct child follow-ups, and chronological position for `id`.
    /// Returns nil for meetings that are not part of a follow-up thread.
    public func meetingThreadNavigation(containing id: Int64) throws -> MeetingThreadNavigation? {
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        let thread = try meetingThreadIDs(containing: id, db: db)
        guard thread.count > 1, thread.contains(id) else { return nil }
        return MeetingThreadNavigation(
            predecessorID: try meetingPredecessorID(of: id, db: db),
            successorIDs: try meetingSuccessorIDs(of: id, db: db),
            count: thread.count
        )
    }

    /// The follow-up tree containing `id`, ordered chronologically. A meeting
    /// with no links returns just itself.
    public func meetingThreadIDs(containing id: Int64) throws -> [Int64] {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        return try meetingThreadIDs(containing: id, db: db)
    }

    private func meetingThreadIDs(containing id: Int64, db: OpaquePointer?) throws -> [Int64] {
        // Walk back to the root.
        var root = id
        var visited: Set<Int64> = [id]
        while let predecessor = try meetingPredecessorID(of: root, db: db) {
            guard visited.insert(predecessor).inserted else { break }
            root = predecessor
        }

        let sql = """
        WITH RECURSIVE thread(id, start_time, path) AS (
            SELECT id, start_time, ',' || id || ','
            FROM meetings
            WHERE id = ?
              AND deleted_at IS NULL
            UNION ALL
            SELECT child.id, child.start_time, thread.path || child.id || ','
            FROM meetings AS child
            JOIN thread ON child.follow_up_to_id = thread.id
            WHERE child.deleted_at IS NULL
              AND instr(thread.path, ',' || child.id || ',') = 0
        )
        SELECT id
        FROM thread
        ORDER BY start_time ASC, id ASC
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, root)

        var thread: [Int64] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            thread.append(sqlite3_column_int64(statement, 0))
        }
        return thread
    }

    private func meetingCloudRecordName(id: Int64, db: OpaquePointer?) throws -> String? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT cloud_record_name FROM meetings WHERE id = ? LIMIT 1", -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, id)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return optionalStringColumn(statement, index: 0)
    }

    /// Median of saved English runs from Bodhan Flex Mixed dictations only.
    /// Existing dictations without a Bodhan measurement do not contribute.
    public func wordsBeforeCodeSwitch(
        fromDate: String? = nil,
        toDate: String? = nil,
        origin: RecordOriginFilter = .all,
        targetApplication: DictationTargetApplication? = nil
    ) throws -> Double? {
        try Task.checkCancellation()
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        return try wordsBeforeCodeSwitch(fromDate: fromDate, toDate: toDate,
            origin: origin, targetApplication: targetApplication, db: db)
    }

    private func wordsBeforeCodeSwitch(
        fromDate: String?, toDate: String? = nil,
        origin: RecordOriginFilter = .all,
        targetApplication: DictationTargetApplication? = nil,
        db: OpaquePointer?
    ) throws -> Double? {
        let filter = historyFilterConditions(
            alias: "d",
            dateColumn: "timestamp",
            fromDate: fromDate,
            toDate: toDate,
            origin: origin,
            targetApplication: targetApplication
        )
        let conditions = filter.conditions + ["LOWER(TRIM(COALESCE(d.source, ''))) <> 'quil'"]
        let sql = """
        SELECT m.run_lengths
        FROM dictations d
        JOIN bodhan_wbcs_measurements m
          ON m.dictation_id = d.id AND m.version = \(Self.wbcsMeasurementVersion)
        WHERE \(conditions.joined(separator: " AND ")) AND m.run_lengths IS NOT NULL
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        for (index, value) in filter.boundValues.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), (value as NSString).utf8String, -1, nil)
        }
        let decoder = JSONDecoder()
        var lengths: [Int] = []
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            try Task.checkCancellation()
            if let data = optionalDataColumn(statement, index: 0),
               let recordLengths = try? decoder.decode([Int].self, from: data),
               recordLengths.allSatisfy({ $0 > 0 }) {
                lengths += recordLengths
            }
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else { throw lastError(db) }
        try Task.checkCancellation()
        return WordsBeforeCodeSwitch.median(of: lengths)
    }

    /// Loads the optional curiosity separately from the main Insights snapshot.
    public func insightsWordsBeforeCodeSwitch(
        range: InsightsRange,
        now: Date = Date(),
        calendar: Calendar = .current
    ) throws -> Double? {
        try wordsBeforeCodeSwitch(fromDate: range.startDate(now: now, calendar: calendar).map { formatISODate($0) })
    }

    /// The per-window language chosen by Bodhan, plus optional Flex Mixed WBCS runs.
    public func bodhanWBCSMeasurement(dictationID: Int64) throws -> BodhanWBCSMeasurement? {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let sql = """
        SELECT m.language_samples, m.run_lengths
        FROM bodhan_wbcs_measurements m
        JOIN dictations d ON d.id = m.dictation_id
        WHERE m.dictation_id = ? AND m.version = \(Self.wbcsMeasurementVersion)
          AND d.deleted_at IS NULL
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, dictationID)
        guard sqlite3_step(statement) == SQLITE_ROW,
              let sampleData = optionalDataColumn(statement, index: 0),
              let samples = try? JSONDecoder().decode([BodhanLanguageSample].self, from: sampleData)
        else { return nil }
        let runs = optionalDataColumn(statement, index: 1).flatMap { try? JSONDecoder().decode([Int].self, from: $0) }
        return BodhanWBCSMeasurement(languageSamples: samples, runLengths: runs)
    }

    /// One consistent snapshot; no transcript or record identifiers leave this API's caller.
    /// Synced rows without local-only model provenance are ambiguous and excluded.
    public func localDictationWordBaseline() throws -> (lastID: Int64, words: Int) {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        var lastID: Int64 = 0
        var words = 0
        try withStatement("""
        SELECT COALESCE(MAX(id), 0), COALESCE(SUM(CASE
          WHEN source = 'dictation' AND deleted_at IS NULL
            AND (cloud_record_name IS NULL OR transcription_backend IS NOT NULL)
          THEN MAX(word_count, 0) ELSE 0 END), 0)
        FROM dictations
        """, db: db, row: {
            lastID = sqlite3_column_int64($0, 0)
            words = Int(sqlite3_column_int64($0, 1))
        })
        return (lastID, words)
    }

    public func dictationStats(
        fromDate: String? = nil,
        toDate: String? = nil,
        origin: RecordOriginFilter = .all,
        targetApplication: DictationTargetApplication? = nil
    ) throws -> DictationStats {
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        let filter = historyFilterConditions(
            alias: nil,
            dateColumn: "timestamp",
            fromDate: fromDate,
            toDate: toDate,
            origin: origin,
            targetApplication: targetApplication
        )
        let sql = """
        SELECT
            COUNT(*) AS total_sessions,
            COALESCE(SUM(word_count), 0) AS total_words,
            COALESCE(SUM(CASE WHEN duration_seconds > 0 THEN word_count ELSE 0 END), 0)
                AS timed_words,
            COALESCE(SUM(CASE WHEN duration_seconds > 0 THEN duration_seconds ELSE 0 END), 0)
                AS timed_duration_seconds
        FROM dictations
        WHERE \(filter.conditions.joined(separator: " AND "))
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        for (index, value) in filter.boundValues.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), (value as NSString).utf8String, -1, nil)
        }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            return DictationStats(totalWords: 0, totalSessions: 0, averageWordsPerSession: 0, averageWPM: 0, currentStreakDays: 0, longestStreakDays: 0)
        }

        let totalSessions = Int(sqlite3_column_int(statement, 0))
        let totalWords = Int(sqlite3_column_int(statement, 1))
        let timedWords = Int(sqlite3_column_int(statement, 2))
        let timedDuration = sqlite3_column_double(statement, 3)
        let streaks = try dictationStreaks(
            fromDate: fromDate,
            toDate: toDate,
            origin: origin,
            targetApplication: targetApplication,
            db: db
        )
        return DictationStats(
            totalWords: totalWords,
            totalSessions: totalSessions,
            averageWordsPerSession: totalSessions > 0 ? Double(totalWords) / Double(totalSessions) : 0,
            averageWPM: timedDuration > 0 ? Double(timedWords) / (timedDuration / 60.0) : 0,
            currentStreakDays: streaks.current,
            longestStreakDays: streaks.longest
        )
    }

    public func meetingStats() throws -> MeetingStats {
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        let sql = """
        SELECT
            COUNT(*) AS total_meetings,
            COALESCE(SUM(word_count), 0) AS total_words,
            COALESCE(SUM(CASE WHEN duration_seconds > 0 THEN word_count ELSE 0 END), 0)
                AS timed_words,
            COALESCE(SUM(CASE WHEN duration_seconds > 0 THEN duration_seconds ELSE 0 END), 0)
                AS timed_duration_seconds
        FROM meetings
        WHERE deleted_at IS NULL AND meeting_status IN (?, ?)
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (MeetingStatus.completed.rawValue as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 2, (MeetingStatus.noteOnly.rawValue as NSString).utf8String, -1, nil)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            return MeetingStats(totalWords: 0, totalMeetings: 0, averageWPM: 0)
        }

        let totalMeetings = Int(sqlite3_column_int(statement, 0))
        let totalWords = Int(sqlite3_column_int(statement, 1))
        let timedWords = Int(sqlite3_column_int(statement, 2))
        let timedDuration = sqlite3_column_double(statement, 3)
        return MeetingStats(
            totalWords: totalWords,
            totalMeetings: totalMeetings,
            averageWPM: timedDuration > 0 ? Double(timedWords) / (timedDuration / 60.0) : 0
        )
    }

    public func insightsSnapshot(
        range: InsightsRange,
        now: Date = Date(),
        calendar: Calendar = .current
    ) throws -> InsightsSnapshot {
        try insightsSnapshot(
            range: range,
            now: now,
            calendar: calendar,
            afterLifetimeRead: {}
        )
    }

    func insightsSnapshot(
        range: InsightsRange,
        now: Date,
        calendar: Calendar,
        afterLifetimeRead: () throws -> Void
    ) throws -> InsightsSnapshot {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try reconcileInsightsCache(db: db, calendar: calendar)

        let startDate = range.startDate(now: now, calendar: calendar)
        let startDay = startDate.map { cacheDay($0, calendar: calendar) }
        try exec("BEGIN TRANSACTION", db: db)
        do {
            let lifetime = try cachedInsightsTotals(db: db, sinceDay: nil)
            try afterLifetimeRead()
            let selected = try cachedInsightsTotals(db: db, sinceDay: startDay)
            let cachedDays = try cachedDailyActivity(db: db, sinceDay: startDay, calendar: calendar)
            let today = calendar.startOfDay(for: now)
            let firstDay = startDate.map { calendar.startOfDay(for: $0) }
                ?? cachedDays.keys.min()
                ?? today
            var activity: [InsightsDailyActivity] = []
            var cursor = min(firstDay, today)
            while cursor <= today {
                let value = cachedDays[cursor, default: (0, 0, 0)]
                activity.append(InsightsDailyActivity(date: cursor, words: value.words, meetings: value.meetings, meetingWords: value.meetingWords))
                guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
                cursor = next
            }

            let streaks = try dictationStreaks(
                fromDate: nil,
                toDate: nil,
                origin: .all,
                targetApplication: nil,
                db: db
            )
            let snapshot = InsightsSnapshot(
                range: range,
                generatedAt: now,
                lifetime: lifetime,
                selected: selected,
                dailyActivity: activity,
                currentStreakDays: streaks.current,
                longestStreakDays: streaks.longest,
                activeDaysInRange: activity.filter { $0.words > 0 || $0.meetings > 0 }.count,
                dictationWords: try cachedTopWords(db: db, sinceDay: startDay, meeting: false),
                meetingWords: try cachedTopWords(db: db, sinceDay: startDay, meeting: true),
                modelUsage: try insightsUsage(db: db, sinceDay: startDay, byModel: true),
                appUsage: try insightsUsage(db: db, sinceDay: startDay, byModel: false),
                autoType: try insightsAutoType(db: db, since: startDate, now: now)
            )
            try exec("COMMIT", db: db)
            return snapshot
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private struct InsightsCacheSource {
        let kind: String
        let id: Int64
        let updatedAt: Double
        let date: Date
        let wordCount: Int
        let duration: Double
        let deleted: Bool
        let eligible: Bool
    }

    private static let insightsCacheBatchSize = 64

    private func reconcileInsightsCache(db: OpaquePointer?, calendar: Calendar) throws {
        let signature = "3|\(calendar.timeZone.identifier)"
        if try insightsCacheMeta("signature", db: db) != signature {
            try resetInsightsCache(signature: signature, db: db)
        }

        while true {
            let stale = try staleInsightsCacheKeys(db: db, limit: Self.insightsCacheBatchSize)
            guard !stale.isEmpty else { break }
            for (kind, id) in stale {
                if Task.isCancelled { throw CancellationError() }
                try withInsightsWriteTransaction(db: db) {
                    try removeCachedInsightsRecord(kind: kind, id: id, db: db)
                }
            }
        }

        while true {
            let changed = try changedInsightsSources(db: db, limit: Self.insightsCacheBatchSize)
            guard !changed.isEmpty else { break }
            for source in changed {
                if Task.isCancelled { throw CancellationError() }
                var counts: [String: Int] = [:]
                if !source.deleted, source.eligible {
                    guard let text = try insightsSourceText(source, db: db) else { continue }
                    if source.kind == "meeting" {
                        InsightsWordAnalyzer.accumulateMeetingTranscript(text, into: &counts)
                    } else {
                        InsightsWordAnalyzer.accumulate(text, into: &counts)
                    }
                }
                try applyInsightsSource(source, counts: counts, calendar: calendar, db: db)
            }
        }

        try withInsightsWriteTransaction(db: db) {
            try exec("""
            DELETE FROM insights_daily_cache
              WHERE dictation_words = 0 AND dictation_sessions = 0 AND meeting_words = 0 AND meetings = 0;
            DELETE FROM insights_daily_tokens WHERE dictation_count = 0 AND meeting_count = 0;
            DELETE FROM insights_token_totals WHERE dictation_count = 0 AND meeting_count = 0;
            """, db: db)
        }
    }

    private func resetInsightsCache(signature: String, db: OpaquePointer?) throws {
        try withInsightsWriteTransaction(db: db) {
            try exec("""
            DELETE FROM insights_record_cache;
            DELETE FROM insights_daily_cache;
            DELETE FROM insights_daily_tokens;
            DELETE FROM insights_token_totals;
            DELETE FROM insights_tokens;
            """, db: db)
            let sql = """
            INSERT INTO insights_cache_meta(key, value) VALUES('signature', ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value
            """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, (signature as NSString).utf8String, -1, nil)
            guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else { throw lastError(db) }
        }
    }

    private func changedInsightsSources(db: OpaquePointer?, limit: Int) throws -> [InsightsCacheSource] {
        let sql = """
        SELECT kind, record_id, source_updated_at, activity_date, word_count,
               duration_seconds, deleted, eligible
        FROM (
            SELECT 'dictation' AS kind, d.id AS record_id, d.updated_at AS source_updated_at,
                   d.timestamp AS activity_date, d.word_count AS word_count,
                   COALESCE(d.duration_seconds, 0) AS duration_seconds,
                   d.deleted_at IS NOT NULL AS deleted, 1 AS eligible
            FROM dictations d
            LEFT JOIN insights_record_cache c ON c.kind = 'dictation' AND c.record_id = d.id
            WHERE c.record_id IS NULL OR c.source_updated_at != d.updated_at
            UNION ALL
            SELECT 'meeting', m.id, m.updated_at, m.start_time, m.word_count,
                   COALESCE(m.duration_seconds, 0), m.deleted_at IS NOT NULL,
                   m.meeting_status IN ('completed', 'note_only')
            FROM meetings m
            LEFT JOIN insights_record_cache c ON c.kind = 'meeting' AND c.record_id = m.id
            WHERE c.record_id IS NULL OR c.source_updated_at != m.updated_at
        )
        ORDER BY kind, record_id
        LIMIT ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(limit))
        var rows: [InsightsCacheSource] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let parsedDate = parseISODate(stringColumn(statement, index: 3))
            rows.append(InsightsCacheSource(
                kind: stringColumn(statement, index: 0), id: sqlite3_column_int64(statement, 1),
                updatedAt: sqlite3_column_double(statement, 2),
                date: parsedDate ?? Date(timeIntervalSince1970: 0),
                wordCount: Int(sqlite3_column_int64(statement, 4)), duration: sqlite3_column_double(statement, 5),
                deleted: sqlite3_column_int(statement, 6) != 0,
                eligible: parsedDate != nil && sqlite3_column_int(statement, 7) != 0
            ))
        }
        return rows
    }

    private func insightsSourceText(_ source: InsightsCacheSource, db: OpaquePointer?) throws -> String? {
        if source.kind == "meeting" {
            let sql = """
            SELECT CASE WHEN meeting_status = 'note_only' THEN COALESCE(manual_notes, '') ELSE COALESCE(raw_transcript, '') END
            FROM meetings WHERE id = ? AND updated_at = ?
            """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, source.id)
            sqlite3_bind_double(statement, 2, source.updatedAt)
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return stringColumn(statement, index: 0)
        }

        let sql = """
        SELECT COALESCE(d.source, ''), COALESCE(d.raw_text, ''), t.trace_json
        FROM dictations d
        LEFT JOIN computer_use_traces t ON t.dictation_id = d.id
        WHERE d.id = ? AND d.updated_at = ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, source.id)
        sqlite3_bind_double(statement, 2, source.updatedAt)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }

        let dictationSource = stringColumn(statement, index: 0)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard dictationSource == "quil" else {
            return stringColumn(statement, index: 1)
        }
        guard let traceJSON = optionalStringColumn(statement, index: 2),
              let data = traceJSON.data(using: .utf8),
              let events = try? JSONDecoder().decode([ComputerUseTraceEvent].self, from: data) else {
            return ""
        }
        return events.first(where: { $0.kind == "quil_instruction" })?.body ?? ""
    }

    @discardableResult
    private func applyInsightsSource(
        _ source: InsightsCacheSource,
        counts: [String: Int],
        calendar: Calendar,
        db: OpaquePointer?
    ) throws -> Bool {
        try withInsightsWriteTransaction(db: db) {
            guard try insightsSourceIsCurrent(source, db: db) else { return false }
            try removeCachedInsightsRecord(kind: source.kind, id: source.id, db: db)
            let day = cacheDay(source.date, calendar: calendar)
            guard !source.deleted, source.eligible else {
                try markInsightsSourceProcessed(source, day: day, db: db)
                return true
            }
            var pairs: [InsightsContributionCodec.Pair] = []
            pairs.reserveCapacity(counts.count)
            for (token, count) in counts {
                pairs.append(.init(tokenID: try internInsightsToken(token, db: db), count: count))
            }
            try addCachedInsightsRecord(source, day: day, pairs: pairs, db: db)
            return true
        }
    }

    private func insightsSourceIsCurrent(_ source: InsightsCacheSource, db: OpaquePointer?) throws -> Bool {
        let table = source.kind == "meeting" ? "meetings" : "dictations"
        let sql = "SELECT 1 FROM \(table) WHERE id = ? AND updated_at = ? LIMIT 1"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, source.id)
        sqlite3_bind_double(statement, 2, source.updatedAt)
        return sqlite3_step(statement) == SQLITE_ROW
    }

    private func staleInsightsCacheKeys(db: OpaquePointer?, limit: Int) throws -> [(String, Int64)] {
        let sql = """
        SELECT kind, record_id FROM insights_record_cache c
        WHERE (kind = 'dictation' AND NOT EXISTS (SELECT 1 FROM dictations d WHERE d.id = c.record_id))
           OR (kind = 'meeting' AND NOT EXISTS (SELECT 1 FROM meetings m WHERE m.id = c.record_id))
        ORDER BY kind, record_id
        LIMIT ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(limit))
        var keys: [(String, Int64)] = []
        while sqlite3_step(statement) == SQLITE_ROW { keys.append((stringColumn(statement, index: 0), sqlite3_column_int64(statement, 1))) }
        return keys
    }

    private func withInsightsWriteTransaction<T>(db: OpaquePointer?, _ work: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE", db: db)
        do {
            let result = try work()
            try exec("COMMIT", db: db)
            return result
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private func addCachedInsightsRecord(_ source: InsightsCacheSource, day: String, pairs: [InsightsContributionCodec.Pair], db: OpaquePointer?) throws {
        let isMeeting = source.kind == "meeting"
        try adjustInsightsDaily(day: day, dictationWords: isMeeting ? 0 : source.wordCount,
            dictationSessions: isMeeting ? 0 : 1, meetingWords: isMeeting ? source.wordCount : 0,
            meetings: isMeeting ? 1 : 0, duration: source.duration, db: db)
        for pair in pairs { try adjustInsightsToken(day: day, pair: pair, meeting: isMeeting, multiplier: 1, db: db) }
        let sql = """
        INSERT INTO insights_record_cache
          (kind, record_id, source_updated_at, activity_day, word_count, duration_seconds,
           dictation_sessions, meeting_words, meetings, token_blob)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (source.kind as NSString).utf8String, -1, nil)
        sqlite3_bind_int64(statement, 2, source.id); sqlite3_bind_double(statement, 3, source.updatedAt)
        sqlite3_bind_text(statement, 4, (day as NSString).utf8String, -1, nil)
        sqlite3_bind_int64(statement, 5, Int64(isMeeting ? 0 : source.wordCount)); sqlite3_bind_double(statement, 6, source.duration)
        sqlite3_bind_int(statement, 7, isMeeting ? 0 : 1); sqlite3_bind_int64(statement, 8, Int64(isMeeting ? source.wordCount : 0))
        sqlite3_bind_int(statement, 9, isMeeting ? 1 : 0)
        let blob = InsightsContributionCodec.encode(pairs)
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = blob.withUnsafeBytes { sqlite3_bind_blob(statement, 10, $0.baseAddress, Int32(blob.count), transient) }
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else { throw lastError(db) }
    }

    /// Records the source revision even when it contributes no analytics. This keeps
    /// deleted and unfinished rows out of subsequent delta scans until they change.
    private func markInsightsSourceProcessed(_ source: InsightsCacheSource, day: String, db: OpaquePointer?) throws {
        let sql = """
        INSERT INTO insights_record_cache
          (kind, record_id, source_updated_at, activity_day, word_count, duration_seconds,
           dictation_sessions, meeting_words, meetings, token_blob)
        VALUES (?, ?, ?, ?, 0, 0, 0, 0, 0, ?)
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (source.kind as NSString).utf8String, -1, nil)
        sqlite3_bind_int64(statement, 2, source.id)
        sqlite3_bind_double(statement, 3, source.updatedAt)
        sqlite3_bind_text(statement, 4, (day as NSString).utf8String, -1, nil)
        let blob = InsightsContributionCodec.encode([])
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = blob.withUnsafeBytes { sqlite3_bind_blob(statement, 5, $0.baseAddress, Int32(blob.count), transient) }
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else { throw lastError(db) }
    }

    private func removeCachedInsightsRecord(kind: String, id: Int64, db: OpaquePointer?) throws {
        let sql = "SELECT activity_day, word_count, duration_seconds, dictation_sessions, meeting_words, meetings, token_blob FROM insights_record_cache WHERE kind = ? AND record_id = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        sqlite3_bind_text(statement, 1, (kind as NSString).utf8String, -1, nil); sqlite3_bind_int64(statement, 2, id)
        guard sqlite3_step(statement) == SQLITE_ROW else { sqlite3_finalize(statement); return }
        let day = stringColumn(statement, index: 0), words = Int(sqlite3_column_int64(statement, 1))
        let duration = sqlite3_column_double(statement, 2), sessions = Int(sqlite3_column_int(statement, 3))
        let meetingWords = Int(sqlite3_column_int64(statement, 4)), meetings = Int(sqlite3_column_int(statement, 5))
        let bytes = sqlite3_column_blob(statement, 6), count = Int(sqlite3_column_bytes(statement, 6))
        let blob = bytes.map { Data(bytes: $0, count: count) } ?? Data()
        sqlite3_finalize(statement)
        do {
            try adjustInsightsDaily(day: day, dictationWords: -words, dictationSessions: -sessions,
                meetingWords: -meetingWords, meetings: -meetings, duration: -duration, db: db)
        } catch {
            throw NSError(domain: "MuesliInsightsCache", code: 3, userInfo: [NSLocalizedDescriptionKey: "Subtracting daily contribution: \(error.localizedDescription)"])
        }
        for pair in InsightsContributionCodec.decode(blob) {
            do {
                try adjustInsightsToken(day: day, pair: pair, meeting: kind == "meeting", multiplier: -1, db: db)
            } catch {
                throw NSError(domain: "MuesliInsightsCache", code: 4, userInfo: [NSLocalizedDescriptionKey: "Subtracting token \(pair.tokenID): \(error.localizedDescription)"])
            }
        }
        var delete: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM insights_record_cache WHERE kind = ? AND record_id = ?", -1, &delete, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(delete) }
        sqlite3_bind_text(delete, 1, (kind as NSString).utf8String, -1, nil); sqlite3_bind_int64(delete, 2, id)
        guard try GlobalSearchIndex.stepSourceWrite(delete) == SQLITE_DONE else { throw lastError(db) }
    }

    private func adjustInsightsDaily(day: String, dictationWords: Int, dictationSessions: Int, meetingWords: Int, meetings: Int, duration: Double, db: OpaquePointer?) throws {
        let sql = """
        INSERT INTO insights_daily_cache(day, dictation_words, dictation_sessions, meeting_words, meetings, duration_seconds)
        VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(day) DO UPDATE SET dictation_words=dictation_words+excluded.dictation_words,
          dictation_sessions=dictation_sessions+excluded.dictation_sessions, meeting_words=meeting_words+excluded.meeting_words,
          meetings=meetings+excluded.meetings, duration_seconds=duration_seconds+excluded.duration_seconds
        """
        var s: OpaquePointer?; guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK else { throw lastError(db) }; defer { sqlite3_finalize(s) }
        sqlite3_bind_text(s, 1, (day as NSString).utf8String, -1, nil); sqlite3_bind_int64(s, 2, Int64(dictationWords))
        sqlite3_bind_int(s, 3, Int32(dictationSessions)); sqlite3_bind_int64(s, 4, Int64(meetingWords)); sqlite3_bind_int(s, 5, Int32(meetings)); sqlite3_bind_double(s, 6, duration)
        guard try GlobalSearchIndex.stepSourceWrite(s) == SQLITE_DONE else { throw lastError(db) }
    }

    private func adjustInsightsToken(day: String, pair: InsightsContributionCodec.Pair, meeting: Bool, multiplier: Int, db: OpaquePointer?) throws {
        let dictation = meeting ? 0 : pair.count * multiplier, meetingCount = meeting ? pair.count * multiplier : 0
        for sql in [
            "INSERT INTO insights_token_totals(token_id,dictation_count,meeting_count) VALUES(?,?,?) ON CONFLICT(token_id) DO UPDATE SET dictation_count=dictation_count+excluded.dictation_count, meeting_count=meeting_count+excluded.meeting_count",
            "INSERT INTO insights_daily_tokens(day,token_id,dictation_count,meeting_count) VALUES(?,?,?,?) ON CONFLICT(day,token_id) DO UPDATE SET dictation_count=dictation_count+excluded.dictation_count, meeting_count=meeting_count+excluded.meeting_count"
        ] {
            var s: OpaquePointer?; guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK else { throw lastError(db) }; defer { sqlite3_finalize(s) }
            var index: Int32 = 1
            if sql.contains("daily_tokens") { sqlite3_bind_text(s, index, (day as NSString).utf8String, -1, nil); index += 1 }
            sqlite3_bind_int64(s, index, pair.tokenID); sqlite3_bind_int(s, index + 1, Int32(dictation)); sqlite3_bind_int(s, index + 2, Int32(meetingCount))
            guard try GlobalSearchIndex.stepSourceWrite(s) == SQLITE_DONE else { throw lastError(db) }
        }
    }

    private func internInsightsToken(_ token: String, db: OpaquePointer?) throws -> Int64 {
        var insert: OpaquePointer?; guard sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO insights_tokens(token) VALUES(?)", -1, &insert, nil) == SQLITE_OK else { throw lastError(db) }
        sqlite3_bind_text(insert, 1, (token as NSString).utf8String, -1, nil); guard try GlobalSearchIndex.stepSourceWrite(insert) == SQLITE_DONE else { sqlite3_finalize(insert); throw lastError(db) }; sqlite3_finalize(insert)
        var select: OpaquePointer?; guard sqlite3_prepare_v2(db, "SELECT id FROM insights_tokens WHERE token=?", -1, &select, nil) == SQLITE_OK else { throw lastError(db) }; defer { sqlite3_finalize(select) }
        sqlite3_bind_text(select, 1, (token as NSString).utf8String, -1, nil); guard sqlite3_step(select) == SQLITE_ROW else { throw lastError(db) }
        return sqlite3_column_int64(select, 0)
    }

    private func insightsCacheMeta(_ key: String, db: OpaquePointer?) throws -> String? {
        var s: OpaquePointer?; guard sqlite3_prepare_v2(db, "SELECT value FROM insights_cache_meta WHERE key=?", -1, &s, nil) == SQLITE_OK else { throw lastError(db) }; defer { sqlite3_finalize(s) }
        sqlite3_bind_text(s, 1, (key as NSString).utf8String, -1, nil); return sqlite3_step(s) == SQLITE_ROW ? stringColumn(s, index: 0) : nil
    }

    private func cacheDay(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    private func cachedInsightsTotals(db: OpaquePointer?, sinceDay: String?) throws -> InsightsTotals {
        let sql = """
        WITH selected_day(value) AS (VALUES (?)),
        daily AS (
            SELECT dictation_words, dictation_sessions, meeting_words, meetings
            FROM insights_daily_cache
            WHERE (SELECT value FROM selected_day) IS NULL
               OR day >= (SELECT value FROM selected_day)
        ),
        timed AS (
            SELECT word_count AS words, duration_seconds
            FROM insights_record_cache
            WHERE kind = 'dictation' AND duration_seconds > 0
              AND ((SELECT value FROM selected_day) IS NULL
                   OR activity_day >= (SELECT value FROM selected_day))
        )
        SELECT
          (SELECT COALESCE(SUM(dictation_words), 0) FROM daily),
          (SELECT COALESCE(SUM(dictation_sessions), 0) FROM daily),
          (SELECT COALESCE(SUM(meeting_words), 0) FROM daily),
          (SELECT COALESCE(SUM(meetings), 0) FROM daily),
          (SELECT COALESCE(SUM(words), 0) FROM timed),
          (SELECT COALESCE(SUM(duration_seconds), 0) FROM timed)
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        bindOptionalText(sinceDay, at: 1, statement: statement)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            return InsightsTotals(dictationWords: 0, dictationSessions: 0, meetingWords: 0, meetings: 0, averageWPM: 0)
        }
        let dictationWords = Int(sqlite3_column_int64(statement, 0))
        let dictationSessions = Int(sqlite3_column_int64(statement, 1))
        let meetingWords = Int(sqlite3_column_int64(statement, 2))
        let meetings = Int(sqlite3_column_int64(statement, 3))
        let timedWords = Int(sqlite3_column_int64(statement, 4))
        let timedDuration = sqlite3_column_double(statement, 5)
        return InsightsTotals(
            dictationWords: dictationWords,
            dictationSessions: dictationSessions,
            meetingWords: meetingWords,
            meetings: meetings,
            averageWPM: timedDuration > 0 ? Double(timedWords) / (timedDuration / 60) : 0
        )
    }

    private func cachedDailyActivity(db: OpaquePointer?, sinceDay: String?, calendar: Calendar) throws -> [Date: (words: Int, meetings: Int, meetingWords: Int)] {
        var s: OpaquePointer?; guard sqlite3_prepare_v2(db, "SELECT day,dictation_words+meeting_words,meetings,meeting_words FROM insights_daily_cache WHERE (? IS NULL OR day>=?) ORDER BY day", -1, &s, nil) == SQLITE_OK else { throw lastError(db) }; defer { sqlite3_finalize(s) }
        bindOptionalText(sinceDay, at: 1, statement: s); bindOptionalText(sinceDay, at: 2, statement: s)
        var result: [Date: (Int, Int, Int)] = [:]
        while sqlite3_step(s) == SQLITE_ROW {
            let parts = stringColumn(s, index: 0).split(separator: "-").compactMap { Int($0) }
            if parts.count == 3, let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) {
                result[calendar.startOfDay(for: date)] = (Int(sqlite3_column_int64(s, 1)), Int(sqlite3_column_int64(s, 2)), Int(sqlite3_column_int64(s, 3)))
            }
        }
        return result
    }

    /// Reads attribution in the same SQLite snapshot as the cached totals. Old and
    /// remotely synced records remain explicitly unattributed; never infer a model.
    private func insightsUsage(db: OpaquePointer?, sinceDay: String?, byModel: Bool) throws -> [InsightsUsage] {
        let key = byModel
            ? "CASE WHEN NULLIF(TRIM(d.transcription_model), '') IS NULL THEN 'unknown' ELSE COALESCE(d.transcription_backend, '') || ':' || d.transcription_model || CASE WHEN NULLIF(d.transcription_endpoint, '') IS NULL THEN '' ELSE ':' || d.transcription_endpoint END END"
            : "CASE WHEN NULLIF(TRIM(d.target_app_bundle_id), '') IS NOT NULL THEN 'bundle:' || TRIM(d.target_app_bundle_id) WHEN NULLIF(TRIM(d.target_app_name), '') IS NOT NULL THEN 'name:' || LOWER(TRIM(d.target_app_name)) ELSE 'unknown' END"
        let name = byModel
            ? "COALESCE(NULLIF(TRIM(d.transcription_model_name), ''), NULLIF(TRIM(d.transcription_model), ''), 'Not recorded')"
            : "COALESCE(NULLIF(TRIM(d.target_app_name), ''), NULLIF(TRIM(d.target_app_bundle_id), ''), 'No destination recorded')"
        let sql = """
        SELECT \(key) AS usage_id, MAX(\(name)), COUNT(*), SUM(c.word_count),
               \(byModel ? "MAX(d.transcription_backend), MAX(d.transcription_endpoint)" : "NULL, NULL")
        FROM insights_record_cache c JOIN dictations d ON d.id = c.record_id
        WHERE c.kind = 'dictation' AND c.dictation_sessions > 0 AND d.deleted_at IS NULL
          AND LOWER(TRIM(COALESCE(d.source, ''))) NOT IN ('quil', 'cua')
          AND (? IS NULL OR c.activity_day >= ?)
        GROUP BY usage_id ORDER BY COUNT(*) DESC, SUM(c.word_count) DESC, usage_id ASC
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        bindOptionalText(sinceDay, at: 1, statement: statement)
        bindOptionalText(sinceDay, at: 2, statement: statement)
        var result: [InsightsUsage] = []
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            result.append(InsightsUsage(id: stringColumn(statement, index: 0),
                name: stringColumn(statement, index: 1),
                sessions: Int(sqlite3_column_int64(statement, 2)), words: Int(sqlite3_column_int64(statement, 3)),
                backend: optionalStringColumn(statement, index: 4), endpoint: optionalStringColumn(statement, index: 5)))
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else { throw lastError(db) }
        return result
    }

    private func insightsAutoType(db: OpaquePointer?, since start: Date?, now: Date) throws -> InsightsAutoTypeTotals? {
        // Untaken suggestions are pruned by age and by count, so the rate only counts the span
        // whose untaken history is complete.
        var rateStart = now.addingTimeInterval(-Self.autoTypeUnacceptedRetention)
        if let start { rateStart = max(rateStart, start) }
        try withStatement("""
        SELECT MIN(timestamp) FROM cotypist_suggestions WHERE accepted_text = ''
        HAVING COUNT(*) >= ?
        """, db: db, bind: { sqlite3_bind_int($0, 1, Int32(Self.autoTypeUnacceptedLimit)) }, row: {
            if let oldest = self.optionalStringColumn($0, index: 0).flatMap(self.parseISODate) { rateStart = max(rateStart, oldest) }
        })
        var totals: InsightsAutoTypeTotals?
        try withStatement("""
        SELECT COALESCE(SUM(CASE WHEN accepted_text <> '' AND timestamp >= ?1 THEN words_accepted END), 0),
               COUNT(CASE WHEN accepted_text <> '' AND timestamp >= ?1 THEN 1 END),
               COUNT(CASE WHEN accepted_text <> '' AND timestamp >= ?2 THEN 1 END),
               COUNT(CASE WHEN timestamp >= ?2 THEN 1 END)
        FROM cotypist_suggestions
        """, db: db, bind: {
            bindAutoTypeText(start.map(formatISODate) ?? "", at: 1, statement: $0)
            bindAutoTypeText(formatISODate(rateStart), at: 2, statement: $0)
        }, row: {
            let accepted = Int(sqlite3_column_int64($0, 1))
            guard accepted > 0 else { return }
            let shownForRate = Int(sqlite3_column_int64($0, 3))
            totals = InsightsAutoTypeTotals(
                wordsAccepted: Int(sqlite3_column_int64($0, 0)),
                suggestionsAccepted: accepted,
                acceptanceRate: shownForRate > 0 ? Double(sqlite3_column_int64($0, 2)) / Double(shownForRate) : nil,
                rateDays: Int((now.timeIntervalSince(rateStart) / 86_400).rounded()))
        })
        return totals
    }

    private func cachedTopWords(db: OpaquePointer?, sinceDay: String?, meeting: Bool) throws -> [InsightsWordFrequency] {
        let column = meeting ? "meeting_count" : "dictation_count"
        let sql = "SELECT t.token,SUM(d.\(column)) total FROM insights_daily_tokens d JOIN insights_tokens t ON t.id=d.token_id WHERE (? IS NULL OR d.day>=?) GROUP BY d.token_id HAVING total>0 ORDER BY total DESC,t.token ASC LIMIT 48"
        var s: OpaquePointer?; guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK else { throw lastError(db) }; defer { sqlite3_finalize(s) }
        bindOptionalText(sinceDay, at: 1, statement: s); bindOptionalText(sinceDay, at: 2, statement: s)
        var words: [InsightsWordFrequency] = []
        while sqlite3_step(s) == SQLITE_ROW { words.append(.init(word: stringColumn(s, index: 0), count: Int(sqlite3_column_int64(s, 1)))) }
        return words
    }

    public func deleteDictation(id: Int64) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try deleteComputerUseTrace(dictationID: id, db: db)
        let sql = """
        UPDATE dictations
        SET raw_text = '',
            app_context = '',
            word_count = 0,
            duration_seconds = 0,
            deleted_at = ?,
            updated_at = ?,
            sync_dirty = 1
        WHERE id = ? AND deleted_at IS NULL
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        let now = Date().timeIntervalSince1970
        sqlite3_bind_double(statement, 1, now)
        sqlite3_bind_double(statement, 2, now)
        sqlite3_bind_int64(statement, 3, id)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
        guard sqlite3_changes(db) > 0 else {
            throw DictationStoreError.dictationNotFound(id: id)
        }
        try removeOrphanedRecordings(db: db)
    }

    public func deleteMeeting(id: Int64) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE", db: db)

        do {
            try deleteResumeSnapshot(meetingID: id, db: db)
            try deleteLiveTranscriptCheckpoints(meetingID: id, db: db)
            try deleteMeetingParticipants(meetingID: id, db: db)
            try deleteMeetingSpeakerAttributions(meetingID: id, db: db)
            let sql = """
            UPDATE meetings
            SET title = 'Deleted Meeting',
                raw_transcript = '',
                transcription_model_name = NULL,
                formatted_notes = NULL,
                previous_notes = NULL,
                manual_notes = '',
                mic_audio_path = NULL,
                system_audio_path = NULL,
                saved_recording_path = NULL,
                follow_up_to_id = NULL,
                follow_up_to_record_name = NULL,
                visual_context = NULL,
                word_count = 0,
                duration_seconds = 0,
                deleted_at = ?,
                updated_at = ?,
                sync_dirty = 1
            WHERE id = ? AND deleted_at IS NULL
            """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw lastError(db)
            }
            defer { sqlite3_finalize(statement) }
            let now = Date().timeIntervalSince1970
            sqlite3_bind_double(statement, 1, now)
            sqlite3_bind_double(statement, 2, now)
            sqlite3_bind_int64(statement, 3, id)
            guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
                throw lastError(db)
            }
            guard sqlite3_changes(db) > 0 else {
                throw DictationStoreError.meetingNotFound(id: id)
            }
            try detachFollowUpSuccessors(of: id, db: db)
            try exec("COMMIT", db: db)
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    public func clearDictations() throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("DELETE FROM computer_use_traces", db: db)
        try exec(
            """
            UPDATE dictations
            SET raw_text = '',
                app_context = '',
                word_count = 0,
                duration_seconds = 0,
                deleted_at = strftime('%s','now'),
                updated_at = strftime('%s','now'),
                sync_dirty = 1
            WHERE deleted_at IS NULL
            """,
            db: db
        )
        try removeOrphanedRecordings(db: db)
    }

    /// Marks computer use traces left in "running" state as interrupted. This
    /// app is the only writer of trace rows, so a row still marked running
    /// after the owning process died is stale by definition: the task that
    /// was writing it can no longer finish. Returns how many rows changed.
    @discardableResult
    public func markRunningComputerUseTracesInterrupted(
        message: String = "The run was interrupted when the app stopped."
    ) throws -> Int {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let sql = """
        UPDATE computer_use_traces
        SET final_status = 'interrupted', final_message = ?
        WHERE final_status = 'running'
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (message as NSString).utf8String, -1, nil)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
        return Int(sqlite3_changes(db))
    }

    public func insertComputerUseTrace(
        dictationID: Int64,
        finalStatus: String,
        finalMessage: String,
        events: [ComputerUseTraceEvent]
    ) throws {
        try ContentPrivacy.shared.beginWrite()
        defer { ContentPrivacy.shared.endWrite() }

        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try insertComputerUseTrace(
            dictationID: dictationID,
            finalStatus: finalStatus,
            finalMessage: finalMessage,
            events: events,
            db: db
        )
    }

    private func insertComputerUseTrace(
        dictationID: Int64,
        finalStatus: String,
        finalMessage: String,
        events: [ComputerUseTraceEvent],
        db: OpaquePointer?
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(events)
        let traceJSON = String(data: data, encoding: .utf8) ?? "[]"

        var existenceCheck: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "SELECT 1 FROM dictations WHERE id = ? AND deleted_at IS NULL LIMIT 1",
            -1,
            &existenceCheck,
            nil
        ) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(existenceCheck) }
        sqlite3_bind_int64(existenceCheck, 1, dictationID)
        guard sqlite3_step(existenceCheck) == SQLITE_ROW else {
            throw DictationStoreError.dictationNotFound(id: dictationID)
        }

        let sql = """
        INSERT OR REPLACE INTO computer_use_traces
        (dictation_id, final_status, final_message, trace_json)
        VALUES (?, ?, ?, ?)
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, dictationID)
        sqlite3_bind_text(statement, 2, (finalStatus as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 3, (finalMessage as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 4, (traceJSON as NSString).utf8String, -1, nil)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    public func clearMeetings() throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE", db: db)
        defer { _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        try MeetingChatSQL.clear(db: db)
        try exec("DELETE FROM meeting_resume_snapshots", db: db)
        try exec("DELETE FROM meeting_transcript_checkpoints", db: db)
        try exec("DELETE FROM meeting_participant_suggestions", db: db)
        try exec("DELETE FROM meeting_speaker_attributions", db: db)
        try exec("DELETE FROM meeting_participants", db: db)
        try exec("DELETE FROM meeting_people_merge_participants", db: db)
        try exec("DELETE FROM meeting_people_merge_emails", db: db)
        try exec("DELETE FROM meeting_people_merge_identifiers", db: db)
        try exec("DELETE FROM meeting_people_merges", db: db)
        try exec("DELETE FROM meeting_person_emails", db: db)
        try exec("DELETE FROM meeting_person_identifiers", db: db)
        try exec("DELETE FROM meeting_people", db: db)
        try exec(
            """
            UPDATE meetings
            SET title = 'Deleted Meeting',
                raw_transcript = '',
                transcription_model_name = NULL,
                formatted_notes = NULL,
                previous_notes = NULL,
                manual_notes = '',
                mic_audio_path = NULL,
                system_audio_path = NULL,
                saved_recording_path = NULL,
                visual_context = NULL,
                word_count = 0,
                duration_seconds = 0,
                deleted_at = strftime('%s','now'),
                updated_at = strftime('%s','now'),
                sync_dirty = 1
            WHERE deleted_at IS NULL
            """,
            db: db
        )
        try exec("COMMIT", db: db)
    }

    public func updateMeeting(id: Int64, title: String, formattedNotes: String) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let sql = "UPDATE meetings SET title = ?, formatted_notes = ?, updated_at = ?, sync_dirty = 1 WHERE id = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (title as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 2, (formattedNotes as NSString).utf8String, -1, nil)
        sqlite3_bind_double(statement, 3, Date().timeIntervalSince1970)
        sqlite3_bind_int64(statement, 4, id)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    public func updateMeetingNotes(id: Int64, formattedNotes: String) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let sql = "UPDATE meetings SET formatted_notes = ?, updated_at = ?, sync_dirty = 1 WHERE id = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (formattedNotes as NSString).utf8String, -1, nil)
        sqlite3_bind_double(statement, 2, Date().timeIntervalSince1970)
        sqlite3_bind_int64(statement, 3, id)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    public func updateMeetingTranscript(id: Int64, rawTranscript: String) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let manualNotes = try manualNotesForMeeting(id: id, db: db)
        let wordCount = Self.countWords(in: rawTranscript) + Self.countWords(in: manualNotes)
        let sql = "UPDATE meetings SET raw_transcript = ?, word_count = ?, updated_at = ?, sync_dirty = 1 WHERE id = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (rawTranscript as NSString).utf8String, -1, nil)
        sqlite3_bind_int(statement, 2, Int32(wordCount))
        sqlite3_bind_double(statement, 3, Date().timeIntervalSince1970)
        sqlite3_bind_int64(statement, 4, id)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
        guard sqlite3_changes(db) > 0 else {
            throw DictationStoreError.meetingNotFound(id: id)
        }
        try deleteLiveTranscriptCheckpoints(meetingID: id, db: db)
        try deleteResumeSnapshot(meetingID: id, db: db)
    }

    // MARK: - Meeting Speaker Attributions (local-only)

    public func listMeetingSpeakerAttributions(meetingID: Int64) throws -> [MeetingSpeakerAttribution] {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        return try listMeetingSpeakerAttributions(meetingID: meetingID, db: db)
    }

    public func saveMeetingSpeakerAttributions(
        meetingID: Int64,
        attributions: [MeetingSpeakerAttribution]
    ) throws {
        guard !attributions.isEmpty else { return }
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE", db: db)
        do {
            guard try isLiveMeeting(id: meetingID, db: db) else {
                _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                return
            }
            let now = Date().timeIntervalSince1970
            for attribution in attributions {
                try upsertMeetingSpeakerAttribution(
                    meetingID: meetingID,
                    attribution: attribution,
                    updatedAt: now,
                    db: db
                )
            }
            try exec("COMMIT", db: db)
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    /// Atomically applies automatic speaker attributions and an optional transcript rewrite
    /// only if the meeting is still live (`deleted_at IS NULL`) and its `raw_transcript`
    /// still matches `expectedRawTranscript`. Returns `false` without writing if the meeting
    /// was deleted or the transcript changed concurrently.
    @discardableResult
    public func applyAutomaticSpeakerAttribution(
        meetingID: Int64,
        expectedRawTranscript: String,
        updatedRawTranscript: String,
        attributions: [MeetingSpeakerAttribution]
    ) throws -> Bool {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE", db: db)
        do {
            guard let live = try liveMeetingRawTranscriptAndStatus(id: meetingID, db: db),
                  live.rawTranscript == expectedRawTranscript else {
                _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                return false
            }
            if updatedRawTranscript != expectedRawTranscript {
                let hasSnapshot = try hasResumeSnapshot(meetingID: meetingID, db: db)
                if live.status == MeetingStatus.recording.rawValue || hasSnapshot {
                    _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                    return false
                }
            }

            let existing = try listMeetingSpeakerAttributions(meetingID: meetingID, db: db)
            let existingManualRows = existing.filter { $0.source == .manual }
            if !existingManualRows.isEmpty && !attributions.isEmpty {
                let existingManualKeys = Set(existingManualRows.map(\.speakerKey))
                let existingManualKeysFolded = Set(
                    existingManualRows
                        .map { OCRNameplateParser.foldName($0.speakerKey) }
                        .filter { !$0.isEmpty }
                )
                let existingManualDisplayNamesFolded = Set(
                    existingManualRows
                        .map { OCRNameplateParser.foldName($0.displayName) }
                        .filter { !$0.isEmpty }
                )
                let hasManualConflict = attributions.contains { attribution in
                    guard attribution.source != .manual else { return false }
                    if existingManualKeys.contains(attribution.speakerKey) {
                        return true
                    }
                    let foldedIncomingKey = OCRNameplateParser.foldName(attribution.speakerKey)
                    guard !foldedIncomingKey.isEmpty else { return false }
                    return existingManualKeysFolded.contains(foldedIncomingKey)
                        || existingManualDisplayNamesFolded.contains(foldedIncomingKey)
                }
                if hasManualConflict {
                    _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                    return false
                }
            }

            if !attributions.isEmpty {
                let existingByKey = Dictionary(uniqueKeysWithValues: existing.map { ($0.speakerKey, $0) })
                let now = Date().timeIntervalSince1970
                for attribution in attributions {
                    if existingByKey[attribution.speakerKey]?.source == .manual && attribution.source != .manual {
                        continue
                    }
                    try upsertMeetingSpeakerAttribution(
                        meetingID: meetingID,
                        attribution: attribution,
                        updatedAt: now,
                        db: db
                    )
                }
            }

            if updatedRawTranscript != expectedRawTranscript {
                try updateMeetingTranscriptInTransaction(id: meetingID, rawTranscript: updatedRawTranscript, db: db)
            }

            try exec("COMMIT", db: db)
            return true
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    /// Atomically marks the speaker attribution as `.manual`, rewrites `raw_transcript`,
    /// and fires normal transcript update triggers (FTS, Ask Meetings invalidation, sync_dirty).
    @discardableResult
    public func renameMeetingSpeaker(
        meetingID: Int64,
        currentLabel: String,
        newLabel: String,
        speakerKey: String? = nil,
        personID: String? = nil,
        addToPeople: Bool = false
    ) throws -> String {
        let trimmedCurrent = currentLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let sanitizedNew = SpeakerTranscriptRewriter.sanitizeReplacementLabel(newLabel)
        guard !trimmedCurrent.isEmpty,
              !sanitizedNew.isEmpty,
              SpeakerTranscriptRewriter.speakerLabelValidationError(
                  for: newLabel,
                  currentLabel: trimmedCurrent,
                  requiresUntimestampedRecognition: false
              ) == nil else {
            throw DictationStoreError.invalidSpeakerLabel
        }

        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE", db: db)
        do {
            guard let currentTranscript = try liveMeetingRawTranscript(id: meetingID, db: db) else {
                throw DictationStoreError.meetingNotFound(id: meetingID)
            }
            let existing = try listMeetingSpeakerAttributions(meetingID: meetingID, db: db)
            let knownSpeakerLabels = Set(existing.map(\.displayName)).union([trimmedCurrent])
            let requiresUntimestampedRecognition = SpeakerTranscriptRewriter.hasUntimestampedTurns(
                for: trimmedCurrent,
                in: currentTranscript,
                knownSpeakerLabels: knownSpeakerLabels
            )
            if SpeakerTranscriptRewriter.speakerLabelValidationError(
                for: newLabel,
                currentLabel: trimmedCurrent,
                requiresUntimestampedRecognition: requiresUntimestampedRecognition
            ) != nil {
                throw DictationStoreError.invalidSpeakerLabel
            }

            let transcriptLabels = SpeakerTranscriptRewriter.extractSpeakerLabels(
                from: currentTranscript,
                knownSpeakerLabels: knownSpeakerLabels
            )
            let transcriptLabelSet = Set(transcriptLabels)
            let existingByKey = Dictionary(uniqueKeysWithValues: existing.map { ($0.speakerKey, $0) })
            let ownedKeys = ownedSpeakerKeys(
                explicitKey: speakerKey,
                matchingLabel: trimmedCurrent,
                existing: existing,
                existingByKey: existingByKey,
                transcriptLabels: transcriptLabelSet
            )
            let targetKeys = resolvedTargetSpeakerKeys(
                ownedKeys: ownedKeys,
                preferredKey: trimmedCurrent,
                existingByKey: existingByKey
            )
            let foldedNew = OCRNameplateParser.foldName(sanitizedNew)
            let collidesWithTranscriptSpeaker = transcriptLabels.contains { label in
                label != trimmedCurrent && OCRNameplateParser.foldName(label) == foldedNew
            }
            let ownedKeySet = Set(ownedKeys)
            let collidesWithAttribution = existing.contains { attribution in
                !ownedKeySet.contains(attribution.speakerKey)
                    && OCRNameplateParser.foldName(attribution.displayName) == foldedNew
            }
            if collidesWithTranscriptSpeaker || collidesWithAttribution {
                throw DictationStoreError.speakerLabelCollision
            }

            let normalizedPersonID = personID?.trimmingCharacters(in: .whitespacesAndNewlines)
            var resolvedPersonID = (normalizedPersonID?.isEmpty == false) ? normalizedPersonID : nil
            if addToPeople {
                resolvedPersonID = try attachRenamedSpeakerToPeopleInTransaction(
                    meetingID: meetingID,
                    displayName: sanitizedNew,
                    requestedPersonID: resolvedPersonID,
                    db: db
                )
            }
            let now = Date().timeIntervalSince1970

            for key in targetKeys {
                let prior = existingByKey[key]
                let filteredRejected = (prior?.rejectedNames ?? []).filter {
                    OCRNameplateParser.foldName($0) != foldedNew
                }
                let preservesPriorPersonID = prior.map {
                    OCRNameplateParser.foldName($0.displayName) == foldedNew
                } ?? false
                let effectivePersonID = resolvedPersonID ?? (preservesPriorPersonID ? prior?.personID : nil)
                let updated = MeetingSpeakerAttribution(
                    speakerKey: key,
                    displayName: sanitizedNew,
                    source: .manual,
                    confidence: 1.0,
                    personID: effectivePersonID,
                    rejectedNames: filteredRejected
                )
                try upsertMeetingSpeakerAttribution(
                    meetingID: meetingID,
                    attribution: updated,
                    updatedAt: now,
                    db: db
                )
            }

            let rewritten = SpeakerTranscriptRewriter.replaceSpeakerLabel(
                in: currentTranscript,
                from: trimmedCurrent,
                to: sanitizedNew,
                knownSpeakerLabels: knownSpeakerLabels
            )
            try updateMeetingTranscriptInTransaction(id: meetingID, rawTranscript: rewritten, db: db)
            try exec("COMMIT", db: db)
            return rewritten
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    /// Atomically records `currentLabel` as rejected, reverts to `fallbackLabel`,
    /// rewrites `raw_transcript`, and fires normal transcript update triggers.
    @discardableResult
    public func rejectMeetingSpeakerAttribution(
        meetingID: Int64,
        currentLabel: String,
        fallbackLabel: String,
        speakerKey: String? = nil
    ) throws -> String {
        let trimmedCurrent = currentLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let sanitizedFallback = SpeakerTranscriptRewriter.sanitizeReplacementLabel(fallbackLabel)
        guard !trimmedCurrent.isEmpty,
              !sanitizedFallback.isEmpty,
              SpeakerTranscriptRewriter.speakerLabelValidationError(
                  for: fallbackLabel,
                  currentLabel: trimmedCurrent,
                  requiresUntimestampedRecognition: false
              ) == nil else {
            throw DictationStoreError.invalidSpeakerLabel
        }

        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE", db: db)
        do {
            guard let currentTranscript = try liveMeetingRawTranscript(id: meetingID, db: db) else {
                throw DictationStoreError.meetingNotFound(id: meetingID)
            }
            let existing = try listMeetingSpeakerAttributions(meetingID: meetingID, db: db)
            let knownSpeakerLabels = Set(existing.map(\.displayName)).union([trimmedCurrent])
            let requiresUntimestampedRecognition = SpeakerTranscriptRewriter.hasUntimestampedTurns(
                for: trimmedCurrent,
                in: currentTranscript,
                knownSpeakerLabels: knownSpeakerLabels
            )
            if SpeakerTranscriptRewriter.speakerLabelValidationError(
                for: fallbackLabel,
                currentLabel: trimmedCurrent,
                requiresUntimestampedRecognition: requiresUntimestampedRecognition
            ) != nil {
                throw DictationStoreError.invalidSpeakerLabel
            }

            let transcriptLabels = SpeakerTranscriptRewriter.extractSpeakerLabels(
                from: currentTranscript,
                knownSpeakerLabels: knownSpeakerLabels
            )
            let transcriptLabelSet = Set(transcriptLabels)
            let existingByKey = Dictionary(uniqueKeysWithValues: existing.map { ($0.speakerKey, $0) })
            let ownedKeys = ownedSpeakerKeys(
                explicitKey: speakerKey,
                matchingLabel: trimmedCurrent,
                existing: existing,
                existingByKey: existingByKey,
                transcriptLabels: transcriptLabelSet
            )
            let targetKeys = resolvedTargetSpeakerKeys(
                ownedKeys: ownedKeys,
                preferredKey: sanitizedFallback,
                existingByKey: existingByKey
            )
            let foldedFallback = OCRNameplateParser.foldName(sanitizedFallback)
            let collidesWithTranscriptSpeaker = transcriptLabels.contains { label in
                label != trimmedCurrent && OCRNameplateParser.foldName(label) == foldedFallback
            }
            let ownedKeySet = Set(ownedKeys)
            let collidesWithAttribution = existing.contains { attribution in
                !ownedKeySet.contains(attribution.speakerKey)
                    && OCRNameplateParser.foldName(attribution.displayName) == foldedFallback
            }
            if collidesWithTranscriptSpeaker || collidesWithAttribution {
                throw DictationStoreError.speakerLabelCollision
            }

            let foldedRejected = OCRNameplateParser.foldName(trimmedCurrent)
            let now = Date().timeIntervalSince1970

            for key in targetKeys {
                var rejected = existingByKey[key]?.rejectedNames ?? []
                if !rejected.contains(where: { OCRNameplateParser.foldName($0) == foldedRejected }) {
                    rejected.append(trimmedCurrent)
                }
                let updated = MeetingSpeakerAttribution(
                    speakerKey: key,
                    displayName: sanitizedFallback,
                    source: .manual,
                    confidence: 0,
                    personID: nil,
                    rejectedNames: rejected
                )
                try upsertMeetingSpeakerAttribution(
                    meetingID: meetingID,
                    attribution: updated,
                    updatedAt: now,
                    db: db
                )
            }

            let rewritten = SpeakerTranscriptRewriter.replaceSpeakerLabel(
                in: currentTranscript,
                from: trimmedCurrent,
                to: sanitizedFallback,
                knownSpeakerLabels: knownSpeakerLabels
            )
            try updateMeetingTranscriptInTransaction(id: meetingID, rawTranscript: rewritten, db: db)
            try exec("COMMIT", db: db)
            return rewritten
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private func listMeetingSpeakerAttributions(
        meetingID: Int64,
        db: OpaquePointer?
    ) throws -> [MeetingSpeakerAttribution] {
        let sql = """
        SELECT speaker_key, display_name, source, confidence, person_id, rejected_names_json
        FROM meeting_speaker_attributions
        WHERE meeting_id = ?
        ORDER BY speaker_key ASC
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)

        var result: [MeetingSpeakerAttribution] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                let speakerKey = stringColumn(statement, index: 0)
                let displayName = stringColumn(statement, index: 1)
                let sourceRaw = stringColumn(statement, index: 2)
                let source = SpeakerAttributionSource(rawValue: sourceRaw) ?? .manual
                let confidence = sqlite3_column_double(statement, 3)
                let personID = optionalStringColumn(statement, index: 4)
                let rejectedJSON = stringColumn(statement, index: 5)
                let rejectedNames = (try? JSONDecoder().decode([String].self, from: Data(rejectedJSON.utf8))) ?? []
                result.append(MeetingSpeakerAttribution(
                    speakerKey: speakerKey,
                    displayName: displayName,
                    source: source,
                    confidence: confidence,
                    personID: personID,
                    rejectedNames: rejectedNames
                ))
            case SQLITE_DONE:
                return result
            default:
                throw lastError(db)
            }
        }
    }

    private func upsertMeetingSpeakerAttribution(
        meetingID: Int64,
        attribution: MeetingSpeakerAttribution,
        updatedAt: Double,
        db: OpaquePointer?
    ) throws {
        let sql = """
        INSERT INTO meeting_speaker_attributions (
            meeting_id, speaker_key, display_name, source, confidence, person_id, rejected_names_json, updated_at
        )
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(meeting_id, speaker_key) DO UPDATE SET
            display_name = excluded.display_name,
            source = excluded.source,
            confidence = excluded.confidence,
            person_id = excluded.person_id,
            rejected_names_json = excluded.rejected_names_json,
            updated_at = excluded.updated_at
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let rejectedJSONData = (try? JSONEncoder().encode(attribution.rejectedNames)) ?? Data("[]".utf8)
        let rejectedJSON = String(data: rejectedJSONData, encoding: .utf8) ?? "[]"

        sqlite3_bind_int64(statement, 1, meetingID)
        sqlite3_bind_text(statement, 2, attribution.speakerKey, -1, transient)
        sqlite3_bind_text(statement, 3, attribution.displayName, -1, transient)
        sqlite3_bind_text(statement, 4, attribution.source.rawValue, -1, transient)
        sqlite3_bind_double(statement, 5, attribution.confidence)
        if let personID = attribution.personID, !personID.isEmpty {
            sqlite3_bind_text(statement, 6, personID, -1, transient)
        } else {
            sqlite3_bind_null(statement, 6)
        }
        sqlite3_bind_text(statement, 7, rejectedJSON, -1, transient)
        sqlite3_bind_double(statement, 8, updatedAt)

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    private func deleteMeetingSpeakerAttributions(meetingID: Int64, db: OpaquePointer?) throws {
        let sql = "DELETE FROM meeting_speaker_attributions WHERE meeting_id = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    private func isLiveMeeting(id: Int64, db: OpaquePointer?) throws -> Bool {
        let sql = "SELECT 1 FROM meetings WHERE id = ? AND deleted_at IS NULL LIMIT 1"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, id)
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            return true
        case SQLITE_DONE:
            return false
        default:
            throw lastError(db)
        }
    }

    private func liveMeetingRawTranscript(id: Int64, db: OpaquePointer?) throws -> String? {
        try liveMeetingRawTranscriptAndStatus(id: id, db: db)?.rawTranscript
    }

    private func liveMeetingRawTranscriptAndStatus(
        id: Int64,
        db: OpaquePointer?
    ) throws -> (rawTranscript: String, status: String)? {
        let sql = "SELECT raw_transcript, meeting_status FROM meetings WHERE id = ? AND deleted_at IS NULL LIMIT 1"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, id)
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            return (stringColumn(statement, index: 0), stringColumn(statement, index: 1))
        case SQLITE_DONE:
            return nil
        default:
            throw lastError(db)
        }
    }

    private func hasResumeSnapshot(meetingID: Int64, db: OpaquePointer?) throws -> Bool {
        let rows = try MeetingChatSQL.rows(
            "SELECT 1 FROM meeting_resume_snapshots WHERE meeting_id = ? LIMIT 1",
            [.integer(meetingID)],
            db: db
        ) { _ in true }
        return !rows.isEmpty
    }

    private func attachRenamedSpeakerToPeopleInTransaction(
        meetingID: Int64,
        displayName: String,
        requestedPersonID: String?,
        db: OpaquePointer?
    ) throws -> String {
        let identifier = "manual:speaker:\(UUID().uuidString)"
        let effectiveRequestedPersonID: String?
        if let requestedPersonID, !requestedPersonID.isEmpty {
            effectiveRequestedPersonID = try MeetingChatSQL.rows(
                "SELECT id FROM meeting_people WHERE id = ? LIMIT 1",
                [.text(requestedPersonID)],
                db: db
            ) { MeetingChatSQL.text($0, 0) }.first
        } else {
            effectiveRequestedPersonID = nil
        }
        let draft = MeetingParticipantDraft(
            participantIdentifier: identifier,
            displayName: displayName,
            emailAddress: nil,
            personID: effectiveRequestedPersonID
        )
        let normalized = try Self.normalizedMeetingParticipants([draft])
        try upsertMeetingParticipants(
            meetingID: meetingID,
            participants: normalized,
            source: .manual,
            db: db
        )
        let savedPersonID = try MeetingChatSQL.rows(
            "SELECT person_id FROM meeting_participants WHERE meeting_id = ? AND participant_identifier = ? LIMIT 1",
            [.integer(meetingID), .text(normalized[0].participantIdentifier)],
            db: db
        ) { MeetingChatSQL.text($0, 0) }.first
        return savedPersonID ?? effectiveRequestedPersonID ?? identifier
    }

    private func updateMeetingTranscriptInTransaction(
        id: Int64,
        rawTranscript: String,
        db: OpaquePointer?
    ) throws {
        let manualNotes = try manualNotesForMeeting(id: id, db: db)
        let wordCount = Self.countWords(in: rawTranscript) + Self.countWords(in: manualNotes)
        let sql = "UPDATE meetings SET raw_transcript = ?, word_count = ?, updated_at = ?, sync_dirty = 1 WHERE id = ? AND deleted_at IS NULL"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, rawTranscript, -1, transient)
        sqlite3_bind_int(statement, 2, Int32(wordCount))
        sqlite3_bind_double(statement, 3, Date().timeIntervalSince1970)
        sqlite3_bind_int64(statement, 4, id)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
        guard sqlite3_changes(db) > 0 else {
            throw DictationStoreError.meetingNotFound(id: id)
        }
        try deleteLiveTranscriptCheckpoints(meetingID: id, db: db)
        try deleteResumeSnapshot(meetingID: id, db: db)
    }

    private func ownedSpeakerKeys(
        explicitKey: String?,
        matchingLabel: String,
        existing: [MeetingSpeakerAttribution],
        existingByKey: [String: MeetingSpeakerAttribution],
        transcriptLabels: Set<String>
    ) -> [String] {
        let exactMatches = existing.filter {
            $0.displayName.trimmingCharacters(in: .whitespacesAndNewlines) == matchingLabel
        }.map(\.speakerKey)
        let foldedTarget = OCRNameplateParser.foldName(matchingLabel)
        let canClaimFolded: (String) -> Bool = { existingDisplay in
            guard existingDisplay != matchingLabel else { return true }
            guard OCRNameplateParser.foldName(existingDisplay) == foldedTarget else { return false }
            // Never take an attribution row whose exact display label still identifies a distinct turn.
            return !transcriptLabels.contains(existingDisplay)
        }
        let matchingKeys: [String]
        if !exactMatches.isEmpty {
            matchingKeys = exactMatches
        } else {
            matchingKeys = existing.filter {
                canClaimFolded($0.displayName.trimmingCharacters(in: .whitespacesAndNewlines))
            }.map(\.speakerKey)
        }

        if let explicit = explicitKey?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            let explicitAllowed: Bool
            if let existingRow = existingByKey[explicit] {
                let existingDisplay = existingRow.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                explicitAllowed = canClaimFolded(existingDisplay)
            } else {
                explicitAllowed = true
            }

            if explicitAllowed {
                var keys: [String] = [explicit]
                for key in matchingKeys where !keys.contains(key) {
                    keys.append(key)
                }
                return keys
            }
        }
        return matchingKeys
    }

    private func resolvedTargetSpeakerKeys(
        ownedKeys: [String],
        preferredKey: String,
        existingByKey: [String: MeetingSpeakerAttribution]
    ) -> [String] {
        if !ownedKeys.isEmpty {
            return ownedKeys
        }
        let trimmedPreferred = preferredKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPreferred.isEmpty && existingByKey[trimmedPreferred] == nil {
            return [trimmedPreferred]
        }
        return [nextAvailableManualSpeakerKey(base: trimmedPreferred, existingKeys: Set(existingByKey.keys))]
    }

    private func nextAvailableManualSpeakerKey(
        base: String,
        existingKeys: Set<String>
    ) -> String {
        let trimmedBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = trimmedBase.isEmpty ? "speaker" : trimmedBase
        var index = 1
        while true {
            let candidate = "manual-\(index):\(suffix)"
            if !existingKeys.contains(candidate) {
                return candidate
            }
            index += 1
        }
    }

    /// Returns the stored raw transcript for a meeting, or `nil` if the meeting does not exist.
    /// Used by the resume-recording flow to append new transcript onto the prior one.
    public func meetingRawTranscript(id: Int64) throws -> String? {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let sql = """
        SELECT raw_transcript
        FROM meetings
        WHERE id = ? AND deleted_at IS NULL
        LIMIT 1
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, id)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            return nil
        }
        return stringColumn(statement, index: 0)
    }

    /// Atomically records the prior completed state and reopens the same row for resume recording.
    /// Returns the transcript snapshot to use for in-memory merge on a normal stop.
    public func prepareMeetingForResume(id: Int64) throws -> String {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        do {
            let snapshot = try resumeSnapshotSource(meetingID: id, db: db)
            try upsertResumeSnapshot(meetingID: id, snapshot: snapshot, db: db)
            try deleteLiveTranscriptCheckpoints(meetingID: id, db: db)
            try updateMeetingStatus(id: id, status: .recording, db: db)
            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                throw lastError(db)
            }
            return snapshot.rawTranscript
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    public func appendLiveTranscriptCheckpoints(meetingID: Int64, entries: [LiveTranscriptCheckpointEntry]) throws {
        let trimmedEntries = entries.compactMap { entry -> LiveTranscriptCheckpointEntry? in
            let text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return LiveTranscriptCheckpointEntry(
                timestampLabel: entry.timestampLabel,
                speaker: entry.speaker,
                startSeconds: entry.startSeconds,
                endSeconds: entry.endSeconds,
                text: text
            )
        }
        guard !trimmedEntries.isEmpty else { return }

        let db = try openDatabase()
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, "BEGIN TRANSACTION", nil, nil, nil) == SQLITE_OK else {
            throw lastError(db)
        }

        do {
            let sql = """
            INSERT INTO meeting_transcript_checkpoints
            (meeting_id, timestamp_label, speaker, start_seconds, end_seconds, text)
            VALUES (?, ?, ?, ?, ?, ?)
            """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw lastError(db)
            }
            defer { sqlite3_finalize(statement) }

            for entry in trimmedEntries {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                sqlite3_bind_int64(statement, 1, meetingID)
                sqlite3_bind_text(statement, 2, (entry.timestampLabel as NSString).utf8String, -1, nil)
                sqlite3_bind_text(statement, 3, (entry.speaker as NSString).utf8String, -1, nil)
                sqlite3_bind_double(statement, 4, entry.startSeconds)
                sqlite3_bind_double(statement, 5, entry.endSeconds)
                sqlite3_bind_text(statement, 6, (entry.text as NSString).utf8String, -1, nil)
                guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
                    throw lastError(db)
                }
            }

            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                throw lastError(db)
            }
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    public func liveTranscriptCheckpointText(meetingID: Int64) throws -> String? {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        return try liveTranscriptCheckpointText(meetingID: meetingID, db: db)
    }

    @discardableResult
    public func recoverLiveMeetingFromTranscriptCheckpoints(id: Int64) throws -> Bool {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        if let snapshot = try resumeSnapshot(meetingID: id, db: db) {
            return try recoverResumedMeeting(id: id, snapshot: snapshot, db: db)
        }
        guard let transcript = try liveTranscriptCheckpointText(meetingID: id, db: db) else {
            return false
        }

        let manualNotes = try manualNotesForMeeting(id: id, db: db)
        let formattedNotes = """
        ## Raw Transcript

        Recovered from live transcript checkpoints after the meeting did not finalize normally. This fallback may be incomplete and may not include final diarization or reconciliation.

        \(transcript)
        """
        let wordCount = Self.countWords(in: transcript) + Self.countWords(in: manualNotes)
        let durationSeconds = try liveTranscriptCheckpointDuration(meetingID: id, db: db)
        let endTime = try liveMeetingFallbackEndTime(meetingID: id, durationSeconds: durationSeconds, db: db)
        let sql = """
        UPDATE meetings
        SET end_time = ?, duration_seconds = ?, raw_transcript = ?, formatted_notes = ?, meeting_status = ?, word_count = ?, updated_at = ?, sync_dirty = 1
        WHERE id = ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        bindOptionalText(endTime, at: 1, statement: statement)
        sqlite3_bind_double(statement, 2, durationSeconds)
        sqlite3_bind_text(statement, 3, (transcript as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 4, (formattedNotes as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 5, (MeetingStatus.completed.rawValue as NSString).utf8String, -1, nil)
        sqlite3_bind_int(statement, 6, Int32(wordCount))
        sqlite3_bind_double(statement, 7, Date().timeIntervalSince1970)
        sqlite3_bind_int64(statement, 8, id)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
        guard sqlite3_changes(db) > 0 else {
            throw DictationStoreError.meetingNotFound(id: id)
        }
        try deleteLiveTranscriptCheckpoints(meetingID: id, db: db)
        return true
    }

    public func updateMeetingManualNotes(id: Int64, manualNotes: String) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE", db: db)
        var committed = false
        defer { if !committed { try? exec("ROLLBACK", db: db) } }
        guard let meeting = try meeting(id: id, db: db) else {
            throw DictationStoreError.meetingNotFound(id: id)
        }
        let wordCount = Self.countWords(in: meeting.rawTranscript) + Self.countWords(in: manualNotes)
        let sql = "UPDATE meetings SET manual_notes = ?, word_count = ?, updated_at = ?, sync_dirty = 1 WHERE id = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (manualNotes as NSString).utf8String, -1, nil)
        sqlite3_bind_int64(statement, 2, Int64(wordCount))
        sqlite3_bind_double(statement, 3, Date().timeIntervalSince1970)
        sqlite3_bind_int64(statement, 4, id)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
        guard sqlite3_changes(db) > 0 else {
            throw DictationStoreError.meetingNotFound(id: id)
        }
        try exec("COMMIT", db: db)
        committed = true
    }

    public func updateMeetingStatus(id: Int64, status: MeetingStatus) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try updateMeetingStatus(id: id, status: status, db: db)
    }

    @discardableResult
    public func restoreResumedMeetingIfNeeded(id: Int64) throws -> Bool {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        guard let snapshot = try resumeSnapshot(meetingID: id, db: db) else { return false }
        try restoreResumedMeeting(id: id, snapshot: snapshot, db: db)
        return true
    }

    private func updateMeetingStatus(id: Int64, status: MeetingStatus, db: OpaquePointer?) throws {
        let wordCount = try manualNoteWordCountIfNeeded(for: status, id: id, db: db)
        let sql = wordCount == nil
            ? "UPDATE meetings SET meeting_status = ?, updated_at = ?, sync_dirty = 1 WHERE id = ?"
            : "UPDATE meetings SET meeting_status = ?, word_count = ?, updated_at = ?, sync_dirty = 1 WHERE id = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (status.rawValue as NSString).utf8String, -1, nil)
        if let wordCount {
            sqlite3_bind_int(statement, 2, Int32(wordCount))
            sqlite3_bind_double(statement, 3, Date().timeIntervalSince1970)
            sqlite3_bind_int64(statement, 4, id)
        } else {
            sqlite3_bind_double(statement, 2, Date().timeIntervalSince1970)
            sqlite3_bind_int64(statement, 3, id)
        }
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
        guard sqlite3_changes(db) > 0 else {
            throw DictationStoreError.meetingNotFound(id: id)
        }
    }

    /// The SQL assignments use the row's pre-update values, so a replacement
    /// summary and its preserved sources commit together. No parsing or matching.
    private static func preserveLegacyNotesSQL(originalStatus: MeetingStatus? = nil) -> String {
        let completed = originalStatus.map { $0 == .completed ? "1" : "0" } ?? "meeting_status = 'completed'"
        let useCombined = "(\(completed)) AND source != 'granola_import'"
        return """
        previous_notes = CASE WHEN notes_layout_version != 0 THEN previous_notes
            WHEN \(useCombined) THEN manual_notes ELSE formatted_notes END,
        manual_notes = CASE WHEN notes_layout_version = 0 AND (\(useCombined))
            THEN COALESCE(formatted_notes, '') ELSE manual_notes END,
        notes_layout_version = CASE WHEN notes_layout_version = 0 THEN 1 ELSE notes_layout_version END,
        """
    }

    public func completeLiveMeeting(
        id: Int64,
        title: String,
        calendarEventID: String?,
        startTime: Date,
        endTime: Date,
        durationSeconds explicitDurationSeconds: Double? = nil,
        rawTranscript: String,
        formattedNotes: String,
        micAudioPath: String?,
        systemAudioPath: String?,
        savedRecordingPath: String? = nil,
        selectedTemplateID: String? = nil,
        selectedTemplateName: String? = nil,
        selectedTemplateKind: MeetingTemplateKind? = nil,
        selectedTemplatePrompt: String? = nil,
        visualContext: String? = nil,
        preserveExistingVisualContext: Bool = false,
        transcriptionModelName: String? = nil
    ) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let visualContextClause = preserveExistingVisualContext ? "" : "visual_context = ?, "
        let sql = """
        UPDATE meetings
        SET \(Self.preserveLegacyNotesSQL(originalStatus: .recording))
            title = ?, calendar_event_id = ?, start_time = ?, end_time = ?, duration_seconds = ?, raw_transcript = ?, formatted_notes = ?, mic_audio_path = ?, system_audio_path = ?, saved_recording_path = ?, meeting_status = ?, word_count = ?, selected_template_id = ?, selected_template_name = ?, selected_template_kind = ?, selected_template_prompt = ?, \(visualContextClause)transcription_model_name = COALESCE(?, transcription_model_name), updated_at = ?, sync_dirty = 1
        WHERE id = ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }

        let formatter = ISO8601DateFormatter()
        let startString = formatter.string(from: startTime)
        let endString = formatter.string(from: endTime)
        let durationSeconds = max(explicitDurationSeconds ?? endTime.timeIntervalSince(startTime), 0)
        let manualNotes = try manualNotesForMeeting(id: id, db: db)
        let wordCount = Self.countWords(in: rawTranscript) + Self.countWords(in: manualNotes)

        sqlite3_bind_text(statement, 1, (title as NSString).utf8String, -1, nil)
        bindOptionalText(calendarEventID, at: 2, statement: statement)
        sqlite3_bind_text(statement, 3, (startString as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 4, (endString as NSString).utf8String, -1, nil)
        sqlite3_bind_double(statement, 5, durationSeconds)
        sqlite3_bind_text(statement, 6, (rawTranscript as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 7, (formattedNotes as NSString).utf8String, -1, nil)
        bindOptionalText(micAudioPath, at: 8, statement: statement)
        bindOptionalText(systemAudioPath, at: 9, statement: statement)
        bindOptionalText(savedRecordingPath, at: 10, statement: statement)
        sqlite3_bind_text(statement, 11, (MeetingStatus.completed.rawValue as NSString).utf8String, -1, nil)
        sqlite3_bind_int(statement, 12, Int32(wordCount))
        bindOptionalText(selectedTemplateID, at: 13, statement: statement)
        bindOptionalText(selectedTemplateName, at: 14, statement: statement)
        bindOptionalText(selectedTemplateKind?.rawValue, at: 15, statement: statement)
        bindOptionalText(selectedTemplatePrompt, at: 16, statement: statement)
        var nextIndex: Int32 = 17
        if !preserveExistingVisualContext {
            bindOptionalText(visualContext, at: nextIndex, statement: statement)
            nextIndex += 1
        }
        bindOptionalText(transcriptionModelName, at: nextIndex, statement: statement)
        nextIndex += 1
        sqlite3_bind_double(statement, nextIndex, Date().timeIntervalSince1970)
        sqlite3_bind_int64(statement, nextIndex + 1, id)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
        guard sqlite3_changes(db) > 0 else {
            throw DictationStoreError.meetingNotFound(id: id)
        }
        try deleteLiveTranscriptCheckpoints(meetingID: id, db: db)
        try deleteResumeSnapshot(meetingID: id, db: db)
    }

    private func manualNoteWordCountIfNeeded(for status: MeetingStatus, id: Int64, db: OpaquePointer?) throws -> Int? {
        switch status {
        case .noteOnly, .failed:
            return Self.countWords(in: try manualNotesForMeeting(id: id, db: db))
        case .recording, .processing, .completed:
            return nil
        }
    }

    private func manualNotesForMeeting(id: Int64, db: OpaquePointer?) throws -> String {
        let sql = "SELECT manual_notes FROM meetings WHERE id = ? LIMIT 1"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, id)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw DictationStoreError.meetingNotFound(id: id)
        }
        return stringColumn(statement, index: 0)
    }

    private func liveTranscriptCheckpointText(meetingID: Int64, db: OpaquePointer?) throws -> String? {
        let sql = """
        SELECT timestamp_label, speaker, text
        FROM meeting_transcript_checkpoints
        WHERE meeting_id = ?
        ORDER BY start_seconds ASC, id ASC
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)

        var lines: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let timestamp = stringColumn(statement, index: 0)
            let speaker = stringColumn(statement, index: 1)
            let text = stringColumn(statement, index: 2).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            lines.append("[\(timestamp)] \(speaker): \(text)")
        }

        guard !lines.isEmpty else { return nil }
        return lines.joined(separator: "\n")
    }

    private func liveTranscriptCheckpointDuration(meetingID: Int64, db: OpaquePointer?) throws -> Double {
        let sql = """
        SELECT COALESCE(MAX(end_seconds), 0)
        FROM meeting_transcript_checkpoints
        WHERE meeting_id = ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw lastError(db)
        }
        return max(sqlite3_column_double(statement, 0), 0)
    }

    private func liveMeetingFallbackEndTime(meetingID: Int64, durationSeconds: Double, db: OpaquePointer?) throws -> String? {
        guard durationSeconds > 0 else { return nil }
        let sql = "SELECT start_time FROM meetings WHERE id = ? LIMIT 1"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw DictationStoreError.meetingNotFound(id: meetingID)
        }
        let startTimeString = stringColumn(statement, index: 0)
        guard let startTime = ISO8601DateFormatter().date(from: startTimeString) else {
            return nil
        }
        return ISO8601DateFormatter().string(from: startTime.addingTimeInterval(durationSeconds))
    }

    private struct ResumeSnapshot {
        var rawTranscript: String
        var formattedNotes: String
        var durationSeconds: Double
        var startTime: String
        var endTime: String?
    }

    private func resumeSnapshotSource(meetingID: Int64, db: OpaquePointer?) throws -> ResumeSnapshot {
        let sql = """
        SELECT raw_transcript, formatted_notes, COALESCE(duration_seconds, 0), start_time, end_time
        FROM meetings
        WHERE id = ? AND deleted_at IS NULL AND meeting_status = ?
        LIMIT 1
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)
        sqlite3_bind_text(statement, 2, (MeetingStatus.completed.rawValue as NSString).utf8String, -1, nil)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw DictationStoreError.meetingNotFound(id: meetingID)
        }
        return ResumeSnapshot(
            rawTranscript: stringColumn(statement, index: 0),
            formattedNotes: stringColumn(statement, index: 1),
            durationSeconds: max(sqlite3_column_double(statement, 2), 0),
            startTime: stringColumn(statement, index: 3),
            endTime: optionalStringColumn(statement, index: 4)
        )
    }

    private func upsertResumeSnapshot(meetingID: Int64, snapshot: ResumeSnapshot, db: OpaquePointer?) throws {
        let sql = """
        INSERT INTO meeting_resume_snapshots
            (meeting_id, raw_transcript, formatted_notes, duration_seconds, start_time, end_time, created_at)
        VALUES (?, ?, ?, ?, ?, ?, datetime('now'))
        ON CONFLICT(meeting_id) DO UPDATE SET
            raw_transcript = excluded.raw_transcript,
            formatted_notes = excluded.formatted_notes,
            duration_seconds = excluded.duration_seconds,
            start_time = excluded.start_time,
            end_time = excluded.end_time,
            created_at = excluded.created_at
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)
        sqlite3_bind_text(statement, 2, (snapshot.rawTranscript as NSString).utf8String, -1, nil)
        bindOptionalText(snapshot.formattedNotes, at: 3, statement: statement)
        sqlite3_bind_double(statement, 4, snapshot.durationSeconds)
        sqlite3_bind_text(statement, 5, (snapshot.startTime as NSString).utf8String, -1, nil)
        bindOptionalText(snapshot.endTime, at: 6, statement: statement)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    private func resumeSnapshot(meetingID: Int64, db: OpaquePointer?) throws -> ResumeSnapshot? {
        let sql = """
        SELECT raw_transcript, formatted_notes, duration_seconds, start_time, end_time
        FROM meeting_resume_snapshots
        WHERE meeting_id = ?
        LIMIT 1
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return ResumeSnapshot(
            rawTranscript: stringColumn(statement, index: 0),
            formattedNotes: stringColumn(statement, index: 1),
            durationSeconds: max(sqlite3_column_double(statement, 2), 0),
            startTime: stringColumn(statement, index: 3),
            endTime: optionalStringColumn(statement, index: 4)
        )
    }

    @discardableResult
    private func recoverResumedMeeting(id: Int64, snapshot: ResumeSnapshot, db: OpaquePointer?) throws -> Bool {
        guard let checkpointTranscript = try liveTranscriptCheckpointText(meetingID: id, db: db) else {
            try restoreResumedMeeting(id: id, snapshot: snapshot, db: db)
            return true
        }

        let combined = combinedResumeRecoveryTranscript(prior: snapshot.rawTranscript, new: checkpointTranscript)
        let manualNotes = try manualNotesForMeeting(id: id, db: db)
        let resumedDurationSeconds = try liveTranscriptCheckpointDuration(meetingID: id, db: db)
        let durationSeconds = snapshot.durationSeconds + resumedDurationSeconds
        let endTime = snapshotEndTime(
            startTimeString: snapshot.startTime,
            fallbackEndTime: snapshot.endTime,
            durationSeconds: durationSeconds
        )
        let formattedNotes = resumedRecoveryNotes(priorNotes: snapshot.formattedNotes, combinedTranscript: combined)
        let wordCount = Self.countWords(in: combined) + Self.countWords(in: manualNotes)
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        do {
            try completeResumedRecovery(
                id: id,
                snapshot: snapshot,
                rawTranscript: combined,
                formattedNotes: formattedNotes,
                endTime: endTime,
                durationSeconds: durationSeconds,
                wordCount: wordCount,
                db: db
            )
            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                throw lastError(db)
            }
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
        return true
    }

    private func restoreResumedMeeting(id: Int64, snapshot: ResumeSnapshot, db: OpaquePointer?) throws {
        let manualNotes = try manualNotesForMeeting(id: id, db: db)
        let wordCount = Self.countWords(in: snapshot.rawTranscript) + Self.countWords(in: manualNotes)
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        do {
            try completeResumedRecovery(
                id: id,
                snapshot: snapshot,
                rawTranscript: snapshot.rawTranscript,
                formattedNotes: snapshot.formattedNotes,
                endTime: snapshot.endTime,
                durationSeconds: snapshot.durationSeconds,
                wordCount: wordCount,
                db: db
            )
            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                throw lastError(db)
            }
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private func completeResumedRecovery(
        id: Int64,
        snapshot: ResumeSnapshot,
        rawTranscript: String,
        formattedNotes: String,
        endTime: String?,
        durationSeconds: Double,
        wordCount: Int,
        db: OpaquePointer?
    ) throws {
        let sql = """
        UPDATE meetings
        SET start_time = ?, end_time = ?, duration_seconds = ?, raw_transcript = ?, formatted_notes = ?, meeting_status = ?, word_count = ?, updated_at = ?, sync_dirty = 1
        WHERE id = ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (snapshot.startTime as NSString).utf8String, -1, nil)
        bindOptionalText(endTime, at: 2, statement: statement)
        sqlite3_bind_double(statement, 3, durationSeconds)
        sqlite3_bind_text(statement, 4, (rawTranscript as NSString).utf8String, -1, nil)
        bindOptionalText(formattedNotes, at: 5, statement: statement)
        sqlite3_bind_text(statement, 6, (MeetingStatus.completed.rawValue as NSString).utf8String, -1, nil)
        sqlite3_bind_int(statement, 7, Int32(wordCount))
        sqlite3_bind_double(statement, 8, Date().timeIntervalSince1970)
        sqlite3_bind_int64(statement, 9, id)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
        guard sqlite3_changes(db) > 0 else {
            throw DictationStoreError.meetingNotFound(id: id)
        }
        try deleteLiveTranscriptCheckpoints(meetingID: id, db: db)
        try deleteResumeSnapshot(meetingID: id, db: db)
    }

    private func combinedResumeRecoveryTranscript(prior: String, new: String) -> String {
        let trimmedPrior = prior.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNew = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNew.isEmpty else { return prior }
        guard !trimmedPrior.isEmpty else { return new }
        return prior + "\n\n— Resumed —\n\n" + new
    }

    private func resumedRecoveryNotes(priorNotes: String, combinedTranscript: String) -> String {
        let recoveryNotes = """
        ## Raw Transcript

        Recovered from live transcript checkpoints after a resumed meeting did not finalize normally. This fallback may be incomplete and may not include final diarization or reconciliation.

        \(combinedTranscript)
        """
        let trimmedPriorNotes = priorNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPriorNotes.isEmpty else { return recoveryNotes }
        return trimmedPriorNotes + "\n\n" + recoveryNotes
    }

    private func snapshotEndTime(startTimeString: String, fallbackEndTime: String?, durationSeconds: Double) -> String? {
        guard durationSeconds > 0,
              let startTime = ISO8601DateFormatter().date(from: startTimeString) else {
            return fallbackEndTime
        }
        return ISO8601DateFormatter().string(from: startTime.addingTimeInterval(durationSeconds))
    }

    private func deleteResumeSnapshot(meetingID: Int64, db: OpaquePointer?) throws {
        let sql = "DELETE FROM meeting_resume_snapshots WHERE meeting_id = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    private func deleteLiveTranscriptCheckpoints(meetingID: Int64, db: OpaquePointer?) throws {
        let sql = "DELETE FROM meeting_transcript_checkpoints WHERE meeting_id = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    private func deleteMeetingParticipants(meetingID: Int64, db: OpaquePointer?) throws {
        let sql = "DELETE FROM meeting_participants WHERE meeting_id = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    private func deleteComputerUseTrace(dictationID: Int64, db: OpaquePointer?) throws {
        let sql = "DELETE FROM computer_use_traces WHERE dictation_id = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, dictationID)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    public func updateMeetingSummary(
        id: Int64,
        title: String,
        formattedNotes: String,
        selectedTemplateID: String,
        selectedTemplateName: String,
        selectedTemplateKind: MeetingTemplateKind,
        selectedTemplatePrompt: String,
        replacingTitleIfUnchanged expectedTitle: String? = nil,
        replacingSummary: Bool = true
    ) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let sql = """
        UPDATE meetings
        SET \(replacingSummary ? Self.preserveLegacyNotesSQL() : "")
            title = CASE WHEN ? IS NULL OR title = ? THEN ? ELSE title END, formatted_notes = ?, selected_template_id = ?, selected_template_name = ?, selected_template_kind = ?, selected_template_prompt = ?, updated_at = ?, sync_dirty = 1
        WHERE id = ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        if let expectedTitle {
            sqlite3_bind_text(statement, 1, (expectedTitle as NSString).utf8String, -1, nil)
            sqlite3_bind_text(statement, 2, (expectedTitle as NSString).utf8String, -1, nil)
        }
        sqlite3_bind_text(statement, 3, (title as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 4, (formattedNotes as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 5, (selectedTemplateID as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 6, (selectedTemplateName as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 7, (selectedTemplateKind.rawValue as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 8, (selectedTemplatePrompt as NSString).utf8String, -1, nil)
        sqlite3_bind_double(statement, 9, Date().timeIntervalSince1970)
        sqlite3_bind_int64(statement, 10, id)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    public func updateMeetingTranscriptAndSummary(
        id: Int64,
        rawTranscript: String,
        formattedNotes: String,
        selectedTemplateID: String,
        selectedTemplateName: String,
        selectedTemplateKind: MeetingTemplateKind,
        selectedTemplatePrompt: String,
        replacingSummary: Bool = true,
        originalStatus: MeetingStatus? = nil,
        transcriptionModelName: String? = nil
    ) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let manualNotes = try manualNotesForMeeting(id: id, db: db)
        let wordCount = Self.countWords(in: rawTranscript) + Self.countWords(in: manualNotes)
        let sql = """
        UPDATE meetings
        SET \(replacingSummary ? Self.preserveLegacyNotesSQL(originalStatus: originalStatus) : "")
            raw_transcript = ?, formatted_notes = ?, meeting_status = ?, word_count = ?, selected_template_id = ?, selected_template_name = ?, selected_template_kind = ?, selected_template_prompt = ?, transcription_model_name = COALESCE(?, transcription_model_name), updated_at = ?, sync_dirty = 1
        WHERE id = ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (rawTranscript as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 2, (formattedNotes as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 3, (MeetingStatus.completed.rawValue as NSString).utf8String, -1, nil)
        sqlite3_bind_int(statement, 4, Int32(wordCount))
        sqlite3_bind_text(statement, 5, (selectedTemplateID as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 6, (selectedTemplateName as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 7, (selectedTemplateKind.rawValue as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 8, (selectedTemplatePrompt as NSString).utf8String, -1, nil)
        bindOptionalText(transcriptionModelName, at: 9, statement: statement)
        sqlite3_bind_double(statement, 10, Date().timeIntervalSince1970)
        sqlite3_bind_int64(statement, 11, id)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
        guard sqlite3_changes(db) > 0 else {
            throw DictationStoreError.meetingNotFound(id: id)
        }
    }

    public func updateMeetingTitle(id: Int64, title: String) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let sql = "UPDATE meetings SET title = ?, updated_at = ?, sync_dirty = 1 WHERE id = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (title as NSString).utf8String, -1, nil)
        sqlite3_bind_double(statement, 2, Date().timeIntervalSince1970)
        sqlite3_bind_int64(statement, 3, id)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    public func updateMeetingSavedRecordingPath(id: Int64, path: String?) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let sql = "UPDATE meetings SET saved_recording_path = ? WHERE id = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        bindOptionalText(path, at: 1, statement: statement)
        sqlite3_bind_int64(statement, 2, id)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    @discardableResult
    public func createFolder(name: String, parentID: Int64? = nil) throws -> Int64 {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let sql = "INSERT INTO meeting_folders (name, parent_id) VALUES (?, ?)"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (name as NSString).utf8String, -1, nil)
        if let parentID {
            sqlite3_bind_int64(statement, 2, parentID)
        } else {
            sqlite3_bind_null(statement, 2)
        }
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
        return sqlite3_last_insert_rowid(db)
    }

    public func renameFolder(id: Int64, name: String) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let sql = "UPDATE meeting_folders SET name = ? WHERE id = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (name as NSString).utf8String, -1, nil)
        sqlite3_bind_int64(statement, 2, id)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    public func deleteFolder(id: Int64) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, "BEGIN TRANSACTION", nil, nil, nil) == SQLITE_OK else {
            throw lastError(db)
        }

        do {
            // Look up the deleted folder's parent so children can be reparented.
            var parentID: Int64?
            var pStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT parent_id FROM meeting_folders WHERE id = ?", -1, &pStmt, nil) == SQLITE_OK else {
                throw lastError(db)
            }
            defer { sqlite3_finalize(pStmt) }
            sqlite3_bind_int64(pStmt, 1, id)
            if sqlite3_step(pStmt) == SQLITE_ROW, sqlite3_column_type(pStmt, 0) != SQLITE_NULL {
                parentID = sqlite3_column_int64(pStmt, 0)
            }

            var childIDs: [Int64] = []
            var childStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT id FROM meeting_folders WHERE parent_id = ?", -1, &childStmt, nil) == SQLITE_OK else {
                throw lastError(db)
            }
            sqlite3_bind_int64(childStmt, 1, id)
            while sqlite3_step(childStmt) == SQLITE_ROW {
                childIDs.append(sqlite3_column_int64(childStmt, 0))
            }
            sqlite3_finalize(childStmt)

            func folderExists(_ folderID: Int64) throws -> Bool {
                var existsStmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, "SELECT 1 FROM meeting_folders WHERE id = ? LIMIT 1", -1, &existsStmt, nil) == SQLITE_OK else {
                    throw lastError(db)
                }
                defer { sqlite3_finalize(existsStmt) }
                sqlite3_bind_int64(existsStmt, 1, folderID)
                return sqlite3_step(existsStmt) == SQLITE_ROW
            }

            func safeReplacementParent(for childID: Int64) throws -> Int64? {
                guard let parentID,
                      parentID != id,
                      parentID != childID,
                      try folderExists(parentID)
                else {
                    return nil
                }
                let descendants = try descendantFolderIDs(of: childID, db: db)
                return descendants.contains(parentID) ? nil : parentID
            }

            var reparentStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "UPDATE meeting_folders SET parent_id = ? WHERE id = ?", -1, &reparentStmt, nil) == SQLITE_OK else {
                throw lastError(db)
            }
            defer { sqlite3_finalize(reparentStmt) }
            for childID in childIDs where childID != id {
                sqlite3_reset(reparentStmt)
                sqlite3_clear_bindings(reparentStmt)
                if let replacementParent = try safeReplacementParent(for: childID) {
                    sqlite3_bind_int64(reparentStmt, 1, replacementParent)
                } else {
                    sqlite3_bind_null(reparentStmt, 1)
                }
                sqlite3_bind_int64(reparentStmt, 2, childID)
                guard try GlobalSearchIndex.stepSourceWrite(reparentStmt) == SQLITE_DONE else {
                    throw lastError(db)
                }
            }

            // Move meetings in deleted folder to unfiled.
            var s1: OpaquePointer?
            guard sqlite3_prepare_v2(db, "UPDATE meetings SET folder_id = NULL WHERE folder_id = ?", -1, &s1, nil) == SQLITE_OK else {
                throw lastError(db)
            }
            defer { sqlite3_finalize(s1) }
            sqlite3_bind_int64(s1, 1, id)
            guard try GlobalSearchIndex.stepSourceWrite(s1) == SQLITE_DONE else {
                throw lastError(db)
            }

            var s2: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM meeting_folders WHERE id = ?", -1, &s2, nil) == SQLITE_OK else {
                throw lastError(db)
            }
            defer { sqlite3_finalize(s2) }
            sqlite3_bind_int64(s2, 1, id)
            guard try GlobalSearchIndex.stepSourceWrite(s2) == SQLITE_DONE else {
                throw lastError(db)
            }

            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                throw lastError(db)
            }
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    public func listFolders() throws -> [MeetingFolder] {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        return try listFoldersInternal(db: db)
    }

    public func moveMeeting(id: Int64, toFolder folderID: Int64?) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let sql = "UPDATE meetings SET folder_id = ? WHERE id = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        if let folderID {
            sqlite3_bind_int64(statement, 1, folderID)
        } else {
            sqlite3_bind_null(statement, 1)
        }
        sqlite3_bind_int64(statement, 2, id)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    public func moveFolder(id: Int64, toParent newParentID: Int64?) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        // Prevent moving a folder into itself or one of its own descendants.
        if let newParentID {
            let descendants = try descendantFolderIDs(of: id, db: db)
            guard newParentID != id, !descendants.contains(newParentID) else { return }
        }
        let sql = "UPDATE meeting_folders SET parent_id = ? WHERE id = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        if let newParentID {
            sqlite3_bind_int64(statement, 1, newParentID)
        } else {
            sqlite3_bind_null(statement, 1)
        }
        sqlite3_bind_int64(statement, 2, id)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    public func descendantFolderIDs(of folderID: Int64) throws -> Set<Int64> {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        return try descendantFolderIDs(of: folderID, db: db)
    }

    func descendantFolderIDs(of folderID: Int64, db: OpaquePointer?) throws -> Set<Int64> {
        // BFS traversal to collect all descendant folder IDs.
        var result: Set<Int64> = []
        var queue: [Int64] = [folderID]
        let sql = "SELECT id FROM meeting_folders WHERE parent_id = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        while !queue.isEmpty {
            let current = queue.removeFirst()
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            sqlite3_bind_int64(statement, 1, current)
            while sqlite3_step(statement) == SQLITE_ROW {
                let childID = sqlite3_column_int64(statement, 0)
                if childID != folderID, result.insert(childID).inserted {
                    queue.append(childID)
                }
            }
        }
        return result
    }

    public func textRecordsNeedingSync(limit: Int = 200) throws -> [SyncTextRecord] {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try ensureCloudRecordNames(db: db)

        let boundedLimit = max(limit, 1)
        let dictationShare = (boundedLimit + 1) / 2
        let meetingShare = boundedLimit - dictationShare

        var dictations = try dirtyDictationTextRecords(limit: dictationShare, offset: 0, db: db)
        var meetings = try dirtyMeetingTextRecords(limit: meetingShare, offset: 0, db: db)

        var remaining = boundedLimit - dictations.count - meetings.count
        if remaining > 0, dictations.count == dictationShare {
            let additional = try dirtyDictationTextRecords(limit: remaining, offset: dictationShare, db: db)
            dictations.append(contentsOf: additional)
            remaining -= additional.count
        }
        if remaining > 0, meetings.count == meetingShare {
            let additional = try dirtyMeetingTextRecords(limit: remaining, offset: meetingShare, db: db)
            meetings.append(contentsOf: additional)
        }

        return Array((dictations + meetings).prefix(boundedLimit))
    }

    /// Returns the current local snapshot for a CloudKit record name.
    ///
    /// CKSyncEngine may restore pending changes from its serialized state after an
    /// app restart, so the record provider cannot rely on an in-memory upload cache.
    public func textRecordForSync(recordName: String) throws -> SyncTextRecord? {
        try textRecordsForSync(recordNames: [recordName])[recordName]
    }

    /// Returns local snapshots for a batch of CloudKit record names using one
    /// database connection and one record-name migration pass.
    public func textRecordsForSync(recordNames: [String]) throws -> [String: SyncTextRecord] {
        let recordNames = Array(Set(recordNames.filter { !$0.isEmpty }))
        guard !recordNames.isEmpty else { return [:] }

        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try ensureCloudRecordNames(db: db)

        let placeholders = Array(repeating: "?", count: recordNames.count).joined(separator: ", ")
        var records: [String: SyncTextRecord] = [:]

        let dictationSQL = """
        SELECT cloud_record_name, raw_text, app_context, timestamp, started_at, ended_at,
               duration_seconds, word_count, source, updated_at, deleted_at, cloud_change_tag,
               cloud_system_fields
        FROM dictations
        WHERE cloud_record_name IN (\(placeholders))
        """
        var dictationStatement: OpaquePointer?
        guard sqlite3_prepare_v2(db, dictationSQL, -1, &dictationStatement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(dictationStatement) }
        for (index, recordName) in recordNames.enumerated() {
            sqlite3_bind_text(
                dictationStatement,
                Int32(index + 1),
                (recordName as NSString).utf8String,
                -1,
                nil
            )
        }
        while sqlite3_step(dictationStatement) == SQLITE_ROW {
            if let record = makeSyncDictationRecord(dictationStatement) {
                records[record.id] = record
            }
        }

        let meetingSQL = """
        SELECT m.cloud_record_name, m.title, m.raw_transcript, m.formatted_notes, m.manual_notes,
               m.start_time, m.duration_seconds, m.word_count, m.source, m.meeting_status,
               m.updated_at, m.deleted_at, m.cloud_change_tag,
               COALESCE(m.follow_up_to_record_name, predecessor.cloud_record_name),
               m.cloud_system_fields, m.notes_layout_version, m.previous_notes
        FROM meetings AS m
        LEFT JOIN meetings AS predecessor ON predecessor.id = m.follow_up_to_id
        WHERE m.cloud_record_name IN (\(placeholders))
        """
        var meetingStatement: OpaquePointer?
        guard sqlite3_prepare_v2(db, meetingSQL, -1, &meetingStatement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(meetingStatement) }
        for (index, recordName) in recordNames.enumerated() {
            sqlite3_bind_text(
                meetingStatement,
                Int32(index + 1),
                (recordName as NSString).utf8String,
                -1,
                nil
            )
        }
        while sqlite3_step(meetingStatement) == SQLITE_ROW {
            if let record = makeSyncMeetingRecord(meetingStatement) {
                records[record.id] = record
            }
        }
        return records
    }

    public func cloudSyncStateData(forKey key: String) throws -> Data? {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let sql = "SELECT value FROM cloud_sync_state WHERE key = ? LIMIT 1"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (key as NSString).utf8String, -1, nil)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        guard let bytes = sqlite3_column_blob(statement, 0) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
    }

    public func saveCloudSyncStateData(_ data: Data, forKey key: String) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let sql = """
        INSERT INTO cloud_sync_state (key, value, updated_at)
        VALUES (?, ?, ?)
        ON CONFLICT(key) DO UPDATE SET
            value = excluded.value,
            updated_at = excluded.updated_at
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (key as NSString).utf8String, -1, nil)
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = data.withUnsafeBytes {
            sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32(data.count), transient)
        }
        sqlite3_bind_double(statement, 3, Date().timeIntervalSince1970)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else { throw lastError(db) }
    }

    public func clearCloudSyncStateData(forKey key: String) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let sql = "DELETE FROM cloud_sync_state WHERE key = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (key as NSString).utf8String, -1, nil)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else { throw lastError(db) }
    }

    /// Promotes a legacy environment namespace only when its hashed account owner
    /// exactly matches the current account. The obsolete CKSyncEngine cursor is
    /// discarded and eligible text rows are requeued without reading or changing
    /// authored content, timestamps, or record names. Environment-ambiguous
    /// CloudKit version metadata is cleared so it cannot be reused in Production.
    public func migrateCloudSyncAccountScope(
        expectedScope: String,
        fromKey legacyAccountScopeKey: String,
        legacyStateKey: String,
        toKey accountScopeKey: String
    ) throws -> Bool {
        guard legacyAccountScopeKey != accountScopeKey else { return false }
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE TRANSACTION", db: db)
        do {
            func stateValue(for key: String) throws -> Data? {
                let sql = "SELECT value FROM cloud_sync_state WHERE key = ? LIMIT 1"
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                    throw lastError(db)
                }
                defer { sqlite3_finalize(statement) }
                sqlite3_bind_text(statement, 1, (key as NSString).utf8String, -1, nil)
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    guard let bytes = sqlite3_column_blob(statement, 0) else { return Data() }
                    return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
                case SQLITE_DONE:
                    return nil
                default:
                    throw lastError(db)
                }
            }

            guard try stateValue(for: accountScopeKey) == nil,
                  try stateValue(for: legacyAccountScopeKey) == Data(expectedScope.utf8) else {
                try exec("COMMIT", db: db)
                return false
            }

            let insertSQL = "INSERT INTO cloud_sync_state (key, value, updated_at) VALUES (?, ?, ?)"
            var insertStatement: OpaquePointer?
            guard sqlite3_prepare_v2(db, insertSQL, -1, &insertStatement, nil) == SQLITE_OK else {
                throw lastError(db)
            }
            sqlite3_bind_text(insertStatement, 1, (accountScopeKey as NSString).utf8String, -1, nil)
            bindOptionalBlob(Data(expectedScope.utf8), at: 2, statement: insertStatement)
            sqlite3_bind_double(insertStatement, 3, Date().timeIntervalSince1970)
            guard try GlobalSearchIndex.stepSourceWrite(insertStatement) == SQLITE_DONE else {
                sqlite3_finalize(insertStatement)
                throw lastError(db)
            }
            sqlite3_finalize(insertStatement)

            let deleteSQL = "DELETE FROM cloud_sync_state WHERE key IN (?, ?)"
            var deleteStatement: OpaquePointer?
            guard sqlite3_prepare_v2(db, deleteSQL, -1, &deleteStatement, nil) == SQLITE_OK else {
                throw lastError(db)
            }
            sqlite3_bind_text(deleteStatement, 1, (legacyAccountScopeKey as NSString).utf8String, -1, nil)
            sqlite3_bind_text(deleteStatement, 2, (legacyStateKey as NSString).utf8String, -1, nil)
            guard try GlobalSearchIndex.stepSourceWrite(deleteStatement) == SQLITE_DONE else {
                sqlite3_finalize(deleteStatement)
                throw lastError(db)
            }
            sqlite3_finalize(deleteStatement)

            try exec(
                """
                UPDATE dictations
                SET cloud_change_tag = NULL,
                    cloud_system_fields = NULL,
                    last_synced_at = NULL,
                    sync_dirty = 1
                WHERE cloud_record_name IS NOT NULL
                """,
                db: db
            )
            try exec(
                """
                UPDATE meetings
                SET cloud_change_tag = NULL,
                    cloud_system_fields = NULL,
                    last_synced_at = NULL,
                    sync_dirty = CASE
                        WHEN meeting_status NOT IN ('recording', 'processing') THEN 1
                        ELSE sync_dirty
                    END
                WHERE cloud_record_name IS NOT NULL
                """,
                db: db
            )
            try exec(Self.requeueSettingsSyncItemsSQL, db: db)
            try exec("COMMIT", db: db)
            return true
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    /// Explicitly reconnects an environment-ambiguous legacy library to the
    /// current account. A previously-bound current-environment or legacy owner
    /// can only confirm the same scope; a mismatch is never overwritten. On
    /// first adoption, obsolete engine/version metadata is cleared and eligible
    /// text is requeued without changing authored content, timestamps, or audio
    /// paths.
    public func reconnectCloudSyncAccountScope(
        expectedScope: String,
        accountScopeKey: String,
        stateKey: String,
        legacyAccountScopeKey: String,
        legacyStateKey: String
    ) throws -> Bool {
        guard accountScopeKey != stateKey,
              accountScopeKey != legacyAccountScopeKey,
              accountScopeKey != legacyStateKey else { return false }

        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE TRANSACTION", db: db)
        do {
            func stateValue(for key: String) throws -> Data? {
                let sql = "SELECT value FROM cloud_sync_state WHERE key = ? LIMIT 1"
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                    throw lastError(db)
                }
                defer { sqlite3_finalize(statement) }
                sqlite3_bind_text(statement, 1, (key as NSString).utf8String, -1, nil)
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    guard let bytes = sqlite3_column_blob(statement, 0) else { return Data() }
                    return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
                case SQLITE_DONE:
                    return nil
                default:
                    throw lastError(db)
                }
            }

            let expectedData = Data(expectedScope.utf8)
            if let currentOwner = try stateValue(for: accountScopeKey) {
                try exec("COMMIT", db: db)
                return currentOwner == expectedData
            }

            if let legacyOwner = try stateValue(for: legacyAccountScopeKey),
               legacyOwner != expectedData {
                try exec("COMMIT", db: db)
                return false
            }

            let deleteSQL = "DELETE FROM cloud_sync_state WHERE key IN (?, ?, ?)"
            var deleteStatement: OpaquePointer?
            guard sqlite3_prepare_v2(db, deleteSQL, -1, &deleteStatement, nil) == SQLITE_OK else {
                throw lastError(db)
            }
            sqlite3_bind_text(deleteStatement, 1, (stateKey as NSString).utf8String, -1, nil)
            sqlite3_bind_text(deleteStatement, 2, (legacyAccountScopeKey as NSString).utf8String, -1, nil)
            sqlite3_bind_text(deleteStatement, 3, (legacyStateKey as NSString).utf8String, -1, nil)
            guard try GlobalSearchIndex.stepSourceWrite(deleteStatement) == SQLITE_DONE else {
                sqlite3_finalize(deleteStatement)
                throw lastError(db)
            }
            sqlite3_finalize(deleteStatement)

            let insertSQL = "INSERT INTO cloud_sync_state (key, value, updated_at) VALUES (?, ?, ?)"
            var insertStatement: OpaquePointer?
            guard sqlite3_prepare_v2(db, insertSQL, -1, &insertStatement, nil) == SQLITE_OK else {
                throw lastError(db)
            }
            sqlite3_bind_text(insertStatement, 1, (accountScopeKey as NSString).utf8String, -1, nil)
            bindOptionalBlob(expectedData, at: 2, statement: insertStatement)
            sqlite3_bind_double(insertStatement, 3, Date().timeIntervalSince1970)
            guard try GlobalSearchIndex.stepSourceWrite(insertStatement) == SQLITE_DONE else {
                sqlite3_finalize(insertStatement)
                throw lastError(db)
            }
            sqlite3_finalize(insertStatement)

            try exec(
                """
                UPDATE dictations
                SET cloud_change_tag = NULL,
                    cloud_system_fields = NULL,
                    last_synced_at = NULL,
                    sync_dirty = 1
                WHERE cloud_record_name IS NOT NULL
                """,
                db: db
            )
            try exec(
                """
                UPDATE meetings
                SET cloud_change_tag = NULL,
                    cloud_system_fields = NULL,
                    last_synced_at = NULL,
                    sync_dirty = CASE
                        WHEN meeting_status NOT IN ('recording', 'processing') THEN 1
                        ELSE sync_dirty
                    END
                WHERE cloud_record_name IS NOT NULL
                """,
                db: db
            )
            try exec(Self.requeueSettingsSyncItemsSQL, db: db)
            try exec("COMMIT", db: db)
            return true
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    /// Resets local CloudKit account state after explicit user confirmation.
    /// Authored content and audio paths remain untouched. Current and optional
    /// legacy engine metadata is cleared and eligible text is requeued so the
    /// next setup can claim the currently signed-in account without inheriting
    /// stale CloudKit cursors or change tags.
    public func resetCloudSyncAccountLink(
        accountScopeKey: String,
        stateKey: String,
        legacyAccountScopeKey: String? = nil,
        legacyStateKey: String? = nil
    ) throws -> Bool {
        let orderedKeys = [accountScopeKey, stateKey, legacyAccountScopeKey, legacyStateKey]
            .compactMap { $0 }
        guard Set(orderedKeys).count == orderedKeys.count else { return false }

        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE TRANSACTION", db: db)
        do {
            let placeholders = Array(repeating: "?", count: orderedKeys.count).joined(separator: ", ")
            let deleteSQL = "DELETE FROM cloud_sync_state WHERE key IN (\(placeholders))"
            var deleteStatement: OpaquePointer?
            guard sqlite3_prepare_v2(db, deleteSQL, -1, &deleteStatement, nil) == SQLITE_OK else {
                throw lastError(db)
            }
            for (index, key) in orderedKeys.enumerated() {
                sqlite3_bind_text(
                    deleteStatement,
                    Int32(index + 1),
                    (key as NSString).utf8String,
                    -1,
                    nil
                )
            }
            guard try GlobalSearchIndex.stepSourceWrite(deleteStatement) == SQLITE_DONE else {
                sqlite3_finalize(deleteStatement)
                throw lastError(db)
            }
            sqlite3_finalize(deleteStatement)

            try exec(
                """
                UPDATE dictations
                SET cloud_change_tag = NULL,
                    cloud_system_fields = NULL,
                    last_synced_at = NULL,
                    sync_dirty = 1
                WHERE cloud_record_name IS NOT NULL
                """,
                db: db
            )
            try exec(
                """
                UPDATE meetings
                SET cloud_change_tag = NULL,
                    cloud_system_fields = NULL,
                    last_synced_at = NULL,
                    sync_dirty = CASE
                        WHEN meeting_status NOT IN ('recording', 'processing') THEN 1
                        ELSE sync_dirty
                    END
                WHERE cloud_record_name IS NOT NULL
                """,
                db: db
            )
            try exec(Self.requeueSettingsSyncItemsSQL, db: db)
            try exec("COMMIT", db: db)
            return true
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    /// Atomically claims an environment-scoped CloudKit account boundary.
    /// The first claimant wins; subsequent callers may only confirm the same scope.
    public func claimCloudSyncAccountScope(_ scope: String, forKey key: String) throws -> Bool {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE TRANSACTION", db: db)
        do {
            let selectSQL = "SELECT value FROM cloud_sync_state WHERE key = ? LIMIT 1"
            var selectStatement: OpaquePointer?
            guard sqlite3_prepare_v2(db, selectSQL, -1, &selectStatement, nil) == SQLITE_OK else {
                throw lastError(db)
            }
            sqlite3_bind_text(selectStatement, 1, (key as NSString).utf8String, -1, nil)
            let existing: Data?
            switch sqlite3_step(selectStatement) {
            case SQLITE_ROW:
                if let bytes = sqlite3_column_blob(selectStatement, 0) {
                    existing = Data(bytes: bytes, count: Int(sqlite3_column_bytes(selectStatement, 0)))
                } else {
                    existing = Data()
                }
            case SQLITE_DONE:
                existing = nil
            default:
                sqlite3_finalize(selectStatement)
                throw lastError(db)
            }
            sqlite3_finalize(selectStatement)

            let scopeData = Data(scope.utf8)
            if let existing {
                try exec("COMMIT", db: db)
                return existing == scopeData
            }

            let insertSQL = "INSERT INTO cloud_sync_state (key, value, updated_at) VALUES (?, ?, ?)"
            var insertStatement: OpaquePointer?
            guard sqlite3_prepare_v2(db, insertSQL, -1, &insertStatement, nil) == SQLITE_OK else {
                throw lastError(db)
            }
            defer { sqlite3_finalize(insertStatement) }
            sqlite3_bind_text(insertStatement, 1, (key as NSString).utf8String, -1, nil)
            bindOptionalBlob(scopeData, at: 2, statement: insertStatement)
            sqlite3_bind_double(insertStatement, 3, Date().timeIntervalSince1970)
            guard try GlobalSearchIndex.stepSourceWrite(insertStatement) == SQLITE_DONE else { throw lastError(db) }
            try exec("COMMIT", db: db)
            return true
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    /// Returns stable IDs only for rows that have evidence of prior CloudKit sync.
    /// Fresh local-only rows intentionally do not participate in account proof.
    public func textRecordNamesRequiringAccountVerification() throws -> Set<String> {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try ensureCloudRecordNames(db: db)
        let sql = """
        SELECT cloud_record_name
        FROM dictations
        WHERE cloud_record_name IS NOT NULL
          AND (
              cloud_change_tag IS NOT NULL
              OR cloud_system_fields IS NOT NULL
              OR last_synced_at IS NOT NULL
              OR sync_dirty = 0
          )
        UNION
        SELECT cloud_record_name
        FROM meetings
        WHERE cloud_record_name IS NOT NULL
          AND meeting_status NOT IN ('recording', 'processing')
          AND (
              cloud_change_tag IS NOT NULL
              OR cloud_system_fields IS NOT NULL
              OR last_synced_at IS NOT NULL
              OR sync_dirty = 0
          )
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        var names = Set<String>()
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let value = sqlite3_column_text(statement, 0) else { continue }
            let name = String(cString: value)
            if !name.isEmpty { names.insert(name) }
        }
        return names
    }

    private func dirtyDictationTextRecords(
        limit: Int,
        offset: Int,
        db: OpaquePointer?
    ) throws -> [SyncTextRecord] {
        guard limit > 0 else { return [] }
        var records: [SyncTextRecord] = []
        let dictationSQL = """
        SELECT cloud_record_name, raw_text, app_context, timestamp, started_at, ended_at,
               duration_seconds, word_count, source, updated_at, deleted_at, cloud_change_tag,
               cloud_system_fields
        FROM dictations
        WHERE sync_dirty = 1 AND cloud_record_name IS NOT NULL
        ORDER BY updated_at DESC, id DESC
        LIMIT ?
        OFFSET ?
        """
        var dictationStatement: OpaquePointer?
        guard sqlite3_prepare_v2(db, dictationSQL, -1, &dictationStatement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(dictationStatement) }
        sqlite3_bind_int(dictationStatement, 1, Int32(limit))
        sqlite3_bind_int(dictationStatement, 2, Int32(max(offset, 0)))
        while sqlite3_step(dictationStatement) == SQLITE_ROW {
            guard let record = makeSyncDictationRecord(dictationStatement) else { continue }
            records.append(record)
        }
        return records
    }

    private func dirtyMeetingTextRecords(
        limit: Int,
        offset: Int,
        db: OpaquePointer?
    ) throws -> [SyncTextRecord] {
        guard limit > 0 else { return [] }
        var records: [SyncTextRecord] = []
        let meetingSQL = """
        SELECT m.cloud_record_name, m.title, m.raw_transcript, m.formatted_notes, m.manual_notes,
               m.start_time, m.duration_seconds, m.word_count, m.source, m.meeting_status,
               m.updated_at, m.deleted_at, m.cloud_change_tag,
               COALESCE(m.follow_up_to_record_name, predecessor.cloud_record_name),
               m.cloud_system_fields, m.notes_layout_version, m.previous_notes
        FROM meetings AS m
        LEFT JOIN meetings AS predecessor ON predecessor.id = m.follow_up_to_id
        WHERE m.sync_dirty = 1 AND m.cloud_record_name IS NOT NULL
          AND m.meeting_status NOT IN (?, ?)
        ORDER BY m.updated_at DESC, m.id DESC
        LIMIT ?
        OFFSET ?
        """
        var meetingStatement: OpaquePointer?
        guard sqlite3_prepare_v2(db, meetingSQL, -1, &meetingStatement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(meetingStatement) }
        sqlite3_bind_text(meetingStatement, 1, (MeetingStatus.recording.rawValue as NSString).utf8String, -1, nil)
        sqlite3_bind_text(meetingStatement, 2, (MeetingStatus.processing.rawValue as NSString).utf8String, -1, nil)
        sqlite3_bind_int(meetingStatement, 3, Int32(limit))
        sqlite3_bind_int(meetingStatement, 4, Int32(max(offset, 0)))
        while sqlite3_step(meetingStatement) == SQLITE_ROW {
            guard let record = makeSyncMeetingRecord(meetingStatement) else { continue }
            records.append(record)
        }
        return records
    }

    public func hasTextRecordsNeedingSync() throws -> Bool {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try ensureCloudRecordNames(db: db)

        if try hasDirtyTextRecords(table: "dictations", db: db) {
            return true
        }
        return try hasDirtyMeetingTextRecords(db: db)
    }

    public func textRecordsForSyncMigration(
        kind: SyncTextRecordKind,
        limit: Int = 500,
        offset: Int = 0
    ) throws -> [SyncTextRecord] {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try ensureCloudRecordNames(db: db)

        let boundedLimit = max(limit, 1)
        let boundedOffset = max(offset, 0)

        switch kind {
        case .dictation:
            return try textDictationRecordsForSyncMigration(
                limit: boundedLimit,
                offset: boundedOffset,
                db: db
            )
        case .meeting:
            return try textMeetingRecordsForSyncMigration(
                limit: boundedLimit,
                offset: boundedOffset,
                db: db
            )
        }
    }

    private func textDictationRecordsForSyncMigration(
        limit: Int,
        offset: Int,
        db: OpaquePointer?
    ) throws -> [SyncTextRecord] {
        var records: [SyncTextRecord] = []
        let dictationSQL = """
        SELECT cloud_record_name, raw_text, app_context, timestamp, started_at, ended_at,
               duration_seconds, word_count, source, updated_at, deleted_at, cloud_change_tag,
               cloud_system_fields
        FROM dictations
        WHERE cloud_record_name IS NOT NULL
        ORDER BY updated_at DESC, id DESC
        LIMIT ?
        OFFSET ?
        """
        var dictationStatement: OpaquePointer?
        guard sqlite3_prepare_v2(db, dictationSQL, -1, &dictationStatement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(dictationStatement) }
        sqlite3_bind_int(dictationStatement, 1, Int32(limit))
        sqlite3_bind_int(dictationStatement, 2, Int32(offset))
        while sqlite3_step(dictationStatement) == SQLITE_ROW {
            guard let record = makeSyncDictationRecord(dictationStatement) else { continue }
            records.append(record)
        }
        return records
    }

    private func textMeetingRecordsForSyncMigration(
        limit: Int,
        offset: Int,
        db: OpaquePointer?
    ) throws -> [SyncTextRecord] {
        var records: [SyncTextRecord] = []
        let meetingSQL = """
        SELECT m.cloud_record_name, m.title, m.raw_transcript, m.formatted_notes, m.manual_notes,
               m.start_time, m.duration_seconds, m.word_count, m.source, m.meeting_status,
               m.updated_at, m.deleted_at, m.cloud_change_tag,
               COALESCE(m.follow_up_to_record_name, predecessor.cloud_record_name),
               m.cloud_system_fields, m.notes_layout_version, m.previous_notes
        FROM meetings AS m
        LEFT JOIN meetings AS predecessor ON predecessor.id = m.follow_up_to_id
        WHERE m.cloud_record_name IS NOT NULL
        ORDER BY m.updated_at DESC, m.id DESC
        LIMIT ?
        OFFSET ?
        """
        var meetingStatement: OpaquePointer?
        guard sqlite3_prepare_v2(db, meetingSQL, -1, &meetingStatement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(meetingStatement) }
        sqlite3_bind_int(meetingStatement, 1, Int32(limit))
        sqlite3_bind_int(meetingStatement, 2, Int32(offset))
        while sqlite3_step(meetingStatement) == SQLITE_ROW {
            guard let record = makeSyncMeetingRecord(meetingStatement) else { continue }
            records.append(record)
        }
        return records
    }

    private func hasDirtyTextRecords(table: String, db: OpaquePointer?) throws -> Bool {
        let sql = """
        SELECT 1
        FROM \(table)
        WHERE sync_dirty = 1 AND cloud_record_name IS NOT NULL
        LIMIT 1
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW
    }

    private func hasDirtyMeetingTextRecords(db: OpaquePointer?) throws -> Bool {
        let sql = """
        SELECT 1
        FROM meetings
        WHERE sync_dirty = 1
          AND cloud_record_name IS NOT NULL
          AND meeting_status NOT IN (?, ?)
        LIMIT 1
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (MeetingStatus.recording.rawValue as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 2, (MeetingStatus.processing.rawValue as NSString).utf8String, -1, nil)
        return sqlite3_step(statement) == SQLITE_ROW
    }

    @discardableResult
    public func upsertSyncedTextRecord(_ record: SyncTextRecord) throws -> Bool {
        let applied = try upsertSyncedTextRecords([record])
        return !applied.isEmpty
    }

    @discardableResult
    public func upsertSyncedTextRecords(_ records: [SyncTextRecord]) throws -> [SyncTextRecord] {
        guard !records.isEmpty else { return [] }

        let db = try openDatabase()
        defer { sqlite3_close(db) }

        try exec("BEGIN IMMEDIATE TRANSACTION", db: db)
        do {
            var applied: [SyncTextRecord] = []
            var sawMeeting = false
            for record in records {
                let changed: Bool
                switch record.kind {
                case .dictation:
                    changed = try upsertSyncedDictation(record, db: db)
                case .meeting:
                    sawMeeting = true
                    changed = try upsertSyncedMeeting(record, db: db)
                }
                if changed {
                    applied.append(record)
                }
            }
            if sawMeeting {
                try reconcileFollowUpLinks(db: db)
            }
            try exec("COMMIT", db: db)
            if applied.contains(where: { $0.kind == .dictation && $0.isDeleted }) {
                try removeOrphanedRecordings(db: db)
            }
            return applied
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    public func markTextRecordSynced(
        kind: SyncTextRecordKind,
        recordName: String,
        changeTag: String?,
        systemFields: Data? = nil,
        recordUpdatedAt: Date,
        syncedAt: Date = Date()
    ) throws -> Bool {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let table = kind == .dictation ? "dictations" : "meetings"
        let sql = """
        UPDATE \(table)
        SET cloud_change_tag = ?, cloud_system_fields = ?, last_synced_at = ?, sync_dirty = 0
        WHERE cloud_record_name = ? AND updated_at <= ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        bindOptionalText(changeTag, at: 1, statement: statement)
        bindOptionalBlob(systemFields, at: 2, statement: statement)
        sqlite3_bind_double(statement, 3, syncedAt.timeIntervalSince1970)
        sqlite3_bind_text(statement, 4, (recordName as NSString).utf8String, -1, nil)
        sqlite3_bind_double(statement, 5, recordUpdatedAt.timeIntervalSince1970)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
        return sqlite3_changes(db) > 0
    }

    /// Refreshes CKRecord identity/version metadata without touching local text,
    /// timestamps, or the durable dirty flag. This is used when a fetched server
    /// record loses last-write-wins to a newer local edit.
    public func updateTextRecordCloudMetadata(
        kind: SyncTextRecordKind,
        recordName: String,
        changeTag: String?,
        systemFields: Data?
    ) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let table = kind == .dictation ? "dictations" : "meetings"
        let sql = """
        UPDATE \(table)
        SET cloud_change_tag = ?, cloud_system_fields = ?
        WHERE cloud_record_name = ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        bindOptionalText(changeTag, at: 1, statement: statement)
        bindOptionalBlob(systemFields, at: 2, statement: statement)
        sqlite3_bind_text(statement, 3, (recordName as NSString).utf8String, -1, nil)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else { throw lastError(db) }
    }

    /// Drops obsolete CKRecord versions after this same account's zone was recreated.
    /// Stable names and local text remain intact while eligible rows return to the
    /// durable dirty outbox for the newly-created zone.
    public func resetTextRecordCloudMetadataForZoneRecreation() throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE TRANSACTION", db: db)
        do {
            try exec(
                """
                UPDATE dictations
                SET cloud_change_tag = NULL,
                    cloud_system_fields = NULL,
                    last_synced_at = NULL,
                    sync_dirty = 1
                WHERE cloud_record_name IS NOT NULL
                """,
                db: db
            )
            try exec(
                """
                UPDATE meetings
                SET cloud_change_tag = NULL,
                    cloud_system_fields = NULL,
                    last_synced_at = NULL,
                    sync_dirty = 1
                WHERE cloud_record_name IS NOT NULL
                  AND meeting_status NOT IN ('recording', 'processing')
                """,
                db: db
            )
            // Words, shortcuts and templates lived in the deleted zone too.
            try exec(Self.requeueSettingsSyncItemsSQL, db: db)
            try exec("COMMIT", db: db)
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    /// Retained for source compatibility. Account switches must not invoke this:
    /// requeueing would copy the previous account's library into the new account.
    public func resetTextRecordCloudMetadataForAccountChange() throws {
        try resetTextRecordCloudMetadataForZoneRecreation()
    }

    public func databasePath() -> URL {
        databaseURL
    }

    @discardableResult
    public func purgeSoftDeletedTextRecords(
        olderThan retentionInterval: TimeInterval = DictationStore.defaultTombstoneRetentionInterval,
        now: Date = Date()
    ) throws -> (dictations: Int, meetings: Int) {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        return try purgeSoftDeletedTextRecords(olderThan: retentionInterval, now: now, db: db)
    }

    public static func countWords(in text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }

    private func purgeSoftDeletedTextRecords(
        olderThan retentionInterval: TimeInterval,
        now: Date = Date(),
        db: OpaquePointer?
    ) throws -> (dictations: Int, meetings: Int) {
        let cutoff = now.addingTimeInterval(-max(retentionInterval, 0)).timeIntervalSince1970
        try exec("BEGIN IMMEDIATE", db: db)
        do {
            let dictations = try purgeSoftDeletedRows(table: "dictations", deletedBefore: cutoff, db: db)
            try detachFollowUpSuccessorsOfPurgeableMeetings(deletedBefore: cutoff, db: db)
            let meetings = try purgeSoftDeletedRows(table: "meetings", deletedBefore: cutoff, db: db)
            try exec("COMMIT", db: db)
            return (dictations, meetings)
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private func detachFollowUpSuccessors(of predecessorID: Int64, db: OpaquePointer?) throws {
        let sql = """
        UPDATE meetings
        SET follow_up_to_id = NULL,
            follow_up_to_record_name = NULL,
            updated_at = ?,
            sync_dirty = 1
        WHERE (
            follow_up_to_id = ?
            OR follow_up_to_record_name = (
                SELECT cloud_record_name
                FROM meetings
                WHERE id = ?
                  AND cloud_record_name IS NOT NULL
                  AND cloud_record_name != ''
                LIMIT 1
            )
        )
          AND deleted_at IS NULL
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, Date().timeIntervalSince1970)
        sqlite3_bind_int64(statement, 2, predecessorID)
        sqlite3_bind_int64(statement, 3, predecessorID)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    private func detachFollowUpSuccessorsOfPurgeableMeetings(
        deletedBefore cutoff: TimeInterval,
        db: OpaquePointer?
    ) throws {
        let sql = """
        UPDATE meetings
        SET follow_up_to_id = NULL,
            follow_up_to_record_name = NULL,
            updated_at = ?,
            sync_dirty = 1
        WHERE deleted_at IS NULL
          AND (
              follow_up_to_id IN (
                  SELECT id
                  FROM meetings
                  WHERE deleted_at IS NOT NULL
                    AND deleted_at <= ?
                    AND (sync_dirty = 0 OR cloud_record_name IS NULL OR cloud_record_name = '')
              )
              OR follow_up_to_record_name IN (
                  SELECT cloud_record_name
                  FROM meetings
                  WHERE deleted_at IS NOT NULL
                    AND deleted_at <= ?
                    AND cloud_record_name IS NOT NULL
                    AND cloud_record_name != ''
                    AND sync_dirty = 0
              )
          )
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, Date().timeIntervalSince1970)
        sqlite3_bind_double(statement, 2, cutoff)
        sqlite3_bind_double(statement, 3, cutoff)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    private func purgeSoftDeletedRows(
        table: String,
        deletedBefore cutoff: TimeInterval,
        db: OpaquePointer?
    ) throws -> Int {
        let sql = """
        DELETE FROM \(table)
        WHERE deleted_at IS NOT NULL
          AND deleted_at <= ?
          AND (sync_dirty = 0 OR cloud_record_name IS NULL OR cloud_record_name = '')
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, cutoff)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
        return Int(sqlite3_changes(db))
    }

    private func ensureCloudRecordNames(db: OpaquePointer?) throws {
        try ensureCloudRecordNames(table: "dictations", prefix: "dictation", db: db)
        try ensureCloudRecordNames(table: "meetings", prefix: "meeting", db: db)
        try reconcileFollowUpLinks(db: db)
    }

    private func ensureCloudRecordNames(table: String, prefix: String, db: OpaquePointer?) throws {
        let sql = """
        SELECT id
        FROM \(table)
        WHERE (cloud_record_name IS NULL OR cloud_record_name = '')
          AND deleted_at IS NULL
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }

        var ids: [Int64] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            ids.append(sqlite3_column_int64(statement, 0))
        }

        for id in ids {
            let recordName = "\(prefix)-\(UUID().uuidString)"
            let updateSQL = """
            UPDATE \(table)
            SET cloud_record_name = ?,
                updated_at = CASE WHEN updated_at = 0 THEN ? ELSE updated_at END,
                sync_dirty = 1
            WHERE id = ?
            """
            var update: OpaquePointer?
            guard sqlite3_prepare_v2(db, updateSQL, -1, &update, nil) == SQLITE_OK else {
                throw lastError(db)
            }
            defer { sqlite3_finalize(update) }
            sqlite3_bind_text(update, 1, (recordName as NSString).utf8String, -1, nil)
            sqlite3_bind_double(update, 2, Date().timeIntervalSince1970)
            sqlite3_bind_int64(update, 3, id)
            guard try GlobalSearchIndex.stepSourceWrite(update) == SQLITE_DONE else {
                throw lastError(db)
            }
        }
    }

    private func reconcileFollowUpLinks(db: OpaquePointer?) throws {
        let now = Date().timeIntervalSince1970
        let fillRecordNameSQL = """
        UPDATE meetings AS child
        SET follow_up_to_record_name = (
                SELECT predecessor.cloud_record_name
                FROM meetings AS predecessor
                WHERE predecessor.id = child.follow_up_to_id
                LIMIT 1
            ),
            updated_at = ?,
            sync_dirty = 1
        WHERE child.deleted_at IS NULL
          AND child.follow_up_to_id IS NOT NULL
          AND (child.follow_up_to_record_name IS NULL OR child.follow_up_to_record_name = '')
          AND EXISTS (
              SELECT 1
              FROM meetings AS predecessor
              WHERE predecessor.id = child.follow_up_to_id
                AND predecessor.cloud_record_name IS NOT NULL
                AND predecessor.cloud_record_name != ''
          )
        """
        var fillRecordName: OpaquePointer?
        guard sqlite3_prepare_v2(db, fillRecordNameSQL, -1, &fillRecordName, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(fillRecordName) }
        sqlite3_bind_double(fillRecordName, 1, now)
        guard try GlobalSearchIndex.stepSourceWrite(fillRecordName) == SQLITE_DONE else {
            throw lastError(db)
        }

        let fillLocalIDSQL = """
        UPDATE meetings AS child
        SET follow_up_to_id = (
                SELECT predecessor.id
                FROM meetings AS predecessor
                WHERE predecessor.cloud_record_name = child.follow_up_to_record_name
                  AND predecessor.deleted_at IS NULL
                  AND predecessor.id != child.id
                LIMIT 1
            )
        WHERE child.deleted_at IS NULL
          AND child.follow_up_to_record_name IS NOT NULL
          AND child.follow_up_to_record_name != ''
          AND (
              child.follow_up_to_id IS NULL
              OR NOT EXISTS (
                  SELECT 1
                  FROM meetings AS current_predecessor
                  WHERE current_predecessor.id = child.follow_up_to_id
                    AND current_predecessor.deleted_at IS NULL
              )
          )
          AND EXISTS (
              SELECT 1
              FROM meetings AS predecessor
              WHERE predecessor.cloud_record_name = child.follow_up_to_record_name
                AND predecessor.deleted_at IS NULL
                AND predecessor.id != child.id
          )
        """
        var fillLocalID: OpaquePointer?
        guard sqlite3_prepare_v2(db, fillLocalIDSQL, -1, &fillLocalID, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(fillLocalID) }
        guard try GlobalSearchIndex.stepSourceWrite(fillLocalID) == SQLITE_DONE else {
            throw lastError(db)
        }
    }

    private func makeSyncDictationRecord(_ statement: OpaquePointer?) -> SyncTextRecord? {
        guard let recordName = optionalStringColumn(statement, index: 0), !recordName.isEmpty else { return nil }
        let timestamp = stringColumn(statement, index: 3)
        let createdAt = parseISODate(timestamp) ?? Date()
        let startedAt = parseOptionalISODate(statement, index: 4)
        let endedAt = parseOptionalISODate(statement, index: 5)
        let updatedAt = dateFromUnixColumn(statement, index: 9) ?? endedAt ?? createdAt
        let localSource = normalizedSourceColumn(from: statement, index: 8)
        let source = cloudSyncDeviceSource(localSource)
        return SyncTextRecord(
            id: recordName,
            kind: .dictation,
            text: stringColumn(statement, index: 1),
            source: source,
            localSource: localSource,
            createdAt: createdAt,
            updatedAt: updatedAt,
            startedAt: startedAt,
            endedAt: endedAt,
            durationSeconds: sqlite3_column_double(statement, 6),
            wordCount: Int(sqlite3_column_int(statement, 7)),
            isDeleted: sqlite3_column_type(statement, 10) != SQLITE_NULL,
            cloudChangeTag: optionalStringColumn(statement, index: 11),
            cloudSystemFields: optionalDataColumn(statement, index: 12)
        )
    }

    private func makeSyncMeetingRecord(_ statement: OpaquePointer?) -> SyncTextRecord? {
        guard let recordName = optionalStringColumn(statement, index: 0), !recordName.isEmpty else { return nil }
        let startTime = stringColumn(statement, index: 5)
        let createdAt = parseISODate(startTime) ?? Date()
        let duration = sqlite3_column_double(statement, 6)
        let updatedAt = dateFromUnixColumn(statement, index: 10) ?? createdAt
        let rawTranscript = stringColumn(statement, index: 2)
        let localSource = normalizedSourceColumn(from: statement, index: 8)
        let source = cloudSyncDeviceSource(localSource)
        let meetingStatus = MeetingStatus(rawValue: stringColumn(statement, index: 9)) ?? .completed
        return SyncTextRecord(
            id: recordName,
            kind: .meeting,
            title: stringColumn(statement, index: 1),
            text: rawTranscript,
            summaryText: optionalStringColumn(statement, index: 3),
            manualNotes: optionalStringColumn(statement, index: 4),
            previousNotes: optionalStringColumn(statement, index: 16, keepingEmpty: true),
            notesLayoutVersion: Int(sqlite3_column_int(statement, 15)),
            source: source,
            localSource: localSource,
            meetingStatus: meetingStatus,
            createdAt: createdAt,
            updatedAt: updatedAt,
            startedAt: createdAt,
            endedAt: createdAt.addingTimeInterval(duration),
            durationSeconds: duration,
            wordCount: Int(sqlite3_column_int(statement, 7)),
            isDeleted: sqlite3_column_type(statement, 11) != SQLITE_NULL,
            cloudChangeTag: optionalStringColumn(statement, index: 12),
            cloudSystemFields: optionalDataColumn(statement, index: 14),
            followUpToRecordName: optionalStringColumn(statement, index: 13)
        )
    }

    private func normalizedSourceColumn(from statement: OpaquePointer?, index: Int32) -> String? {
        let source = optionalStringColumn(statement, index: index)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return source?.isEmpty == true ? nil : source
    }

    private func cloudSyncDeviceSource(_ localSource: String?) -> String {
        switch localSource {
        case "ios", "iphone":
            return "ios"
        case "macos", "mac":
            return "macos"
        default:
            return "macos"
        }
    }

    private func syncImportSource(for record: SyncTextRecord, fallback: String) -> String {
        if let localSource = normalizedSyncLocalSource(record.localSource, kind: record.kind),
           record.source == "macos" || isMacGeneratedCloudRecordName(record.id, prefix: record.kind.rawValue) {
            return localSource
        }

        switch record.kind {
        case .dictation where isMacGeneratedCloudRecordName(record.id, prefix: "dictation"):
            return "dictation"
        case .meeting where isMacGeneratedCloudRecordName(record.id, prefix: "meeting"):
            return MeetingSource.meeting.rawValue
        default:
            return record.source ?? fallback
        }
    }

    private func normalizedSyncLocalSource(_ source: String?, kind: SyncTextRecordKind) -> String? {
        let normalized = source?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard let normalized, !normalized.isEmpty else { return nil }
        switch kind {
        case .dictation:
            return normalized
        case .meeting:
            return MeetingSource(rawValue: normalized)?.rawValue
        }
    }

    private func repairLegacyMacOriginSources(db: OpaquePointer?) throws {
        try repairLegacyMacOriginSource(
            table: "dictations",
            source: "dictation",
            recordPrefix: "dictation",
            db: db
        )
        try repairLegacyMacOriginSource(
            table: "meetings",
            source: MeetingSource.meeting.rawValue,
            recordPrefix: "meeting",
            db: db
        )
    }

    private func repairLegacyMacOriginSource(
        table: String,
        source: String,
        recordPrefix: String,
        db: OpaquePointer?
    ) throws {
        let selectSQL = """
        SELECT id, cloud_record_name
        FROM \(table)
        WHERE lower(trim(source)) IN ('ios', 'iphone')
          AND cloud_record_name LIKE ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, selectSQL, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, ("\(recordPrefix)-%" as NSString).utf8String, -1, nil)

        var ids: [Int64] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let recordName = stringColumn(statement, index: 1)
            guard isMacGeneratedCloudRecordName(recordName, prefix: recordPrefix) else { continue }
            ids.append(sqlite3_column_int64(statement, 0))
        }

        let updateSQL = """
        UPDATE \(table)
        SET source = ?,
            sync_dirty = 1
        WHERE id = ?
        """
        for id in ids {
            var update: OpaquePointer?
            guard sqlite3_prepare_v2(db, updateSQL, -1, &update, nil) == SQLITE_OK else {
                throw lastError(db)
            }
            defer { sqlite3_finalize(update) }
            sqlite3_bind_text(update, 1, (source as NSString).utf8String, -1, nil)
            sqlite3_bind_int64(update, 2, id)
            guard try GlobalSearchIndex.stepSourceWrite(update) == SQLITE_DONE else {
                throw lastError(db)
            }
        }
    }

    private func isMacGeneratedCloudRecordName(_ recordName: String, prefix: String) -> Bool {
        let marker = "\(prefix)-"
        guard recordName.hasPrefix(marker) else { return false }
        let uuidPart = String(recordName.dropFirst(marker.count))
        return UUID(uuidString: uuidPart) != nil
    }

    private func upsertSyncedDictation(_ record: SyncTextRecord, db: OpaquePointer?) throws -> Bool {
        if let localUpdatedAt = try localUpdatedAt(table: "dictations", recordName: record.id, db: db),
           localUpdatedAt > record.updatedAt.timeIntervalSince1970 {
            return false
        }

        let sql = """
        INSERT INTO dictations (
            timestamp, duration_seconds, raw_text, app_context, word_count, source,
            started_at, ended_at, updated_at, deleted_at, cloud_record_name,
            cloud_change_tag, cloud_system_fields, last_synced_at, sync_dirty
        )
        VALUES (?, ?, ?, '', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
        ON CONFLICT(cloud_record_name) DO UPDATE SET
            timestamp = excluded.timestamp,
            duration_seconds = excluded.duration_seconds,
            raw_text = excluded.raw_text,
            word_count = excluded.word_count,
            source = excluded.source,
            started_at = excluded.started_at,
            ended_at = excluded.ended_at,
            updated_at = excluded.updated_at,
            deleted_at = excluded.deleted_at,
            cloud_change_tag = excluded.cloud_change_tag,
            cloud_system_fields = excluded.cloud_system_fields,
            last_synced_at = excluded.last_synced_at,
            sync_dirty = 0
        WHERE excluded.updated_at > dictations.updated_at
           OR (excluded.updated_at = dictations.updated_at AND dictations.sync_dirty = 0)
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }

        let timestamp = record.endedAt ?? record.createdAt
        sqlite3_bind_text(statement, 1, (formatISODate(timestamp) as NSString).utf8String, -1, nil)
        sqlite3_bind_double(statement, 2, record.durationSeconds)
        sqlite3_bind_text(statement, 3, (record.text as NSString).utf8String, -1, nil)
        sqlite3_bind_int(statement, 4, Int32(record.wordCount))
        sqlite3_bind_text(statement, 5, (syncImportSource(for: record, fallback: "icloud") as NSString).utf8String, -1, nil)
        bindOptionalText(record.startedAt.map(formatISODate), at: 6, statement: statement)
        bindOptionalText(record.endedAt.map(formatISODate), at: 7, statement: statement)
        sqlite3_bind_double(statement, 8, record.updatedAt.timeIntervalSince1970)
        bindOptionalDouble(record.isDeleted ? record.updatedAt.timeIntervalSince1970 : nil, at: 9, statement: statement)
        sqlite3_bind_text(statement, 10, (record.id as NSString).utf8String, -1, nil)
        bindOptionalText(record.cloudChangeTag, at: 11, statement: statement)
        bindOptionalBlob(record.cloudSystemFields, at: 12, statement: statement)
        sqlite3_bind_double(statement, 13, Date().timeIntervalSince1970)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
        return sqlite3_changes(db) > 0
    }

    private func upsertSyncedMeeting(_ record: SyncTextRecord, db: OpaquePointer?) throws -> Bool {
        if let localUpdatedAt = try localUpdatedAt(table: "meetings", recordName: record.id, db: db),
           localUpdatedAt > record.updatedAt.timeIntervalSince1970 {
            return false
        }

        let start = record.startedAt ?? record.createdAt
        let end = record.endedAt ?? start.addingTimeInterval(record.durationSeconds)
        let followUpRecordName = normalizedFollowUpRecordName(record.followUpToRecordName, recordName: record.id)
        let sql = """
        INSERT INTO meetings (
            title, calendar_event_id, start_time, end_time, duration_seconds,
            raw_transcript, formatted_notes, mic_audio_path, system_audio_path,
            saved_recording_path, meeting_status, manual_notes, word_count, source,
            follow_up_to_id, follow_up_to_record_name, updated_at, deleted_at, cloud_record_name, cloud_change_tag,
            cloud_system_fields, last_synced_at, sync_dirty, notes_layout_version, previous_notes
        )
        VALUES (?, NULL, ?, ?, ?, ?, ?, NULL, NULL, NULL, ?, ?, ?, ?,
                (SELECT id FROM meetings WHERE cloud_record_name = ? AND deleted_at IS NULL LIMIT 1),
                ?, ?, ?, ?, ?, ?, ?, 0, ?, ?)
        ON CONFLICT(cloud_record_name) DO UPDATE SET
            title = excluded.title,
            start_time = excluded.start_time,
            end_time = excluded.end_time,
            duration_seconds = excluded.duration_seconds,
            raw_transcript = excluded.raw_transcript,
            transcription_model_name = CASE WHEN excluded.raw_transcript IS meetings.raw_transcript
                THEN meetings.transcription_model_name ELSE NULL END,
            formatted_notes = excluded.formatted_notes,
            meeting_status = excluded.meeting_status,
            manual_notes = excluded.manual_notes,
            previous_notes = CASE WHEN excluded.deleted_at IS NOT NULL THEN NULL ELSE COALESCE(excluded.previous_notes, meetings.previous_notes) END,
            notes_layout_version = MAX(meetings.notes_layout_version, excluded.notes_layout_version),
            word_count = excluded.word_count,
            source = excluded.source,
            follow_up_to_id = excluded.follow_up_to_id,
            follow_up_to_record_name = excluded.follow_up_to_record_name,
            updated_at = excluded.updated_at,
            deleted_at = excluded.deleted_at,
            cloud_change_tag = excluded.cloud_change_tag,
            cloud_system_fields = excluded.cloud_system_fields,
            last_synced_at = excluded.last_synced_at,
            sync_dirty = 0
        WHERE excluded.updated_at > meetings.updated_at
           OR (excluded.updated_at = meetings.updated_at AND meetings.sync_dirty = 0)
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_text(statement, 1, ((record.title ?? "Meeting") as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 2, (formatISODate(start) as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 3, (formatISODate(end) as NSString).utf8String, -1, nil)
        sqlite3_bind_double(statement, 4, record.durationSeconds)
        let rawTranscript = record.speakerTranscript ?? record.text
        sqlite3_bind_text(statement, 5, (rawTranscript as NSString).utf8String, -1, nil)
        bindOptionalText(record.summaryText, at: 6, statement: statement)
        let meetingStatus = record.meetingStatus ?? .completed
        sqlite3_bind_text(statement, 7, (meetingStatus.rawValue as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 8, ((record.manualNotes ?? "") as NSString).utf8String, -1, nil)
        sqlite3_bind_int(statement, 9, Int32(record.wordCount))
        sqlite3_bind_text(statement, 10, (syncImportSource(for: record, fallback: MeetingSource.meeting.rawValue) as NSString).utf8String, -1, nil)
        bindOptionalText(followUpRecordName, at: 11, statement: statement)
        bindOptionalText(followUpRecordName, at: 12, statement: statement)
        sqlite3_bind_double(statement, 13, record.updatedAt.timeIntervalSince1970)
        bindOptionalDouble(record.isDeleted ? record.updatedAt.timeIntervalSince1970 : nil, at: 14, statement: statement)
        sqlite3_bind_text(statement, 15, (record.id as NSString).utf8String, -1, nil)
        bindOptionalText(record.cloudChangeTag, at: 16, statement: statement)
        bindOptionalBlob(record.cloudSystemFields, at: 17, statement: statement)
        sqlite3_bind_double(statement, 18, Date().timeIntervalSince1970)
        sqlite3_bind_int(statement, 19, Int32(record.notesLayoutVersion == 1 ? 1 : 0))
        bindOptionalText(record.isDeleted ? nil : record.previousNotes, at: 20, statement: statement)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else {
            throw lastError(db)
        }
        return sqlite3_changes(db) > 0
    }

    private func normalizedFollowUpRecordName(_ followUpRecordName: String?, recordName: String) -> String? {
        let trimmed = followUpRecordName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty, trimmed != recordName else { return nil }
        return trimmed
    }

    private func localUpdatedAt(table: String, recordName: String, db: OpaquePointer?) throws -> Double? {
        let sql = "SELECT updated_at FROM \(table) WHERE cloud_record_name = ? LIMIT 1"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (recordName as NSString).utf8String, -1, nil)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return sqlite3_column_double(statement, 0)
    }

    private func makeDictationRecord(_ statement: OpaquePointer?) -> DictationRecord {
        let trace: ComputerUseTraceRecord?
        if sqlite3_column_type(statement, 9) == SQLITE_NULL {
            trace = nil
        } else {
            let traceJSON = stringColumn(statement, index: 12)
            let events = (try? JSONDecoder().decode(
                [ComputerUseTraceEvent].self,
                from: Data(traceJSON.utf8)
            )) ?? []
            trace = ComputerUseTraceRecord(
                id: sqlite3_column_int64(statement, 9),
                dictationID: sqlite3_column_int64(statement, 0),
                finalStatus: stringColumn(statement, index: 10),
                finalMessage: stringColumn(statement, index: 11),
                events: events,
                createdAt: stringColumn(statement, index: 13)
            )
        }

        var record = DictationRecord(
            id: sqlite3_column_int64(statement, 0),
            timestamp: stringColumn(statement, index: 1),
            durationSeconds: sqlite3_column_double(statement, 2),
            rawText: stringColumn(statement, index: 3),
            appContext: stringColumn(statement, index: 4),
            wordCount: Int(sqlite3_column_int(statement, 5)),
            source: stringColumn(statement, index: 6),
            targetAppName: optionalStringColumn(statement, index: 7),
            targetAppBundleID: optionalStringColumn(statement, index: 8),
            computerUseTrace: trace
        )
        record.hasRetainedAudio = sqlite3_column_int(statement, 14) != 0
        record.waveformPreview = optionalDataColumn(statement, index: 15)
        return record
    }

    private func makeMeetingRecord(_ statement: OpaquePointer?) -> MeetingRecord {
        let folderID: Int64? = sqlite3_column_type(statement, 7) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 7)
        let calendarEventID: String? = sqlite3_column_type(statement, 8) == SQLITE_NULL ? nil : stringColumn(statement, index: 8)
        let micAudioPath: String? = sqlite3_column_type(statement, 9) == SQLITE_NULL ? nil : stringColumn(statement, index: 9)
        let systemAudioPath: String? = sqlite3_column_type(statement, 10) == SQLITE_NULL ? nil : stringColumn(statement, index: 10)
        let savedRecordingPath: String? = sqlite3_column_type(statement, 11) == SQLITE_NULL ? nil : stringColumn(statement, index: 11)
        let status = MeetingStatus(rawValue: stringColumn(statement, index: 12)) ?? .completed
        let manualNotes = stringColumn(statement, index: 13)
        let selectedTemplateID: String? = sqlite3_column_type(statement, 14) == SQLITE_NULL ? nil : stringColumn(statement, index: 14)
        let selectedTemplateName: String? = sqlite3_column_type(statement, 15) == SQLITE_NULL ? nil : stringColumn(statement, index: 15)
        let selectedTemplateKind: MeetingTemplateKind? = sqlite3_column_type(statement, 16) == SQLITE_NULL
            ? nil
            : MeetingTemplateKind(rawValue: stringColumn(statement, index: 16))
        let selectedTemplatePrompt: String? = sqlite3_column_type(statement, 17) == SQLITE_NULL ? nil : stringColumn(statement, index: 17)
        let source = MeetingSource(rawValue: stringColumn(statement, index: 18)) ?? .meeting
        let followUpToID: Int64? = sqlite3_column_type(statement, 19) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 19)
        let followUpToRecordName = optionalStringColumn(statement, index: 20)
        let calendarSource = optionalStringColumn(statement, index: 22)
            .flatMap(CalendarOccurrenceReference.Provider.init(rawValue:))
        let calendarOccurrenceStart: Date? = sqlite3_column_type(statement, 25) == SQLITE_NULL
            ? nil
            : Date(timeIntervalSince1970: sqlite3_column_double(statement, 25))
        let calendarOccurrence: CalendarOccurrenceReference?
        if let calendarSource, let calendarEventID, let calendarOccurrenceStart {
            calendarOccurrence = CalendarOccurrenceReference(
                provider: calendarSource,
                calendarID: optionalStringColumn(statement, index: 23),
                eventID: calendarEventID,
                seriesID: optionalStringColumn(statement, index: 24),
                originalStartTime: calendarOccurrenceStart
            )
        } else {
            calendarOccurrence = nil
        }
        return MeetingRecord(
            id: sqlite3_column_int64(statement, 0),
            title: stringColumn(statement, index: 1),
            startTime: stringColumn(statement, index: 2),
            durationSeconds: sqlite3_column_double(statement, 3),
            rawTranscript: stringColumn(statement, index: 4),
            formattedNotes: stringColumn(statement, index: 5),
            wordCount: Int(sqlite3_column_int(statement, 6)),
            folderID: folderID,
            calendarEventID: calendarEventID,
            calendarOccurrence: calendarOccurrence,
            micAudioPath: micAudioPath,
            systemAudioPath: systemAudioPath,
            savedRecordingPath: savedRecordingPath,
            status: status,
            manualNotes: manualNotes,
            previousNotes: optionalStringColumn(statement, index: 28, keepingEmpty: true),
            notesLayoutVersion: Int(sqlite3_column_int(statement, 27)),
            selectedTemplateID: selectedTemplateID,
            selectedTemplateName: selectedTemplateName,
            selectedTemplateKind: selectedTemplateKind,
            selectedTemplatePrompt: selectedTemplatePrompt,
            source: source,
            followUpToID: followUpToID,
            followUpToRecordName: followUpToRecordName,
            visualContext: optionalStringColumn(statement, index: 26),
            transcriptionModelName: optionalStringColumn(statement, index: 29)
        )
    }

    func withChatDatabase<T>(_ operation: (OpaquePointer?) throws -> T) throws -> T {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        return try operation(db)
    }

    private func openDatabase() throws -> OpaquePointer? {
        if !readOnly {
            try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        var db: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(databaseURL.path, &db, flags | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let error = lastError(db)
            sqlite3_close(db)
            throw error
        }
        do {
            guard sqlite3_busy_timeout(db, 5_000) == SQLITE_OK else { throw lastError(db) }
            if !readOnly {
                guard sqlite3_exec(db, "PRAGMA foreign_keys=ON", nil, nil, nil) == SQLITE_OK,
                      sqlite3_exec(db, "PRAGMA journal_mode=WAL", nil, nil, nil) == SQLITE_OK else { throw lastError(db) }
            }
            return db
        } catch {
            sqlite3_close(db)
            throw error
        }
    }

    private func exec(_ sql: String, db: OpaquePointer?) throws {
        // Match sqlite3_exec's multi-statement behavior, but give each source
        // statement the same narrowly scoped FTS recovery as bound writes.
        try sql.withCString { start in
            var cursor = start
            while cursor.pointee != 0 {
                var statement: OpaquePointer?
                var tail: UnsafePointer<CChar>?
                guard sqlite3_prepare_v2(db, cursor, -1, &statement, &tail) == SQLITE_OK else { throw lastError(db) }
                defer { sqlite3_finalize(statement) }
                if let statement {
                    var status = try GlobalSearchIndex.stepSourceWrite(statement)
                    while status == SQLITE_ROW { status = try GlobalSearchIndex.stepSourceWrite(statement) }
                    guard status == SQLITE_DONE else { throw lastError(db) }
                }
                guard let tail, tail > cursor else { break }
                cursor = tail
            }
        }
    }

    private func lastError(_ db: OpaquePointer?) -> NSError {
        NSError(
            domain: "MuesliDB",
            code: Int(sqlite3_errcode(db)),
            userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))]
        )
    }

    private func stringColumn(_ statement: OpaquePointer?, index: Int32) -> String {
        guard let pointer = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: pointer)
    }

    private func optionalStringColumn(_ statement: OpaquePointer?, index: Int32, keepingEmpty: Bool = false) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let pointer = sqlite3_column_text(statement, index) else {
            return nil
        }
        let value = String(cString: pointer)
        return value.isEmpty && !keepingEmpty ? nil : value
    }

    private func optionalDataColumn(_ statement: OpaquePointer?, index: Int32) -> Data? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        let count = Int(sqlite3_column_bytes(statement, index))
        guard count > 0, let bytes = sqlite3_column_blob(statement, index) else { return Data() }
        return Data(bytes: bytes, count: count)
    }

    private func bindOptionalText(_ value: String?, at index: Int32, statement: OpaquePointer?) {
        if let value {
            sqlite3_bind_text(statement, index, (value as NSString).utf8String, -1, nil)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    private func bindOptionalBlob(_ value: Data?, at index: Int32, statement: OpaquePointer?) {
        guard let value else {
            sqlite3_bind_null(statement, index)
            return
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = value.withUnsafeBytes {
            sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(value.count), transient)
        }
    }

    private func bindOptionalDouble(_ value: Double?, at index: Int32, statement: OpaquePointer?) {
        if let value {
            sqlite3_bind_double(statement, index, value)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    private func parseOptionalISODate(_ statement: OpaquePointer?, index: Int32) -> Date? {
        optionalStringColumn(statement, index: index).flatMap(parseISODate)
    }

    private func parseISODate(_ value: String) -> Date? {
        Self.iso8601FormatterLock.lock()
        defer { Self.iso8601FormatterLock.unlock() }
        return Self.iso8601Formatter.date(from: value)
    }

    private func formatISODate(_ date: Date) -> String {
        Self.iso8601FormatterLock.lock()
        defer { Self.iso8601FormatterLock.unlock() }
        return Self.iso8601Formatter.string(from: date)
    }

    private func dateFromUnixColumn(_ statement: OpaquePointer?, index: Int32) -> Date? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        let value = sqlite3_column_double(statement, index)
        guard value > 0 else { return nil }
        return Date(timeIntervalSince1970: value)
    }

    private func dictationStreaks(
        fromDate: String?,
        toDate: String?,
        origin: RecordOriginFilter,
        targetApplication: DictationTargetApplication?,
        db: OpaquePointer?
    ) throws -> (current: Int, longest: Int) {
        let filter = historyFilterConditions(
            alias: nil,
            dateColumn: "timestamp",
            fromDate: fromDate,
            toDate: toDate,
            origin: origin,
            targetApplication: targetApplication
        )
        let sql = """
        SELECT DISTINCT date(timestamp) AS used_day
        FROM dictations
        WHERE \(filter.conditions.joined(separator: " AND "))
        ORDER BY used_day ASC
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        for (index, value) in filter.boundValues.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), (value as NSString).utf8String, -1, nil)
        }

        var days: [Date] = []
        let formatter = ISO8601DateFormatter()
        while sqlite3_step(statement) == SQLITE_ROW {
            let raw = stringColumn(statement, index: 0)
            if let date = formatter.date(from: "\(raw)T00:00:00Z") {
                days.append(date)
            }
        }
        return Self.computeStreak(days: days)
    }

    private func historyFilterConditions(
        alias: String?,
        dateColumn: String,
        fromDate: String?,
        toDate: String?,
        origin: RecordOriginFilter,
        targetApplication: DictationTargetApplication? = nil
    ) -> (conditions: [String], boundValues: [String]) {
        let prefix = alias.map { "\($0)." } ?? ""
        var conditions = ["\(prefix)deleted_at IS NULL"]
        var boundValues: [String] = []
        if let fromDate {
            conditions.append("\(prefix)\(dateColumn) >= ?")
            boundValues.append(fromDate)
        }
        if let toDate {
            conditions.append("\(prefix)\(dateColumn) <= ?")
            boundValues.append(toDate)
        }
        switch origin {
        case .all:
            break
        case .thisMac:
            conditions.append("LOWER(TRIM(COALESCE(\(prefix)source, ''))) <> 'ios'")
        case .fromIPhone:
            conditions.append("LOWER(TRIM(COALESCE(\(prefix)source, ''))) = 'ios'")
        }
        if let targetApplication {
            if let bundleID = targetApplication.bundleID, !bundleID.isEmpty {
                conditions.append("TRIM(COALESCE(\(prefix)target_app_bundle_id, '')) = ?")
                boundValues.append(bundleID)
            } else {
                conditions.append("TRIM(COALESCE(\(prefix)target_app_bundle_id, '')) = ''")
                conditions.append("LOWER(TRIM(COALESCE(\(prefix)target_app_name, ''))) = LOWER(?)")
                boundValues.append(targetApplication.name)
            }
        }
        return (conditions, boundValues)
    }

    /// Quill originally stored the generated output's word count. Analytics should
    /// instead describe what the user spoke, while the full output remains history.
    private func backfillQuillStatisticsIfNeeded(db: OpaquePointer?) throws {
        guard !(try localMigrationCompleted(Self.quillStatisticsBackfillMigration, db: db)) else {
            return
        }

        try exec("BEGIN IMMEDIATE TRANSACTION", db: db)
        do {
            if !(try localMigrationCompleted(Self.quillStatisticsBackfillMigration, db: db)) {
                let selectSQL = """
                SELECT d.id, t.trace_json
                FROM dictations d
                LEFT JOIN computer_use_traces t ON t.dictation_id = d.id
                WHERE LOWER(TRIM(COALESCE(d.source, ''))) = 'quil'
                """
                var select: OpaquePointer?
                guard sqlite3_prepare_v2(db, selectSQL, -1, &select, nil) == SQLITE_OK else {
                    throw lastError(db)
                }
                defer { sqlite3_finalize(select) }

                let updateSQL = """
                UPDATE dictations
                SET word_count = ?,
                    updated_at = MAX(updated_at, ?),
                    sync_dirty = 1
                WHERE id = ?
                """
                var update: OpaquePointer?
                guard sqlite3_prepare_v2(db, updateSQL, -1, &update, nil) == SQLITE_OK else {
                    throw lastError(db)
                }
                defer { sqlite3_finalize(update) }

                let migrationTime = Date().timeIntervalSince1970
                while sqlite3_step(select) == SQLITE_ROW {
                    let dictationID = sqlite3_column_int64(select, 0)
                    guard let traceJSON = optionalStringColumn(select, index: 1),
                          let data = traceJSON.data(using: .utf8),
                          let events = try? JSONDecoder().decode([ComputerUseTraceEvent].self, from: data),
                          let instruction = events.first(where: { $0.kind == "quil_instruction" })?.body,
                          !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    else {
                        // Computer-use traces are device-local. A synced Quill row can
                        // legitimately have only the already-correct prompt word count.
                        continue
                    }

                    sqlite3_reset(update)
                    sqlite3_clear_bindings(update)
                    sqlite3_bind_int(update, 1, Int32(Self.countWords(in: instruction)))
                    sqlite3_bind_double(update, 2, migrationTime)
                    sqlite3_bind_int64(update, 3, dictationID)
                    guard try GlobalSearchIndex.stepSourceWrite(update) == SQLITE_DONE else { throw lastError(db) }
                }

                let markSQL = """
                INSERT INTO local_migrations (identifier, completed_at)
                VALUES (?, CAST(strftime('%s', 'now') AS REAL))
                """
                var mark: OpaquePointer?
                guard sqlite3_prepare_v2(db, markSQL, -1, &mark, nil) == SQLITE_OK else {
                    throw lastError(db)
                }
                defer { sqlite3_finalize(mark) }
                sqlite3_bind_text(
                    mark,
                    1,
                    (Self.quillStatisticsBackfillMigration as NSString).utf8String,
                    -1,
                    nil
                )
                guard try GlobalSearchIndex.stepSourceWrite(mark) == SQLITE_DONE else { throw lastError(db) }
            }
            try exec("COMMIT", db: db)
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private func localMigrationCompleted(_ identifier: String, db: OpaquePointer?) throws -> Bool {
        let sql = "SELECT EXISTS(SELECT 1 FROM local_migrations WHERE identifier = ?)"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (identifier as NSString).utf8String, -1, nil)
        guard sqlite3_step(statement) == SQLITE_ROW else { throw lastError(db) }
        return sqlite3_column_int(statement, 0) != 0
    }

    private func backfillLegacyTargetApplicationsIfNeeded(db: OpaquePointer?) throws {
        guard !(try targetApplicationBackfillCompleted(db: db)) else { return }

        try exec("BEGIN IMMEDIATE TRANSACTION", db: db)
        do {
            if !(try targetApplicationBackfillCompleted(db: db)) {
                try exec(
                    """
                    WITH contexts AS (
                        SELECT id,
                               TRIM(SUBSTR(app_context, 1, INSTR(app_context, '|') - 1)) AS app_name,
                               SUBSTR(app_context, INSTR(app_context, '|') + 1) AS remainder
                        FROM dictations
                        WHERE target_app_name IS NULL
                          AND target_app_bundle_id IS NULL
                          AND INSTR(app_context, '|') > 0
                          AND LOWER(TRIM(COALESCE(source, ''))) NOT IN ('ios', 'cua')
                    ), parsed AS (
                        SELECT id, app_name,
                               TRIM(CASE WHEN INSTR(remainder, '|') > 0
                                   THEN SUBSTR(remainder, 1, INSTR(remainder, '|') - 1)
                                   ELSE remainder
                               END) AS bundle_id
                        FROM contexts
                    )
                    UPDATE dictations
                    SET target_app_name = parsed.app_name,
                        target_app_bundle_id = parsed.bundle_id
                    FROM parsed
                    WHERE dictations.id = parsed.id
                      AND parsed.app_name <> ''
                      AND parsed.bundle_id <> '';
                    INSERT INTO local_migrations (identifier, completed_at)
                    VALUES ('\(Self.targetApplicationBackfillMigration)', CAST(strftime('%s', 'now') AS REAL));
                    """,
                    db: db
                )
            }
            try exec("COMMIT", db: db)
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private func targetApplicationBackfillCompleted(db: OpaquePointer?) throws -> Bool {
        let sql = """
        SELECT EXISTS(
            SELECT 1 FROM local_migrations
            WHERE identifier = '\(Self.targetApplicationBackfillMigration)'
        )
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw lastError(db) }
        return sqlite3_column_int(statement, 0) != 0
    }

    private static func computeStreak(days: [Date]) -> (current: Int, longest: Int) {
        let calendar = Calendar.current
        let normalized = days
            .map { calendar.startOfDay(for: $0) }
            .sorted()
        guard !normalized.isEmpty else { return (0, 0) }

        var longest = 1
        var run = 1
        for index in 1..<normalized.count {
            let previous = normalized[index - 1]
            let current = normalized[index]
            if let next = calendar.date(byAdding: .day, value: 1, to: previous), calendar.isDate(next, inSameDayAs: current) {
                run += 1
            } else if !calendar.isDate(previous, inSameDayAs: current) {
                longest = max(longest, run)
                run = 1
            }
        }
        longest = max(longest, run)

        let today = calendar.startOfDay(for: Date())
        let anchor: Date
        if calendar.isDate(normalized.last!, inSameDayAs: today) {
            anchor = today
        } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: today),
                  calendar.isDate(normalized.last!, inSameDayAs: yesterday) {
            anchor = yesterday
        } else {
            return (0, longest)
        }

        var current = 0
        var cursor = anchor
        let set = Set(normalized)
        while set.contains(cursor) {
            current += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: cursor) else { break }
            cursor = previous
        }
        return (current, longest)
    }
}

extension DictationStore {
    /// The import folder, meetings and local provenance are committed together.
    /// The folder is created only when a new meeting is inserted. Existing records, including
    /// tombstones and records received through sync, are left untouched on repeat import.
    public func importGranola(_ records: [GranolaImportRecord]) throws -> GranolaImportReport {
        guard records.count <= GranolaImport.maximumMeetings else {
            throw GranolaImportError.invalid("Import up to 10,000 meetings at a time.")
        }
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE", db: db)
        var committed = false
        defer { if !committed { try? exec("ROLLBACK", db: db) } }
        try exec("""
            CREATE TABLE IF NOT EXISTS meeting_imports (
                meeting_id INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
                provider TEXT NOT NULL,
                document_id TEXT NOT NULL,
                workspace_name TEXT NOT NULL,
                owner_email TEXT NOT NULL,
                imported_at REAL NOT NULL,
                PRIMARY KEY (provider, document_id)
            )
            """, db: db)
        func prepare(_ sql: String) throws -> OpaquePointer? {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
            return statement
        }
        func text(_ value: String, _ index: Int32, _ statement: OpaquePointer?) {
            sqlite3_bind_text(statement, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        var destinationFolderID: Int64?
        func importFolder() throws -> Int64 {
            if let destinationFolderID { return destinationFolderID }
            let find = try prepare("SELECT id FROM meeting_folders WHERE name = ? AND parent_id IS NULL ORDER BY id LIMIT 1")
            defer { sqlite3_finalize(find) }
            text("Granola", 1, find)
            let step = sqlite3_step(find)
            if step == SQLITE_ROW {
                let id = sqlite3_column_int64(find, 0)
                destinationFolderID = id
                return id
            }
            guard step == SQLITE_DONE else { throw lastError(db) }
            let create = try prepare("INSERT INTO meeting_folders (name, parent_id) VALUES (?, NULL)")
            defer { sqlite3_finalize(create) }
            text("Granola", 1, create)
            guard try GlobalSearchIndex.stepSourceWrite(create) == SQLITE_DONE else { throw lastError(db) }
            let id = sqlite3_last_insert_rowid(db)
            destinationFolderID = id
            return id
        }
        let exists = try prepare("""
            SELECT 1 FROM meetings WHERE cloud_record_name = ?
            UNION ALL SELECT 1 FROM meeting_imports WHERE provider = 'granola' AND document_id = ? LIMIT 1
            """)
        defer { sqlite3_finalize(exists) }
        let insert = try prepare("""
            INSERT INTO meetings (title, start_time, end_time, duration_seconds, raw_transcript,
                formatted_notes, manual_notes, word_count, source, folder_id, meeting_status,
                updated_at, sync_dirty, cloud_record_name)
            VALUES (?, ?, NULL, 0, ?, ?, ?, ?, 'granola_import', ?, 'completed', ?, 1, ?)
            """)
        defer { sqlite3_finalize(insert) }
        let provenance = try prepare("""
            INSERT INTO meeting_imports (meeting_id, provider, document_id, workspace_name, owner_email, imported_at)
            VALUES (?, 'granola', ?, ?, ?, ?)
            """)
        defer { sqlite3_finalize(provenance) }
        var imported = 0, skipped = 0
        for record in records {
            sqlite3_reset(exists); sqlite3_clear_bindings(exists)
            text(record.syncIdentity, 1, exists); text(record.id, 2, exists)
            let step = sqlite3_step(exists)
            if step == SQLITE_ROW { skipped += 1; continue }
            guard step == SQLITE_DONE else { throw lastError(db) }
            sqlite3_reset(insert); sqlite3_clear_bindings(insert)
            text(record.title, 1, insert); text(formatISODate(record.createdAt), 2, insert)
            text(record.transcript, 3, insert); text(record.summary, 4, insert); text(record.notes, 5, insert)
            sqlite3_bind_int64(insert, 6, Int64(Self.countWords(in: record.transcript) + Self.countWords(in: record.notes)))
            sqlite3_bind_int64(insert, 7, try importFolder())
            sqlite3_bind_double(insert, 8, Date().timeIntervalSince1970)
            text(record.syncIdentity, 9, insert)
            guard try GlobalSearchIndex.stepSourceWrite(insert) == SQLITE_DONE else { throw lastError(db) }
            let meetingID = sqlite3_last_insert_rowid(db)
            sqlite3_reset(provenance); sqlite3_clear_bindings(provenance)
            sqlite3_bind_int64(provenance, 1, meetingID)
            text(record.id, 2, provenance); text(record.workspace, 3, provenance); text(record.ownerEmail, 4, provenance)
            sqlite3_bind_double(provenance, 5, Date().timeIntervalSince1970)
            guard try GlobalSearchIndex.stepSourceWrite(provenance) == SQLITE_DONE else { throw lastError(db) }
            imported += 1
        }
        // Finalize the existence cursor before committing when the last record was a duplicate.
        sqlite3_reset(exists)
        try exec("COMMIT", db: db)
        committed = true
        return GranolaImportReport(imported: imported, skipped: skipped)
    }
}

// MARK: - iCloud settings sync (dictionary, shortcuts, meeting templates)

/// A local settings item as the app currently holds it, before reconciliation.
public struct LocalSettingsItem {
    public var itemID: String
    public var fields: [String: Any]

    public init(itemID: String, fields: [String: Any]) {
        self.itemID = itemID
        self.fields = fields
    }
}

extension DictationStore {
    static let requeueSettingsSyncItemsSQL = """
    UPDATE settings_sync_items
    SET cloud_change_tag = NULL,
        cloud_system_fields = NULL,
        last_synced_at = NULL,
        sync_dirty = 1
    """

    private static let settingsItemColumns = """
    record_name, item_type, item_id, payload, created_at, updated_at, deleted_at,
    cloud_change_tag, cloud_system_fields
    """

    private func makeSettingsItem(_ statement: OpaquePointer?) -> SyncSettingsItem? {
        guard let type = SyncSettingsItemType(rawValue: stringColumn(statement, index: 1)) else { return nil }
        let isDeleted = sqlite3_column_type(statement, 6) != SQLITE_NULL
        return SyncSettingsItem(
            itemType: type,
            itemID: stringColumn(statement, index: 2),
            payload: optionalDataColumn(statement, index: 3),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 4)),
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 5)),
            isDeleted: isDeleted,
            cloudChangeTag: sqlite3_column_type(statement, 7) == SQLITE_NULL ? nil : stringColumn(statement, index: 7),
            cloudSystemFields: optionalDataColumn(statement, index: 8)
        )
    }

    private func settingsItems(where clause: String, db: OpaquePointer?, bind: (OpaquePointer?) -> Void = { _ in }) throws -> [SyncSettingsItem] {
        let sql = "SELECT \(Self.settingsItemColumns) FROM settings_sync_items WHERE \(clause)"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        bind(statement)
        var items: [SyncSettingsItem] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let item = makeSettingsItem(statement) { items.append(item) }
        }
        return items
    }

    /// Records local additions, edits and removals of one item type. Rows waiting
    /// to be projected into the app's settings are skipped: they carry a newer
    /// remote change that the app has not applied yet, so their absence or older
    /// content locally is not a user edit. Returns the number of rows marked dirty.
    @discardableResult
    public func reconcileLocalSettingsItems(
        type: SyncSettingsItemType,
        items: [LocalSettingsItem],
        now: Date = Date()
    ) throws -> Int {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE TRANSACTION", db: db)
        do {
            struct Row { var payload: Data?; var isDeleted: Bool; var needsProjection: Bool }
            var rows: [String: Row] = [:]
            let selectSQL = """
            SELECT record_name, payload, deleted_at, needs_projection
            FROM settings_sync_items WHERE item_type = ?
            """
            var select: OpaquePointer?
            guard sqlite3_prepare_v2(db, selectSQL, -1, &select, nil) == SQLITE_OK else { throw lastError(db) }
            sqlite3_bind_text(select, 1, (type.rawValue as NSString).utf8String, -1, nil)
            while sqlite3_step(select) == SQLITE_ROW {
                rows[stringColumn(select, index: 0)] = Row(
                    payload: optionalDataColumn(select, index: 1),
                    isDeleted: sqlite3_column_type(select, 2) != SQLITE_NULL,
                    needsProjection: sqlite3_column_int(select, 3) != 0
                )
            }
            sqlite3_finalize(select)

            let upsertSQL = """
            INSERT INTO settings_sync_items (
                record_name, item_type, item_id, payload, created_at, updated_at,
                deleted_at, sync_dirty, needs_projection
            ) VALUES (?, ?, ?, ?, ?, ?, NULL, 1, 0)
            ON CONFLICT(record_name) DO UPDATE SET
                payload = excluded.payload,
                updated_at = excluded.updated_at,
                deleted_at = NULL,
                sync_dirty = 1
            """
            let tombstoneSQL = """
            UPDATE settings_sync_items
            SET payload = NULL, updated_at = ?, deleted_at = ?, sync_dirty = 1
            WHERE record_name = ?
            """
            var changed = 0
            var seen = Set<String>()
            for item in items {
                let recordName = SettingsSyncContract.recordName(itemType: type, itemID: item.itemID)
                guard seen.insert(recordName).inserted else { continue }
                let existing = rows[recordName]
                if existing?.needsProjection == true { continue }
                let payload = SettingsSyncContract.payload(known: item.fields, base: existing?.payload)
                if let existing, !existing.isDeleted, existing.payload == payload { continue }

                var upsert: OpaquePointer?
                guard sqlite3_prepare_v2(db, upsertSQL, -1, &upsert, nil) == SQLITE_OK else { throw lastError(db) }
                defer { sqlite3_finalize(upsert) }
                sqlite3_bind_text(upsert, 1, (recordName as NSString).utf8String, -1, nil)
                sqlite3_bind_text(upsert, 2, (type.rawValue as NSString).utf8String, -1, nil)
                sqlite3_bind_text(upsert, 3, (item.itemID as NSString).utf8String, -1, nil)
                bindOptionalBlob(payload, at: 4, statement: upsert)
                sqlite3_bind_double(upsert, 5, now.timeIntervalSince1970)
                sqlite3_bind_double(upsert, 6, now.timeIntervalSince1970)
                guard try GlobalSearchIndex.stepSourceWrite(upsert) == SQLITE_DONE else { throw lastError(db) }
                changed += 1
            }

            for (recordName, row) in rows where !row.isDeleted && !row.needsProjection && !seen.contains(recordName) {
                var tombstone: OpaquePointer?
                guard sqlite3_prepare_v2(db, tombstoneSQL, -1, &tombstone, nil) == SQLITE_OK else { throw lastError(db) }
                defer { sqlite3_finalize(tombstone) }
                sqlite3_bind_double(tombstone, 1, now.timeIntervalSince1970)
                sqlite3_bind_double(tombstone, 2, now.timeIntervalSince1970)
                sqlite3_bind_text(tombstone, 3, (recordName as NSString).utf8String, -1, nil)
                guard try GlobalSearchIndex.stepSourceWrite(tombstone) == SQLITE_DONE else { throw lastError(db) }
                changed += 1
            }
            try exec("COMMIT", db: db)
            return changed
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    public func settingsItemsNeedingSync(limit: Int = 200) throws -> [SyncSettingsItem] {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        return try settingsItems(where: "sync_dirty = 1 ORDER BY updated_at ASC LIMIT ?", db: db) {
            sqlite3_bind_int($0, 1, Int32(max(limit, 1)))
        }
    }

    public func hasSettingsItemsNeedingSync() throws -> Bool {
        try !settingsItemsNeedingSync(limit: 1).isEmpty
    }

    public func settingsItemsForSync(recordNames: [String]) throws -> [String: SyncSettingsItem] {
        guard !recordNames.isEmpty else { return [:] }
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        var result: [String: SyncSettingsItem] = [:]
        // Stay well under SQLite's bound-parameter limit.
        for chunk in stride(from: 0, to: recordNames.count, by: 500).map({ Array(recordNames[$0..<min($0 + 500, recordNames.count)]) }) {
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            let items = try settingsItems(where: "record_name IN (\(placeholders))", db: db) { statement in
                for (index, name) in chunk.enumerated() {
                    sqlite3_bind_text(statement, Int32(index + 1), (name as NSString).utf8String, -1, nil)
                }
            }
            for item in items { result[item.recordName] = item }
        }
        return result
    }

    public func settingsItemForSync(recordName: String) throws -> SyncSettingsItem? {
        try settingsItemsForSync(recordNames: [recordName])[recordName]
    }

    /// Applies fetched items with per-item last-writer-wins (contract rule 1), then
    /// merges duplicate vocabulary entries the fetch introduced (rule 4).
    /// Returns the record names whose content was applied.
    @discardableResult
    public func upsertSyncedSettingsItems(_ remoteItems: [SyncSettingsItem], now: Date = Date()) throws -> Set<String> {
        guard !remoteItems.isEmpty else { return [] }
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE TRANSACTION", db: db)
        do {
            var applied = Set<String>()
            for remote in remoteItems {
                let local = try settingsItems(where: "record_name = ?", db: db) {
                    sqlite3_bind_text($0, 1, (remote.recordName as NSString).utf8String, -1, nil)
                }.first
                if let local {
                    let localDirty = try settingsItemIsDirty(recordName: remote.recordName, db: db)
                    let wins = remote.updatedAt > local.updatedAt
                        || (remote.updatedAt == local.updatedAt && !localDirty)
                    guard wins else { continue }
                }
                try writeSettingsItem(remote, dirty: false, syncedAt: now, db: db)
                applied.insert(remote.recordName)
            }
            if applied.contains(where: { $0.hasPrefix(SyncSettingsItemType.vocabulary.rawValue + "-") }) {
                try mergeDuplicateVocabulary(involving: applied, now: now, db: db)
            }
            try exec("COMMIT", db: db)
            return applied
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private func settingsItemIsDirty(recordName: String, db: OpaquePointer?) throws -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT sync_dirty FROM settings_sync_items WHERE record_name = ?", -1, &statement, nil) == SQLITE_OK else {
            throw lastError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (recordName as NSString).utf8String, -1, nil)
        return sqlite3_step(statement) == SQLITE_ROW && sqlite3_column_int(statement, 0) != 0
    }

    private func writeSettingsItem(_ item: SyncSettingsItem, dirty: Bool, syncedAt: Date?, db: OpaquePointer?) throws {
        let sql = """
        INSERT INTO settings_sync_items (
            record_name, item_type, item_id, payload, created_at, updated_at, deleted_at,
            sync_dirty, needs_projection, cloud_change_tag, cloud_system_fields, last_synced_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?)
        ON CONFLICT(record_name) DO UPDATE SET
            payload = excluded.payload,
            created_at = excluded.created_at,
            updated_at = excluded.updated_at,
            deleted_at = excluded.deleted_at,
            sync_dirty = excluded.sync_dirty,
            needs_projection = 1,
            cloud_change_tag = COALESCE(excluded.cloud_change_tag, settings_sync_items.cloud_change_tag),
            cloud_system_fields = COALESCE(excluded.cloud_system_fields, settings_sync_items.cloud_system_fields),
            last_synced_at = COALESCE(excluded.last_synced_at, settings_sync_items.last_synced_at)
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (item.recordName as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 2, (item.itemType.rawValue as NSString).utf8String, -1, nil)
        sqlite3_bind_text(statement, 3, (item.itemID as NSString).utf8String, -1, nil)
        bindOptionalBlob(item.isDeleted ? nil : item.payload, at: 4, statement: statement)
        sqlite3_bind_double(statement, 5, item.createdAt.timeIntervalSince1970)
        sqlite3_bind_double(statement, 6, item.updatedAt.timeIntervalSince1970)
        bindOptionalDouble(item.isDeleted ? item.updatedAt.timeIntervalSince1970 : nil, at: 7, statement: statement)
        sqlite3_bind_int(statement, 8, dirty ? 1 : 0)
        bindOptionalText(item.cloudChangeTag, at: 9, statement: statement)
        bindOptionalBlob(item.cloudSystemFields, at: 10, statement: statement)
        bindOptionalDouble(syncedAt?.timeIntervalSince1970, at: 11, statement: statement)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else { throw lastError(db) }
    }

    private func mergeDuplicateVocabulary(involving applied: Set<String>, now: Date, db: OpaquePointer?) throws {
        let live = try settingsItems(where: "item_type = 'vocabulary' AND deleted_at IS NULL", db: db)
        var groups: [String: [SyncSettingsItem]] = [:]
        for item in live {
            guard let payload = item.payload,
                  let key = SettingsSyncContract.vocabularyMergeKey(payload: payload) else { continue }
            groups[key, default: []].append(item)
        }
        for group in groups.values where group.count > 1 && group.contains(where: { applied.contains($0.recordName) }) {
            let candidates = group.compactMap { item in
                item.payload.map { SettingsSyncDuplicateResolver.Candidate(recordName: item.recordName, payload: $0, updatedAt: item.updatedAt) }
            }
            guard let resolution = SettingsSyncDuplicateResolver.resolve(candidates) else { continue }
            for var item in group {
                if item.recordName == resolution.survivorRecordName {
                    guard resolution.survivorChanged else { continue }
                    item.payload = resolution.survivorPayload
                } else if resolution.tombstonedRecordNames.contains(item.recordName) {
                    item.isDeleted = true
                    item.payload = nil
                } else {
                    continue
                }
                item.updatedAt = now
                try writeSettingsItem(item, dirty: true, syncedAt: nil, db: db)
            }
        }
    }

    /// Clears the outbox flag only when the row has not changed since the upload.
    @discardableResult
    public func markSettingsItemSynced(
        recordName: String,
        changeTag: String?,
        systemFields: Data?,
        recordUpdatedAt: Date,
        syncedAt: Date = Date()
    ) throws -> Bool {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let sql = """
        UPDATE settings_sync_items
        SET cloud_change_tag = ?, cloud_system_fields = ?, last_synced_at = ?, sync_dirty = 0
        WHERE record_name = ? AND updated_at <= ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        bindOptionalText(changeTag, at: 1, statement: statement)
        bindOptionalBlob(systemFields, at: 2, statement: statement)
        sqlite3_bind_double(statement, 3, syncedAt.timeIntervalSince1970)
        sqlite3_bind_text(statement, 4, (recordName as NSString).utf8String, -1, nil)
        sqlite3_bind_double(statement, 5, recordUpdatedAt.timeIntervalSince1970)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else { throw lastError(db) }
        return sqlite3_changes(db) > 0
    }

    /// Refreshes CloudKit version metadata without touching content or the outbox flag.
    public func updateSettingsItemCloudMetadata(recordName: String, changeTag: String?, systemFields: Data?) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let sql = "UPDATE settings_sync_items SET cloud_change_tag = ?, cloud_system_fields = ? WHERE record_name = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        bindOptionalText(changeTag, at: 1, statement: statement)
        bindOptionalBlob(systemFields, at: 2, statement: statement)
        sqlite3_bind_text(statement, 3, (recordName as NSString).utf8String, -1, nil)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else { throw lastError(db) }
    }

    /// Items whose newest state came from another device and still has to be
    /// applied to the app's settings.
    public func settingsItemsNeedingProjection(type: SyncSettingsItemType) throws -> [SyncSettingsItem] {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        return try settingsItems(where: "item_type = ? AND needs_projection = 1 ORDER BY created_at ASC", db: db) {
            sqlite3_bind_text($0, 1, (type.rawValue as NSString).utf8String, -1, nil)
        }
    }

    /// Marks items as applied, unless a newer remote change arrived meanwhile.
    public func markSettingsItemsProjected(_ items: [SyncSettingsItem]) throws {
        guard !items.isEmpty else { return }
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try exec("BEGIN IMMEDIATE TRANSACTION", db: db)
        do {
            let sql = "UPDATE settings_sync_items SET needs_projection = 0 WHERE record_name = ? AND updated_at = ?"
            for item in items {
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
                defer { sqlite3_finalize(statement) }
                sqlite3_bind_text(statement, 1, (item.recordName as NSString).utf8String, -1, nil)
                sqlite3_bind_double(statement, 2, item.updatedAt.timeIntervalSince1970)
                guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else { throw lastError(db) }
            }
            try exec("COMMIT", db: db)
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    /// Content-free counts for diagnostics.
    public func settingsSyncCounts() throws -> (live: Int, dirty: Int) {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        let sql = "SELECT COALESCE(SUM(deleted_at IS NULL), 0), COALESCE(SUM(sync_dirty), 0) FROM settings_sync_items"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(db) }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return (0, 0) }
        return (Int(sqlite3_column_int(statement, 0)), Int(sqlite3_column_int(statement, 1)))
    }
}
