# Background finalization smoke test

Historical development record; dates, implementation plans, and validation results describe the work at that time. See [current development documentation](../README.md) for present workflows.

Run on September 5, 2026, using the installed local Whisper large-v3 and FluidAudio models.

## Results

| Check | Result |
|---|---|
| Build and ad-hoc sign updated app | Passed (debug configuration) |
| Launch updated app | Process launched; sampled main thread was idle in the normal AppKit event loop |
| Ingest second meeting while first finalizes | Passed |
| Second meeting produces live transcript | Passed (1 live segment) |
| Both whole-file transcription passes succeed | Passed |
| Meeting contents stay separate | Passed: orchard/apples in meeting A, satellite/orbit in meeting B |
| Real speaker analysis | Passed (3 timestamp ranges) |
| Load both transcription services | 7.40 seconds |
| Concurrent inference and subsequent speaker analysis | 13.58 seconds |
| Complete real-model test | 21.01 seconds |
| Live microphone/system capture and Start/Stop controls | Not verified: computer-control attachment to the built app repeatedly timed out |

The inputs were two synthetic speech WAV files, approximately 9–10 seconds each, generated locally without playing audio. The test used separate transcription services, then checked both final transcripts for expected content and cross-meeting contamination. The September 5 run also gave each service its own call-context vocabulary as a Whisper prompt; Ears no longer sends call context to Whisper, so the test now resets both services without it. The test did not capture microphone or system audio, contact a coaching provider, or write transcripts to the user's library. Short fixtures do not establish endurance performance or a memory bound for long meetings.

## Reproduce

Create a temporary fixture directory. Use macOS `say -o` and `afconvert -f WAVE -d LEF32@16000 -c 1` to render these texts as `first.wav` and `second.wav`:

- First: “The orchard meeting is about harvesting apples. We will inspect the apple trees on Monday. The orchard team will pack the apples and send the boxes to the market.”
- Second: “The satellite meeting is about the next orbit. We will check the spacecraft engines on Friday. The satellite team will prepare the rocket and confirm the launch schedule.”

Run the opt-in test with the path to an installed WhisperKit model and the fixture directory:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
EARS_RUN_BACKGROUND_SMOKE=1 \
EARS_TEST_MODEL_FOLDER=/path/to/installed/whisperkit/model \
EARS_SMOKE_FIXTURE_ROOT=/path/to/fixtures \
swift test --filter realModelsTranscribeNextMeetingWhilePreviousMeetingFinalizes
```

The test uses installed models without downloading and writes `results.json` beside the fixtures. Finish validation by recording two actual meetings in the packaged app, starting B while A is finalizing, and checking both saved sessions and recovery-audio cleanup.
