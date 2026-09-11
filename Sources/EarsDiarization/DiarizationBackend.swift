import EarsCore
import Foundation

/// Per-finalization knobs forwarded to the diarizer.
public struct DiarizationOptions: Sendable, Equatable {
    /// Number of speakers on the diarized track. The Sortformer hybrid treats it as an
    /// upper bound on identities. FluidAudio VBx treats it as exact: in measurement its
    /// offline clusterer did not reliably respect min/max bounds and collapsed a room
    /// into one cluster unconstrained, so only an exact count separated the speakers.
    /// `nil` leaves clustering unconstrained.
    public var expectedSpeakerCount: Int?

    public init(expectedSpeakerCount: Int? = nil) {
        self.expectedSpeakerCount = expectedSpeakerCount
    }
}

public protocol SpeakerDiarizationBackend: Sendable {
    func prepareModels(allowDownload: Bool) async throws
    func diarize(fileURL: URL, options: DiarizationOptions) async throws -> [DiarizationRange]
    func resetSession() async
    /// Stage timings of the most recent `diarize` call, when the backend measures them.
    func lastTimings() async -> DiarizationTimingReport?
}

public extension SpeakerDiarizationBackend {
    func lastTimings() async -> DiarizationTimingReport? { nil }
}
