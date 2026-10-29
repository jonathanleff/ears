# UI/UX development recommendations

Historical development record; dates, implementation plans, and validation results describe the work at that time. See [current development documentation](../README.md) for present workflows.

Recorded October 28, 2026 from a review of the UI source and the running app's accessibility tree. The lower Settings pane was visually inspected; main-window screenshots were blank. First-run rendering, light/dark readability, VoiceOver navigation, and live capture still need hands-on validation.

## Agreed direction

Keep Ears a native Mac transcription app. Improve first-use setup, meeting identity, and reading hierarchy before considering a broader visual redesign. Preserve segment counts in History: the user explicitly prefers them to speaker counts.

Remove **Insert into another application** entirely as the first step. It is unused. Preserve Copy and exports, and remove the Accessibility permission dependency associated with insertion.

## Implementation priorities

1. **First-run setup.** Replace conflicting “Start a recording” messaging when models are unavailable with a prominent setup panel and clear next action. Explain the roughly 1 GB model download, microphone/system-audio access, and a short test recording. Hide or disable irrelevant transcript actions until there is content.
2. **Permissions.** Explain microphone and system-audio access separately, provide appropriate actions, and refresh permission information on returning to Ears. Accessibility is no longer needed after removing insertion.
3. **Model installation progress.** Display downloading, verification/loading, and speaker-model preparation stages in the same panel. Do not leave the user watching a completed download bar while additional setup runs. Show an explicit ready state afterward and a useful retry path on failure.
4. **Settings hierarchy.** Put readiness and permissions first. Move backend selection and diagnostics into Advanced. Replace developer environment-variable instructions in unconfigured Google export UI with useful user-facing guidance. Remove obsolete capture-mode copy.
5. **Transcript identity and warnings.** Put the selected meeting title/date above its transcript and contextualize quality warnings there. Resolve titles dynamically so renaming a session cannot leave stale titles in warnings. Keep background failures discoverable without confusing them with the selected meeting.
6. **History and reading polish.** Keep segment counts, improve date/title scanning, and avoid redundant metadata. Consider modest paragraph spacing and adjustable text size, preserving editor selection, highlighting, find, undo, and plain-text exports. Make Copy the straightforward handoff action. Move backend details out of the everyday transcript toolbar where appropriate.

## Preserve

- Native split-view navigation and searchable History.
- A clear recording toggle and separate microphone/system-audio meters.
- Background finalization and explicit recovery from save errors.
- Speaker highlighting with accessible labels and non-color selection cues.
- Coaching hidden by default, with explicit per-session consent when enabled.
- Local-first behavior and existing session/recovery data compatibility.

## Review evidence

- Setup action exists in the footer; the problem is prominence and conflicting messaging, not a dead end.
- Settings calls Accessibility required even though it serves insertion.
- Whisper download progress and subsequent model preparation do not share accurate stage presentation in Settings.
- Settings exposes backend internals, diagnostic paths, and build-variable instructions.
- A warning observed in the running app retained the session's original title after a rename.
- History shows technical segment counts; keep these by user preference.
- Typography and action-hierarchy recommendations are inferred from code, not confirmed rendering defects.

## Integration and validation

Work is split into isolated worktrees for insertion removal, setup/progress, Settings organization, and transcript/History polish. Integrate insertion removal first, reconcile shared SwiftUI/model changes, then build and run relevant automated tests. Inspect the integrated UI where capture works. Do not claim fresh-user, live-device, or visual acceptance from code checks alone.

Developer ID signing/notarization is tracked separately on `codex/notarized-releases`; avoid mixing that release work into the UI changes.

## Implemented first pass

Integrated on `codex/ui-ux-improvements` from four isolated worktrees:

- Removed insertion UI, destination selection, application tracking, insertion services/tests, and Accessibility permission requests. Copy and export remain.
- Added shared setup/permission views, explicit model preparation stages, permission refresh on activation, and a Verify or Repair action for installed models. Setup does not replace active operations or saved transcripts; Start controls and hotkey share model-readiness gating.
- Reordered Settings and moved backend/diagnostic controls under Advanced; Google Docs availability now uses user-facing guidance.
- Added selected-meeting identity, contextual warnings and History warning badges, date/duration/segment metadata, persistent transcript text sizes, and modest paragraph/line spacing. Recovery warnings also enter the contextual warning store.
- Kept segment counts as requested. Plain-text editing/export, undo, find, speaker highlighting, and default-hidden coaching remain.

Validation: the integrated `swift test --no-parallel` run passed 532 tests across the three targets, with one pre-existing expected issue in `aQuickReplySplitAcrossLiveSegmentsLosesOneCopy`. New setup, rename-safe warning, and text-size/typing/undo checks passed. A pre-existing fixed pale-color test was made explicitly light-mode rather than inheriting the host appearance; production palette checks still exercise both appearances. Two synthetic snapshot checks passed; light/dark transcript renders were visually reviewed. Full-window first-run rendering, VoiceOver, and real recording remain manual acceptance checks. No user recordings or preferences were changed for acceptance testing.

These UI changes are separate from the earlier signed build submitted for notarization and require a new release build before distribution.
