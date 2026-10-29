# Ears

Ears is a private, local-first macOS meeting transcription app. It captures system audio and the microphone as separate channels, transcribes both with WhisperKit, and separates speakers within each session with a Sortformer/WeSpeaker hybrid engine (FluidAudio's Standard VBx clusterer remains selectable and is the automatic fallback). Speakers are separated on both tracks in every session, so remote participants on the system-audio track and everyone in the room on the microphone are identified in the same transcript without choosing a mode first.

## Requirements

- Apple-silicon Mac running macOS 15 or newer
- Full Xcode 16 or newer (the standalone Command Line Tools are insufficient for a macOS 15 app)
- Approximately 1 GB of free disk space for the 626 MB Whisper model, approximately 381 MB of speaker models (129 MB of FluidAudio assets plus the 252 MB Sortformer model), and app data

## Build and run

1. Install Xcode from the Mac App Store, launch it once, and accept its license.
2. Select it: `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`. The build script finds Xcode on its own, but selecting it also lets `swift build` and `swift test` run directly.
3. From this directory, run `./Scripts/build-app.sh`.
4. Open `dist/Ears.app`.
5. Follow **Set up Ears** to download the local models and allow microphone access. macOS checks System Audio Recording permission when capture starts. The same controls are in Settings; **Verify or Repair Models…** remains available after installation.

The model download is the only required network-backed operation for recording. Local exports remain offline. Ears can also keep Markdown transcript copies in a user-selected folder, including a folder synced by Google Drive for desktop. Google Docs transmits transcript content only after explicit selection and Google consent.

The default build uses ordinary hash-bound ad-hoc signing. Rebuilding changes this identity and may require granting macOS privacy permissions again. For a stable certificate-bound development identity, set `CODE_SIGN_IDENTITY` to an installed development certificate's name when building. The build never creates certificates or changes the TCC database.

### App version

Choose **Ears → About Ears**, or **About Ears** from the menu-bar icon menu,
to see the installed app's version, build number, and source revision, for example
`0.2.1 (3, abc1234)`.

`Resources/Info.plist` is the source of truth: `CFBundleShortVersionString`
is the release version (currently `0.2.1`), and `CFBundleVersion` is the build
number (currently `4`, the `0.2.1-dev.1` prerelease). Update the release version for a new release and
increment the build number for each distributed build, including rebuilds of
the same release. Commit those changes before building. The packaging script
copies this metadata into the app before signing; never edit a signed app's plist.

The build script also stamps the full Git commit hash into `EarsSourceRevision`.
About shows its first seven characters, with `-dirty` when tracked changes or
untracked files were present at build time (ignored build output does not count).
A dirty revision identifies the base commit but cannot reproduce the uncommitted
changes; distribute clean, committed builds. Source archives without Git metadata
record `unknown` and omit the revision from About. The hash is kept separate from
Apple's numeric version/build fields. A checksum of the final distribution ZIP,
if needed, is a separate artifact checksum rather than a source version.

Running the unpackaged Swift executable shows “Development” because it has no
app bundle version metadata.
### Signed and notarized releases

Create a **Developer ID Application** certificate through Xcode's account settings.
The certificate and its private key must be available in your local Keychain.
Developer ID builds enable Hardened Runtime, secure timestamping, and audio-input
access. The optional Google keychain access group is included only when Google
Sign-In is configured.

For the one-time notarization login, generate an app-specific password at
[Apple Account](https://account.apple.com/) under **Sign-In and Security → App-Specific Passwords**.
Run the following in Terminal, replacing the email and team ID with your own:

```sh
xcrun notarytool store-credentials ears-notary \
  --apple-id "YOUR_APPLE_ACCOUNT_EMAIL" \
  --team-id "YOUR_TEAM_ID"
```

Enter the app-specific password at the secure prompt. The command validates and
stores it in Keychain; do not put the password in the repository or command arguments.

To build, sign, notarize, staple Apple's ticket, and create the distribution ZIP:

```sh
CODE_SIGN_IDENTITY="Developer ID Application: Your Name (YOUR_TEAM_ID)" \
NOTARY_PROFILE="ears-notary" \
./Scripts/release-app.sh
```

Share `dist/Ears-notarized.zip` only after the command succeeds. It contains the
stapled app and is created after signature, ticket, and Gatekeeper verification.
Each changed build needs its own notarization. The last successful ZIP remains
in place if a later release fails; it is not the failed build.
The submission status and ID are saved to `dist/notarization-result.plist`.
If rejected, retrieve Apple's diagnostic log with
`xcrun notarytool log SUBMISSION_ID --keychain-profile ears-notary`.
Before sharing a first signed release, check model loading, microphone/system
capture, and transcript editing/export on a fresh account or another Mac.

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

- Opening Ears shows the console with History and the transcript workspace (or first-run setup). Click the Ears Dock icon, choose **Window → Show Console**, or choose **Show Console** from the waveform menu to reopen it. Closing the console leaves Ears running and does not stop a recording; use **Quit Ears** to exit.
- Press `⌥⌘R` or choose **Start Recording** from the menu bar. Capture starts right away, before the local model has finished loading. While it loads, the status line says so; live hypotheses for what was said meanwhile appear once it is ready, and the finished transcript covers everything from the moment capture started. If the model fails to load, capture stops, the error is shown, and the audio recorded so far is kept as an interrupted session.
- There is no capture mode to choose. At finalization Ears separates speakers on each track that carried at least a few seconds of speech: remote participants on the system-audio track, and everyone near the Mac on the microphone. When the microphone carried a single voice it is labeled **Me**; when it carried several, each is a numbered speaker you can rename, and one of them can be renamed **Me**. Numbers are shared across both tracks, so every `Speaker N` is a different person. Microphone lines without a speaker read **Me** only when the microphone carried one voice, and an anonymous **Speaker** otherwise. A `?` after a name marks a line worth checking: another voice competes for some of its words, or Ears could not place a word with confidence.
- Laptop speakers and conference speakerphones are supported. On speakers, the microphone also hears the remote participants; Ears finds runs of microphone words that repeat the system-audio transcript in order and at a consistent delay, and removes them. It drops a microphone speaker only when nearly all of their speech is such echo and another microphone speaker remains. The filter errs toward keeping speech: backchannels, replies in the same breath as the echo, and short echoed phrases stay in the transcript. Headphones and speakerphones that cancel their own echo leave nothing to remove.
- With the experimental coaching feature flag enabled, optionally choose **Context…** before starting. **This session only** applies a one-call draft; **Saved template** stores reusable context locally and remains selected for future calls. Starting never requires context.
- Keep the transcript window open to see live, timestamped hypotheses. Speech stays labeled `Me` (microphone) or `Others` (system audio) while recording, and remote speech can briefly appear on both until the echo is removed at finalization; dim text is still unstable.
- With the experimental coaching feature flag enabled, open **Coaching** to optionally enable Claude Code for the current call. Ears shows a consent sheet before sending applied context or finalized transcript text through Claude Code to its configured model provider; coaching is off again for every new call. Live coaching treats the microphone as you; post-call analysis uses the finalized speaker names. When several people shared the microphone, post-call coaching waits until you rename your own speaker **Me**, so the room is not analysed as you. Coaching stays unavailable for sessions recorded in the earlier **In person** mode.
- Watch the independent **Me** and **Others** meters to confirm that both inputs are arriving. Amber text with a warning icon is low confidence and must be corroborated before Ears keeps it.
- Press `⌥⌘R` or **Stop** to finalize. Once capture stops, **Start** and the hotkey are available for the next meeting while the previous transcript finishes in the background. The sidebar lists finalizing sessions; completed transcripts appear in History without interrupting the new recording. Each meeting keeps its own audio, call context, and transcription state. Nonfatal finalization warnings appear with the selected transcript and mark its History row for the current app session. Overlapping transcription uses additional memory and compute.
- Sessions recorded with the earlier **Call** and **In person** modes keep their labels. Recovering one of them still checks the recorded mode against what the tracks carried and warns on a mismatch.
- Click a speaker in the ready-state speaker list to highlight their lines in the transcript; click again to stop. A highlighted speaker's button fills with their colour and shows a checkmark. Several speakers can be highlighted at once, each in its own colour; the colours are ordered so that neighbouring speakers stay distinct with the common forms of colour blindness. Selected text in a highlighted line, including a match Find selects, shows on a stronger shade of that colour rather than the system selection colour, which can look the same as the highlight. Highlighting reads the text as it stands, so a line counts as a speaker's while it starts with their label (`[mm:ss] Name:` or the unsure `[mm:ss] Name?:`), and lines without a timestamp continue the line above them. Highlights are only drawn on screen: they are not saved, copied, exported, or undone with edits. They follow a renamed speaker and clear when you switch sessions or hide speaker labels; with labels hidden no line names a speaker, so highlighting is unavailable until they are shown again.
- Use **Transcript appearance** beside the meeting title to adjust text size. This preference changes only presentation; copied and exported text is unchanged. The menu also identifies the speaker analysis engine. History keeps segment counts alongside date and duration.
- Rename detected speakers with the pencil button beside each name, or **Rename…** from its context menu. Renames update label prefixes atomically without rerunning inference or replacing body edits.
- Use the ready-state **Speaker labels** switch to hide or restore diarization for that transcript. This changes generated prefixes only, preserves body edits, and never reruns inference.
- Press `⌘F` (**Edit ▸ Find ▸ Find in Transcript…**) to search the ready transcript, wherever focus is in the window. The find bar highlights matches as you type; `⌘G` and `⇧⌘G` move to the next and previous match, `⌘E` searches for the selected text, and `Esc` or **Done** closes the bar. Find is unavailable while recording, finalizing, or a sheet is open.
- Edit the transcript, then choose **Export** or **Copy**. The editor keeps typed text exactly as entered: smart quotes, smart dashes, text replacement, and automatic spelling correction are off. Undo steps back through your edits since you opened the session or last renamed a speaker or used the **Speaker labels** switch. A rename or the switch changes the speaker list along with the labels in the text, so undo cannot take it back and starts afresh after it; undoing only the text would leave labels that no speaker in the list has. Edits save independently for each session, including after switching History or starting another recording. If saving fails, Ears retains the draft, shows **Retry Save**, and prevents normal quit until the edits are saved.
- Rename saved sessions from the sidebar, or Command/Shift-select completed and interrupted sessions to delete them together. Ears always confirms whether deletion removes saved transcript files, temporary recovery audio, or both.

Completed transcripts are stored in `~/Library/Application Support/Ears/Sessions`. Temporary recovery audio is deleted after a successful save unless a finalization warning fires or the developer-only diarization audio setting below is enabled; in either case only the tracks speaker analysis ran on are kept (both on a mismatch in an earlier-mode session). If the app stops unexpectedly, Ears shows the recovery state, audio age, expiry time, and any known failure reason on the next launch. Empty interrupted recordings are discarded automatically, and abandoned recovery files expire after 24 hours. Recovery is idempotent: retrying a session that was already saved will not create a duplicate history entry.

### Experimental coaching feature flag

Coaching and its pre-call context controls are hidden by default, including Claude settings. The app also refuses to activate coaching while the flag is off. To opt in on your own Mac, quit Ears, run:

```sh
defaults write com.jonathan.ears EarsCoachingEnabled -bool true
```

Then relaunch Ears. To hide it again, quit and run `defaults delete com.jonathan.ears EarsCoachingEnabled`. This preference stays on your Mac and is not packaged into the app you share. Enabling the feature still requires per-session consent; hiding it preserves existing saved context and coaching results.

### Pre-call context and privacy

Pre-call context is optional and saved on this Mac. Templates are stored atomically in `~/Library/Application Support/Ears/CallContext/templates.json`. Up to 100 templates are supported; names are limited to 128 Unicode scalar values, and the template document is capped at 16 MB. If the document cannot be decoded, Ears moves it to a uniquely named `templates-unreadable-<UUID>.json` backup in the same directory before starting with an empty template list. Each recording and recovery manifest owns an immutable snapshot of the context that was applied when recording began; later template edits or deletion do not alter historical snapshots. Deleting a saved session, deleting interrupted recovery data, or automatic recovery expiry removes the snapshot owned by that record. Deleting a template does not delete historical sessions.

Participant names and vocabulary are kept with the session for optional coaching and do not change transcription. Ears keeps up to 128 entries per list and 128 Unicode scalar values per entry, trims empty entries, and removes duplicates. Meeting purpose, desired outcomes, and instructions are kept with the session for optional coaching as well, and are limited to 8,000 Unicode scalar values per field, with longer input truncated. No part of the call context is sent to Whisper. With WhisperKit 1.1.0, any decoding prompt switches off Whisper's timestamp rules, misaligns word timings, and empties more decode windows, so prompted calls came back with window-long repeated passages and missing speech, and took several times longer to finalize. Ears therefore decodes every call without a prompt until WhisperKit fixes these upstream.

Plain text, Markdown, structured JSON, synced-folder, clipboard, and Google Docs exports omit call context. Ears does not transmit templates; an applied snapshot is transmitted only when the user explicitly enables optional coaching as described below. A one-session draft clears only after capture starts successfully; a start that fails before capture begins preserves it. Saved-template selection persists until changed or the template is deleted.

### Optional Claude coaching

Live and post-call coaching requires a separately installed and authenticated Claude Code CLI. In Settings, choose its executable path and optionally enter a model alias or full model ID. Leaving the model empty uses the CLI default. Ears stores no model-provider credentials.

Coaching is off by default for each session. Enabling it explicitly sends only the applied call context and finalized transcript text, timestamps, source channel, and speaker labels through Claude Code to the model provider configured for that CLI. Audio, interim transcript hypotheses, diagnostics, repository files, and unrelated local files are not sent. The CLI runs in non-interactive safe/restricted mode with tools, plugins, hooks, MCP servers, project instructions, and session persistence disabled; prompt content is delivered through standard input rather than command arguments.

Starting the next meeting lets the previous meeting’s enabled post-call coaching finish and save to that meeting. Coaching remains off by default for the new meeting. Select the previous meeting from History to pause, disable, or clear its pending coaching.

**Pause** queues finalized transcript moments and catches up after resume. **Disable** stops requests and suppresses automatic post-call analysis while retaining results already saved with the session. **Clear Coaching Data** cancels work and removes consent, suggestions, analysis, and provider state without deleting the transcript or applied context. Re-enabling or regenerating after Clear requires consent again. Deleting a session deletes its coaching record, while every transcript export continues to omit coaching data. Remote retention follows the user's Claude Code backend and provider settings.

### Local transcription diagnostics

Settings → **Advanced** can enable an opt-in diagnostic report for each session. Reports are stored beside saved sessions as `*.diagnostics.json` and contain sanitized candidate text, source channel, RMS, Whisper no-speech probability, average log probability, processing latency, and the accept/reject decision. They never contain audio. Deleting a session also deletes its report.

### Diarization debugging

The separate **Retain all captured audio** setting is off by default. When enabled, successful finalization moves both captured tracks into `Sessions/`: the system-audio channel to `<session-id>.diarization.caf` and the microphone channel to `<session-id>.microphone.caf`. Keeping both is what lets an earlier-mode session be re-analyzed with both tracks later. It also writes the model's timestamped ranges, quality scores, cluster summary, authoritative/fallback state, and warning to `<session-id>.diarization.json`. The retained track can contain sensitive speech; it remains local until the saved session is deleted, which removes every retained artifact.

A retained microphone track can be re-diarized with the developer tool `swift run DiarizeBackfill --engine sortformer|vbx --num-speakers N <session-uuid>`, which writes the result to the current directory (or `--output DIR`) and applies it to the library with `--apply`. The engine defaults to `vbx`, where the count is exact; with `sortformer` it is an upper limit. Applying regenerates the transcript text and the `Speaker N` names from the new clusters, so any hand edits and speaker renames on that session are replaced. Use it for in-person meetings recorded in Call mode before the mode existed, or to try a different speaker count.

`swift run DiarizeBackfill --engine sortformer --automatic <session-uuid>` runs the pipeline new recordings use on a session whose two tracks were both retained: it removes speaker echo from the microphone transcript, diarizes both tracks without a speaker count, and marks the session automatic. Use it to re-run earlier Call or In person sessions, including hybrid meetings, with speakers on both tracks. Re-running a session that was already recorded automatically uses the echo record saved with it, since its echoed words were removed at finalization.

Sessions recorded by this version store the capture topology `automatic`, which earlier builds cannot decode; after a downgrade they are skipped in History until Ears is updated again. The files are untouched.

### Re-transcribing a retained session

`Scripts/retranscribe-session.sh <session-uuid> <output-dir>` runs a saved session through the current build again from the two tracks kept with **Retain all captured audio** (`<session-id>.microphone.caf` and `<session-id>.diarization.caf`). DiarizeBackfill re-runs speaker analysis on the saved words; this tool transcribes the session again, through the app's own recovery code and the installed models: the whole-file transcription pass, echo removal, and speaker analysis on both tracks. That is most of finalization, not all of it. A recovery has no live decoder, so it cannot do what finalization does after the whole-file pass, which is to keep live text where that pass left a gap: a pause between its segments, a candidate it rejected, or a window it lost (see [Stitching the live and whole-file passes](Docs/TranscriptionValidation.md#stitching-the-live-and-whole-file-passes)). A change to the live pass or to stitching does not show in this tool; `sessionAudioEvaluation` with `EARS_EVAL_STREAM_LIVE=1`, described in the same document, exercises those. Echo removal uses the microphone start delay the original capture measured, as finalization did. An automatic session saved before Ears recorded that delay has none, and both searched for echo in either direction. A session recorded in Call or In person mode had no echo removed at finalization, and the tool removes it, as DiarizeBackfill `--automatic` does. Use it to see how a session comes out after a transcription fix, and optionally to replace the saved transcript with the new one. The session can also be given as the path of a saved `<session-id>.json`, and `EARS_RETRANSCRIBE_LIBRARY` looks a UUID up in a library other than `~/Library/Application Support/Ears`. The script runs the opt-in test `SessionRetranscriptionTests` in a release build (a plain `swift test` skips it), and takes about as long as the meeting's own finalization, plus the release build the first time.

The tool does not change the library. It copies both tracks into a throwaway library under the output directory and recovers them there, with capture and coaching refused and transcript folder sync off. The originals are only read, and their size and modification date are checked afterwards. Because the output holds meeting text and copies of both tracks, the tool refuses an output directory inside the Ears library, the session's folder, the checkout, iCloud Drive (`~/Library/Mobile Documents`), `~/Library/CloudStorage`, a Google Drive folder or `/Volumes/GoogleDrive*` volume, the synced transcript folder, any `Ears transcripts` folder, or any folder a File Provider syncs, which includes Desktop and Documents when they sync to iCloud. Other sync tools, such as a Dropbox folder outside `~/Library/CloudStorage`, are not detected, so pick a local folder such as one under `~/Downloads` or `/tmp`. `--check-only` checks the session and the output location and exits without creating anything. The script lists the library and the synced transcript folders before and after the run and reports whether either changed; an Ears that is recording or finalizing at the same time also writes there.

It has two modes:

- By default the output directory receives `run.json` (settings, timings, counts and checks), `session.json` (the recovered session as `SessionStore` wrote it) and `transcript.txt`, for comparison with the saved transcript. `savedTextOutsideRecovery` in `run.json` lists the saved text the recovery has no counterpart for, found with the rule finalization uses to decide which live text to keep. Some of it can be text the current build no longer produces, such as echo it now removes. The rest is live text the original finalization kept, which is missing only because a recovery has no live pass, so leave it out when judging what a transcription change did. The test prints the count as `RETRANSCRIBE_NOTE`.
- `--stage` also prepares a replacement for the saved session under `<output-dir>/stage`. The replacement keeps the session's id, title, start and end, and what transcription does not produce: post-call coaching and live suggestions (which quote the earlier transcript), the applied call context, the microphone start delay and an In person speaker count (`stage.carriedOver` in `run.json` lists them). It is an automatic session, as every recording by this build is, so a session recorded in Call or In person mode becomes automatic, as with DiarizeBackfill `--automatic`, and builds from before that mode skip it in History (see above); `stage.topologyChange` says when this happens. Each new speaker takes the name of the saved speaker whose words overlap theirs most in time on the same track. At least 90% of that overlap must be with that one named speaker, and names must stay unique, or nothing is staged and `run.json` says why. Saved words without a speaker count in the overlap but for nobody, so they lower the share, and a speaker whose overlap is mostly with them is not staged. The single microphone voice, which is `me` in every automatic session, follows the same rule with two differences. If the saved session treated the microphone as the user alone, as in Call mode or an automatic session that found one voice there, all of its microphone words without a speaker count as the saved `me`, whether they read Me or Unknown Speaker. And matched with the saved `me`, it keeps the name the saved session gave `me`, so a rename of Me carries over, or stays Me when the saved session had none. Matched with another named speaker, such as the one microphone voice of an In person session, it takes that speaker's name. So when the re-run finds one voice where the saved session named several, as VBx can when it merges a room, the replacement is staged only if one of them has 90% of the overlap, and all of that voice's lines then carry its name, including the few that were someone else's. `EARS_RETRANSCRIBE_STAGE_KEEP_NAMES=remote-3` lets a listed speaker keep its generated name. The transcript text is regenerated from the new segments, so edits other than speaker renames are not carried over; `run.json` records whether the saved transcript had any. The replacement has only the recovery's text, so nothing listed in `savedTextOutsideRecovery` is in it. Staging does not fail over that list, because a transcription fix is expected to remove some saved text. `stage/library/Sessions/` holds `<session-id>.json` and `.txt`, plus new `.diagnostics.json` and `.diarization.json` when run with `--diagnostics`. `stage/drive/` holds the Markdown copy, written by the folder-sync code under the filename Ears remembers for the session. The run passes only if the staged library reopens with `SessionStore` and matches what was staged.

Applying a staged replacement is a manual step. Ears keeps sessions in memory while it runs, so replacing the files under it would leave the old transcript on screen, and a later edit or rename could save the old session back over the new files.

1. Read `savedTextOutsideRecovery` in `run.json`. Applying the replacement removes every passage listed there from the session and from the synced copy, and afterwards only the backup from step 3 has them. If any of it is speech you want to keep, don't apply.
2. Quit Ears.
3. Back up the session's files, `~/Library/Application Support/Ears/Sessions/<session-id>.*`.
4. Copy the files in `<output-dir>/stage/library/Sessions/` into `Sessions/`, replacing the old ones. The retained tracks and `<session-id>.capture-diagnostics.json` stay as they are. Without `--diagnostics`, the old `.diagnostics.json` and `.diarization.json` also stay and describe the previous run.
5. Copy the Markdown file in `<output-dir>/stage/drive/` into the synced transcript folder, replacing the old copy of the same name. `stage.appSyncFolderHasStagedFilename` in `run.json` says whether one exists.
6. Launch Ears.

### Speaker analysis engine

**Sortformer hybrid** is the default. Sortformer supplies whole-call speech boundaries; Ears extracts WeSpeaker embeddings from clean spans and clusters them without Sortformer's four-speaker ceiling or a speaker count. Each track is analysed on its own, one after the other. Settings → **Advanced** can switch future recordings to **Standard VBx**, FluidAudio's offline clusterer. Without a count VBx tends to merge a room into one voice, so Sortformer is the better choice for room and hybrid meetings. If the Sortformer model is unavailable, finds no speech, fails at runtime, or the recording exceeds the engine's safe bound (three hours of audio or 6,000 embedding windows), Ears automatically uses Standard VBx, says so in the finalization warning, keeps the affected track so the session can be re-run, and still saves the transcript. Each finished transcript shows which engine produced its labels. Neither engine provides live speaker labels during capture.

See [Transcription validation](Docs/TranscriptionValidation.md) for the confidence policy and repeatable smoke/endurance procedure.
See [Diarization validation](Docs/DiarizationValidation.md) for the two-voice fixture, real-model integration gate, performance record, and bounded-memory procedure.

## Third-party models

- [FluidAudio](https://github.com/FluidInference/FluidAudio) 0.15.5 is used under the Apache License 2.0.
- [FluidInference speaker diarization Core ML models](https://huggingface.co/FluidInference/speaker-diarization-coreml) are licensed CC BY 4.0. Model attribution: FluidInference.
- [FluidInference streaming Sortformer Core ML model](https://huggingface.co/FluidInference/diar-streaming-sortformer-coreml), derived from NVIDIA Sortformer, is licensed under the NVIDIA Open Model License. Model attribution: NVIDIA and FluidInference.

FluidAudio and its model assets, including the NVIDIA-licensed Sortformer model, are downloaded only during the explicit **Download Models** or **Verify or Repair Models…** actions. Audio, embeddings, speaker assignments, names, and transcripts remain on the Mac.

## Tests

Run `swift test` after selecting full Xcode. Tests cover timestamps, ordering, overlap stabilization, deduplication, post-processing, atomic persistence, edits, recovery retention, deterministic exports, local search, Drive uploads, and the transcript editor's speaker highlighting, find bar, undo, and input-method handling. Set `EARS_SNAPSHOT_DIR` to a folder to have the editor tests also write PNG snapshots, drawn at Retina scale as in an active window, of highlighted transcripts in light and dark appearance, of a selection across highlighted lines, of the find bar, and of the speaker bar with nothing highlighted; that run briefly uses the system find pasteboard and restores it afterwards.

Live acceptance testing requires real macOS permissions and call applications. Validate Zoom, browser-based Google Meet, headphones, microphone switching, sleep/wake, revoked permissions, and long-running calls before relying on Ears for important meetings.

See [P1 validation](Docs/P1Validation.md) for the September reliability regressions and remaining live acceptance checks.
