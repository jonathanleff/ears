# First tester handoff

## Before sharing

- Build with `Scripts/release-app.sh` using the Developer ID certificate and notary Keychain profile described in the README. Share only after notarization, ticket validation, and Gatekeeper assessment succeed.
- Share the release ZIP, not your Application Support folder, preferences, or repository. Models download separately on the recipient's Mac.
- Coaching, Claude settings, and pre-call context controls are hidden unless the recipient explicitly sets `EarsCoachingEnabled`. Your local preference is not part of the app bundle.
- Release builds are signed with Developer ID and notarized. macOS may still ask to confirm opening a downloaded app; an unidentified-developer or damaged-app warning needs investigation. Managed Macs may restrict installation.
- Test first launch in a fresh macOS user account: no installed models or permissions, download and verify models, grant permissions, record, stop, reopen the saved transcript, and export. Confirm no coaching controls appear.
- Do a short call in the tester's usual meeting app, checking that both microphone and remote speech appear in the saved transcript. Test headphones first, then laptop speakers if needed.

## Instructions for the tester

1. Use an Apple-silicon Mac with macOS 15 or newer. Xcode is not needed to run the packaged app.
2. Unzip Ears and move it to Applications before opening it.
3. Follow **Set up Ears** to download and verify the models. The models total about 1 GB; allow additional free space for downloads, recordings, and transcripts.
4. Grant Microphone and System Audio Recording permissions. Ears does not require Accessibility access.
5. Start a short test call. Confirm both input meters move, stop recording, wait for finalization, and check both sides of the transcript.
6. Transcription runs locally. Saved transcripts live in `~/Library/Application Support/Ears/Sessions`. Recovery audio can remain after interruptions or analysis warnings.
7. Use Copy or local export initially. A synced transcript folder is optional. Google Docs export needs a separately configured build.
8. This is an early test build. Report the version/build/source revision from **About Ears**, macOS version, meeting app, headphones/speakers, and steps to reproduce a problem. Share meeting content only intentionally.

Updates are manual. Quit Ears before replacing the app; its saved sessions remain in Application Support. The first switch from an ad-hoc build to a Developer ID build may require granting recording permissions again.
