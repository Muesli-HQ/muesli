# Meeting chat architecture

## Shared task execution

`MuesliTaskRunner` owns the native function-call/replay loop and the bounded
compatibility loop used by both Chat and Time Turner's Generate recap action.
Provider preparation, capability detection and context-budget selection are shared.
Native execution enforces registered tools, unique call IDs, input/replay budgets,
cancellation, final-only repair and explicit budget exhaustion. It does not own
SQLite writes or UI navigation.

Task adapters supply instructions, scoped tool implementations, source validation
and a typed final result. Chat retains its meeting/document permissions, current
citation validation, dependency tracking and conversation persistence. Daily recap
retains its sampled day scope, source IDs and existing local recap storage. Registered history tasks load their own bundled `Skills/<id>/SKILL.md` on invocation. Chat gives the model the available skill catalog and a scoped `read_skill` tool. A tag restricts the reader to the chosen skill. The tool supplies the selected instructions on demand. Tagged skills use the same retrieval tools and captured permissions as ordinary Chat. The Recap button starts with the selected day's sample. It registers `search_history(kind, query)` for the enabled classes and `read_history(handle, offset)` for issued sources. Search intersects the saved day with the current generation's permitted meeting scope. Accepted results join the citation registry and are revalidated and saved alongside the opening sources.
Unicode-scalar offsets and 4 KB pages bound reads;
these reads never imply complete day or meeting coverage. Both native and
compatibility providers use this capability. Recap source validity is checked
before and after inference and before persistence. No screenshots are uploaded.

