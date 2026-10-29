# September 2026 P1 fixes

Historical development record; dates, implementation plans, and validation results describe the work at that time. See [current development documentation](../README.md) for present workflows.

Implemented TSK-182 through TSK-188. TSK-70 and TSK-71 are excluded.

## Automated validation — September 8, 2026

With `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`:

- `swift test`: 245 tests passed. The five existing opt-in real-model/smoke tests returned without running their gated workloads; no model downloads or provider requests were made.
- `./Scripts/build-app.sh`: release app built and signed successfully.
- `./Scripts/verify-signing.sh`: strict app signature verification passed. The default designated requirement contains `cdhash`; an unrelated ad-hoc-signed copy of `/usr/bin/true` using `com.jonathan.ears` failed that requirement. No TCC grants were exercised or changed.
- `git diff --check`: passed.

Coverage includes:

| Task | Regression evidence |
| --- | --- |
| TSK-182 | Saved and pending A→B→A navigation; restart; stale save completion; refresh overlays; failed-save retry and quit refusal; speaker rename/label toggling; deletion; transition to a modeled recording. |
| TSK-183 | Isolated production clipboard snapshot crash probe; multi-item/multi-type restore; newer clipboard changes preserved; denied permission does not post a paste event and explains the remedy. |
| TSK-184 | Isolated production runner with an immediately exiting child and 1 MB input; successful 1 MB echo; timeout; cancellation; temporary-directory cleanup. Existing descendant-termination and provider-failure tests also pass. |
| TSK-185 | Production conversion/recovery boundary with mono, left-only, right-only, stereo, positive/negative full-scale signals at 16/44.1/48 kHz, interleaved and planar buffers; recovery samples match bounded mono output; converter replaced after format change. |
| TSK-186 | Authoritative prefix/suffix and interior growth, partial overlaps, many-to-one/one-to-many segmentation, repeated words, punctuation, source separation, confidence and word timing preservation. Legacy fragments have bounded segment-time estimates and no fabricated word timestamps. |
| TSK-187 | Unwritable recovery-directory deletion and rename failures preserve a modeled recording's state, current session, Stop availability, and disabled Start. |
| TSK-188 | Packaged signature and same-identifier impersonation rejection described above. Certificate signing and Google-entitlements packaging paths remain intact; no certificate was created. |

The app was not installed or launched, and no live microphone or system-audio capture was started during this validation.

## Remaining live acceptance

Keep TSK-183, TSK-185, and TSK-187 open until these checks are performed:

1. **Insertion (retired October 2026):** insertion into other applications and its Accessibility permission requirement have been removed. The historical TS-183 evidence above remains a record of the September build; its live insertion acceptance check no longer applies.
2. **Stereo capture:** play known left-only and right-only speech on a real device. Confirm both appear in live input and recovered audio/transcription. Repeat with a mono input and a format change.
3. **Recording lifecycle:** while a test recording is active, force an unrelated interrupted-session deletion or rename to fail using disposable test storage. Confirm Stop remains available, Start stays disabled, session identity remains unchanged, and live transcript/checkpoints continue. Stop normally and confirm the saved transcript.

These checks require an interactive device/destination session. The deterministic tests above do not establish live-device acceptance. Apple-certificate signing was preserved but was not separately exercised with a certificate.

## Repeating the crash probes

The Swift tests compile production source into temporary standalone executables. A regression that raises an Objective-C exception or SIGPIPE therefore fails a child process rather than terminating the entire suite. Clipboard tests use unique named pasteboards; they do not access the user's general clipboard.
