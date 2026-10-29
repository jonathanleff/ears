# Ears

A local-first meeting transcription app for Apple-silicon Macs. Ears records your
microphone and system audio, transcribes on your Mac, and separates speakers so
you can review, edit, and export the conversation.

## Install

Requires **macOS 15 or newer** and an **Apple-silicon Mac**. Xcode is not needed to
use the app. Models download on first use and take roughly 1 GB, plus space for
recordings and transcripts.

1. Download the ZIP from the [latest release](https://github.com/jonathanleff/ears/releases/latest).
2. Unzip it and move **Ears.app** to **Applications**. Official releases are signed and notarized.
3. Open Ears and follow **Set up Ears** to download models and allow microphone/system-audio access.
   If Ears is absent from the permission list, click **+** and choose it from Applications.

To update, quit Ears and replace the app with the new download. Saved sessions remain on your Mac.

## Use

- Press **⌥⌘R** or use the waveform menu to start and stop recording.
- Watch the live transcript, then review the finished session in History. Edit text,
  rename speakers, and **Copy** or **Export** the result.
- Closing the window leaves Ears running. Reopen it from the Dock or **Show Console**
  in the waveform menu; use **Quit Ears** to exit.

Transcription runs locally after model setup. Cloud folder sync, Google Docs export,
and experimental coaching are optional and can send text off your Mac. Coaching
is hidden by default. See [privacy and storage](Docs/Privacy.md).

## Help and project status

Ears is an early personal project, built with substantial AI assistance. Transcripts
and speaker labels can be wrong; review important details. Contributions and bug
reports are welcome, with maintenance and support as time permits.

- [User guide](Docs/Usage.md) · [Troubleshooting](Docs/Troubleshooting.md)
- [Experimental coaching](Docs/Coaching.md) · [Release notes](Docs/Releases/)
- [Report a bug](https://github.com/jonathanleff/ears/issues) — include **About Ears**
  version details and steps to reproduce; omit private meeting content.
- [Build and contribute](Development/README.md)

## License

Ears is licensed under [MIT](LICENSE). Third-party libraries and downloaded models
retain their own licenses; see [attributions](Docs/ThirdPartyNotices.md).
