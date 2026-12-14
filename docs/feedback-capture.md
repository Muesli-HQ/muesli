# Vidshot (experimental)

Vidshot records a selected window or screen region with microphone narration for local playback. Enable **Settings → Experimental → Vidshot**. Grant Screen Recording, Microphone, Accessibility and Input Monitoring in macOS System Settings; a blocked pill names the missing permission and opens its setup action.

Press **Option–Shift–S (⌥⇧S)** and release every key, then click a window or drag a region. During selection, the screen outside the hovered window or dragged region is dimmed. Press Escape to cancel selection before recording begins. A region stays fixed to the chosen display; a window capture follows the selected window. Speak while demonstrating the issue, then press the shortcut again or click **Finish** to save. To abandon a recording, click the indicator’s left ×. Change the shortcut in **Settings → Shortcuts** using a modifier-plus-letter chord. Closing a window or pressing Escape leaves an established capture running.

Vidshot stops after ten minutes, when the recorded display disconnects or changes geometry, or when the Mac sleeps or locks. Starting a meeting finishes the capture and releases its microphone before meeting audio starts. If device teardown takes longer than eight seconds, the meeting reports that it is still pending; retry after teardown finishes. Finish stops screen collection immediately while already captured narration drains. Dictation, Quill and computer-use commands cannot start while Vidshot owns the microphone; an active meeting or other audio activity also prevents a new capture.

After Finish, processing continues in the background while you work. Once the microphone is released, another Vidshot can start while earlier captures finalize independently. Thumbnail preparation, frame rendering, and transcription have no fixed processing deadline; actual failures are reported while retained media and recovery journals remain available. When it completes, a Vidshot notification offers **Open Vidshot**. The completion indicator offers **Copy** and **Open** for 15 seconds. Click **×** to dismiss it sooner without deleting the saved Vidshot. Vidshot copies the summary to the clipboard if it has not changed since Finish. If you copied something else, the indicator shows **Ready** and leaves your clipboard alone; click **Copy** to use the saved summary. Named partial failures, such as **no transcript** or **frames failed**, remain visible. Click **Open** on the Ready pill, or open a saved Vidshot from the Timeline. The capture window offers playback, narration and optional frames with timestamps. Use **Copy context**, **Copy image**, or **Copy video** as needed; **Show in Finder** reveals the bundle, and **Delete…** removes it and all its files after confirmation. Saved captures remain accessible from the Timeline after disabling Vidshot.

A red outline shows the selected region or window while recording; it follows a moving window and stays out of the recording. The clipboard copy contains the text summary and, when available, the contact sheet as a PNG. Use **Copy image** to paste just the contact sheet in apps that choose text when both are present. The capture window also offers **Copy video**, which places the recording's local file URL and the summary on the clipboard. The receiving app decides which clipboard formats it accepts; a paste may include just the image, the video, or the text. In Codex, paste the summary and video separately to provide both. The summary lists the local capture folder once; artifact paths are relative to that folder. Those paths are accessible only to an agent that can read the files on this Mac. Vidshot does not currently add an accessibility tree to the summary.

Recording excludes Muesli's application windows, including its indicator, and captures microphone narration without system audio. Passive pointer monitoring logs clicks, drags and scrolls within the selected capture; it never logs keys. Files stay on this Mac and appear under **Vidshot captures** in Local storage. Narration is transcribed on device using an installed local model, with selectable timestamped text beneath playback. Audio is transcribed once in disjoint chunks of at most eight seconds, cut at quiet points. Complete measured word times are retained; chunks without complete word times use estimated timing. Parakeet Unified uses estimated timing. Missing models or failed transcription leave the media playable with a named reason.

The local bundle contains `capture.json`, `summary.md`, available `recording.mp4` and `narration.wav`, the pointer journal `events.jsonl`, numbered PNGs under `frames/`, and `contact-sheet.png` when rendering succeeds. Keyframes follow actions and settled scene changes, with up to six through 40 seconds and up to twelve for longer captures. Clicks within 650 ms and four display points merge into one burst. Click frames show blue rings over the source image, with number chips in a reserved top band that leaves the embedded cursor and source content unobscured. The summary links to absolute local paths that a coding agent on this Mac can open. Every narration word belongs to one consecutive frame range; words whose frames failed remain as unillustrated narration in the summary and capture window. Estimated timing and missing-transcript reasons remain visible alongside any surviving frames. A failed stage preserves the available artifacts and records its reason. Older captures retain their narration and media presentation without requiring generated images or a summary.

Discarded captures are marked for deletion before their media finishes closing; an interrupted deletion is retried on the next launch and is never recovered as a recording.

After an interrupted recording, relaunch Muesli to recover playable media and surviving pointer events. Recovery retains completed video fragments and available narration, replays complete journal records despite a truncated tail, resumes processing through the normal finalizer, and reuses any checkpointed transcript. Event-only captures also survive. Recovery never automatically replaces the clipboard; open the capture and use **Copy**. A corrupt or unsupported-version bundle reports its own failure while healthy captures continue recovery. A partial capture may contain only audio, video or events. The Vidshot window refreshes when processing finishes and shows its recovery state and any failures. A damaged narration file does not prevent surviving video from appearing. If saving fails, Open still selects that capture using its recovery journal. Temporary microphone files use separate app-identity directories and are cleaned on normal stop or the next launch of that identity. Foreground dictation or meetings can defer background transcription until the model is available.

