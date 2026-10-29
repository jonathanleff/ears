# Using Ears

## Record a meeting

Open Ears and finish **Set up Ears**. Start or stop recording with **⌥⌘R** or the
waveform menu. Watch the **Me** and **Others** meters to check microphone and
system audio. Capture starts while the local model loads; the live transcript
appears when it is ready.

The console shows live text that can change as recognition improves. Speaker
names are assigned after you stop. Ears processes microphone and system audio
separately and attempts to remove repeated speech picked up from your speakers.
Headphones can help reduce echo. Review the finished transcript for mistakes.

After stopping, finalization continues in the background. You can start another
recording while it finishes; this uses additional memory and processing power.
Completed sessions appear in History. A warning beside a session means part of
its processing needs attention.

Closing the console does not stop recording or quit Ears. Reopen it from the Dock,
**Window → Show Console**, or **Show Console** in the waveform menu. Use **Quit Ears**
to exit.

## Read and edit

- Select a completed session in History to edit its transcript. Edits save automatically;
  if saving fails, use **Retry Save** before quitting.
- Use the speaker controls to rename speakers or merge identities that represent the
  same person. Select speaker buttons to highlight their lines. A **?** marks uncertain attribution.
- **Speaker labels** hides or restores labels while preserving body edits.
- **Transcript appearance** changes text size without changing copied or exported text.
- **⌘F** searches a finished transcript; **⌘G** and **⇧⌘G** move between matches.
- Rename sessions in the sidebar. Command/Shift-select sessions to delete several;
  Ears explains which transcript and recovery files will be removed before deletion.

## Export and sync

Use **Copy** or **Export** for plain text, Markdown, or structured JSON. These exports
exclude coaching and call context. Speaker highlighting is display-only.

Choose a transcript folder in Settings to keep Markdown copies named
`YYYY-MM-DD Title.md`. Ears updates them when edits save and renames the copy when
you rename a session. A folder managed by a sync service can upload those copies.
Stopping sync leaves existing external files in place.

Google Docs export is available only in a build configured for Google Sign-In.
It requires your consent and uploads the selected transcript. A synced folder is
an alternative that does not require this integration.

## Advanced options

Settings → **Advanced** includes the speaker-analysis engine and optional diagnostics.
The default Sortformer hybrid engine falls back to Standard VBx if it cannot finish;
Ears shows a warning and retains affected audio for recovery. Speaker separation
happens after recording, not live.

Diagnostic reports can contain recognized speech. **Retain all captured audio**
keeps recordings after successful finalization. Leave these options off unless
you need them, and review [data storage and privacy](Privacy.md) before sharing files.

[Experimental coaching](Coaching.md) is hidden by default and requires separate opt-in.
