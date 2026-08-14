# Ears

Ears is a private, local-first macOS call transcription app. It captures system audio and the microphone as separate channels, transcribes both with WhisperKit, labels the result as **Me** and **Others**, and lets you review the final transcript before inserting it into another app.

## Requirements

- Apple-silicon Mac running macOS 15 or newer
- Full Xcode 16 or newer (the standalone Command Line Tools are insufficient for a macOS 15 app)
- Approximately 1 GB of free disk space for the default Core ML model and app data

## Build and run

1. Install Xcode from the Mac App Store, launch it once, and accept its license.
2. Select it: `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`.
3. From this directory, run `./Scripts/build-app.sh`.
4. Open `dist/Ears.app`.
5. In Settings, download the local model and grant Microphone, Screen & System Audio Recording, and Accessibility permissions.

The model download is the only required network-backed operation for recording. Local exports remain offline. Google Docs transmits transcript content only after explicit selection and Google consent.

The build script uses a stable designated requirement for local ad-hoc signing, so macOS privacy grants survive normal rebuilds. If a development certificate is installed, set `CODE_SIGN_IDENTITY` to its name when building instead.

### Optional Google Docs export

Google Docs export uses Google Sign-In 9.x with only the `drive.file` scope. Configure an iOS-type OAuth client for bundle identifier `com.jonathan.ears`, then package an Apple-signed build without storing credentials in the repository:

```sh
GOOGLE_CLIENT_ID="…apps.googleusercontent.com" \
GOOGLE_REVERSED_CLIENT_ID="com.googleusercontent.apps.…" \
APPLE_TEAM_ID="…" \
CODE_SIGN_IDENTITY="Apple Development: …" \
./Scripts/build-app.sh
```

The build script injects the client ID and reversed callback scheme into the packaged app and signs it with the Keychain access group required for persistent macOS sign-in. A normal local build omits Google configuration and shows an actionable message in Settings.

If the Apple account’s App Identifier Prefix differs from its Team ID, also set `APP_IDENTIFIER_PREFIX` to the prefix shown in the Apple Developer portal.

## Usage

- Press `⌥⌘R` or choose **Start Recording** from the menu bar.
- Keep the transcript window open to see live, timestamped hypotheses. Dim text is still unstable.
- Watch the independent **Me** and **Others** meters to confirm that both inputs are arriving. Amber text with a warning icon is low confidence and must be corroborated before Ears keeps it.
- Press `⌥⌘R` or **Stop** to finalize.
- Edit the transcript, then choose **Export**, **Insert…**, or **Copy**. Insertion always asks you to confirm one of the currently running foreground applications.
- Rename saved sessions from the sidebar, or Command/Shift-select completed and interrupted sessions to delete them together. Ears always confirms whether deletion removes saved transcript files, temporary recovery audio, or both.

Completed transcripts are stored in `~/Library/Application Support/Ears/Sessions`. Temporary recovery audio is deleted after a successful save. If the app stops unexpectedly, Ears shows the recovery state, audio age, expiry time, and any known failure reason on the next launch. Empty interrupted recordings are discarded automatically, and abandoned recovery files expire after 24 hours. Recovery is idempotent: retrying a session that was already saved will not create a duplicate history entry.

### Local transcription diagnostics

Settings can enable an opt-in diagnostic report for each session. Reports are stored beside saved sessions as `*.diagnostics.json` and contain sanitized candidate text, source channel, RMS, Whisper no-speech probability, average log probability, processing latency, and the accept/reject decision. They never contain audio. Deleting a session also deletes its report, and successful finalization continues to remove temporary recovery audio.

See [Transcription validation](Docs/TranscriptionValidation.md) for the confidence policy and repeatable smoke/endurance procedure.

## Tests

Run `swift test` after selecting full Xcode. Tests cover timestamps, ordering, overlap stabilization, deduplication, post-processing, atomic persistence, edits, recovery retention, deterministic exports, local search, Drive uploads, and insertion destination validation.

Live acceptance testing requires real macOS permissions and call applications. Validate Zoom, browser-based Google Meet, headphones, microphone switching, sleep/wake, revoked permissions, and long-running calls before relying on Ears for important meetings.
