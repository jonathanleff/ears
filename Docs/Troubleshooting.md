# Setup and troubleshooting

## Models

The first launch downloads roughly 1 GB of transcription and speaker-analysis models.
Allow additional space for downloads, recordings, and saved sessions. Use
**Verify or Repair Models…** in Settings if model installation or loading fails.

## Recording permissions

Allow **Microphone** and **System Audio Recording** when prompted. macOS may group
system audio with screen recording in System Settings; Ears captures audio only.

The system-audio permission is requested when recording first starts. Opening its
Settings page alone does not request permission. If Ears is missing from the list,
click **+** and select **Applications → Ears**. Follow any macOS instruction to quit
and reopen the app, then retry a short recording. Ears does not need Accessibility access.

If the microphone meter stays flat, check the Mac’s input device and microphone
permission. If the system-audio meter stays flat, play sound in the meeting app
and check its output and Ears’ system-audio permission.

## Updates and opening the app

Quit Ears, unzip the new download, and replace Ears.app in Applications. Saved
sessions remain in Application Support. Updates are manual. Prefer the latest
stable release; 0.2.2 fixes a launch crash on macOS 15.5 in earlier builds.

Official downloads are Developer ID signed and notarized. If macOS reports a
damaged app or cannot verify its developer, download a fresh copy of the official
release and report the exact message. Managed Macs may have additional restrictions.

Closing the console leaves Ears running. Use the Dock, **Window → Show Console**,
or the waveform menu to reopen it.

## Recover or report a problem

Interrupted recordings appear with recovery information on the next launch. If
edits could not save, use **Retry Save** before quitting. Avoid downgrading: old
versions may not recognize newer saved-session formats.

For a bug report, include the version, build, and revision from **About Ears**, your
macOS version, meeting app, headphones/speaker setup, and steps to reproduce.
Review logs and screenshots before attaching them; they may include meeting content.
Do not attach your Application Support folder or recordings by default.
