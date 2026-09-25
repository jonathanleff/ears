# Transcription validation

Ears evaluates microphone and system audio independently. The adaptive gate analyzes 20 ms frames, estimates each channel's noise floor from its rolling lower-energy frames, and opens only after at least 60 ms rises sufficiently above that floor. This rejects digital silence and steady room noise without imposing one fixed amplitude cutoff on quiet speech.

Every Whisper candidate is first checked against measured audio activity. Ears keeps a per-channel timeline of when the adaptive gate was open: the live path records it from capture chunks, and the whole-file finalization pass rebuilds it by running the same gate over the retained audio. A candidate whose decoder span, padded by 0.25 s on each side, contains less than 0.1 s of activity per decoded word (capped at 0.3 s) is rejected as `insufficientAudioActivity`. This is the primary hallucination defense: WhisperKit 1.1.0 does not compute `noSpeechProbability` (it is always 0), and silence hallucinations such as "Thank you." decode with a high average log probability, so neither decoder statistic can catch them.

Surviving candidates are classified using both `noSpeechProbability` and `averageLogProbability`:

- **High confidence:** no-speech probability below `0.35` and average log probability at least `-0.8`.
- **Low confidence:** outside the high-confidence range but below the rejection thresholds. The live preview marks these candidates in amber, and the same phrase must appear in a later decode before it can be finalized.
- **Rejected:** no-speech probability at least `0.60`, average log probability below `-1.25`, or a low-confidence phrase after at least four seconds without detected activity. The whole-file pass measures that silence gap from its rebuilt activity timeline, and also rejects text written into a decode window's zero padding (`outsideDecodeWindow`, below).

The whole-file pass decodes with WhisperKit's first-token check switched off (`firstTokenLogProbThreshold = nil`); live decodes keep WhisperKit's default of `-1.5`. With the check on, WhisperKit abandons any window whose opening timestamp token scores below `-1.5` and resamples it at temperature 0.2, then 0.4. Voice-activity chunks of a long recording often start mid-sentence and fail the check, and the resampled text is garbled. WhisperKit copies a window's average log probability onto every segment in it, so the garbled window fell below `-1.25` and every segment in it was rejected. Whole passages of clear speech were lost, and which ones changed from run to run. Decoded greedily, those windows transcribe cleanly. Removing the first-token trigger stops the random window losses it caused, but it does not make the pass fully repeatable: both passes keep two temperature fallbacks, and a window that still fails WhisperKit's compression-ratio (above 2.4) or average-log-probability (below -1.0) check is resampled at a higher temperature with unseeded randomness, so its text can differ between runs. The first-token check was never the silence defense: the activity check above rejects text that has no measured activity under it.

Before the activity check, the whole-file pass compares every segment with the audio its decode window actually held. WhisperKit splits a long recording into voice-activity chunks of at most 30 s and pads each decode window to 30 s with zeros. When a window's last segment ends with a single timestamp, WhisperKit seeks back to it and decodes the rest of the chunk, often about a second, as a new window that is almost all padding. Whisper writes a stock phrase such as "Thank you." into that padding, and word alignment places its words 20 s or more past the end of the chunk. They land on the next chunk's speech, the activity check finds activity there, and the phrase used to appear in the middle of someone else's sentence. `DecodeWindowSeamFilter` takes the end of a window's audio as the end of its chunk, or 30 s after the window starts if that comes first, and handles words that start past it:

- If every word of a segment starts past the audio and the decoder's own last timestamp for the segment reaches the end of the audio (within one 0.02 s timestamp step) or runs past it, Whisper wrote the segment into the padding. It is rejected as `outsideDecodeWindow`. Word times alone are not enough, because alignment can slide a real short reply past the end of a chunk as well, and the decoder places such a reply before the chunk's cut, which voice-activity chunking puts in a pause. A silence hallucination instead runs into the padding (`<0.00> Thank you.<29.98>` in a one-second window) or spans its whole window and closes exactly where the audio stops. WhisperKit overwrites a segment's start and end with the aligned word times, so Ears reads the decoder's timestamp tokens.
- Out-of-window words that repeat the phrase just before them, with at least one full extra repetition of it, are a decoder loop running on into the padding and are removed.
- Any other out-of-window word is kept and moved into the last 0.2 s of the window's audio. A single trailing word is never treated as a loop, even when it repeats an earlier word ("go to the store the"), and a whole segment the decoder placed inside the audio is clamped the same way instead of being dropped.

Segments whose words all start inside their window are left exactly as decoded. Live decodes are not filtered.

At finalization, the live stabilizer also discards a hypothesis whose words are a punctuation-only variant of, or at least 70 % contained in, an already committed phrase over the same audio span. Overlapping decode windows otherwise re-emit the tail of a phrase as a second line.

## Stitching the live and whole-file passes

Finalization runs a second, whole-file ("authoritative") decode over the retained audio and stitches it together with the segments the live stabilizer committed during the call. The rule is replacement, never merging:

