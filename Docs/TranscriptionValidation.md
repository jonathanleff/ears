# Transcription validation

Ears evaluates microphone and system audio independently. The adaptive gate analyzes 20 ms frames, estimates each channel's noise floor from its rolling lower-energy frames, and opens only after at least 60 ms rises sufficiently above that floor. This rejects digital silence and steady room noise without imposing one fixed amplitude cutoff on quiet speech.

Whisper candidates are classified using both `noSpeechProbability` and `averageLogProbability`:

- **High confidence:** no-speech probability below `0.35` and average log probability at least `-0.8`.
- **Low confidence:** outside the high-confidence range but below the rejection thresholds. The live preview marks these candidates in amber, and the same phrase must appear in a later decode before it can be finalized.
- **Rejected:** no-speech probability at least `0.60`, average log probability below `-1.25`, or a low-confidence phrase after at least four seconds without detected activity.

Rejected candidates are omitted from the transcript. When local diagnostics are enabled, they remain visible in the session's metadata-only diagnostic report with their rejection reason.

## Short smoke test

Run this test with transcription diagnostics enabled and diarization debug audio retention disabled. Use a stopwatch or call recording timeline only for reference; do not retain test audio in Ears after successful finalization.

1. Start Ears and confirm both meters rest near zero during digital silence.
2. Speak normally into the microphone for one minute; confirm only **Me** responds and the text is retained.
3. Play speech from a browser or call app for one minute; confirm only **Others** responds and the text is retained.
4. Introduce steady fan/room noise, then remain silent for one minute; confirm no transcript appears.
5. Speak quietly for one minute, including short pauses; confirm legitimate phrases remain in the finalized transcript.
6. Speak over system audio for one minute; confirm both meters move independently and both sources appear.
7. Repeat quiet speech through headphones or with attenuated system volume.
8. End with at least 30 seconds of silence; confirm no isolated trailing phrase reaches the finalized transcript.

After finalization, inspect `~/Library/Application Support/Ears/Sessions/<session-id>.diagnostics.json` and record:

| Measure | Result |
|---|---|
| Test duration | |
| Median / maximum processing latency | |
| False-positive phrases | |
| Missed or materially incorrect speech | |
| Quiet-speech omissions | |
| Incorrect source labels | |
| Trailing-silence hallucinations | |

Pass when silence and steady noise produce no finalized text, quiet speech remains understandable, both meters respond independently, no isolated phrase appears after trailing silence, and successful-session recovery audio is absent while debug retention is disabled.

## Endurance follow-up

Repeat the same matrix during a 30–60 minute Zoom or browser call. Include microphone switching, headphones, overlapping speakers, at least two sustained-silence intervals, and a trailing-silence interval. Compare diagnostic timestamps with the call timeline and attach the completed results table to the related Altitude task.
