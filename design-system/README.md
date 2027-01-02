# muesli design reference

Open `muesli-design-system.html` in a browser. It is a visual reference with Light, Dark and Ultra Dark previews. It loads the repository’s bundled Nunito Sans fonts locally; no remote font service is used. The **Dashboard & Notch Patterns** section records the UI work in PR #584, updated October 8, 2026.

For a local preview:

```sh
python3 -m http.server 8767 --bind 127.0.0.1
```

Then open http://127.0.0.1:8767/design-system/muesli-design-system.html#typography.

## Current visual language

Nunito Sans is the app-wide text family, matching the website’s Nunito family.
Use `MuesliTheme.font` and semantic typography helpers in SwiftUI; use
`AppFonts` in AppKit. This includes onboarding, chat, settings and auxiliary
surfaces. SF Symbols retain the system symbol font; code retains a system
monospaced font. The bundled regular, medium, semibold, bold, extra-bold, italic
and bold-italic faces use shared registration and caching, never per-render I/O.

| Role | Size / weight |
| --- | --- |
| Page title | 26 bold |
| Section title / smaller title | 20 / 18 semibold |
| Headline | 15 semibold |
| Reading | 15 regular; maximum column 720pt |
| Body / settings label | 14 regular |
| Callout | 13 regular |
| Helper / warning | 12 regular / medium |
| Settings group heading | 12 semibold |
| Metadata / keyboard hint | 11 medium |

Keep the feel quiet and tactile: layered surfaces, restrained borders, rounded
controls, readable hierarchy and clear pressed/selected states. Depth must
serve interaction, without expensive decorative blur, animation or shadows.
Keep native keyboard navigation, focus, IME, selection and undo intact. Honor
Reduce Motion. Font and palette changes must not rebuild view identity or
introduce background work.

### Settings and copy

Use `SettingsSectionHeading`, `SettingsRow` and `SettingsNote`. Standard
controls occupy a 275pt trailing column with 20pt separation; compact switches
keep intrinsic width. Below 540pt of content width, standard controls stack
below labels. The section selector falls back to a menu when needed.
Avoid repeating headings in subtitles; retain short explanations of consequences,
privacy and prerequisites. Put optional setup instructions in disclosures.
Never reduce body/helper sizes to conceal overflow.

Order tabs General, Dictations, Meetings, Appearance, Experimental. iCloud Sync
lives in General; Computer Use, Quill and AutoType live in Experimental. The
meeting-chat destination is labeled Chat.

### Progressive Settings detail

Dependent sub-controls stay hidden while their parent feature toggle is off:
Vidshot (`Draw modifier` and start/finish action), Computer Use planner options,
Quill sounds (writing model source and model/provider controls stay visible for
setup and Computer Use), Post-meeting hook script/timeout/details, and menu bar
`Meeting label`. `Links from the invite` stays visible independently, hiding
`Fetch titles from document providers` while invite links are off. The meeting
auto-stop connectivity note sits inside a collapsed `Connectivity check`
disclosure while auto-stop is enabled.

Within Dictation Profiles (replacing legacy App Formatting while migrating
existing rules 1-to-1 on first visit), each per-app or per-website profile uses
a single-open accordion row showing its icon (app icon, or direct-origin cached
website favicon with adaptive tile backing and globe fallback), name or domain,
effective behavior summary, and a trailing 28×28 red trash icon delete button.
Expanded profile controls indent behind a 2pt border rail. **Add App…** and
**Add Website** sit directly beneath configured profiles above **Most-used
apps**, separated by dividers. Most-used apps use sentence-case callout text,
body text for app names, and caption text for usage, with a small accessible
dismiss action beside Customize. AI cleanup uses a toggle switch (inheriting
the global default until overridden) and only appears when a compatible cleanup
model or configured hosted provider is available (or Muesli Pro ASR built-in
cleanup is active); otherwise the row redirects directly to `Models → Cleanup`
or hosted provider setup. When global cleanup is off while one or more profiles
enable cleanup, Dictation Cleanup keeps its source and model controls visible
with a short active-profile note, and the status bar menu resolves the
effective cleanup status on open without background polling. Cleanup preset
controls remain manual-only and hide when cleanup is off, unavailable, or fixed
by the active model.

Time Turner shows its Screen history description and Set up action while
disabled. Once enabled, Screen history drops its redundant description and
Capture, exclusions (keeping the concise “Pause before opening private content.”
warning), storage/retention controls and their status details appear without
extra filler notes. Hiding these controls does not change saved options or the
retention lifecycle. The explicit setup flow still explains capture before
enablement. Website exclusions use the same settings rows: a domain field with
an accessible Add icon and removable host rows. Host matching includes
subdomains, with a short “Applies to new captures only.” note.

### Permission recovery

Permission setup offers Set up later and finishes on Timeline. Completed onboarding
never makes dashboard navigation depend on recording permissions. Block only the
requested capture or paste action, with Open permissions and Not now actions.
Post-onboarding recovery defaults to Settings → General → Permissions. A restart
requested from Time Turner setup returns to Time Turner with its permission step
(2 of 3) open and freshly checked. This one-shot return also handles macOS Quit &
Reopen; it never enables capture or skips the final setup step.
Feature controls show the missing prerequisite beside Review access, including when
a previously enabled feature loses permission. Guided setup retains a visible exit
and a Manage permissions action; returning refreshes permission state.