The Recap page's Sources menu persists optional Meetings, Dictations, Computer Use
commands, Quill, accepted AutoType text, saved Chat and Vidshot preferences. Time Turner is
always selected. Meetings default on; newly supported inputs require opt-in.
Generation snapshots preferences, queries only enabled classes in the selected
half-open day interval and preserves typed source references. Changing preferences
does not rewrite an existing recap. Chat is dated by conversation update time,
not message time (the schema has no message timestamps), and excludes file-derived
or stale-evidence conversations. Optional source links open revalidated text
previews. See [the data schema](../database-schema.md#time-turner-daily-recaps) for persistence,
sampling limits and mutation invalidation.

Recaps keep their `insights` JSON output contract; they do not masquerade as chat
turns or use the meeting-answer schema. Native recap output is validated by the
same recap parser, with one final-only repair, rather than the meeting-specific
constrained decoding format. Provider failures never trigger a protocol fallback.

## History skill and task templates

Typing `/` in the Chat composer opens the skill picker. The built-in
`MuesliHistoryTask` registry offers `daily-recap`, `resume-work`, `project-brief`, `follow-ups`, and `find-meetings`, each with a stable ID and version. `MuesliHistorySkill` provides
one trusted history-access instruction set. The project brief additionally takes
a user-entered topic; it is quoted as user data, never appended to system instructions.
Chat skills use the selected Chat/meeting model; Time Turner can select its own backend and model in Recap → Settings (including supported local models). Both use
`MuesliTaskRunner`, the same source picker, citation renderer and output validator.
Time Turner’s Recap page persists a day result. In Chat the normal coordinator saves tagged questions, Markdown answers and consulted dependencies as conversation turns. Reopening a chat or switching models preserves those turns and their eligibility for rolling memory.

`MuesliHistoryAccess` in MuesliCore is the shared retrieval/validation boundary for
app tasks and `muesli-cli history sample`. It takes an explicit half-open interval
(up to 31 days) and selected optional source classes. Screen history is always
included. It samples six equal intervals (up to six captures per interval and two
records per optional class per interval); meetings use the existing scoped,
revisioned passage retriever. Topic filtering happens before sampling. This is
bounded partial evidence, not exhaustive history or a new search index. Existing
Time Turner cursor commands remain the exhaustive screen-history interface.

`MuesliHistoryReader` provides read-only current text and content revisions for
optional sources. The app and CLI share exclusion of deleted records, stale chat
evidence, file-derived chats and unaccepted AutoType suggestions. Selected-source
read failures stop task generation with an error; they are not reported as an empty
day. Shared validation checks OCR identity/content, full optional-text revisions,
and meeting dependencies before publishing; individual media expiry does not
invalidate surviving OCR. No general filesystem, shell or network tool is granted.

External agents discover compact task IDs with `muesli-cli skills list`, then load
instructions with `skills get <id>`. `skills get muesli-history --markdown` exports
an installable SKILL.md without installing it. The CLI returns evidence and task
instructions; Codex/Claude supplies its own inference. The app runs the same tasks
internally. See [history skills](history-skills.md) for commands and installation.

The user can tag a skill, or the model can load one from the catalog to guide its answer. Only registered tools execute. Skills do not schedule themselves; Time Turner owns the daily recap schedule. Personal skills and imported SKILL.md instructions use the custom meeting-template catalog. They supply instruction text only: supporting scripts, extra tools and permission changes are not imported.
Ordinary chat turns retain their existing meeting/document scope; opening Skills does not silently broaden that scope or inject new source types into persisted
conversation memory.

## Searching saved user history

Fresh general chats can search all nine classes of saved user content. Meetings use their existing citation and passage tools. For dictations, Computer Use command inputs, Quill conversations, accepted AutoType text, saved Chat, Time Turner OCR, daily recaps, and Vidshot narration, the model uses three shared operations on native and compatibility transports:

- `search_history(kind, query, from, until, app, cursor)` returns up to five recent, verified text previews. Null query browses the chosen class. The date interval uses inclusive start and exclusive end in local civil time. App filtering applies where app metadata exists.
  A continuation uses the same tool with the issued cursor. Consecutive pages share one activity row. An empty page with a cursor can occur when derived records fail validation.
- `query_history_sql(sql)` executes model-authored SELECTs in an isolated in-memory SQLite database. SQLite identifies the public tables referenced during preparation. The host loads eligible rows, detaches the read-only source database, and executes with a default-deny authorizer, cancellation, and work/output limits. Tables cover all nine content classes; rows carry stable IDs, parents, UTC dates and text. SQL can join sources, group, filter and aggregate. `json_each(tokens(text))` and optional `stop_words(language,word)` support lexical queries. The 50-row result cap applies after aggregation; a truncated output is labeled. Dependencies conservatively cover all eligible rows of referenced tables, including rows that may affect an aggregate without appearing in the result. One ten-second deadline spans materialization, SQL execution and dependency publication, with SQLite progress cancellation and a 100,000-row materialization limit. Dependency writes reuse a prepared statement and have a two-second transactional sub-budget. Limit/cancellation failures return no partial analysis; dependency writes roll back. Metadata-only screen queries omit OCR from their projection.
- `read_history(handle, offset)` loads the current original and returns up to 900 Unicode scalars. Follow `next_offset` until null. Both cursor and handle belong to the active turn. The model can refine or combine searches within its tool and context budget.

The main database uses its existing FTS index; OCR uses the Time Turner catalog. The selected model receives returned text. The current chat and conversations with file-dependent completed answers are excluded from saved-chat retrieval. Source dependencies follow search previews as well as full reads. Scoped meeting chats keep their meeting tools; selecting All saved meetings is distinct from starting a general Chat.

## Retrieval harness

Meeting chat uses a bounded inference → retrieval → inference loop. The model chooses retrieval for archive or folder requests, starting with no passages. Explicitly attached meetings supply transcript and summary context when the question has no lexical matches; standalone Markdown headings are excluded. Follow-ups with usable history start without fresh retrieval. ChatGPT, OpenAI, and OpenRouter OpenAI GPT/o-series models use native Responses function calling (up to twelve calls); native on-device Gemma uses the same bounded harness with the pinned MLX runtime. Ollama, LM Studio and OpenAI-compatible custom endpoints use native HTTP tool calling after capability detection. Other transports retain the compatibility protocol. Available retrieval operations:

- `search_history` searches one permitted class. For meetings it returns representative passages, searches passage text, or discovers recent titles and IDs with title, limit and local calendar filters.
- `read_history(handle, offset)` opens issued history records, expands citation markers within their source revision, or reads a scoped meeting in original order using `meeting:<id>` and the returned next page.
- General Chat also exposes `query_history_sql` for analysis across history classes. `read_skill` loads registered instructions. Attachments add document tools according to model capability.

The application validates tool names and arguments, dispatches local operations, accumulates source dependencies before subsequent provider calls, and bounds execution by provider mode. Native call IDs cannot be reused; the compatibility loop also rejects repeated tool signatures. Source markers are not recycled when context is evicted. Empty lexical searches can be retried with different terms and preserve previously gathered evidence; the tool transcript explicitly records the zero-match result. An explicit empty meeting selection with no conversation or files still rejects Send/Retry without reserving busy state. With usable conversation, follow-ups begin with history only and no fresh source packet. The model can transform or explain existing content without retrieval; new meeting-based facts require read-only retrieval inside the current scope and current citations. Empty-scope follow-ups can return conversational answers or explain that new research needs a meeting. Cancellation and request-attempt checks prevent stopped or superseded work from publishing an answer.

Each inference includes the user question, bounded prior conversation, the current evidence packet, and the tool transcript. Historical answers are labeled as untrusted conversation, never evidence for new meeting claims. Old citation markers are removed before sending history so they cannot collide with fresh source IDs. Responses distinguish conversation, answered (new cited meeting facts), and insufficient_evidence; conversation mode requires usable supplied history or file context. The compatibility loop is capped at five inference calls; both transports enforce a selected-model context budget. Native requests replay API output items (including encrypted reasoning) and `function_call_output` items with matching call IDs, with the shared 12 MiB request-size guard, a separate 512 KB provider-output/replay-item limit, and a 200 KB cumulative citation evidence ceiling. Native full reads never silently evict earlier pages. Both paths allow at most one final-answer validation repair; native finalization uses `tool_choice: none`. Repair progress distinguishes formatting, citation checks, context checks, and answer length. Returned citations must resolve to the current evidence packet; citations are never invented or attached automatically to repair a response. Citation validation establishes source identity, not factual entailment.

Conversation memory retains complete raw exchanges locally. A contiguous suffix of recent exchanges is supplied verbatim; older exchanges are compacted by the selected provider/model into a rolling summary stored on the session. The summary has exact covered-turn fingerprints and inherited source revisions; pending-attempt checks protect saves. Source edits, soft/hard deletion, participant changes, and covered-turn changes scrub the summary. Every compaction call revalidates source dependencies before and after inference. Failed compaction preserves existing history and reports a recoverable error instead of silently omitting it.

Budgeting uses selected OpenRouter catalog context sizes and verified direct-model presets where available, with conservative operational defaults for unknown models (64K for native transports, 32K other cloud transports, 8K local/custom). These defaults are not claims about advertised model capacity. Input uses the selected model context minus output/reasoning reservation and any provider-specific input ceiling. Recent history remains bounded at 8K and rolling memory at 2K; history-compaction batches remain bounded separately at 32K. Token estimates use ASCII bytes/3 plus non-ASCII UTF-8 bytes and envelope overhead, not an exact provider tokenizer. Small local/custom windows can return a bounded context error for large evidence packets. Compaction is bounded to 16 batches and one size-repair per batch. Provider switches rebuild context from this portable memory and current exchanges; opaque provider state is not treated as portable memory.

For GPT-6.3 Astra, GPT-6.2 Sol, GPT-6.2 Astra and GPT-6.1 Terra, the direct OpenAI API presets use a 1,050,000-token context window and a 922,000-token input ceiling. The signed-in ChatGPT presets use the default context windows from the Codex catalog, with 500,000 for Sol and Terra, and 272,000 for Astra. [OpenAI model catalog](https://developers.openai.com/api/docs/models) · [Codex models](https://developers.openai.com/codex/models)

On GPT-6.1 Terra, the OpenAI API connection offers None and sends `reasoning.effort` as `none` when selected. The signed-in ChatGPT connection starts at Low. An unset preference defaults to Medium on both connections. Switching connections preserves the saved preference. [GPT-6.1 Terra](https://developers.openai.com/api/docs/models/gpt-6.1-terra)

The persistent “Partial recap” footer is removed. Source disclosures remain; coverage limitations belong in the answer only when material to the question, such as unfinished reads or incomplete requested comparisons.

Provider capability selects the transport each turn. ChatGPT OAuth, OpenAI, and OpenRouter OpenAI GPT/o-series models register strict native function schemas in Responses `tools`, consume function-call events, and send results through `function_call_output`. Final answers use a native strict JSON response schema for status and Markdown; tool requests are never parsed from answer prose on this path. Gemma 4 (on-device) uses native MLX tool events after checkpoint capability detection. Ollama, LM Studio and OpenAI-compatible custom endpoints register native function tools when the selected endpoint/model advertises support or passes a synthetic API probe. Anthropic, Claude Code, other OpenRouter models, custom Anthropic-format endpoints and local models without native capability retain the JSON compatibility loop. There is no silent downgrade after a native-provider error. See the [official Responses function-calling guide](https://developers.openai.com/api/docs/guides/function-calling). ChatGPT reuses `ChatGPTAuthManager`, `ChatGPTResponsesClient`, and a stable session UUID. No new credential store, shell, arbitrary file reader, or web tool is required to answer questions over the local meeting archive. ChatGPT streams use an ephemeral session with a 120-second inactivity timeout and an absolute 180-second resource deadline; cancellation and bounded response accumulation also apply to stream events and HTTP error bodies.

The composer exposes the configured provider's model catalog and supported thinking levels directly, using the canonical meeting-summary setting definitions and validated manual UI mutations. These settings are shared with meeting summaries; the selected model and reasoning effort pass through unchanged. The earlier Fast answers shortcut has been removed. Provider failures give specific configuration, authentication, rate-limit, or connectivity guidance without exposing raw server details.

The design follows the repeated model/tool cycle and explicit context management described in [Unrolling the Codex agent loop](https://openai.com/index/unrolling-the-codex-agent-loop/) and the separation of tool specification and runtime dispatch in [Codex's tool registry](https://github.com/openai/codex/blob/5d1fbf26c43abc65a203928b2e31561cb039e06d/codex-rs/core/src/tools/spec_plan.rs).

Current limits: lexical retrieval can miss paraphrases; the signed-in ChatGPT, native OpenAI/OpenRouter Responses, and native MLX Gemma paths preview the answer as text arrives; tool activity is transient rather than persisted; native adapters cover ChatGPT, OpenAI, OpenRouter OpenAI GPT/o-series models, on-device Gemma and capability-selected local HTTP endpoints. ChatGPT can stream provider-designated reasoning summaries into a transient disclosure when supplied; other providers currently show operational progress only. Partial answer text is attempt-local and source-checked before display. Steering, repair, cancellation and invalidation clear it. Only the complete validated answer enters SQLite, export and citation navigation. Other transports display their completed answer. CLI watch exposes the same provisional text in `partialAnswer`.

## Threads and meeting relationships

Threads are first-class records, separate from meetings. They belong in their own table because a meeting can have several conversations and a conversation can use several meetings.

| Table | Responsibility |
| --- | --- |
| `meeting_chat_sessions` | Thread identity, title, current retrieval scope, timestamps, usable history boundary |
| `meeting_chat_session_meetings` | Normalized many-to-many explicit selection plus at most one stable `anchor` meeting |
| `meeting_chat_turns` | Ordered questions/answers, immutable per-turn scope, attempt/state, citations, editable draft |
| `meeting_chat_dependencies` | Every source revision disclosed to a turn, including inherited history and uncited evidence |
| `meeting_chat_passages` and index tables | Rebuildable local retrieval data |

The anchor records where a conversation started; it is independent of the current set of selected meetings. Timeline, Dictations and Meetings share one dashboard-level composer. General Chat, Timeline and Dictations start new drafts with no meetings selected. An unused new draft shown in a meeting document starts scoped to that meeting; one shown in a meeting folder starts scoped to that folder only. A docked composer omits the open document from its attachment chips. The scope picker still includes it, and first input captures the page context before the draft is pinned. The all-meetings browser never implies archive-wide access. Context suggestions follow only an empty, implicit draft: explicit selections (including empty), typed text, attached files and established conversations keep their scope, editor and undo identity during navigation. Users can select individual meetings through the default Specific meetings picker or `@` attachments; All saved meetings and Folder remain explicit options. Clearing every individual selection is valid and never widens to all meetings. Date filters are optional, the picker is bounded by saved-history dates through today, and future/reversed ranges are refused before scope changes or provider requests. Legacy serialized scopes retain their original meaning; an invalid legacy range must be corrected before another send. Meeting retrieval stays scoped to saved meetings; user-selected files have a separate document capability, including on the Dictations page.

The separate controller method `showMeetingChat(meetingID:)` can resume the newest anchored conversation that still explicitly includes the requested meeting, or prepare a draft when none exists. This method refuses meeting-specific entry while a response or chat update is active; it is not the ordinary saved-meeting selection path. Archive-wide chats which merely cited a meeting are not selected by this anchor lookup.

Selection and evidence are deliberately separate. Selecting a meeting does not mean it was consulted. Conversely, an archive-scoped thread can consult a meeting without explicitly selecting it. `sessions(meetingID:)` can find all three relationships: anchor, selection, or consulted evidence.

Changing retrieval scope no longer erases usable conversation. Every turn preserves its historical scope. Removed meetings are excluded from new retrieval, but their already-displayed answers may remain conversational context while their source revisions are valid. Deleted or changed source answers are excluded from future prompts. Conversational follow-ups inherit source dependencies so deletion invalidates derived replies too. Migration backfills existing explicitly scoped sessions once. Deleting a meeting detaches its session associations and removes answers, excerpts, and drafts derived from it. Incremental retrieval accumulates dependencies; completion persists the union of attached, final, and cited dependencies atomically. An empty explicit selection remains empty and cannot silently widen to the archive.

After the first successful answer, a separate background request generates a short thread title with the same backend, model, and reasoning configuration. The latest validated exchange supplies bounded topic context. Failed title generation leaves the provisional title intact. Atomic checks protect manual renames, newer turns, scope changes, and invalidated sources; generated titles are scrubbed when their source is invalidated. Legacy titles matching the old default are eligible for automatic updates; other legacy names are preserved.

Selecting a conversation publishes the selection, draft and scope immediately; its sessions and turns are read on the chat worker. Each read carries a generation, and only the newest may publish, so a slow read cannot revert later navigation or show another conversation's turns. Mutations (create, scope, rename, delete, send, retry, title) await a worker read before returning. Construction and source invalidation still read synchronously, so deleted evidence disappears before the caller continues. While a selected conversation loads, an empty explicit selection is checked against stored turns after the send is reserved, never widened. Renames and deletes are per-chat pending states: repeats are ignored and a chat being deleted cannot be reopened. The worker is serial, so a history read can wait behind an in-flight retrieval step; the view shows a loading state rather than blocking.

Chat storage is local SQLite. These records are not yet part of CloudKit synchronization. See the [database guide](../database-schema.md#chat-threads-memory-and-retrieval) for physical tables, JSON storage, and deletion invariants.

## Native presentation

The interface uses SwiftUI and the existing Muesli theme: differentiated user messages, readable answer width, block Markdown, context selection, conversation history, actual tool activity, source disclosures, and copy/export actions. Sidebar Chat shows previous threads with the same persistent composer beneath them; choosing a thread opens its conversation. New chat clears the current draft in place. The persistent composer occupies one bottom safe-area inset across Timeline, Dictations and Meetings, keeping the last content rows reachable. It is a real editable input, not a collapsed launcher. The idle dock uses a slim single-line density across the available width with 24-point side margins. Focus or draft text reveals the footer and attachments without remounting the native editor; empty, unfocused input contracts again. “What’s on your mind?” is a non-hit-testing placeholder shown only for an empty draft, including after typing, paste or dictation. Sending opens an inline conversation above the composer; hiding the conversation leaves the editor mounted. The composer grows with its content from 34 to 144 points. Citations group by meeting while retaining each original numbered passage, source type, timestamp when present, and an excerpt preview that opens the exact passage. The local `AIElementsSwift` package supplies chat components and generated Lucide icons, including brain/chevron reasoning disclosures and wrench/status tool cards. Apache-2.0 and ISC/MIT licenses and notices are retained in the package and repository NOTICE.

[AI Elements tools](https://elements.ai-sdk.dev/components/tool) and [sources](https://elements.ai-sdk.dev/components/sources) provide useful interaction patterns, rather than code that can be directly ported from React. Both chat surfaces show the running tool in an expandable row. Its label shimmers during execution, and MCP rows identify the selected connection and tool. The validated answer occupies the same Markdown view as its source-checked stream preview. The activity disclosure shows the step count above the answer, and only final citations are interactive. During provider waits, Chat cycles through 20 shuffled status phrases at five-second intervals. A highlight sweeps across the label independently of that rotation. Reduce Motion keeps the text static between wording changes. Retrieval, validation, and repair keep their specific labels. The [reasoning disclosure](https://elements.ai-sdk.dev/components/reasoning) displays only provider-supplied ChatGPT reasoning-summary events, never raw reasoning or encrypted content. The request opts into `summary: auto` for supported reasoning models, consuming the dedicated [Responses reasoning-summary events](https://developers.openai.com/api/reference/resources/responses/streaming-events/). Availability depends on the provider/model; an accepted request can return no summary. Summaries and tool activity are transient, associated with the latest run, and cleared on stop, retry, or source invalidation. They are not saved in chat history. Event callbacks verify the persisted attempt and source validity before publishing; source validation runs off the main actor and caches against source mutation version.

Meeting choices load from saved metadata without waiting for the passage index. The composer supports caret-aware `@` searches across saved meeting titles, with dated results, keyboard navigation, and removable context chips. It uses an AppKit `NSTextView` bridge for caret and IME handling on macOS 14. Attaching a meeting switches archive/folder context to explicit meetings and clears date filters; subsequent attachments accumulate. Removing the final attachment preserves an empty scope. Prior Ask Meetings chats are not selectable sources.

Exa research compared the following primary sources. Adoption figures are approximate indexed snapshots, not live counts:

| Library | Adoption / license | Fit |
| --- | --- | --- |
| [Exyte Chat](https://github.com/exyte/Chat) | About 1.8k stars; MIT | Established SwiftUI chat, but iOS-focused; not a macOS drop-in |
| [MarkdownUI](https://github.com/gonzalezreal/swift-markdown-ui) | About 3.9k stars; MIT | macOS-capable Markdown, now in maintenance mode; useful reference for richer future rendering |
| [SwiftyChat](https://github.com/EnesKaraosman/SwiftyChat) | About 350 stars; Apache-2.0 | macOS support, smaller chatbot-oriented component collection |
| [Lucide](https://github.com/lucide-icons/lucide) | About 25k stars; ISC | Vector artwork used by the AIElementsSwift package with pinned source and license notices |

None provides a mature, complete macOS equivalent of AI Elements' agentic components. The reusable AI Elements Swift adaptation keeps provider and data policy in Muesli while sharing native presentation. Its pinned chat-icon audit covers 33 upstream Lucide icons, with 47 icons available in total; see `native/AIElementsSwift/README.md` and `PORTING.md` for verified coverage. Keyboard and editor integration remain native to Muesli.

## Validation

The rolling-memory update passed all 868 tests in the meetings shard (61 suites), including a long-history compaction → provider switch → source deletion integration test. CI shard registration passed. MuesliDevB was rebuilt, installed, and verified for code signature, LocalVQE runtime, App Intents metadata, and launch.

The October 12, 2026 native-tool update passed all 853 tests in the meetings CI shard and all 15 ChatGPT transport tests. Synthetic coverage includes native tool/result replay, encrypted reasoning preservation, Codex item-completion events, OpenRouter routing, full-meeting pagination, scope restrictions, and edited/deleted source rejection. A live ChatGPT check using invented meeting content confirmed native full-meeting tool calling followed by a final answer. It exposed terminal events with empty output arrays after completed item events; the stream accumulator now preserves those completed items. The subsequent empty-terminal-output and picker fixes passed 91 focused chat/transport regressions and 15 reusable UI-library tests, including slider drag/commit behavior. Real-archive answer quality still requires user testing.

The October 11, 2026 local review ran 142 meeting-chat/presentation/ChatGPT-transport tests successfully after separating conversation history from retrieval scope; the preceding integration run passed 288 existing storage, sync, summary-provider, and OAuth tests. The 48-test computer-use settings suite passed in isolation after one existing planning-timeout test failed in the parallel combined run. Changed-file classification, CI shard assignment, and update-flow checks with `--skip-dmg` passed. The presentation suite is registered in the meetings CI shard. A writer-lock test now waits for startup recovery before placing the lock, so it tests chat creation rather than racing initialization.

This host uses Xcode 27 / Swift 6.4, newer than the documented CI toolchain. Automated suites use synthetic responses. Live checks using only synthetic content confirmed HTTP 200 and a valid cited Markdown-table answer from the configured `gpt-6.1-sol` model. A real meeting request exposed a response-validation failure; bounded recovery and specific diagnostics were added. A synthetic request with `reasoning.summary: auto` was accepted but emitted no summary events, confirming that the disclosure must remain conditional. End-to-end answer quality across real meeting archives still needs evaluation.

Live synthetic follow-up checks with no current sources returned `conversation` for a rewrite and `insufficient_evidence` for an unsupported new meeting deadline. These checks used invented release-discussion text, not the user’s meeting archive.


## Privacy mode

Private conversations retain their sessions, turns, drafts, evidence links and
retrieval caches only in RAM. The main meeting database is opened read-only;
TEMP tables use `temp_store=MEMORY` and shadow only chat/index tables. The stored
meeting sources remain current, and dependency validation/invalidation still
applies. Switching privacy mode cancels the old coordinator and drops the
in-memory workspace. Epoch-specific workspaces keep late callbacks from touching
a new private conversation. No private conversation is promoted to durable
history when the switch is turned off.

## Original-file attachments

Choose **+ → Attach files…** on the left of either composer to attach images, PDFs, Markdown (`.md`/`.markdown`) and plain text
(`.txt`). The controls expand when the composer is focused or has a draft.
muesli stores original-file bookmarks (security scoped in sandboxed hosts;
ordinary bookmarks in the unsandboxed app),
not managed copies, so the original must remain available when a chat is reopened.
Identical bytes selected twice use one attachment slot. Reattaching a changed
original replaces its composer reference; earlier answers remain tied to the
version actually supplied. Removal from the composer preserves valid conversation
history, while missing/changed evidence invalidates dependent history and memory.
File-only questions work without widening an explicit empty meeting selection.
Files are untrusted conversation input, never meeting citation sources.

All file hashing, extraction and image preparation run off the main actor through
`MeetingChatWorker` and the attempt-owned `ChatDocumentTools` actor. Initial document
preparation supplies only an ID/name/kind/size manifest. Images still use ImageIO
URL downsampling to 2048 pixels, strip metadata by JPEG re-encoding and cap each
result at 2 MiB. No provider Files API objects or application copies are created.
Provider retention follows the selected provider's policy.

Selection limits remain five files, three images, 20 MiB per original, 40 MiB
combined and 100 million image pixels. Markdown/plain text remains bounded at
48,000 characters per file and 192,003 UTF-8 bytes (optional BOM); invalid/empty
text is rejected on reading. Markdown stays literal: links and embedded images
are never fetched. Serialized requests remain bounded at 12 MiB. PDF pages have
no count limit. All tool content must fit the selected model's context after
output, system, schema, history and image reservations. The token estimator is
approximate; backend context rejections fail visibly.

Originals are content-hashed around preparation and rechecked before publishing
answers; cached metadata checks bound repeated context reads. Attach/remove and
file-picker callbacks carry selection ownership. Bookmarks persist with the chat
and are removed by chat deletion; prepared content has no disk cleanup queue.

The implementation follows Apple's [file bookmark guidance](https://developer.apple.com/library/archive/documentation/FileManagement/Conceptual/FileSystemProgrammingGuide/AccessingFilesandDirectories/AccessingFilesandDirectories.html)
and [ImageIO URL thumbnail guidance](https://developer.apple.com/library/archive/documentation/GraphicsImaging/Conceptual/ImageIOGuide/imageio_source/ikpg_source.html),
and uses the [OpenAI inline image format](https://developers.openai.com/api/docs/guides/images-vision)
and [Anthropic inline image format](https://platform.claude.com/docs/en/build-with-claude/vision).

### Attachment previews and local validation

Composer and sent attachments sit above the question in a vertical message group.
PDFs show a first-page thumbnail; images show a downsampled preview. The reusable
AIElements preview tile receives an image from the host and performs no file I/O.
The worker renders at most 320 pixels per dimension with a 128 KiB encoded cap;
a FIFO cache holds at most 12 entries in memory and checks original metadata
before reuse. Views release decoded thumbnails on disappearance. No preview is
written to SQLite, application support, exports or provider input. Missing/changed
originals fall back to the file label; invalidated turns suppress content previews.

File preparation happens before a new turn is accepted, with request ownership
and cancellation. Local validation failure preserves draft text, scope, undo
identity and selected files without a provider request. The composer hides submitted attachment previews immediately on Send, retaining
private recovery references during preparation. Failure or Stop restores them;
accepted sends consume the matching persisted composer selection. Immutable turn
references and valid conversation history remain available. Follow-ups inherit document
capabilities from valid in-context file dependencies without repopulating the
composer. No document preprocessing AI requests happen before accepting a turn.
Retry rereads only pages requested by the model from the original file.

### On-demand document tools

Documents participate in the existing inference → tool → inference loop. Native
providers receive strict function schemas and matching call/result replay;
compatibility providers receive the same operations through the existing
JSON protocol. Both allow up to twelve total tools when documents are available;
meeting-only compatibility chats retain their three-call limit. File-only chats
can use document tools even with zero eligible meetings, without widening scope.

- `read_document` with a null page, null end page and offset zero returns only document metadata, including total pages.
- `search_document(document_id, query, start_page)` performs literal,
  case-insensitive text search over at most 64 pages per call. It returns the first
  matching excerpt per page, up to eight hits, plus the scanned range and
  `next_page` even when there are no hits. This is not a complete occurrence index
  or semantic search; selectable text can omit visual-only content.
- `read_document(document_id, page, offset, end_page)` reads a requested range,
  at most 64 pages and 256,000 UTF-8 bytes per call, reduced for small model windows.
  A null end page requests one page. Pages are 1-based; text/Markdown has one logical
  page. Unicode-scalar offsets preserve large pages without silent truncation. Resume
  with `next_page` and `next_offset` together until `requested_range_complete`;
  whole-document requests can progress through many pages in one call. PDFKit reads
  selectable text, Vision OCR handles textless pages and augments sparse pages on
  explicit reads. Mixed raster/text pages may still require rendering.
- `render_document_page(document_id, page)` supplies a PDF page image to supported
  vision transports. At most three images are rendered per attempt, at 1536 pixels
  and 1 MiB each. Native replay includes a labeled user image after the matching
  function result; compatibility calls retain labeled images only for that attempt.
  Image context reserves 4096 estimated tokens per image, and serialized image
  bytes count toward the request guard. Text-only transports do not register the
  native render tool and receive an actionable fallback on compatibility calls.

Only exact content IDs from the captured manifest are accepted. Tools cannot open
model-selected paths/URLs, fetch links, run a shell or write files. Each call opens
and validates the original, then releases its security scope. There is no extracted
text index, managed original, rendered-page disk cache or persistent tool payload.
A tool reader holds a PDF and one page during the operation; PDFKit can maintain
its own transient caches. Cancellation, original changes and request ownership
prevent late publication through the existing worker/store guards.

Document text is never condensed upfront. The model chooses pages according to the
question, can revisit the original on a follow-up, and must cite filename/page in
ordinary text (meeting `[[S]]` citations remain separate). Tool outputs report actual
range coverage; bounded search is not proof of absence, and a few page reads do not
establish exhaustive understanding. A full summary must sample across the document
and disclose material unread ranges. Context exhaustion returns a bounded tool
error and finalizes from content already disclosed instead of silently dropping
prior pages. Conversation-memory compaction remains a separate mechanism.

Legacy `documentCoverage` records remain readable for previously completed answers.
New on-demand turns do not populate the former “all pages inspected” metadata;
actual operations and their ranges appear in the tool activity/result stream.

## Native on-device Gemma chat

The `gemma_mlx` provider uses the already pinned `mlx-swift-lm` runtime directly,
with general-purpose Gemma 4 E2B/E4B weights from the existing managed model store.
There is no Ollama server, HTTP bridge, new package, weight copy or automatic model
download. Settings and the composer share canonical `summary_gemma_model`; the
optional `gemma_chat_model` config key defaults compatibly to E2B. Presentation
reads the existing cached model-availability snapshot; request preparation checks
live metadata off the main actor. Cleanup-only checkpoints are not chat models.

Each captured attempt resolves native capability from the checkpoint's architecture,
context metadata and native call/response tokens. No model-name heuristic enables
native mode. A prepared capability snapshot is tied to the selected model; switching
providers/models creates a new snapshot. Valid checkpoints without native tool
metadata use the explicit compatibility path; failed native generation does not
silently downgrade. Missing/incompatible files report an actionable error.

Gemma receives native function declarations and trained call/response delimiters.
The MLX SDK uses `ToolCallFormat.gemma4`, disabled cross-dialect recovery, strict
schema validation, and `.toolCall` / `.rejectedToolCall` events. Native decoding
is constrained to a declared Gemma call or the final JSON answer schema. The
allowed answer statuses reflect actual supplied meeting evidence, so a file-only
answer cannot select meeting-only `answered` status. JSON objects printed
in answer prose are never executed as native tools. Call IDs are retained when
present and assigned once when the runtime provides none; harness replay correlates
results by those IDs. Untrusted file/protocol delimiters are neutralized before
framing. Rejected, incomplete, oversized, stopped or stale work cannot execute a
late call or publish an answer. Raw reasoning is not displayed or persisted.

The resident Gemma engine and its serialization gate are shared with existing
Gemma text/audio tasks. Each generation owns fresh KV state; it drains/cancels its
MLX producer before releasing the gate. Existing ASR/cleanup MTP paths are unchanged.
Native chat uses standard SDK decoding, bounded output, chunked prefill and a
180-second generation deadline. Exact tokenizer counts enforce the checkpoint's
context ceiling before inference, in addition to the harness's conservative budget.

This engine currently loads the language/audio backbone without the vision tower.
It supports meeting search and reads and both document text/OCR tools; PDF rendering
and image inputs stay unavailable. Other providers' image behavior is unchanged.
Meeting summaries, rolling memory and generated titles use the same local provider
without tool exposure; plain summary/title output does not pass through the chat
answer schema. Existing scope, source, cancellation and persistence policies apply.

The native framing follows [Google's Gemma function-calling format](https://ai.google.dev/gemma/docs/capabilities/text/function-calling-gemma4)
and the repository's pinned `mlx-swift-lm` Gemma4 parser and generation APIs.


## Native local HTTP tool calling

Ollama uses `/api/show` model capabilities and `/api/chat` function tools. Its
configured `num_ctx` (bounded by architecture metadata) determines the effective
window and is pinned on inference requests. Architecture maximum alone does not
silently expand the allocated context. LM Studio uses `/api/v1/models`, matches
both model keys and loaded instance IDs, and uses loaded-instance context lengths
rather than the unloaded checkpoint maximum. Discovery preserves gateway path
prefixes, query parameters and configured authentication/custom headers.

OpenAI-format custom endpoints use model capability metadata when supplied. Missing
metadata is resolved with a bounded synthetic `muesli_capability_probe` call carrying
only a random token. The probe executes no app operation and contains no meeting,
conversation or attachment content. Custom gateways may deny or omit `/models`
while allowing chat: metadata HTTP/transport failures and malformed responses
therefore proceed to the same probe, without selecting compatibility on that
failure alone. Cancellation still stops discovery. A native API tool call with the matching token
establishes support; prose/JSON printed in answer content does not. Synthetic probe
verdicts are cached in bounded memory (five minutes positive, thirty seconds
negative), keyed by endpoint, model and a hash of request headers. Live context
metadata is refreshed per captured turn. Probe and inference authentication,
cancellation, rate limits and transient server failures propagate without switching protocols. Explicit
unsupported-tool responses or non-native models select compatibility before the
actual turn starts. Native failures never silently downgrade mid-turn.

Both native HTTP adapters preserve call/result correlation and use the shared
scoped twelve-call harness, including full-meeting reads and three document text
operations. Ollama's ID-less calls receive attempt-local IDs once and replay results
by tool name; OpenAI-compatible endpoints retain supplied call IDs and use `tool`
messages with `tool_call_id`. Multiple calls and their results remain paired.
Reasoning fields needed for native replay stay in bounded attempt memory; they are
never displayed or saved as chat history. Incomplete/truncated responses, malformed
arguments, duplicate IDs, oversized outputs and tools emitted during final-only
inference are rejected. Final answer JSON still passes the shared citation, scope,
source-revision and format checks. Image inputs/PDF page rendering retain their
existing provider restrictions; local HTTP document tools read text/OCR.

The wire contracts follow [Ollama tool calling](https://docs.ollama.com/capabilities/tool-calling),
[Ollama model details](https://docs.ollama.com/api-reference/show-model-details),
[LM Studio model capabilities](https://lmstudio.ai/docs/developer/rest/list) and
[LM Studio OpenAI-compatible tools](https://lmstudio.ai/docs/developer/openai-compat/tools).

### Recap reuse and task reconciliation

Manual and scheduled recaps share the same generation gate. Identical model,
source selection, skill recipe and day-content fingerprint reuse a validated
saved result. Explicit updates and model changes preserve prior versions; a
forced rerun is a secondary, confirmed action. Saved versions inherit ordinary
source invalidation, including explicit deletion.

The generating model also reconciles its actions with existing task identities.
Bounded reconciliation responses identify equivalent issued task IDs; the executor
projects them into `taskID` and `duplicateTaskIDs` for persistence.
The executor accepts only IDs issued in that attempt, revalidates the task
snapshot before publication, and transactionally preserves completion, creation
order, reminders and evidence links. There is no fuzzy wording matcher or
secondary reconciliation model. Existing task context is subject to the same
model input budget and is split into batches rather than silently omitting older
tasks. Larger task histories require additional requests to the same model; a
single task that cannot fit fails explicitly. Actions still require
current evidence citations; old task wording is not fresh evidence.

General Chat starts with access to the supported saved-history classes and labels
that scope “Saved history”. Explicit meeting/folder selections, including an empty
selection, retain their boundaries. Imported skills cannot expand those permissions.

Daily recaps reconcile proposed actions against existing task identities in bounded
requests through the same prepared model. Every batch includes the instruction and
protocol budget; older and completed tasks are not silently omitted. Task mutations
can retry reconciliation independently of recap generation. Completion, reminders
and deletion remain user-owned state throughout publication.

## Local Chat clients

The running app owns Chat execution for its lane. Its bundled CLI connects over
an owner-only Unix socket. Both ends verify the peer's code signature. Run
`muesli-cli chat ask "Which dates were promised?" --meeting 42 --jsonl` with
the CLI inside the desired app bundle. A new CLI thread and its first question commit together only if the source version captured at registration still matches. Clearing history invalidates an older queued registration. Status replies read the saved turn after file validation and the handoff from the app coordinator, so a committed source deletion removes the answer and citations from the reply. The first line identifies the thread,
turn and attempt. Without `--jsonl`, ask and follow return after registration.
Use `chat active` to discover the active turn started from either client. Use
`chat follow <thread> <question>`, `chat watch <turn>`, or
`chat steer <turn> --attempt <attempt> <message>`. Stop uses the same pair of
IDs. Stop cancels generation immediately and awaits the SQLite state change before
replying. A turn that already finished keeps its saved result, and a retry with a
new attempt ID cannot be acknowledged by the earlier stop. Each CLI reply has a 30-second deadline, including partial replies. Watching a responsive app can continue for the full turn. Closing the terminal detaches the observer. A new CLI turn leaves the
app's selected thread and composer draft alone. Only one attempt executes per
lane. Private Chat stays inside the app. Independent history and meeting CLI
commands continue to use their existing stores while Chat runs.

Turn snapshots carry ordered activity events. The composer can submit guidance
on the selected active thread. The next inference incorporates the user's
update. Undispatched tools from a superseded plan are skipped, including when steering arrives during compaction. A response that was in flight before steering is superseded before tool
dispatch or publication. A successful answer retains the additional user input
with its question. Under context pressure the active model can summarize quoted
tool results into attempt-local working notes. Continued reads use the same tool
scope, issued handles, citation registry and cumulative call limit. Incomplete
native call batches and opaque reasoning never enter working notes. A single
result that cannot fit still uses the bounded partial-answer path.

### App settings

Hosted and local chat models can call `muesli_settings` to find a preference, inspect its choices or range, and apply a requested change. For example, “Set my dictation activation delay to 375 ms” updates Shortcuts through the same app-owned settings service as the bundled CLI. The tool returns the verified value. Model-dependent changes require compatible active transcription models. Inspecting the default meeting template includes custom template names in the tool result sent to the selected provider. Provider keys expose configured/unset status only. Credential edits, private paths, prompt editing, and changes requiring deletion confirmation stay in native Settings.

### External MCP tools

Type `@` and choose an enabled MCP server by name to insert an inline mention. Return, Tab or a click selects the server for that message. In a fresh meeting-note chat, the open note supplies the meeting context alongside the connection. Clearing an unsent general draft allows it to pick up the next open note. Editing or deleting the selected server name releases its grant. Plain text alone grants no access.

The composer’s **+ → MCP connections…** action opens Settings → Experimental → MCP connections directly when no tools are enabled. When tools are enabled, the picker also offers **Manage connections**. In Settings, **Import from Codex** and **Import from Claude Code** discover configured servers using the installed CLI. Choose a project folder for project-scoped connections. Select **Import** next to a server to save a lane-local copy. Codex discovery uses `mcp list --json` and fetches the selected server with `mcp get --json` to preserve its tool filters. Claude Code’s `mcp list` checks server health. muesli uses the corresponding user, project or local JSON definition for exact arguments and headers, and resolves Claude environment references when opening the connection. Servers requiring a separate Claude sign-in and host-managed connectors that lack a portable configuration are identified in the list. **Add connection → From server URL** accepts a Streamable HTTP endpoint and an optional bearer-token environment variable. Manual Codex JSON import remains available. Inspect tools connects to the endpoint or launches the configured executable. Enable individual tools, then use **+ → MCP connections…** to select the server for one message. The model chooses whether to inspect a tool’s schema or call it. Arguments can include meeting content. Tool output goes to the selected chat model. Successful external results enable the external-only answer status. Mixed meeting and external answers use the answered status and require current meeting citations.

The bundled CLI manages the same connections. For Dev B, set `cli=/Applications/MuesliDevB.app/Contents/MacOS/muesli-cli`, then use:

```sh
codex mcp get NAME --json | "$cli" mcp import -
"$cli" mcp tools NAME
"$cli" mcp enable NAME TOOL
"$cli" chat ask "Use TOOL to answer my question" --mcp NAME --jsonl
"$cli" mcp disable NAME TOOL
"$cli" mcp remove NAME
```

Settings changes to MCP grants use the manual settings executor. The app writes manifests off the main actor, checks the inspected revision under the CLI’s shared lock, and reads the saved grant back from disk. Voice commands cannot change these permissions.

The client uses POST for HTTP requests and accepts JSON and SSE replies. It does not subscribe to unsolicited server events. It limits each HTTP response (including streamed SSE bytes) and each newline-delimited stdio frame before SDK decoding. Inspection allows 36 MiB per catalog page. Chat allows 256 KiB per wire response and 24,000 bytes of decoded tool text. Exceeding the wire budget closes the connection.

The Swift MCP client supports stdio and Streamable HTTP with text tool results. A stdio server uses its own installed executable, arguments, working directory, and configured environment. HTTP redirects must stay on the configured scheme, host and effective port. HTTP servers can use static headers, environment-backed headers, or a bearer-token environment variable. Referenced variables need to be available to the process making the connection (the app for chat). Codex-managed OAuth sessions and host-specific plugin UI or hooks are outside the export. Imported literal credentials are held in the lane’s user-private MCP configuration files. CLI list output omits them.

The native and compatibility model adapters share tool grants and execution. Imported connections start with zero grants, and the importer honors the export’s tool allowlist and denylist. Settings lists unreadable manifests separately so they can be removed and imported again. The CLI reports their names on stderr and supports the same recovery with `mcp remove`. A failed handshake closes the session and its local server process. The client opens lazily, checks the grant revision on use, and closes at turn completion or cancellation. A later message or retry requires a fresh selection to use an external connection. Select the server in the same thread before clicking **Try again**.
