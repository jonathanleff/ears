# Diarization validation

TSK-55 added local speaker diarization for the system-audio channel with the microphone fixed as `Me`. TSK-207 made the diarized track follow the session's capture topology: **Call** diarizes system audio and keeps the microphone as `Me`; **In person** diarizes the microphone with an exact, user-set speaker count (`numSpeakers`) and never labels anyone `Me`. In measurement, FluidAudio's offline clusterer did not reliably respect `minSpeakers`/`maxSpeakers` (a 15-minute room session returned 2 speakers under `min=3`), and left unconstrained it collapsed a room into one cluster, so an exact count is required for in-person sessions.

There is no live speaker pass during recording: rows on the diarized track remain labeled `Others` (calls) or `Speaker` (in person), and finalization applies the authoritative whole-call speaker assignments before the session is saved. The "Live P95" column in the validation record below is historical from the TSK-55 candidate.

## Repeatable fixture and integration test

Generate a 16 kHz mono fixture from two installed macOS system voices. It includes alternating turns, a short interjection, and an overlapping turn:

```sh
swift Scripts/generate-diarization-fixture.swift
EARS_RUN_DIARIZATION_INTEGRATION=1 swift test --filter realModelDiarizationDetectsTwoFixtureSpeakers
EARS_RUN_SORTFORMER_INTEGRATION=1 swift test --filter realExperimentalSortformerHybridDetectsTwoFixtureSpeakers
```

The generated WAV is intentionally ignored by source control. The integration test passes when the real offline model returns timestamped ranges for at least two speakers.

The experimental gate repeats the short fixture to exceed high-context Sortformer's approximately 30-second context window, then verifies that the Sortformer-boundary/WeSpeaker-clustering hybrid emits at least two timestamped speakers. Its optional fp16 model occupies approximately 252 MB locally.

## Experimental hybrid configuration

- Sortformer preset: `highContextV2_1`, fp16, complete-buffer streaming-state processing.
- Embedding windows: non-overlapping single-speaker spans, 0.8–8 seconds each.
- Clustering: duration-weighted centroid agglomeration, cosine-distance threshold 0.55.
- Cleanup: clusters with under 10 seconds of clean speech merge into their nearest centroid.
- UI: inference is selected before recording, while the saved session's labels can be hidden or restored afterward without inference or audio retention.

The retained first and second benchmark experiments scored 96.48% and 89.96% respectively on monotonically matched remote-word attribution proxies. second benchmark still split one real participant into two substantial identities; this is why the engine remains explicitly beta and why each finished transcript exposes a speaker-label switch.

## Validation record

Record one row for each release candidate. Use Activity Monitor or `/usr/bin/time -l` for peak resident memory, and measure latency from submission to returned ranges.

| Date/build | Machine / RAM | macOS | Model bytes on disk | Live P95 (10 s window) | Offline audio duration | Offline elapsed | Real-time factor | Peak RSS delta | 30–60 min peak buffered samples | Result |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---|
| 2026-08-17 / TSK-55 release candidate | Apple M4 Max / 128 GB | 26.3.1 (25D771280a) | 35,764,511 bytes local; published download ≈129 MB | 0.047 s warmed; 2.868 s cold | 22.207 s | 0.274 s | 0.012 | ≈150,110,208 bytes (143.2 MiB) | 160,000 samples in 30 min deterministic service run | Pass |

The RSS delta subtracts `/usr/bin/time -l` peak RSS for a small baseline Swift test (119,652,352 bytes) from the gated integration run (269,762,560 bytes). It is an approximate process-level delta, not a Core ML allocation trace. The model-size value sums file lengths in both Ears-managed FluidAudio cache directories after compilation; sparse/compiled local storage is smaller than the published repository download estimate. The live percentile excludes one explicitly recorded cold Core ML invocation, as a 30–60 minute P95 does; the cold value remains documented above.

Acceptance criteria:

- FluidAudio diarization assets occupy approximately 129 MB; record the measured cache size rather than relying on the published estimate.
- Offline elapsed time is less than the input duration (real-time factor below 1.0).
- Final speaker assignments are applied only after recording. In Call mode microphone segments remain `Me` throughout; in In person mode microphone segments become `Speaker N` and the system track is left alone.
- Simulated live and offline failures still produce and save a transcript. With debug retention disabled, no successful-session recovery audio remains.

## Troubleshooting a real-call result

Before reproducing a clustering problem, enable **Settings → Diagnostics → Retain diarized audio for debugging**. This developer setting is off by default. After successful finalization, collect the matching files from `~/Library/Application Support/Ears/Sessions`:

- `<session-id>.diarization.caf` — the 16 kHz system-audio channel used for whole-call diarization of a Call session.
- `<session-id>.microphone.caf` — the 16 kHz microphone channel used for an In person session (also kept when a mode mismatch warning fires, or when capture was interrupted).
- `<session-id>.diarization.json` — raw timestamped speaker ranges and quality scores, per-cluster summaries, whether the pass was authoritative, and any fallback warning.

Only the diarized track is retained. Ears never silently substitutes one track for the other; instead finalization warns when the selected mode disagrees with observed track energy ("Recorded in call mode, but the system audio track was silent…" or "Recorded in in-person mode, but the system audio track carried sound…") and keeps both tracks. Energy is measured in audible seconds per track: a call needs at least 20 audible seconds on the microphone with at most 5 on system audio to be flagged, and an in-person session is flagged only when system audio carries at least 20 audible seconds and at least a fifth of the microphone's, so a notification chime or a short clip never trips it. Re-cluster a retained microphone track with `swift run DiarizeBackfill --num-speakers N <session-uuid>` (add `--apply` to write the result into the library), or rerun a retained CAF through the gated integration harness, then compare raw cluster IDs and ranges with the saved report before changing clustering thresholds. Delete the saved session when investigation is complete; session deletion removes every retained file.

## Privacy and limitations

All inference runs locally through Apple Core ML. The model setup flow is the only network-backed step. The optional developer retention setting stores the potentially sensitive diarized track locally until its session is deleted; it never uploads audio. Live diarization during capture was removed with TSK-207; it had no caller, so whole-call finalization is the only speaker pass. Overlapping speech is not source-separated: Whisper produces one recognized text stream and Ears marks uncertain speaker assignments with `?` and a warning icon.
