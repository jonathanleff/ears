# Diarization validation

TSK-55 adds local speaker diarization for the system-audio channel. The microphone channel is never submitted to speaker inference and remains labeled `Me`.

## Repeatable fixture and integration test

Generate a 16 kHz mono fixture from two installed macOS system voices. It includes alternating turns, a short interjection, and an overlapping turn:

```sh
swift Scripts/generate-diarization-fixture.swift
EARS_RUN_DIARIZATION_INTEGRATION=1 swift test --filter realModelDiarizationDetectsTwoFixtureSpeakers
```

The generated WAV is intentionally ignored by source control. The integration test passes when the real offline model returns timestamped ranges for at least two speakers.

## Validation record

Record one row for each release candidate. Use Activity Monitor or `/usr/bin/time -l` for peak resident memory, and measure latency from submission to returned ranges.

| Date/build | Machine / RAM | macOS | Model bytes on disk | Live P95 (10 s window) | Offline audio duration | Offline elapsed | Real-time factor | Peak RSS delta | 30–60 min peak buffered samples | Result |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---|
| 2026-08-17 / `feature/tsk-55-diarization` | Apple M4 Max / 128 GB | 26.3.1 (25D771280a) | 35,764,511 bytes local; published download ≈129 MB | 0.032 s warmed; 2.868 s cold | 22.207 s | 0.229 s | 0.010 | ≈150,110,208 bytes (143.2 MiB) | 160,000 samples in 30 min deterministic service run | Pass |

The RSS delta subtracts `/usr/bin/time -l` peak RSS for a small baseline Swift test (119,652,352 bytes) from the gated integration run (269,762,560 bytes). It is an approximate process-level delta, not a Core ML allocation trace. The model-size value sums file lengths in both Ears-managed FluidAudio cache directories after compilation; sparse/compiled local storage is smaller than the published repository download estimate. The live percentile excludes one explicitly recorded cold Core ML invocation, as a 30–60 minute P95 does; the cold value remains documented above.

Acceptance criteria:

- FluidAudio diarization assets occupy approximately 129 MB; record the measured cache size rather than relying on the published estimate.
- Live P95 processing finishes within the two-second cadence.
- Offline elapsed time is less than the input duration (real-time factor below 1.0).
- The 30–60 minute run keeps the live PCM buffer at or below 160,000 samples (10 seconds at 16 kHz), with no sustained RSS growth after model warm-up.
- Final speaker assignments replace live tentative assignments, while microphone segments remain `Me`.
- Simulated live and offline failures still produce and save a transcript without retaining successful-session recovery audio.

## Privacy and limitations

All inference runs locally through Apple Core ML. The model setup flow is the only network-backed step. Overlapping speech is not source-separated: Whisper produces one recognized text stream and Ears marks uncertain speaker assignments with `?` and a warning icon.