- Wherever the authoritative pass produced text, that text is the transcript for the span. Live words whose timing falls inside an authoritative segment are dropped, even when the two passes chose different wording. Word-by-word alignment of the two passes was the previous behavior, and it interleaved both wordings whenever they disagreed (TSK-209: "Overlapping hypotheses interleaved the same words.").
- Authoritative spans are widened by `TranscriptReconciler.coverageTolerance` (0.35 s) on each side before live words are tested, because Whisper's segment boundaries drift by a few hundred milliseconds between the streaming and whole-file decodes.
- Live text survives only for audio the authoritative pass did not cover: pauses between its segments, and candidates it rejected. A live segment that straddles the edge of coverage keeps just its uncovered words as a separate fragment with its own decoder word timings. A text token that WhisperKit split across several decoder words, such as a hyphenated word (" well" + "-known"), keeps the timings of all of them. Punctuation WhisperKit leaves as a word of its own stays with the token whose text ends with it (" 20" + "%" for "20%"), so a fragment boundary next to it neither drops the sign nor moves it to the next fragment; legacy segments without word timings use evenly spaced estimates bounded to the segment.
- An uncovered live word is still dropped when another decode already placed a word with the same normalized spelling within `TranscriptReconciler.duplicateWordTolerance` (0.3 s) of it, or overlapping it. That other decode is the whole-file text or an earlier live segment, so this also applies on a channel where the whole-file pass produced no text. Whisper stretches a word's start back across the pause before it, so a live copy of the first word of the next authoritative segment can have its midpoint in the pause and escape the coverage test ("then Then"); and where the whole-file pass lost a window, overlapping live decode windows re-emit the same words. Only the last `TranscriptReconciler.spokenWordSpan` (0.8 s) of each word is compared, so a stretched start cannot reach an earlier, separate utterance.
- Two kinds of repeat are kept on purpose. Words within one live segment are never compared with each other, so a stutter inside one decode survives. A whole-file word that ends before the live word's spoken span is never its copy, so a short echo reply that only the live pass caught ("Is that okay?" "Okay.") survives. Known limitation: in a span with no whole-file text, a quick reply that repeats the previous live segment's last word ("Yeah?" "Yeah.") is taken for a re-decode and keeps only one copy.
- Live text kept in the gaps must then pass the activity check above, measured on the timeline the whole-file pass rebuilt for its track, with the same 0.25 s padding and amount per word. A kept live segment or fragment with too little activity under it is dropped. The live timeline comes from the gate on capture chunks and can open where the gate over the retained audio stays closed. The check runs on the words the reconciler kept, not on whole live segments: a live segment that straddles coverage can keep a single uncovered word on silence while the rest of it lies on speech, and a one-word fragment on a silent system-audio track reached a finalized transcript that way. A track the whole-file pass did not decode, or whose retained audio could not be analyzed, keeps its live text unchecked, and when the whole-file pass fails, finalization keeps the live segments as they are.
- Authoritative segments pass through unchanged, so their word timings, confidence, and diagnostics are exactly what the whole-file decoder reported.

`Tests/EarsCoreTests/TranscriptStitchingTests.swift` replays the accepted candidates of a retained session (`StitchingFixture`) through the reconciler and speaker attribution, and fails if any authoritative span is altered, any live text survives on covered audio, or a speaker turn splits at a stitching seam.

Rejected candidates are omitted from the transcript. When local diagnostics are enabled, they remain visible in the session's metadata-only diagnostic report with their rejection reason.

## Short smoke test

Run this test with transcription diagnostics enabled and **Retain all captured audio** disabled. Use a stopwatch or call recording timeline only for reference; do not retain test audio in Ears after successful finalization.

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
| Finalized segments on inactive audio (see below) | |

To replay a session's retained audio through the real finalization pipeline offline, enable **Retain all captured audio** for the test session, then run the opt-in evaluation test. It prints every finalized segment with its measured activity, lists rejected candidates with reasons, and fails if any finalized text lacks activity:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
EARS_RUN_SESSION_AUDIO_EVAL=1 \
EARS_TEST_MODEL_FOLDER="$HOME/Library/Application Support/Ears/Models/models/argmaxinc/whisperkit-coreml/openai_whisper-large-v3-v20240930_626MB" \
EARS_EVAL_MICROPHONE_AUDIO="$HOME/Library/Application Support/Ears/Sessions/<session-id>.microphone.caf" \
EARS_EVAL_SYSTEM_AUDIO="$HOME/Library/Application Support/Ears/Sessions/<session-id>.diarization.caf" \
swift test --filter sessionAudioEvaluation
```

Add `EARS_EVAL_STREAM_LIVE=1` to first stream the retained audio through the live decoder in one-second chunks, exactly as capture would, before finalizing. That exercises the stitching rule above against real overlapping live and whole-file candidates, and the test then fails if any repeated word pair appears in the stitched output that the whole-file pass did not itself produce.

To run a whole saved session through the app's recovery pipeline instead, echo removal and speaker analysis included, use `Scripts/retranscribe-session.sh <session-id> <output-dir>` (see [Re-transcribing a retained session](../README.md#re-transcribing-a-retained-session)). It needs both retained tracks, works on copies in a throwaway library, and writes the recovered session, its transcript and a `run.json` report to the output directory. A recovery runs only the whole-file pass, without the live decoder or the stitching above, so a change to either does not show there. Compared with the saved transcript, the result also lacks the live text the original finalization kept; `savedTextOutsideRecovery` in `run.json` lists the saved text the recovery has no counterpart for.

Pass when silence and steady noise produce no finalized text, quiet speech remains understandable, both meters respond independently, no isolated phrase appears after trailing silence, and successful-session recovery audio is absent while debug retention is disabled.

## Endurance follow-up

Repeat the same matrix during a 30–60 minute Zoom or browser call. Include microphone switching, headphones, overlapping speakers, at least two sustained-silence intervals, and a trailing-silence interval. Compare diagnostic timestamps with the call timeline and attach the completed results table to the related Altitude task.