Accessibility, Input Monitoring and Screen Recording requests share the compact
System Settings arrow and draggable app-row guide across onboarding, feature
setup and General Permissions. Screen Recording first directs users to turn on
the existing app row, with dragging as a fallback when it is missing. Microphone
uses its native consent prompt rather than an unsupported drag instruction.
The Screen Recording guide ends when the user returns to muesli, handing off to
the shared restart notice even if the running process still reports old access.

Requests for Accessibility, Input Monitoring and Screen Recording offer a single
restart notice on returning from System Settings, with Restart muesli and Later.
Require an observed System Settings visit after the request; dismissing a native
prompt or switching to another app is not enough. Pending notices and saved setup
destinations expire after 15 minutes, so abandoned setup cannot reappear later.
Do not infer a grant from the request: use conditional copy when macOS still
reports access unavailable. Settings → General → Permissions keeps a Restart
action for already-enabled access that needs a fresh process. Restart uses normal
shutdown, restores the originating permission step or Permissions, and refuses to interrupt recordings,
transcription, imports, AI requests or an unsent chat draft. Never reset permissions
or restart automatically on a background permission poll.
Present restart notices and blocking errors above any open setup sheet, never
queued behind it. Keep the manual restart action only in Settings → General →
Permissions. Feature setup screens use their existing Manage permissions action
for recovery after choosing Later; do not add feature-specific restart controls.
Permission dialogs must allow AppKit termination so System Settings' Quit &
Reopen and the shared restart notice reach normal shutdown safeguards. If a quit
is rejected before shutdown starts, clear the pending restart and allow retry.

Time Turner empty states use the shared Nunito Sans hierarchy: a 20pt semibold
title, 14pt body detail and semantic primary/secondary text colors. SF Symbols
retain their system symbol font. Do not use the platform's default empty-state
text styling, which differs from the dashboard typography.

### Dictation indicator

Plain dictation (not Quill, Computer Use, meetings or dictation over a meeting)
keeps one shape from key press to dismissal, on both surfaces:

- **Surface.** The floating pill is the saved recording colour, fully opaque
  and deepened uniformly via `IndicatorWaveformDynamics.deepenedForWhiteInk` to
  at least 4.6:1 against white (Default `#1E1E2E` and Blue `#2563EB` stay
  unchanged; Settings swatches and the notch edge light keep the raw preset
  hex), with a 1pt white 14% border, inside a nonactivating panel
  (`[.borderless, .nonactivatingPanel]`, joining all spaces and applications) so
  it stays visible over full-screen spaces even when a muesli window is open.
  The Classic idle pill (44×28pt) uses the same solid surface; its hover state
  fits the icon and prompt tightly with symmetric padding (36pt high, no fixed
  minimum width floor). Other work keeps the glass and tint. Derive the pill's
  colours once per saved colour (`RecordingIndicatorColors`), never while drawing.
- **Size.** Plain dictation uses one standardized 76×22pt capsule across
  preparing, hold, hands-free and compact processing — matching the 76×22pt
  five-bar pill used by meetings, Quill and Computer Use — with zero width
  change as controls fade in or out in place. An insertion stop widens to its
  notice.
- **Dots.** Seven 2.5pt dots, 2.5pt apart (matching the notch). Silence is a
  2.5pt dot starting at 35% opacity (strengthened to at least 3:1 on colored
  accents). Speech uses a perceptual `-58dB` to `-14dB` gamma-1.5 curve
  (`voiceAmplitude`), raising a dot to 2.5 + 11.5 × level pt (14pt at most) in
  #89B4FA. Live samples feed a 2-frame averaged right-to-left scrolling ring
  buffer (reacting on frame 1 out of silence), easing 45% toward their target
  per 30Hz frame. During hands-free recording, the seven dots shift left by
  2.5pt to sit optically centred between the thin cancel glyph and filled finish
  disc, gliding back to centre when controls retire. While the microphone opens,
  the dots keep their silent height and fade between 20% and 50% (floored to
  stay readable on colored accents). While text is produced, a soft highlight
  sweeps across the dots and back every 1.1s. Waiting and processing move 35% of
  the way to their target per frame; under Reduce Motion live dots fall back to
  the standing envelope, every dot is drawn directly at its target, the sweep
  holds at a fixed middle highlight, and the hands-free offset snaps.
- **Accent contrast.** Because `solidSurface(hex:)` deepens bright accents to at
  least 4.6:1 against white, every preset uses white marks on the solid pill.
  Speech stays `#89B4FA` only when the mark is white and blue reaches 3:1 on the
  surface (Default `#1E1E2E`); colored presets draw white voiced dots.
  `IndicatorWaveformDynamics.palette(surface:)` keeps its general `#1E1E2E` /
  black-or-white fallback for arbitrary un-deepened surfaces. The quiet cancel
  mark (45%) and silent dots (35%) strengthen until they reach 3:1; Classic idle
  hotkey cue (78%), hover prompt (75%) and plain-pill message text (92%)
  strengthen until they reach 4.5:1.
- **Controls.** Holding shows dots only. The held pill ignores clicks, and Esc
  cancels. Hands-free adds cancel (✕, 10pt frame 6pt from the left) and finish
  (a 14pt white disc with a check in the deepened solid surface colour, 4pt from
  the right). The left 30pt cancels and the rest of the pill finishes. Controls
  fade in and out in place over 0.12s without resizing the pill.