### Drawing and pins

While recording, hold the configured **Draw modifier** alone (Shift by default)
and move the pointer to draw red, 3-point ink without pressing a mouse button.
Settings → Experimental offers Shift, Option, Control, and Fn. The choice is
frozen for that recording. Release the start chord once before drawing; another
modifier in the hold suspends drawing. Movement below a 6-point bounding box is
discarded so typing a capital does not leave a mark. Samples are at least 1.5
points apart and capped at 2,400 per stroke.

Modifier-click drops a numbered pin when travel stays below 12 points and the
press lasts at most one second. A click after drawing in that hold remains part
of the drawing. Passive ⌘Z removes the last stroke or pin while still reaching
the front app. Secure Event Input disables observed undo; drawing and pointer monitoring remain available; these intervals are retained in `inputGaps`, including interrupted gaps
closed at recovered capture end. No typed characters are retained.

The live overlay is nonactivating and click-through on each display. Ink holds
for 650 ms after release and fades over another 650 ms; pins show a 350 ms ring.
When a capture has drawings or pins, Vidshot replays the saved marks into
`annotated.mp4` during processing. Video playback, **Copy video**, **Video + context files**
and the CLI video path use that file. A viewer can see the marks without loading
the manifest. Undo removes the mark from the finished video as well.

Vidshot keeps the clean `recording.mp4` for recovery and precise frame extraction.
Unmarked captures and older saved captures keep their original video. If annotation
export fails, Vidshot reports the failure and keeps the clean video available.
The recording boundary and muesli controls stay out of both files.
Screenshots redraw the stored strokes and pins and include `✎` descriptions in
the summary. Up to six strokes less than 1.2 seconds apart form a mark; each pin
is its own mark. Marks on unchanged regional thumbnail content can share a frame
at the last mark. Mark frames take priority over ordinary frames and remain even
when there are more than twelve. Only the first twelve images enter the contact
sheet; the summary reports `+N more marked frames in frames/`. Missing or failed
frames never publish mark links; their descriptions and narration remain in the
summary.

Manifest version 1 now also has default-empty `strokes` and `marks`, and optional
keyframe `markId`. Strokes store `{t0,t1,fw,fh,pin?,pts}` with target dimensions
in points and flat integer `[x,y,dtMs,…]` triples (coordinates 0…10000).
`events.jsonl` keeps S3 pointer records unchanged alongside tagged `stroke`,
`undo`, and `input_gap` operations. Recovery replays operations in order before
rebuilding marks, preserving complete records around malformed records or a
truncated tail. These additions require no SQL migration or backfill.

### Inspect Vidshot from a coding agent

The bundled CLI reads saved Vidshot bundles locally:

```bash
muesli-cli captures list --limit 10
muesli-cli captures get latest
muesli-cli captures get latest --manifest
muesli-cli captures frames latest
muesli-cli captures zoom latest --at 0:12
muesli-cli captures zoom latest --mark 1
```

Each command returns the existing JSON envelope with absolute local artifact
paths. Open the sheet and frames alongside the summary before changing code.
`get` includes capture metadata, state, summary, available paths, and structured
failures. `--manifest` adds the validated version-1 manifest with relative paths;
unsupported versions are refused. Missing artifacts produce warnings, and a
missing summary is regenerated from surviving artifacts. `latest` always selects
the newest row, even when it is busy or failed. Inspect busy captures with `get`
or `frames`; wait for processing to finish before zooming.

Zoom requires exactly one selector. `--at M:SS` includes two seconds on each
side; `--mark N` selects stable mark ID `mN` (independent of pin and screenshot
numbers), with one second around its full span. Bounds are clipped to capture
and available video. Zoom reserves the requested mark first, then other marks
and clicks nearest the requested moment, sharing co-timed annotations. Spare
slots sample the span evenly, with at most six frames. Marks use their source
completion times; crossing marks use the latest retained ink sample. Ink is
clipped to the span, playable video, and each actual decoded capture time.
Evidence omitted by the frame limit or unplayable time appears in `failures`.
Narration words
overlapping the span retain original times, order, estimated timing, and any
missing-transcript reason.

Zoom writes frames and one contact sheet only under a new private
`zoom/<request>/` directory inside the selected bundle. Source frames have a
maximum 2560-pixel long edge and sheets a maximum 1600-pixel long edge. Partial
decoding reports its failures; no usable sheet is an error. The original
manifest, summary, frames, and database row are preserved. No files are uploaded.
All four commands accept the existing `--db-path`/`--support-dir` options and
`MUESLI_DB_PATH`/`MUESLI_SUPPORT_DIR` environment overrides. The exact payloads
and error codes are documented in the agent skill's CLI contract.
