# Diarization validation

TSK-55 added local speaker diarization for the system-audio channel with the microphone fixed as `Me`. TSK-207 made the diarized track follow the session's capture topology: **Call** diarizes system audio and keeps the microphone as `Me`; **In person** diarizes the microphone with an exact, user-set speaker count (`numSpeakers`) and never labels anyone `Me`. In measurement, FluidAudio's offline clusterer did not reliably respect `minSpeakers`/`maxSpeakers` (a 15-minute room session returned 2 speakers under `min=3`), and left unconstrained it collapsed a room into one cluster, so an exact count is required for in-person sessions under VBx. TSK-71 made the Sortformer hybrid the default engine for both topologies; it treats the in-person count as an upper bound on identities, and Standard VBx stays selectable in Settings and is the automatic fallback.

New recordings no longer choose a topology. They are **automatic**: every track that carried transcribed speech is diarized, one after the other, without a speaker count, and the two tracks share one numbering (`remote-N` on system audio, `room-N` on the microphone, numbered by first appearance). A microphone that carried exactly one voice gets the speaker ID `me` and is labeled `Me`. A room count is not passed because the microphone cluster count also includes any remote voices heard through the speakers. `Call` and `In person` remain as stored topologies so older sessions decode and render unchanged.

Before diarization, `RemoteEchoFilter` removes speaker echo from the microphone transcript. The microphone is captured without echo cancellation, so on laptop speakers every remote sentence is transcribed twice. Deleting a real person's words is the worst outcome, so every rule errs toward keeping speech.

- **Delay.** Each track is timestamped from its own first buffer, and the system tap starts before the microphone engine, so real echo can read as a negative delay. The capture records the gap between the two first buffers as `microphoneStartDelay` on the session. With it, echo must fall between 0.15 s before and 1 s after the corrected system time; a microphone that leads the system track (the remote side playing your own voice back) is never echo. Without it (sessions recorded before this field, or an interrupted capture that never checkpointed), the search is symmetric within ±2 s. The delay is the peak of repeated five-letter-or-longer words, with at least six votes and 40% of all candidate delays in one 0.3 s window.
- **Runs.** Microphone words are aligned to the system transcript one-to-one and in order at that delay, within ±0.8 s; words longer than four letters match with one edit. Up to two misheard words between matches are bridged. A run is removed only with at least three matches, two of them five letters or longer, so function words ("the", "is", "that") never remove anything during double-talk. Unmatched words outside a run, such as a reply in the same Whisper segment or a one-word backchannel, are never touched. A segment without word timings is removed whole only when 75% of its words match with the same evidence.
- **Echo speakers.** After diarization, a microphone cluster whose speaking time is at least 80% text-matched echo is treated as a remote voice, but only when another microphone cluster remains: a single cluster is the user merged with echo. Its ranges are dropped, and its remaining words are removed where the system track carried speech (±0.3 s) and no kept cluster covers them. An untimed segment goes only when 80% of its span qualifies.
- **Record.** What was removed (delay, spans, word count) is saved on the session as `speakerEcho`, so `DiarizeBackfill --automatic` on an already filtered transcript still recognizes the echo cluster.

With no consistent delay (headphones, a speakerphone with its own echo cancellation, a room-only meeting) nothing is removed. `ECHO_FILTER_METRICS` in the log reports the removed word count and the delay whenever echo was found. A track is diarized only when it carried at least 3 s of transcribed speech, so a chime or a Whisper hallucination on a silent track neither costs an analysis nor warns. An automatic session's diagnostics report records per-track timings under `trackTimings`.

There is no live speaker pass during recording: rows remain labeled `Me` and `Others` (or `Speaker` in an earlier in-person session), and finalization applies the authoritative whole-call speaker assignments before the session is saved. The "Live P95" column in the validation record below is historical from the TSK-55 candidate.

