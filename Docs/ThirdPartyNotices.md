# Third-party software and models

The [MIT license for Ears](../LICENSE) does not relicense third-party dependencies
or downloaded models. Their own terms and notices continue to apply.

## Direct libraries

| Component | License |
| --- | --- |
| [WhisperKit 1.1.0](https://github.com/argmaxinc/WhisperKit/tree/1e2a163736dfa5a198e637ae44c114e1c6d5cc2d) | MIT |
| [FluidAudio 0.15.5](https://github.com/FluidInference/FluidAudio/tree/19600a485baa4998812e4654b70d2bab8f2c9949) | Apache-2.0 |
| [Google Sign-In 9.0.0](https://github.com/google/GoogleSignIn-iOS/tree/3996d908c7b3ce8a87d39c808f9a6b2a08fbe043) | Apache-2.0 |

Exact direct and transitive versions are recorded in [Package.resolved](../Package.resolved).
The source checkouts include their license texts. Redistributors must preserve the
applicable license and attribution notices.

## Transitive packages

| Component | Version | License |
| --- | --- | --- |
| [app-check](https://github.com/google/app-check/tree/3e33dd27dd4c69bd81c7c81fe61d8ccf58846902) | 11.3.1 | Apache-2.0 |
| [appauth-ios](https://github.com/openid/AppAuth-iOS/tree/a7caeda164dc5108bf4649472b28a5af65dc6f33) | 2.1.0 | Apache-2.0 |
| [googleutilities](https://github.com/google/GoogleUtilities/tree/9f183ae842be978784f2963a343682e0c46d8fb3) | 8.1.2 | Apache-2.0 |
| [gtm-session-fetcher](https://github.com/google/gtm-session-fetcher/tree/a2ab612cb980066ee56d90d60d8462992c07f24b) | 3.5.0 | Apache-2.0 |
| [gtmappauth](https://github.com/google/GTMAppAuth/tree/56e0ccf09a6dd29dc7e68bdf729598240ca8aa16) | 5.0.0 | Apache-2.0 |
| [interop-ios-for-google-sdks](https://github.com/google/interop-ios-for-google-sdks/tree/040d087ac2267d2ddd4cca36c757d1c6a05fdbfe) | 101.0.0 | Apache-2.0 |
| [promises](https://github.com/google/promises/tree/f4a19a3c313dc2616c70bb49d29a799fb16be837) | 2.4.1 | Apache-2.0 |
| [swift-argument-parser](https://github.com/apple/swift-argument-parser/tree/6a52f3251125d74daf04fcbd5e6f08a75d074382) | 1.8.2 | Apache-2.0 with Swift Runtime Library Exception |

## Models

- [WhisperKit Core ML models](https://huggingface.co/argmaxinc/whisperkit-coreml): MIT; attribution to OpenAI and Argmax.
- [FluidInference speaker diarization Core ML models](https://huggingface.co/FluidInference/speaker-diarization-coreml): Community-1 artifacts are CC BY 4.0; legacy artifacts have their own scope (MIT segmentation and CC BY 4.0 WeSpeaker). Attribution: FluidInference and the upstream pyannote/WeSpeaker authors; see the repository’s [NOTICE](https://huggingface.co/FluidInference/speaker-diarization-coreml/blob/main/NOTICE.md) for the artifact-specific attribution.
- Ears uses the high-context **Sortformer v2.1** conversion from [FluidInference](https://huggingface.co/FluidInference/diar-streaming-sortformer-coreml), derived from [NVIDIA Sortformer v2.1](https://huggingface.co/nvidia/diar_streaming_sortformer_4spk-v2.1), whose upstream license is the NVIDIA Open Model License. Attribution: NVIDIA and FluidInference. The conversion repository hosts multiple variants and currently labels its collection CC BY 4.0; that label does not replace the v2.1 upstream terms. Preserve both the conversion attribution and the applicable upstream license when redistributing artifacts.

Model assets, including the NVIDIA-licensed Sortformer model, are downloaded only during the explicit **Download Models** or **Verify or Repair Models…** actions. Local inference keeps audio and speaker analysis on the Mac. Optional export, sync, and coaching have separate [data-sharing behavior](Privacy.md).