- **Timing.** The pill fades in over 0.09s. When finished, it fades over 0.16s
  and shrinks to 94%; it does not shrink under Reduce Motion. Plain dictation
  keeps its waiting dots however long the microphone takes. Quill, Computer
  Use and meeting work show “Connecting…” 0.6s after the pill first appears,
  and at once if startup becomes pending later than that.

In the notch, plain dictation shows the muesli mark (opens Home) in the left
wing and seven voice dots in the right wing. The dots share the pill's
scrolling `-58dB` to `-14dB` history (standing under Reduce Motion), in white
and blue, and freeze their last frame while fading out. Hands-free adds cancel
at the left wing's outer edge and finish at the right wing's outer edge. Each
has its own full-height target, 28pt wide and 2pt in from the edge; Home's
target starts where cancel's ends, and the dots end where finish's target
starts. A crowded wing keeps cancel in its menu, and finish fills the right
wing. The edge light uses the recording colour, or the default accent blue while
the recording colour is the default `1e1e2e`.

### Dictation feedback

When a plain dictation cannot land, or a press of the key does nothing, a small
card beside the pill says so. Cards use the pill's solid surface, 1pt white 14%
border and mark colours; `IndicatorCardModel` derives its ink once per surface,
never while drawing. Cards never take keyboard focus, and a new dictation
dismisses them at once.