Finalization gives each transcribed word to the speaker whose ranges on its track cover most of it, and splits a Whisper segment wherever that speaker changes. A word is uncertain only when another speaker competes for it (a rival range overlaps it and the leading speaker's margin is under 20% of the word, ties included), when the leading speaker's diarization quality is below 0.60, or, on the microphone, when its speaker covers less than 10% of it. Uncovered time alone is not doubt on system audio, because Whisper's word edges spill into the silence around a turn; on a room microphone a coverage gap can be real diarizer doubt, hence the floor.

A word that no range covers takes a speaker only from what surrounds it:

- A single uncovered word of at most 1 s between two words of the same speaker inside one Whisper segment, within 1 s of each, takes that speaker without doubt.
- An uncovered run at the start or end of a Whisper segment, lasting at most 1 s and within 1 s of the words beside it, takes their speaker when that speaker's range is also the nearest to the run: every other speaker's nearest range on the track must be at least 0.3 s farther. Whisper often opens a segment a word before the diarizer's range or closes it a word after; a backchannel Whisper appended to another speaker's segment, next to its own speaker's range, stays unknown.
- A Whisper segment of at most 1 s that no range on its track touches, such as a one-word aside, takes the speaker of the nearest range when that range is within 1 s and every other speaker's nearest range is at least 0.3 s farther. A longer segment the diarizer found no speech under stays unknown.
- An uncovered stretch of at most 1 s still left between two lines of the same speaker on one track, within 1 s of each, takes that speaker. It may be a run of words inside one Whisper segment or a whole segment.

The last three rules label words with doubt, because no range covers them. Every other uncovered word is `Unknown Speaker`. Consecutive lines on one track with the same speaker, or both `Unknown Speaker`, merge when at most 1 s apart. A line is marked `?` when any of its words is uncertain, and every line from a track whose speaker analysis failed is marked.

On a call where the microphone picked up the speakers (the echo filter found a delay), a short remote reply such as "okay" or "sounds good" can reach the microphone and survive the echo filter, which removes only runs of at least three matched words. No microphone range belongs to the remote speaker, so on the microphone the edge-run and nearest-range rules also weigh a dropped echo speaker's ranges as another speaker's, and leave unknown any word whose midpoint falls where the system track carried speech: each system segment shifted by the delay and padded by 0.3 s, as in the echo-speaker pass. Such a reply reads `Unknown Speaker?` instead of joining the user's line as `Me?`. Covered words and the two bridge rules are unchanged.

## Repeatable fixture and integration test

Generate a 16 kHz mono fixture from two installed macOS system voices. It includes alternating turns, a short interjection, and an overlapping turn:

```sh
swift Scripts/generate-diarization-fixture.swift
EARS_RUN_DIARIZATION_INTEGRATION=1 swift test --filter realModelDiarizationDetectsTwoFixtureSpeakers
EARS_RUN_SORTFORMER_INTEGRATION=1 swift test --filter realExperimentalSortformerHybridDetectsTwoFixtureSpeakers
EARS_RUN_CLUSTERING_BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter BenchmarkScales
EARS_RUN_SORTFORMER_LONG_BENCHMARK=1 /usr/bin/time -l swift test -c release -Xswiftc -enable-testing --filter realExperimentalSortformerLongRecordingStaysUnderRealTime
```

The generated WAV is intentionally ignored by source control. The integration test passes when the real offline model returns timestamped ranges for at least two speakers.

The Sortformer gate repeats the short fixture to exceed high-context Sortformer's approximately 30-second context window, then verifies that the Sortformer-boundary/WeSpeaker-clustering hybrid emits at least two timestamped speakers. Its fp16 model occupies approximately 252 MB locally and is installed by the standard Download and Verify Model flow.

The long-recording gate tiles the fixture to `EARS_LONG_FIXTURE_MINUTES` (default 45) or, with `EARS_LONG_FIXTURE_AUDIO=<path>.caf`, diarizes a retained real track, prints `SORTFORMER_LONG_METRICS`, and requires a real-time factor below 1.0.

## Sortformer hybrid configuration

- Sortformer preset: `highContextV2_1`, fp16, complete-buffer streaming-state processing. Audio is padded with silence to the next 27.2 s chunk boundary plus the 3.2 s right context before inference, because FluidAudio's loader drops a final chunk that lacks its right context; ranges are clipped back to the real duration. Before this, up to 30 s at the end of every recording had no speaker.
- Embedding windows: non-overlapping single-speaker spans, 0.8–8 seconds each.
- Voting: only windows of at least 2 seconds cluster on their own embedding. Shorter windows inherit the identity of the nearest voting window from the same Sortformer slot; a slot with no voting window pools its short windows into one duration-weighted item. Measured on a real in-person session, an adult's 1–2 s replies had embeddings at cosine distance 0.89 from each other and pulled every window into one identity, while the adult's one 2 s window sat at distance about 1.0 from every child window.
- Clustering: duration-weighted centroid agglomeration, cosine-distance threshold 0.55, over a cached distance matrix with per-cluster nearest-neighbour tracking (TSK-71).
- Cleanup: clusters with under 3 seconds of clean speech merge into their nearest centroid. The earlier 10 s rule erased any participant who mostly listened.
- Speaker cap: an in-person `expectedSpeakerCount` is applied after cleanup as a maximum cluster count; the closest clusters keep merging until at most that many remain.
- Safe bounds: audio over four hours (three until 2026-11-02, which refused a 193-minute meeting) or more than 6,000 embedding windows is refused before the expensive stage, and finalization falls back to Standard VBx with the refusal reason in the warning. The diarized track is retained whenever Sortformer fell back so the session can be re-run.
- Timings: every Sortformer finalization logs `SORTFORMER_DIARIZATION_METRICS` (inference, window count, embedding extraction, clustering, total, real-time factor) and records the same fields under `timings` in `<session-id>.diarization.json` when debug retention is on.
- UI: the engine is selected in Settings before recording, while the saved session's labels can be hidden or restored afterward without inference or audio retention.

Two retained-session experiments scored 96.48% and 89.96% respectively on monotonically matched remote-word attribution proxies. The second experiment still split one real participant into two substantial identities; this is why Standard VBx remains selectable, why in-person sessions can pass a speaker cap, and why each finished transcript exposes a speaker-label switch.

## TSK-71 scaling record

Clustering used to recompute every pairwise centroid distance after each merge (cubic in the window count). The rewrite is bit-identical in output (verified against a verbatim copy of the old implementation in `Tests/EarsTests/SortformerClusteringTests.swift`) and scales quadratically. Machine: Apple M4 Max / 128 GB, macOS 26.6.2 (25G83), Xcode 26.6, `swift test -c release`, 256-dimensional synthetic embeddings with four speakers.

| Date | n windows | Clustering old (ms) | Clustering new (ms) | Notes |
|---|---:|---:|---:|---|
| 2026-09-10 | 250 | 331.9 | 5.5 | |
| 2026-09-10 | 500 | 2,620.3 | 19.6 | old ≈ 8× per doubling (cubic) |
| 2026-09-10 | 1,000 | 20,912.1 | 78.0 | new ≈ 4× per doubling (quadratic) |
| 2026-09-10 | 2,000 | not run (projected ≈ 167 s) | 307.3 | |
| 2026-09-10 | 4,000 | not run (projected ≈ 1,340 s) | 1,246.4 | 64 MB distance matrix |

Span planning (`singleSpeakerSpans` sweep and indexed `bestEmbeddingIndex`) at 16,000 Sortformer segments: 140.2 ms → 2.3 ms and 13.4 ms → 0.8 ms.

The 6,000-window bound projects to roughly 2.8 s of clustering and a 144 MB matrix, well inside real time for the 80-plus minutes of clean speech such a count implies.

End-to-end Sortformer finalization (inference, embedding extraction, clustering) through `realExperimentalSortformerLongRecordingStaysUnderRealTime`, `swift test -c release` under `/usr/bin/time -l`. The RSS delta subtracts the 119,685,120-byte baseline test process; the tiled run also holds 173 MB of samples in memory, and the real-track run is measured on a retained in-person microphone track.

| Date | Input | Audio | Inference | Windows | Embedding | Clustering | Total post-call | RTF | Peak RSS delta | Result |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---|
| 2026-09-10 | Two-voice fixture tiled to 45 min | 2,709.3 s | 13.36 s | 608 | 8.17 s | 28.7 ms | 21.56 s | 0.008 | ≈1,467,908,096 bytes (1.37 GiB) | Pass, 2 speakers |
| 2026-09-10 | Retained in-person microphone track, 84 min | 5,043.4 s | 24.34 s | 1,195 | 12.46 s | 114.8 ms | 37.02 s | 0.007 | ≈3,090,923,520 bytes (2.88 GiB) | Pass, 9 identities unconstrained |

Follow-up on a 111 s in-person session (three people, one adult and two children, quiet room): before tail padding and voting, Sortformer output stopped at 84.8 s and every window merged into one identity. After: coverage to 110.98 s, the adult's five windows form their own identity, and the two children remain one identity because Sortformer assigned both to the same slot and their embeddings do not separate. Standard VBx forced to three speakers did no better on the same track (81 s in one identity, the adult split across the other two). Re-measured with the changes: tiled 45 min RTF 0.007 with 611 windows and 2 identities; the 84-minute track RTF 0.007 with 1,197 windows and 8 identities, both now covered to the final sample.

Acceptance for TSK-71: clustering time grows no faster than quadratically with window count, total post-call diarization stays below real time for 30–60 minute recordings, and a workload past the safe bound falls back visibly while the transcript and the diarized track are preserved.

## Validation record

Record one row for each release candidate. Use Activity Monitor or `/usr/bin/time -l` for peak resident memory, and measure latency from submission to returned ranges.

| Date/build | Machine / RAM | macOS | Model bytes on disk | Live P95 (10 s window) | Offline audio duration | Offline elapsed | Real-time factor | Peak RSS delta | 30–60 min peak buffered samples | Result |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---|
| 2026-08-17 / TSK-55 release candidate | Apple M4 Max / 128 GB | 26.3.1 (25D771280a) | 35,764,511 bytes local; published download ≈129 MB | 0.047 s warmed; 2.868 s cold | 22.207 s | 0.274 s | 0.012 | ≈150,110,208 bytes (143.2 MiB) | 160,000 samples in 30 min deterministic service run | Pass |

The RSS delta subtracts `/usr/bin/time -l` peak RSS for a small baseline Swift test (119,652,352 bytes) from the gated integration run (269,762,560 bytes). It is an approximate process-level delta, not a Core ML allocation trace. The model-size value sums file lengths in both Ears-managed FluidAudio cache directories after compilation; sparse/compiled local storage is smaller than the published repository download estimate. The live percentile excludes one explicitly recorded cold Core ML invocation, as a 30–60 minute P95 does; the cold value remains documented above.

Acceptance criteria:

- FluidAudio diarization assets occupy approximately 129 MB; record the measured cache size rather than relying on the published estimate.
- Offline elapsed time is less than the input duration (real-time factor below 1.0).
- Final speaker assignments are applied only after recording. In an automatic session both tracks receive assignments; a single microphone voice is `Me`. Earlier Call sessions keep the microphone as `Me`; earlier In person sessions label microphone segments `Speaker N` and leave the system track alone.
- Simulated live and offline failures still produce and save a transcript. With debug retention disabled, no successful-session recovery audio remains.

## Troubleshooting a real-call result

Before reproducing a clustering problem, enable **Settings → Diagnostics → Retain diarized audio for debugging**. This developer setting is off by default. After successful finalization, collect the matching files from `~/Library/Application Support/Ears/Sessions`:

- `<session-id>.diarization.caf` — the 16 kHz system-audio channel.
- `<session-id>.microphone.caf` — the 16 kHz microphone channel (also kept when a mode mismatch warning fires on an earlier-mode session, or when capture was interrupted).
- `<session-id>.diarization.json` — raw timestamped speaker ranges and quality scores, per-cluster summaries, whether the pass was authoritative, and any fallback warning.

To see what Sortformer and the embedding stage produced for a track, run the gated long-recording test with `EARS_SORTFORMER_DEBUG_DUMP=<file.json>` and `EARS_LONG_FIXTURE_AUDIO=<path>.caf`: the dump holds the raw per-slot Sortformer ranges, every embedding window with its vector and cluster, and lets thresholds, voting rules, and caps be explored offline without rerunning the models.

With **Retain all captured audio** enabled both tracks are retained; otherwise only a warning keeps the tracks it concerns, or a mode mismatch keeps both. Automatic sessions have no mode to mismatch. For sessions recorded with the earlier modes, finalization warns when the selected mode disagrees with what the tracks actually carried, and keeps both tracks. Three rules fire, all measured in audible seconds per track. A call is flagged as an in-person meeting ("Recorded in call mode, but the system audio track was silent…") when the microphone carries at least 20 audible seconds and system audio carries at most 5. A call is flagged as a dead remote feed ("Recorded in call mode, but the system audio track went quiet early…") when system audio clears that silence bar but its last audible moment falls inside the first quarter of a capture at least five minutes long, which is the case energy totals alone miss. An in-person session is flagged ("Recorded in in-person mode, but the system audio track carried sound…") only when system audio carries at least 20 audible seconds and at least a fifth of the microphone's, so a notification chime or a short clip never trips it. Re-diarize a retained microphone track with `swift run DiarizeBackfill --engine sortformer|vbx --num-speakers N --output DIR <session-uuid>`, or both retained tracks through the automatic pipeline with `--automatic` in place of `--num-speakers` (add `--apply` to write the result into the library; run both engines into different output directories to compare their transcripts), or rerun a retained CAF through the gated integration harness, then compare raw cluster IDs and ranges with the saved report before changing clustering thresholds. Delete the saved session when investigation is complete; session deletion removes every retained file.

## Privacy and limitations

All inference runs locally through Apple Core ML. The model setup flow is the only network-backed step. The optional retention setting stores both potentially sensitive captured tracks locally until its session is deleted; it never uploads audio. Live diarization during capture was removed with TSK-207; it had no caller, so whole-call finalization is the only speaker pass. Overlapping speech is not source-separated: Whisper produces one recognized text stream and Ears marks uncertain speaker assignments with `?` and a warning icon.
