# Testing

Run `swift test` after selecting full Xcode. Tests cover timestamps, ordering, overlap stabilization, deduplication, post-processing, atomic persistence, edits, recovery retention, deterministic exports, local search, Drive uploads, and the transcript editor's speaker highlighting, find bar, undo, and input-method handling. Set `EARS_SNAPSHOT_DIR` to a folder to have the editor tests also write PNG snapshots, drawn at Retina scale as in an active window, of highlighted transcripts in light and dark appearance, of a selection across highlighted lines, of the find bar, and of the speaker bar with nothing highlighted; that run briefly uses the system find pasteboard and restores it afterwards.

Live acceptance testing requires real macOS permissions and call applications. Validate Zoom, browser-based Google Meet, headphones, microphone switching, sleep/wake, revoked permissions, and long-running calls before relying on Ears for important meetings.

See [P1 validation](Archive/P1Validation.md) for the September reliability regressions and remaining live acceptance checks.

## Validation procedures

- [Transcription](TranscriptionValidation.md)
- [Speaker analysis](DiarizationValidation.md)
- [Historical background-finalization smoke test](Archive/BackgroundFinalizationSmoke.md)

Use synthetic conversations for committed fixtures. Never commit real transcripts, recording audio, diagnostic reports, or references derived from private meetings.