- **Copied.** Confirmed text targets (text fields, editable muesli inputs,
  focused terminal windows and spreadsheet cells) paste and restore the
  clipboard. Confirmed non-text targets (controls such as buttons, lists or
  outlines; Finder's desktop; non-editable muesli views) skip the paste, keep
  the words on the clipboard and show the card. Ambiguous targets still dispatch
  paste while retaining the dictation on the clipboard and showing the card. A
  refused paste shows the card too. A 112×28pt
  chip shows a check in the voice colour and “Copied” at 12pt, plus a
  recent-dictations button when History has entries (84pt wide without). A
  28pt-high bubble above previews the text at 12pt, at most 260pt wide, with a
  dismiss ✕ that closes the whole card. The button opens a 260pt menu: an 11pt
  uppercase heading, then 32pt rows at 13pt with 11pt ages; a row copies its
  dictation again. The card stays 5s, pauses while hovered, and fades over 0.16s.
- **Hold hint.** A clean quick tap of the dictation key (a bare key or a
  hold-to-talk combination, released before recording starts, with no other
  key, click or scroll in between) shows a 272×72pt card: a 20pt key badge,
  “Hold <key> while you speak” at 13pt semibold and “Let go when you're done
  and your words get typed.” at 12pt. It shows for 3s, at most once a minute.
- **Didn't catch that.** A dictation with no words widens the plain pill to
  128×22pt with “Didn't catch that” at 12pt for 1.5s, with a 0.36s shake that
  Reduce Motion removes.
- **Targets.** Every card action has a 28pt hit region; menu rows are 32pt.
- **Notch.** The same messages appear as notch statuses titled “Copied”, “Tip”
  and “Dictation”, without the recent-dictations menu. Copied shows a check
  instead of a spinner; the tip and “Didn't catch that” show none.

### Recording interactions

While dictating during a meeting, the floating indicator is a 28pt-high single
row, sized to its content: “Dictating”, a red dot for meeting recording (or a
pause symbol for a paused meeting), a live waveform, and distinct Finish
dictation and Cancel dictation controls. The meeting status has an accessible
label and tooltip. Preparing and transcribing retain the meeting status; a
stopped live-insertion warning takes precedence over the dictation label. The
notch retains its two-wing layout, with meeting status on the left and waveform
and dictation controls on the right.

Pause/Resume and Stop retain single-line labels at their intrinsic size; narrow
meeting headers move the status above the controls rather than compressing them.

The meeting Live tab shows in-progress speech and newest captions at the top.
While reading older captions, hold the displayed snapshot steady; show a small
“New messages” action and apply queued updates when returning to the top.
Copy includes the current full transcript. Shortcut activation-delay fields keep
an editable draft and validate on Return or focus loss, never per keystroke.

Manual recordings show a reminder after 45 seconds without new transcript text.
It stays for 30 seconds, pauses its countdown on hover, and never stops recording
automatically. Paused recordings do not prompt; resume starts a fresh quiet period.

### Ultra Dark and color roles

Ultra Dark is an explicit local preference available only in Settings →
Appearance, not in the sidebar quick choices or voice settings actions.
Deep/base backgrounds are #000000; raised #0A0A0A; hover #181818; primary
surface #121212; selected surface #222222. Text uses white at 100%, 80%, 65%;
borders use white at 28%. Primary accent is white and `onAccent` is black.
Use `MuesliTheme.toggleAccent` on switches: their on state keeps the user’s
saved accent (adaptive blue by default), including in Ultra Dark. Accent
selection remains available there; its swatches preview the switch color, not
the white action fill. Preserve semantic recording, warning, error and success
colors.

Switches and Settings swatches keep the raw saved accent (`toggleAccent`), while
filled accent controls (`accent`) deepen pale accents uniformly just enough for
at least 4.6:1 contrast against white ink (matching `New` badges and the
floating dictation pill; Blue `#2563EB` stays unchanged; Ultra Dark keeps a
white primary fill with black ink). Foregrounds use a role matched to the
surface beneath them (6:1 for accent text on neutral/tinted surfaces, at least
4.5:1 for filled-button labels, 3:1 for state glyphs):

| Role | Use |
| --- | --- |
| `onAccent` | Text and glyphs on `accent` fills. White in Light and Dark (over deepened `accent` fills); black on white in Ultra Dark. |
| `accentText` | Accent-hued labels, links, chips, badges and selected icons on neutral surfaces and accent tints. A same-hue shade, deepened in Light and lightened in Dark to reach 6:1 on neutral surfaces and all accent-tint states. Never a fill. White in Ultra Dark. |
| `accentStateShade` | Hover/pressed overlay on accent fills (8%/16%), always darkening away from white ink (or black ink in Ultra Dark). |
| `onSuccess` | Dark ink on `success` fills (Donate, onboarding confirmations). Never `onAccent`. |
| `recordingFill` | #DC2626 with white labels for labelled Stop/Record. `recording` (#EF4444) remains for dots, waveforms and badges. |
| `destructiveText` | Destructive labels, trash glyphs and error text, on cards and red tints up to 16%. |
| `successText`, `warningText` | Status labels; deeper shades in Light. |
| `joinAction` | Join split buttons (dashboard and notification) with dark ink. |

`MuesliAccentPalette` derives these once when the accent changes and caches
them per swatch; views never parse hex or compute contrast while rendering.
`MuesliColorRolesTests` checks every preset and a spread of arbitrary saved
hex values in Light, Dark and Ultra Dark. Native controls keep system rendering.

### Control feedback

Custom buttons use `MuesliButtonStyle` (`.muesli(.primary | .secondary |
.raised | .tinted | .destructive | .destructiveTinted | .success | .recording |
.quiet)`). The label keeps its existing padding, height, width and typography;
the style owns fill, border, foreground and a full-shape hit area, so visible
padding is clickable. Hover and keyboard focus raise one flat color step and
press a second. Quiet controls show hover and press as neutral fills, never
outlines; only keyboard focus draws a ring. `.raised` is the field-like
launcher surface (`backgroundRaised` with a border), also used as the solid
fallback for glass controls. Disabled controls render once, flat, as `surfacePrimary` with
`textTertiary`; do not add opacity on top.

Resting depth is restrained and physical, built from solid 1pt shape edges
(`MuesliControlDepth`), never gradients, blur, shadow filters or offscreen
compositing:

| Depth | Kinds | Treatment |
| --- | --- | --- |
| Lifted | `.primary`, `.success`, `.recording` | Black lower lip (Light 14%, Dark 26%; Increase Contrast 24%/40%) plus a 1pt inset rim (10%, 20% with Increase Contrast) in the same shade the hover overlay uses, so it moves away from the label. |
| Edge | `.secondary`, `.raised` | Neutral lip beneath the bottom border (Light 6%, Dark 20%; 12%/32%). None in Ultra Dark, whose 28% white border already carries the edge. |
| Rim | `.tinted` | Quieter accent rim (14%, 26% with Increase Contrast); no lip. |
| Flat | `.quiet`, `.destructive`, `.destructiveTinted`, `compresses: false`, pressed, disabled | Existing fills/borders; quiet controls reserve their ring for keyboard focus. |

The lip is the face's lower 1pt edge, exposed by drawing a second copy of the
opaque face 1pt shorter; the face under the label keeps its exact color, so
label/fill contrast is unchanged. Edges sit at the shape border inside the
label's own padding, never behind text, and do not hit-test. The layer
structure is fixed per button; only edge opacities change with state, color
scheme and Increase Contrast, with no per-render contrast math.

Press feedback is tactile but small. Mouse-down removes the lip and rim and
shows the pressed color on the same frame; release restores them with the
same 0.12s color fade. The drawn control
compresses to `MuesliMotion.pressedScale` (0.98) in 0.06s and releases in
0.14s, via `MuesliPressCompression`. The scale is visual only: it is applied
before `contentShape`, so layout and the full unscaled hit region do not move,
and the action never waits for the animation. Reduce Motion removes the scale
and the fades but keeps the instant color and depth change. No blur shadows,
springs or offsets.
Full-width list rows (`compresses: false`) and sidebar navigation stay flat and
acknowledge a press with an immediate fill. The 0.12s color fade, navigation
and row-hover animations go through `MuesliMotion`; repeating motion (sync
spinner, onboarding preparation bar, title marquee) becomes static under
Reduce Motion. Native focus rings, keyboard shortcuts and button semantics are
unchanged.

Targets: icon and text actions use at least a 28pt hit region, 32pt where a row
or footer allows (chat footer, Insights refresh, Meetings header actions). Put
the padding inside the Button label, so the label's actual bounds are the
drawn control and its hit region. Align a padded text action by those actual
bounds, adjusting the column's spacing or alignment; do not pull it outward
with negative outer padding, which makes targets overlap their neighbors.
`MuesliTextButton` is the shared text-only action. Adjacent targets' actual
bounds must not overlap: a row's primary target and its trailing actions are separate
buttons, and margins inside a row belong to one of them rather than being dead.
Native switches, pickers and menus keep system rendering; enlarge a `Menu`
label's frame and content shape instead of replacing it with gestures.

Rows that host drag and drop or context menus remain gestures and show hover
and selected fills, but no mouse-down fill: that would require a zero-distance
gesture that competes with drag sources and scrolling. Rows with neither (for
example All Meetings) are buttons. A primary button that shares a row with
other actions reports its press so the row draws one shared fill.

Asynchronous actions show their state at click time and refuse repeats:
copy actions show a short visible confirmation; renames, deletes, model
updates, imports/exports and Insights refresh show local progress and disable
the conflicting controls; refreshing the same range keeps the previous content
visible. Failures stay next to the control that caused them.

Hover-revealed row actions also appear while one of them has keyboard focus,
and carry labels. Rows that host drag and drop, context menus or nested buttons
stay gestures and use `muesliRowActivation` for button/selected traits and
Space/Return activation under full keyboard navigation. Send and Stop share
one 32pt slot in the chat composer; sign-in progress occupies the button's frame.

Use adaptive foreground attributes for native text inputs, including preset
insertion and restored drafts. A replacement into empty NSTextStorage must
carry font and foreground color explicitly; keep undo/redo behavior.

### Limited Liquid Glass prototype

On macOS 26+, `MuesliFloatingGlassButtonStyle` applies native regular glass to
the sidebar collapse/expand button. The former collapsed meeting-chat launcher
has been replaced by a persistent editable composer with a solid input surface.
These isolated navigation affordances keep their existing dimensions, label
bounds, actions and keyboard-focus ring. There is no glass on reading surfaces,
list rows or the expanded native chat editor. Do not layer the solid button
bevel or a custom blur behind native glass.

Ultra Dark, Reduce Transparency, Increase Contrast, disabled controls and
macOS versions before 26 use the solid raised style. Reduce Motion disables
interactive glass reactions while retaining an immediate pressed fill. The sidebar control does not morph into other surfaces; nearby future glass controls
must share a `GlassEffectContainer`. Keep this prototype limited until native
visual, accessibility and performance validation supports broader adoption.

### Brand and identity

Write the visible brand as **muesli**. Display-name changes do not change bundle
IDs, executables, support folders, database paths, keychain identifiers or sync
identity. Older configurations continue to use their existing local data.

## Source of truth

The native implementation owns behavior and token values. Browser specimens illustrate the design and cannot substitute for AppKit/SwiftUI rendering checks. One CSS pixel represents one layout point in the examples, not one physical Retina pixel.

| Pattern | Native source under `native/MuesliNative/Sources/MuesliNativeApp/` |
| --- | --- |
| Adaptive colors, typography, spacing, reading width | `MuesliTheme.swift` |
| Accent-derived foreground roles and contrast math | `MuesliAccentPalette.swift` |
| Shared button feedback, resting depth, motion policy, gesture-row activation | `MuesliControlStyles.swift` |
| Sidebar width, compact layout, global tint | `DashboardRootView.swift`, `SidebarView.swift` |
| Outlined statistics with centered icon/value/caption stacks | `StatsHeaderView.swift` |
| Prominent, labeled Insights Share action and adaptive range controls | `InsightsView.swift` |
| History rows and expandable previews | `DictationRowView.swift`, `TimelineView.swift`, `MeetingListItemView.swift` |
| Notes and transcript reading columns | `MeetingNotesView.swift`, `MeetingDetailView.swift` |
| Accent swatches, account and maintenance actions | `MuesliSettingsOptions.swift`, `SettingsView.swift` |
| Preview-only indicator choice cards (descriptions kept as VoiceOver hints) | `RecordingIndicatorStylePicker.swift` |
| Single-line notch, aligned expansion, and compact computer-use tool responses | `NotchIndicatorController.swift` |
| Image-only notification close button | `NotificationDismissButton.swift` |
| Provider marks, sharing, and sync invitation | `ModelsView.swift`, `AboutView.swift`, `IPhoneBridgeCard.swift` |

When changing these patterns, update the corresponding specimen and token descriptions in the same PR. Reuse existing provider assets rather than exporting replacement logos. The default accent's legacy `1e1e2e` value means adaptive blue, not a literal dark color. Preserve that stored value for compatibility.

## Current constraints

- The native stats header still uses four columns at narrow widths. Its compact-window behavior is an open review finding, not resolved by the reference's scrollable desktop specimen.
- The notch's 78pt right wing leaves 32pt more space than the previous usual 110pt wing. If a Control Centre status item overlaps the bar, only the crowded wing narrows. During recording the left wing displays the muesli icon beside a live waveform when space permits and opens the activity menu. The right carries the primary action. Plain dictation uses the mark-and-dots layout described under Dictation indicator. If live text stops during dictation, a yellow warning appears directly below the notch at the same width while recording continues.
- The close mark is an image-only system xmark centered in a 22pt circular button. Its native rendering has already been verified at 1×/2×; browser text glyphs are not an equivalent implementation.
- Real UI verification must include narrow windows, Light, Dark and Ultra Dark, keyboard focus, and selected/hover states. The HTML theme toggle changes only this reference, never app preferences.

## What Insights means by a session

The app/model rankings in `DictationStore.insightsUsage` count one saved, non-deleted dictation record as one session within the selected calendar-day range. A short utterance and a long dictation both count once; streaming partials are not separate saved sessions. Meetings, Quill (`quil`), and computer-use (`cua`) records are excluded from these rankings. Synced records can count, with unavailable model attribution remaining explicitly unrecorded.

App rankings group by destination bundle ID, falling back to the app name. Model rankings group by backend, model, and recorded endpoint. Rankings sort by session count, then word count. Counts describe saved records, not time spent in an application or model invocations/retries.

The overview's `dictationSessions` currently uses the broader daily cache and includes saved Quill/computer-use records. That inconsistency is documented here, not corrected as part of this visual reference update. The aggregation source is `native/MuesliNative/Sources/MuesliCore/DictationStore.swift`.

## Computer-use expanded notch

Center expanded instruction and question panels beneath the camera, including when a menu bar item narrows one wing. Clamp panels to the active display.

Show the latest three tool summaries under the working status, using 10pt text and at most two lines per summary. Generate display copy from the operation and outcome (for example, “Read page text” or “Open app — failed”), never from raw response bodies. Full responses, observations, errors, and tool arguments remain in Timeline. Older trace events without a summary remain readable there and do not fall back to raw text in the notch. Use 13pt instruction text in a scrollable area. The normal panel starts at 100pt high and adds 30pt per result, capped at 190pt; review and question surfaces retain their dedicated layouts. Clear summaries when a new command starts or the session ends.

Active dictation, processing, and computer-use sessions own the indicator until they finish. Background loading callbacks and cursor feedback must not hide or replace their presentation or cancellation controls. Loading may use the shared floating surface while idle; starting an activity retires that loading presentation so its later completion cannot reset the session.

Custom button focus uses a non-hit-testing 2pt readable-accent outline; sidebar navigation uses subtle selected/hover fills without outlines; appearance choices retain their neutral selection outline. Sidebar rings are reserved for keyboard focus. Composer focus has its own host-supplied color through AIElementsTheme. Native text-editing and recording behavior remain unchanged.

### Persistent chat composer

Timeline, Dictations and Meetings share a real bottom-aligned input with the
empty placeholder “What’s on your mind?”. Keep its native editor mounted across
those destinations; navigation must preserve draft text, selection, undo and
explicit meeting scope. Context remains visible and meeting-only. Sidebar Chat
shows history above the same slim input; New chat opens a fresh draft in place.
Answers can expand above the persistent input without replacing it.
In the dock, skill and meeting suggestions float above the input. Filtering
suggestions keeps the editor, caret and send controls in place.
The left **+** menu groups Attach files, Meeting context and MCP connections. Typing **@** opens inline meeting and connection mentions. The model picker and Send/Stop stay on the right.
Suggested prompts appear on the Chat index.

The composer, including on the Chat index, spans the available content width with 24pt side margins.
At rest it is a single slim input: 4pt vertical inset around the native editor.
Focus, a nonempty draft, a running response or an open context/model picker
reveals its controls and normal padding. Empty, unfocused input contracts again.
The same editor stays mounted in both densities; never replace it with a button.

During an active Chat turn, the selected thread's composer accepts additional
guidance with Return or Steer. Stop remains available beside it. Opening a turn
started by the bundled CLI uses the same activity and citation presentation. In full Chat and the meeting dock, the active tool name shimmers in its disclosure.
Reduce Motion keeps it static. Incoming answer text uses the final Markdown layout
in the same assistant row. The disclosure then shows the step count. Citations
become interactive after validation.

## Official brand assets

The cover and brand specimens use approved artwork from [muesli.works/brand](https://muesli.works/brand), copied from `Muesli-HQ/muesli-landing` commit `7b6b434e5fc54e51d05a002440355fd5b90a416f` (brand library PR #5). Files live in `assets/brand/`; `assets/brand/assets.json` maps local files to their published URLs and descriptions. Keep this directory beside the HTML when sharing the offline reference.

Use the supplied icon, waveform lockups, and outlined wordmarks directly. Do not recreate the brand with CSS bars, a guessed bar count, or separately typeset letters. Outlined wordmarks preserve Nunito Sans lettering and spacing without a font download. The animated recording-indicator specimens remain UI behavior examples.

The light-blue-on-site-ink lockup uses `#6AA0F4` over `#080E16`. The primary transparent lockup uses `#12365B`. These brand values do not replace the native app's adaptive UI accent. Copy updated official files and their metadata together when refreshing this reference.

## Iconography and indicator audit (October 31, 2026)

Audited against `origin/main` at `e1b52117ffb1ab6980f7266b72d9cb9e706a5afb`. Sources: `SidebarView.swift`, `MWaveformIcon.swift`, `FloatingIndicatorController.swift`, `IndicatorWaveformDynamics.swift`, `NotchIndicatorController.swift`, and `RecordingIndicatorStylePicker.swift` under `native/MuesliNative/Sources/MuesliNativeApp/`.

Corrected the missing Chat destination, Meetings symbols (`person.wave.2` expanded, `person.2` collapsed), preparing size/timing, waveform count/geometry/smoothing, waiting animation, and explicit meeting controls. Section 05 now distinguishes Classic, Minimal and Notch behavior. The sidebar icon grid uses locally generated SF Symbols and custom icons based on `TimeTurnerIcon.swift` and `VidshotIcon.swift`. Run `swift design-system/scripts/render-sidebar-symbols.swift` from the repository root to render the locally ignored SF Symbol previews; symbol names remain visible without them. Other browser specimens remain illustrative. This source audit does not certify pixel fidelity or all other component specifications; native visual and interaction checks still apply.

### Reorderable sidebar

The seven navigation destinations (Timeline, Time Turner, Dictations, Vidshots, Meetings, Chat and Dictionary) can be reordered in expanded and icon-only layouts. Models, Shortcuts, Settings and About stay fixed at the bottom. Drag a row
to the upper or lower half of another row; an accent-colored insertion line marks
the exact boundary before or after it. Meetings moves with its entire folder tree,
and the line stays outside that group. Folder drags remain a separate interaction.
Only a completed drop changes the locally saved order. Right-click Move up / Move
down and VoiceOver actions offer alternatives; Reset sidebar order restores defaults.
Reordering does not select a destination or reset the composer draft.

The custom sidebar drag type (`com.muesli.sidebar-tab`) must be declared in the
packaged app’s `UTExportedTypeDeclarations`, not just constructed in Swift.
Without that declaration macOS can start a drag but fail to recognize its drop targets.
Verify registration and actual pointer drops in the installed app, not only order logic.

### Resizable sidebar

The expanded sidebar defaults to 240pt and resizes between 240pt and 480pt by dragging its 1pt divider (9pt hit area, horizontal resize cursor, and 20pt VoiceOver adjustments). Dragging left past 160pt snaps the sidebar into the 68pt collapsed icon rail without overwriting the locally persisted expanded width (`dashboard.sidebar.width.v1`), and dragging the collapsed divider right past 160pt expands it back (tracking smoothly if dragged wider than the saved width). Narrow windows cap the displayed width so the detail pane and divider keep at least 280pt without overwriting the saved expanded width.

### What's New tour

The 0.8.6 tour introduces Chat, Time Turner, live dictation, Quill, AutoType,
app formatting, meeting screen recording, global search, new ASR models, and
cleanup model updates. Failure recovery stays out of the promotional tour.
Use Quill's bundled feather and Time Turner's orbital hourglass; other cards use
the corresponding feature's system symbol. Resolve custom artwork once rather
than loading it during geometry updates. Both sidebar layouts expose the same
Chat, Time Turner and Search spotlight targets.

Tour navigation changes destinations only; it does not enable recording,
download models, accept model terms, or alter settings. Missing controls retain
a centered, navigable card. Activate after the dashboard's first ordered layout,
retain subpixel geometry guards, and cancel Settings/Models scrolls when the
target or destination changes. Scrolling is nonanimated, including with Reduce
Motion. Verify cold presentation, rapid Next/Back, empty libraries, narrow
windows, and all themes in the installed app.

## Quill conversation answers

The Dashboard & Notch specimen includes Quill's content-sized answer state using
the existing feather asset. The panel width and origin match the visible notch
bar, with 16pt padding, a 10pt question/answer gap, and a 26pt footer separated by
12pt. Height is bounded to 96–420pt; longer answers scroll. Question text uses
12pt helper typography and answers use 14pt body with the shared Markdown renderer.
Copy confirms success; Follow up starts hands-free capture; the shortcut retains
hold/release semantics. Dismiss clears active context and New conversation starts
fresh. Background recognition does not display partial text while recording.

## Time Turner workspace (experimental)

Time Turner has a dedicated sidebar destination after Timeline. Its History and
Recap tabs share a date selector; capture status, pause/resume and settings remain
available in both. History prioritizes the screenshot and compact app scrubber. Center the day
control in wide headers and place it on its own centered row at narrow widths;
its formatted date opens a calendar. Meetings and Time Turner share the same
pause/resume control. Recap screenshot citations show small image previews with
timestamps, resolving current media locations after compaction.
Recap uses a bounded reading column with evidence buttons, generation time and
original model attribution. It has no permanent screenshot sidebar; a source
opens the corresponding History moment or meeting passage. The title, date and compact capture controls share one header row, stacking at
narrow widths. Left-aligned underline tabs sit directly above the content;
Recap does not repeat the selected date. Timeline shows up to four pending to-dos directly below its stats, with one linked recap heading per group of adjacent tasks and a compact Updated link when applicable. Use the shared typography and semantic
surfaces in `TimeTurnerPage` and `TimeTurnerRecapView`.

Time Turner settings use the standard section headings, bordered cards and
`SettingsRow` control columns. All controls live in one Time Turner card, with inset Capture, Excluded apps
and Storage & retention subsections separated by dividers. Capture switches
have visible labels; storage budget and usage stay within that card. Permission setup
stays in onboarding, with a recovery action only when required access is missing.

Time Turner Storage & retention uses shared SettingsRow menus for screenshot
retention and searchable-history retention. The screenshot budget does not remove
OCR. Setup uses the same fixed-width SettingsRow menu column. A collapsed
“How retention works” disclosure holds capture-time aging, cleanup while paused/off,
and deletion details; the storage estimate remains visible. OCR-only history displays “Screenshot expired” with readable,
selectable captured text rather than implying a corrupt screenshot.

Time Turner retention and budget reductions show a confirmation before applying
the policy. Manual Settings uses a sheet; voice uses the shared question UI. Keep
current settings is the default action. Increasing limits needs no confirmation.

## Global search

Sidebar Search and the app's ⌘F command open a single search panel above the
current dashboard. Keep the underlying page and chat draft mounted. Use a native
text field for composition, paste, dictation and undo; Up/Down selects a result,
Return opens it and Escape closes the panel. Type chips, date range and app
filters narrow the same shared search service. Rows show their content class,
source app, timestamp and excerpt. A bounded result list explicitly labels its
100-match cap. Screen-history results whose media expired remain readable as text.
Opening re-resolves the source: meetings and chats use their existing destinations,
screen history and recaps use Time Turner, and short writing records have a
selectable text preview with a Copy action. The panel refreshes its bounded query
while visible and retains selection across incoming captures.

### Search availability

Global search keeps verified matches usable when another source cannot be read.
A compact helper-text row names unavailable content types with a quiet Retry
button; it does not replace the results list. Empty partial responses say no
verified matches are available rather than claiming the history has no matches.
Opening an unavailable or deleted item reports that state in the same row while
preserving the other results. Use existing semantic text colors and 12pt helper
typography for this row.

### Meeting people

The Meetings browser uses a floating new-meeting button at the bottom right,
above the chat composer. It uses the sidebar meeting icon, a small plus badge,
and the semantic join green on hover, with an adjacent “Quick Note” label shown
on hover or keyboard focus. The label does not intercept pointer events. Reserve
scroll space beneath the last row.
Meetings includes a People tab for browsing people and reviewing possible
duplicates. Duplicate review uses the adaptive warning color for a subtle amber
surface, border, and evidence label. Global search also offers People alongside
the other content categories. Selecting a person opens their associated meetings,
including with no text query. Meeting notes end with a compact list of other meetings with shared
people. Calendar associations indicate invitations rather than verified attendance.
The People popover allows a name to be entered directly and offers an explicit
Find participants action. Suggestions appear as compact person rows and require
the user to add or dismiss them. The app validates evidence before suggesting a
name. Helper text discloses provider sharing and partial meeting coverage.

## About privacy control

About includes a Privacy card with the canonical “Disable anonymous analytics”
switch, off by default. Use the compact SettingsRow switch and wrapping helper
text explaining immediate local opt-out and the limit for already-sent requests.
Keep the shared toggle accent in all themes; do not conflate this control with
automatic issue-reporting prompts or optional hosted AI features.

## Timeline privacy mode

Place a compact, labelled Privacy switch with an eye-slash symbol at the trailing
edge of the filter row below Timeline search. Use the canonical `private_mode`
setting and shared switch accent; narrow layouts move trailing controls below the
origin/app filters. When on, show a wrapping 12pt note: only meetings and their recordings are retained from new activity on this Mac, while Time Turner and AutoType are paused. The help text
explains that history from other devices still syncs and
anonymous events use the separate analytics preference. Default off; local only.

### Chat meeting context

The composer uses “Choose meetings” when no meeting is selected. The scope picker
keeps All saved meetings, Folder and Specific meetings; general new drafts open
on Specific meetings with no checked rows. Individual selections can be cleared
without broadening to the archive. Optional date fields stay within saved history
through today. Chat in an open meeting uses that note as context. The composer
shows chips for other selected meetings and the scope picker shows the full
selection. Folder context, explicit choices and existing chats retain their scope.

Attachment originals stay in place. The selected provider receives images and
only the document pages requested through tools; on-device Gemma reads document
text locally. Keep this disclosure at the shared 12pt helper-text size.

### New-feature discovery badges

Use one compact, static `New` capsule beside a major feature entry or setting,
not every new control. Use Nunito Sans 11 semibold, white text, 5pt horizontal
and 1pt vertical padding. The fill derives from the saved accent, deepened only
as needed for 4.5:1 white-text contrast, including Ultra Dark. It has no shadow,
animation or hit target; the parent control retains its normal click behavior.
Badges disappear independently after feature interaction and stay dismissed across
relaunches. Scrolling, rendering and the guided tour do not dismiss them. The
0.8.6 introductions are Chat, Time Turner, Granola import, AutoType, live dictation
and App Formatting. Quill predates this release and does not receive a New badge.

### Timeline presentation

The activity filter shows its selected value without a separate visible label;
retain its accessible name. Insights is reached through the Timeline and
Dictations statistics tiles, not a sidebar destination. Saved sidebar orders
ignore the retired Insights entry while preserving the other positions.

Timeline does not display the inline iCloud companion/setup/status card. Keep
the compact header sync control and Settings → General sync setup, status and
recovery actions available. Background sync behavior and saved preferences are
unchanged. Accent labels and tinted actions use the shared 6:1 `accentText` role;
never use the raw saved accent as a label color on a neutral surface.

New completed meetings show a segmented Summary / Your notes / Transcript control.
Your notes reuses the live note editor and its inline save status; generated
summaries never replace that document. Legacy meetings keep Notes / Transcript until a replacement summary is saved.
After that, Saved notes holds the current source, and a collapsed Previous notes
disclosure in Summary exposes the other pre-upgrade document when present.

Time Turner Capture settings use the canonical Capture menu: Focused window,
All displays, or Selected displays. After permissions, setup shows a single checklist of
connected monitors using the meeting screen picker's thumbnails. Continuing without edits
preserves the current scope, including the focused-window default. Checking individual
monitors saves only those displays, even when every connected monitor is checked. Finish saves the draft. Settings
“Choose displays…” edits the same persistent selection with Save/Cancel. Disconnected
monitors retain their selection; newly connected ones require selection. Preview
cards use semantic borders, checkmarks and accessible selection traits. History shows icons for the apps included in a capture alongside its monitor name.
The display filter includes monitors with saved history and today’s connected, configured
monitors, even before their first capture. In display capture mode, the menu bar’s Pause Capture or Resume Capture submenu
groups the global action and individual monitor controls.

### Model language discovery

Models → Dictation includes a native search field for model names and supported
input languages. Search shows individual compatible variants, including experimental
and dictation-capable streaming models. Each result retains download and activation
actions, experimental labels, and compatibility restrictions. Language matches use
structured runtime metadata rather than descriptive copy; searching never changes
the active model or language preference. Cards show short language lists directly
and longer lists in a “Languages” disclosure. Search matches appear as a globe and language names
at the very top of each result card, before its title and description, without an
“Input:” prefix. The search field stays above the result list.
Apple Speech uses macOS-supported locales. Qwen dialects have a separate disclosure.
Gemma labels its published ASR evaluation languages explicitly, with additional
coverage unconfirmed; text-language capabilities never imply speech coverage.
