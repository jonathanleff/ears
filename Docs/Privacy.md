# Privacy and local data

## What stays on your Mac

Recording, transcription, and speaker analysis run locally after the models are
downloaded. Ears captures microphone and system audio; it does not record screen
images or require Accessibility access.

Saved sessions live in `~/Library/Application Support/Ears/Sessions`. They can
contain transcript text, speaker names, edits, and any context or coaching you
chose to save. Treat this folder as private meeting data.

Temporary recovery audio is normally deleted after a successful save. Interrupted
sessions and analysis warnings can retain audio; abandoned recovery files expire
after 24 hours. The next launch shows interrupted sessions and recovery options.
Audio kept with a saved session after a warning, or through **Retain all captured
audio**, can remain until you delete that session.

Optional diagnostic reports may contain recognized words and processing details,
even though they do not contain audio. Deleting a session also deletes its retained
artifacts. Exported or externally synced copies are separate files and should be
managed separately.

## When data can leave the Mac

- Installing or repairing models downloads files from model providers.
- A transcript folder managed by a cloud-sync service follows that service’s settings.
- Optional Google Docs export uploads the selected transcript after Google consent.
- Optional [coaching](Coaching.md) sends applied context and finalized transcript text
  through Claude Code after per-session consent. Provider retention follows your
  CLI/backend settings. Audio is not sent through this integration.
- Anything you manually copy, export, or attach to a bug report goes where you send it.

Coaching and its context controls are hidden by default. Ears stores no model-provider
credentials; Google Sign-In, when configured, uses the macOS Keychain.

Record with the knowledge and permission of the people involved. Check transcripts
before relying on names, quotations, or decisions.
