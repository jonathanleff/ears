# Development

User documentation lives in [Docs](../Docs/README.md). This directory contains
build instructions, implementation notes, and validation procedures.

- [Build and configure Ears](Building.md)
- [Versioning, signing, and releases](Releasing.md)
- [Tests and manual acceptance](Testing.md)
- [Diagnostics and retained-audio tools](Diagnostics.md)
- [Transcription implementation and validation](TranscriptionValidation.md)
- [Speaker analysis and validation](DiarizationValidation.md)
- [Call-context implementation](ContextImplementation.md)
- [Open-source preparation review](OpenSourceReview.md)
- [Historical development records](Archive/)

## Contributing

Open an issue or a focused pull request describing the problem, the change, and
how you verified it. Run relevant tests and a packaged build for app changes.
Use synthetic test data; keep meeting recordings, transcripts, credentials, and
signing keys out of commits, screenshots, and issue attachments. Review the
licenses of any added dependency or model. Do not commit generated build output.

This is a personal project. Contributions are welcome, but there is no promised
response time or release schedule.
