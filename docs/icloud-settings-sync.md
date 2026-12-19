# iCloud settings sync contract

This contract covers syncing the dictionary, spoken shortcuts and custom meeting templates between muesli for Mac and muesli for iPhone/iPad.

The same file exists in both repositories (`Muesli-HQ/muesli` and `Muesli-HQ/muesli-ios`). **Change both copies together.** Each repository also has contract tests that pin the literal names below. If a change breaks one side's tests, the other side needs the same change.

## Scope

| Data | Syncs | Edited on |
|---|---|---|
| Dictionary words (`kind = vocabulary`) | Yes | Mac and iPhone |
| Spoken shortcuts (`kind = shortcut`) | Yes | Mac and iPhone |
| Custom meeting templates | Yes | Mac (iPhone uses them) |
| Built-in meeting templates | No: each app ships its own | — |
| Default template selection | No: per device | — |
| `import_source` (Mac import provenance) | No: local only | — |

Sync is Mac ↔ one iOS device. It uses the existing consent switch: nothing syncs unless iCloud sync is on.

## CloudKit identity

The CloudKit identity is the same one used for text records:

| | |
|---|---|
| Container | `iCloud.com.mueslihq.muesli` |
| Database | private |
| Zone | `MuesliSyncZone` |
| Record type | `MuesliSettingsItem` |

**Record name:** `<itemType>-<itemID>`.
- Vocabulary entries are named `vocabulary-<lowercased UUID>`.
- Templates are named `template-<template id>`.
- The item's identity comes from the payload `id`, not from parsing the record name.

### Fields

| Field | CloudKit type | Notes |
|---|---|---|
| `itemType` | String | `vocabulary` or `template`. Unknown values are ignored. |
| `payload` | String | JSON object (below). Cleared on tombstones. |
| `schemaVersion` | Int64 | `1`. |
| `createdAt` | Date/Time | When the item was first created. |
| `updatedAt` | Date/Time | Last change to any synced field. Drives conflicts. |
| `isDeleted` | Int64 | `1` marks a tombstone. |

New item properties go **inside `payload`**, so they never need a CloudKit schema change.

When a client writes a payload, it starts from the last payload it received and overwrites only the keys it understands. That way an older app keeps keys added by a newer one.

### Payload, `itemType = vocabulary`

```json
{
  "id": "6F1C…",               // UUID string
  "kind": "vocabulary",        // or "shortcut"
  "word": "muesli",            // preferred spelling, or the spoken trigger for a shortcut
  "aliases": ["mew sli"],      // optional, defaults to []
  "replacement": null,         // shortcut expansion; whitespace and newlines kept exactly
  "matching_threshold": 0.85,  // 0.70–0.95, defaults to 0.85
  "is_enabled": true           // defaults to true
}
```

### Payload, `itemType = template`

```json
{ "id": "…", "name": "Board update", "prompt": "…", "icon": "doc.text" }
```

## Rules

1. **Last writer wins, per item.**
   - An incoming item replaces the local one when its `updatedAt` is newer.
   - On a tie, it replaces the local item only if the local one has no unsent change.
   - On `serverRecordChanged`, the newer `updatedAt` wins. Otherwise the local copy is resent on top of the server record.
2. **Deletes are tombstones.** A deleted item is saved with `isDeleted = 1` and an empty payload. Hard-delete notifications are ignored.
3. **SQLite is the outbox.**
   - A row's `sync_dirty` flag means "needs upload".
   - After a successful save, the flag is cleared only if the row hasn't changed since the upload, i.e. `updated_at <=` the uploaded `updatedAt`.
   - The kind is read from the record that was *sent*, never from the server's (possibly partial) reply.
4. **Duplicate words merge the same way on both devices.**
   - Two live vocabulary items are the same entry when they share `kind` and the normalised `word` (trimmed, lowercased, inner whitespace collapsed).
   - The whole group is resolved in one step, so the result never depends on the order rows are read:
     - The item with the lexicographically smaller record name survives.
     - It takes the content of the item with the newest original `updatedAt`. On a tie, the smaller record name wins.
     - A word (`kind = vocabulary`) also keeps every alias from every copy, newest first, dropping case-insensitive repeats and the word itself. A shortcut keeps only the newest copy's expansion and aliases.
   - The other items become tombstones.
   - This merges the default `muesli` entry each app seeds, and any words both apps already had when sync was first turned on.
   - Neither app adds a second entry with the same key on one device. The iPhone has no edit screen, so a new "heard as" for an existing word is added to that word instead.
5. **One-time catch-up after upgrading.**
   - Older apps ignore `MuesliSettingsItem` records, but their fetch position still moves past them.
   - After its first successful fetch, a settings-aware build reads the zone once from the beginning, asking only for the settings fields. Text records come back as small stubs and are skipped, so notes and transcripts are not downloaded again. The CKSyncEngine position is left alone.
   - A fresh install, or an engine starting with no saved state, skips this: its first full fetch already includes every settings item.
   - Marker: `cksyncengine.settingsItems.replay.v1`, stored next to the engine state and set only after the catch-up succeeds.
   - If any record fails to load, the marker stays unset and the catch-up runs again on the next sync. The sync itself does not fail.
6. **Privacy.**
   - Words, shortcuts, template names and prompts never go into logs, telemetry or diagnostics.
   - Only counts by item type are recorded.

## Release checklist

1. Save one `MuesliSettingsItem` from a Development build. Confirm all six fields exist in the Development schema (`cktool export-schema`).
2. Promote the schema to Production in the CloudKit Console. Diff the Development and Production exports; they must match.
3. Test a round trip with both apps on the same environment: Production TestFlight with Mac Production or Preprod, or iOS MuesliDev with a Mac dev lane built with `--cloud-entitlements`.
4. Test these cases:
   - edit on each side;
   - delete on each side;
   - offline edits on both sides;
   - the same new word added on both sides;
   - upgrading from a build without settings sync.
