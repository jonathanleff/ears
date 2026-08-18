# Third-party notices

## FluidAudio SDK

Ears uses [FluidAudio 0.15.5](https://github.com/FluidInference/FluidAudio), copyright FluidInference contributors, under the [Apache License 2.0](https://github.com/FluidInference/FluidAudio/blob/0.15.5/LICENSE).

## FluidInference speaker diarization Core ML models

Ears downloads the [FluidInference speaker diarization Core ML model assets](https://huggingface.co/FluidInference/speaker-diarization-coreml) without modification during explicit model setup.

- Creator and attribution: FluidInference
- License: [Creative Commons Attribution 4.0 International (CC BY 4.0)](https://creativecommons.org/licenses/by/4.0/)
- Changes: none; Ears consumes the published Core ML assets locally

The model output is used to assign session-local labels to remote speakers. No model output, embeddings, audio, or transcript content is sent to FluidInference by Ears.
