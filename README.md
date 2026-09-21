# Ears

Ears is a private, local-first macOS meeting transcription app. It captures system audio and the microphone as separate channels, transcribes both with WhisperKit, and separates speakers within each session with a Sortformer/WeSpeaker hybrid engine (FluidAudio's Standard VBx clusterer remains selectable and is the automatic fallback). In **Call** mode the microphone is labeled **Me** and remote speakers are identified on the system-audio track; in **In person** mode everyone in the room is identified on the microphone track.

## Requirements

- Apple-silicon Mac running macOS 15 or newer
- Full Xcode 16 or newer (the standalone Command Line Tools are insufficient for a macOS 15 app)
- Approximately 1 GB of free disk space for the 626 MB Whisper model, approximately 381 MB of speaker models (129 MB of FluidAudio assets plus the 252 MB Sortformer model), and app data

## Build and run

1. Install Xcode from the Mac App Store, launch it once, and accept its license.
2. Select it: `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`.
3. From this directory, run `./Scripts/build-app.sh`.
4. Open `dist/Ears.app`.
5. In Settings, download the local model and grant Microphone, System Audio Recording, and Accessibility permissions.

The model download is the only required network-backed operation for recording. Local exports remain offline. Ears can also keep Markdown transcript copies in a user-selected folder, including a folder synced by Google Drive for desktop. Google Docs transmits transcript content only after explicit selection and Google consent.

The default build uses ordinary hash-bound ad-hoc signing. Rebuilding changes this identity and may require granting macOS privacy permissions again. For a stable certificate-bound development identity, set `CODE_SIGN_IDENTITY` to an installed development certificate's name when building. The build never creates certificates or changes the TCC database.

### Synced transcript folder

Choose a folder in Settings to keep external Markdown copies of completed transcripts. Ears writes a copy when a transcript is finalized and updates the same copy as edits are saved. Copies are named `YYYY-MM-DD Title.md` from the session's start date and title, and renaming a transcript in Ears moves its existing file rather than leaving a stale copy behind. Selecting a folder managed by Google Drive for desktop syncs those files to Drive without Google OAuth or Apple Developer signing. Stopping sync leaves existing copies untouched.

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

- Click the Ears Dock icon or choose **Show Transcript** from the menu bar to bring the transcript window forward.
- Press `⌥⌘R` or choose **Start Recording** from the menu bar.
- Choose the capture mode before starting. **Call** is for headphones-on remote meetings: you are **Me** on the microphone and speakers on the system-audio track are separated. **In person** is for a room: everyone is on the microphone, so set how many people are present with the speaker stepper. The default Sortformer engine treats the count as an upper limit, while Standard VBx separates exactly that many voices, so an accurate count matters. The last mode and count are remembered for the next recording, and each session keeps the mode it started with.
- Optionally choose **Context…** before starting. **This session only** applies a one-call draft; **Saved template** stores reusable context locally and remains selected for future calls. Starting never requires context.
- Keep the transcript window open to see live, timestamped hypotheses. Speech on the diarized track stays labeled `Others` (calls) or `Speaker` (in person) while recording; dim text is still unstable.
- Open **Coaching** to optionally enable Claude Code for the current call. Ears shows a consent sheet before sending applied context or finalized transcript text through Claude Code to its configured model provider; coaching is off again for every new call. Coaching is unavailable for in-person sessions because it treats the microphone as you.
- Watch the independent **Me** and **Others** meters to confirm that both inputs are arriving. Amber text with a warning icon is low confidence and must be corroborated before Ears keeps it.
- Press `⌥⌘R` or **Stop** to finalize. Once capture stops, **Start** and the hotkey are available for the next meeting while the previous transcript finishes in the background. The sidebar lists finalizing sessions; completed transcripts appear in History without interrupting the new recording. Each meeting keeps its own audio, call context, and transcription state. Nonfatal finalization warnings stay visible under **Transcript warnings** in the sidebar for the current app session. Overlapping transcription uses additional memory and compute.
- Finalization checks the chosen mode against what the tracks actually carried. A call whose system-audio track was silent, or an in-person session whose system-audio track carried sound, produces a warning naming the mismatch and keeps both audio tracks so the session can be re-run in the right mode.
- Rename detected speakers from the ready-state speaker list. Renames update label prefixes atomically without rerunning inference or replacing body edits.
- Use the ready-state **Speaker labels** switch to hide or restore diarization for that transcript. This changes generated prefixes only, preserves body edits, and never reruns inference.
- Edit the transcript, then choose **Export**, **Insert…**, or **Copy**. Edits save independently for each session, including after switching History or starting another recording. If saving fails, Ears retains the draft, shows **Retry Save**, and prevents normal quit until the edits are saved. Insertion always asks you to confirm one of the currently running foreground applications.
- Rename saved sessions from the sidebar, or Command/Shift-select completed and interrupted sessions to delete them together. Ears always confirms whether deletion removes saved transcript files, temporary recovery audio, or both.

Completed transcripts are stored in `~/Library/Application Support/Ears/Sessions`. Temporary recovery audio is deleted after a successful save unless a finalization warning fires or the developer-only diarization audio setting below is enabled; in either case only the track that speaker analysis ran on is kept (both on a mode mismatch). If the app stops unexpectedly, Ears shows the recovery state, audio age, expiry time, and any known failure reason on the next launch. Empty interrupted recordings are discarded automatically, and abandoned recovery files expire after 24 hours. Recovery is idempotent: retrying a session that was already saved will not create a duplicate history entry.

### Pre-call context and privacy

Pre-call context is optional and local to this Mac. Templates are stored atomically in `~/Library/Application Support/Ears/CallContext/templates.json`. Up to 100 templates are supported; names are limited to 128 Unicode scalar values, and the template document is capped at 16 MB. If the document cannot be decoded, Ears moves it to a uniquely named `templates-unreadable-<UUID>.json` backup in the same directory before starting with an empty template list. Each recording and recovery manifest owns an immutable snapshot of the context that was applied when recording began; later template edits or deletion do not alter historical snapshots. Deleting a saved session, deleting interrupted recovery data, or automatic recovery expiry removes the snapshot owned by that record. Deleting a template does not delete historical sessions.

Only normalized participant names and vocabulary influence local Whisper decoding. Ears keeps up to 128 entries per list and 128 Unicode scalar values per entry, trims empty entries, removes duplicates, filters special/control tokens, and caps the prompt to Whisper's supported token budget separately for each audio channel. Meeting purpose, desired outcomes, and instructions are limited to 8,000 Unicode scalar values per field; they remain structured context for future local coaching and never enter Whisper. Prompt state is cleared between calls.

Plain text, Markdown, structured JSON, synced-folder, insertion, clipboard, and Google Docs exports omit call context. Ears does not transmit templates; an applied snapshot is transmitted only when the user explicitly enables optional coaching as described below. A one-session draft clears only after capture starts successfully; a failed start preserves it. Saved-template selection persists until changed or the template is deleted.

### Optional Claude coaching

Live and post-call coaching requires a separately installed and authenticated Claude Code CLI. In Settings, choose its executable path and optionally enter a model alias or full model ID. Leaving the model empty uses the CLI default. Ears stores no model-provider credentials.

Coaching is off by default for each session. Enabling it explicitly sends only the applied call context and finalized transcript text, timestamps, source channel, and speaker labels through Claude Code to the model provider configured for that CLI. Audio, interim transcript hypotheses, diagnostics, repository files, and unrelated local files are not sent. The CLI runs in non-interactive safe/restricted mode with tools, plugins, hooks, MCP servers, project instructions, and session persistence disabled; prompt content is delivered through standard input rather than command arguments.

Starting the next meeting lets the previous meeting’s enabled post-call coaching finish and save to that meeting. Coaching remains off by default for the new meeting. Select the previous meeting from History to pause, disable, or clear its pending coaching.

**Pause** queues finalized transcript moments and catches up after resume. **Disable** stops requests and suppresses automatic post-call analysis while retaining results already saved with the session. **Clear Coaching Data** cancels work and removes consent, suggestions, analysis, and provider state without deleting the transcript or applied context. Re-enabling or regenerating after Clear requires consent again. Deleting a session deletes its coaching record, while every transcript export continues to omit coaching data. Remote retention follows the user's Claude Code backend and provider settings.

### Local transcription diagnostics

Settings can enable an opt-in diagnostic report for each session. Reports are stored beside saved sessions as `*.diagnostics.json` and contain sanitized candidate text, source channel, RMS, Whisper no-speech probability, average log probability, processing latency, and the accept/reject decision. They never contain audio. Deleting a session also deletes its report.

### Diarization debugging

The separate **Retain all captured audio** setting is off by default. When enabled, successful finalization moves both captured tracks into `Sessions/`: the system-audio channel to `<session-id>.diarization.caf` and the microphone channel to `<session-id>.microphone.caf`. Keeping both, rather than only the track speaker analysis ran on, is what lets a session recorded in the wrong capture mode be re-analyzed later; the diarized track alone already carries the speaker labels. It also writes the model's timestamped ranges, quality scores, cluster summary, authoritative/fallback state, and warning to `<session-id>.diarization.json`. The retained track can contain sensitive speech; it remains local until the saved session is deleted, which removes every retained artifact.

A retained microphone track can be re-diarized with the developer tool `swift run DiarizeBackfill --engine sortformer|vbx --num-speakers N <session-uuid>`, which writes the result to the current directory (or `--output DIR`) and applies it to the library with `--apply`. The engine defaults to `vbx`, where the count is exact; with `sortformer` it is an upper limit. Applying regenerates the transcript text and the `Speaker N` names from the new clusters, so any hand edits and speaker renames on that session are replaced. Use it for in-person meetings recorded in Call mode before the mode existed, or to try a different speaker count.

### Speaker analysis engine

**Sortformer hybrid** is the default for calls and in-person sessions. Sortformer supplies whole-call speech boundaries; Ears extracts WeSpeaker embeddings from clean spans and clusters them without Sortformer's four-speaker ceiling. For in-person sessions the speaker count is an upper limit on identities. Settings can switch future recordings to **Standard VBx**, FluidAudio's offline clusterer, which separates exactly the chosen count. If the Sortformer model is unavailable, finds no speech, fails at runtime, or the recording exceeds the engine's safe bound (three hours of audio or 6,000 embedding windows), Ears automatically uses Standard VBx, says so in the finalization warning, keeps the diarized track so the session can be re-run, and still saves the transcript. Each finished transcript shows which engine produced its labels. Neither engine provides live speaker labels during capture.

See [Transcription validation](Docs/TranscriptionValidation.md) for the confidence policy and repeatable smoke/endurance procedure.
See [Diarization validation](Docs/DiarizationValidation.md) for the two-voice fixture, real-model integration gate, performance record, and bounded-memory procedure.

## Third-party models

- [FluidAudio](https://github.com/FluidInference/FluidAudio) 0.15.5 is used under the Apache License 2.0.
- [FluidInference speaker diarization Core ML models](https://huggingface.co/FluidInference/speaker-diarization-coreml) are licensed CC BY 4.0. Model attribution: FluidInference.
- [FluidInference streaming Sortformer Core ML model](https://huggingface.co/FluidInference/diar-streaming-sortformer-coreml), derived from NVIDIA Sortformer, is licensed under the NVIDIA Open Model License. Model attribution: NVIDIA and FluidInference.

FluidAudio and its model assets, including the NVIDIA-licensed Sortformer model, are downloaded only during the explicit Download and Verify Model setup in Settings. Audio, embeddings, speaker assignments, names, and transcripts remain on the Mac.

## Tests

Run `swift test` after selecting full Xcode. Tests cover timestamps, ordering, overlap stabilization, deduplication, post-processing, atomic persistence, edits, recovery retention, deterministic exports, local search, Drive uploads, and insertion destination validation.

Live acceptance testing requires real macOS permissions and call applications. Validate Zoom, browser-based Google Meet, headphones, microphone switching, sleep/wake, revoked permissions, and long-running calls before relying on Ears for important meetings.

See [P1 validation](Docs/P1Validation.md) for the September reliability regressions and remaining live acceptance checks.
