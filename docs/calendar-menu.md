**Created:** 2026-11-10 · **Status:** current

# Calendar menu

The menu-bar label selects an ongoing timed calendar event, or the next event in the selected agenda window. Within that window the occurrence linked to the active recording takes precedence, even when recording starts early. When there is no calendar-linked recording, the most recently joined occurrence takes precedence until its scheduled end. Other events are ordered by scheduled start, with occurrence identity breaking ties. The countdown uses the scheduled end, not elapsed recording time. Only the title is shortened. The menu uses the existing calendar monitor’s cached events. Opening it or updating the countdown does not poll EventKit.

In Appearance, “Show next meeting in menu bar” controls whether the meeting label is visible. Choose “Title + time” or “Time only” for its format. “Links from the invite” controls whether links appear in the meeting submenu. The hotkey has its own visibility setting. The separate Marauder’s Map countdown retains precedence. Calendar selection, hidden occurrences, and the meeting-link visibility filter apply to the label and menu. Coming Up, the menu-bar label and its dropdown share the configured window, including when it crosses midnight. Ongoing meetings remain available until their scheduled end, including for late joins.

Open the submenu beside any meeting, including the featured meeting, for Join, Join & Record, Record Only, links from the invite, and Hide from muesli. Opening a meeting link through muesli marks that occurrence as joined for this app session. Its submenu then offers Reopen Meeting Link and, when available, Start Recording. Starting or running a recording hides actions that would start another. Record Only leaves Join available. Invite links open through the default handler. Only HTTP(S) links without embedded credentials are accepted; Google and Outlook Safe Links wrappers are resolved locally. Meet dial-in and help links are omitted. Document links use local invite labels by default. Enabling “Fetch titles from document providers” in Appearance allows muesli to send links to supported providers for public page titles when the menu opens. These bounded HTTPS metadata requests use no cookies, credentials, subresources, or Drive permissions, stop at the page title/head, and reject redirects to login pages or unsupported hosts. Private documents retain invite-provided titles or readable type/domain fallbacks.

## Which invite links are available

The app continues to use macOS Calendar through EventKit, as established in upstream PR #510. It does not restore direct Google sign-in, background Google API requests, or OAuth configuration.

Documents are read from EventKit notes and the event URL. Google and other accounts configured in macOS Internet Accounts remain supported. EventKit does not expose Google attachment metadata through a public API, so an attachment must also appear as a link in the synced notes or event URL to be shown.

The dormant Google Calendar utility retains tested attachment parsing and document merging, but is not part of the live app pipeline. No new account permissions are requested.
