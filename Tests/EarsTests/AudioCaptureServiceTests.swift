import AVFoundation
import CoreAudio
import Foundation
import Testing
@testable import Ears

@Test func systemAudioUsesPrivateUnmutedGlobalTap() {
    let description = CoreAudioSystemCapture.makeTapDescription(excludingProcess: 42)

    #expect(description.isPrivate)
    #expect(description.muteBehavior == .unmuted)
    #expect(description.isExclusive)
    #expect(description.isMixdown)
    #expect(!description.isMono)
    #expect(description.processes == [42])
}

@Test func aggregateDeviceIsPrivateAndStartsWithoutWaitingForTappedAudio() {
    let aggregateUID = "com.ears.tests.aggregate"
    let description = CoreAudioSystemCapture.makeAggregateDescription(
        tapUID: "com.ears.tests.tap",
        aggregateUID: aggregateUID
    )

    #expect(description[kAudioAggregateDeviceUIDKey] as? String == aggregateUID)
    #expect(description[kAudioAggregateDeviceIsPrivateKey] as? Bool == true)
    #expect(description[kAudioAggregateDeviceTapAutoStartKey] as? Bool == false)

    let taps = description[kAudioAggregateDeviceTapListKey] as? [[String: Any]]
    #expect(taps?.count == 1)
    #expect(taps?.first?[kAudioSubTapUIDKey] as? String == "com.ears.tests.tap")
    #expect(taps?.first?[kAudioSubTapDriftCompensationKey] as? Bool == true)
}

@Test func successfulSystemCaptureStopsAndDestroysResourcesInReverseOrder() throws {
    let hal = RecordingCoreAudioHAL()
    let capture = CoreAudioSystemCapture(hal: hal)

    try capture.start { _, _ in }
    try capture.stop()
    try capture.stop()

    #expect(hal.operations == [
        .currentProcess,
        .createTap,
        .createAggregate,
        .installIO,
        .installMonitoring,
        .startIO,
        .stopIO,
        .removeMonitoring,
        .removeIO,
        .destroyAggregate,
        .destroyTap,
    ])
}

@Test(arguments: StartupFailurePoint.allCases)
private func partialSystemCaptureStartupRollsBackCreatedResources(failingAt failure: StartupFailurePoint) {
    let hal = RecordingCoreAudioHAL(failingAt: failure.operation)
    let capture = CoreAudioSystemCapture(hal: hal)

    #expect(throws: (any Error).self) {
        try capture.start { _, _ in }
    }

    if !failure.expectedCleanup.isEmpty {
        #expect(Array(hal.operations.suffix(failure.expectedCleanup.count)) == failure.expectedCleanup)
    }
}

@Test func callbacksAreSuppressedAfterSystemCaptureStops() throws {
    let hal = RecordingCoreAudioHAL()
    let capture = CoreAudioSystemCapture(hal: hal)
    let callbackCount = LockedCounter()

    try capture.start { _, _ in callbackCount.increment() }
    hal.emitBuffer()
    try capture.stop()
    hal.emitBuffer()

    #expect(callbackCount.value == 1)
}

@Test func runtimeFailuresAreReportedOnlyWhileSystemCaptureIsActive() throws {
    let hal = RecordingCoreAudioHAL()
    let capture = CoreAudioSystemCapture(hal: hal)
    let failureCount = LockedCounter()

    try capture.start(handler: { _, _ in }) { _ in failureCount.increment() }
    hal.emitRuntimeFailure()
    hal.emitRuntimeFailure()
    try capture.stop()
    hal.emitRuntimeFailure()

    #expect(failureCount.value == 1)
}

@Test func runtimeFailureDuringStartupFailsAndRollsBackWithoutEscaping() {
    let hal = RecordingCoreAudioHAL(runtimeFailureDuringStart: true)
    let capture = CoreAudioSystemCapture(hal: hal)
    let failureCount = LockedCounter()
    var startFailed = false

    do {
        try capture.start(handler: { _, _ in }) { _ in failureCount.increment() }
    } catch {
        startFailed = true
    }
    if !startFailed { try? capture.stop() }

    #expect(startFailed)
    #expect(failureCount.value == 0)
    #expect(Array(hal.operations.suffix(5)) == [
        .stopIO,
        .removeMonitoring,
        .removeIO,
        .destroyAggregate,
        .destroyTap,
    ])
}

@Test func serviceStartupGateLatchesFailuresUntilStartupCompletes() {
    let gate = CaptureStartupFailureGate()
    let failure = AudioCaptureError.systemAudioCaptureFailed("Test startup boundary failure")

    #expect(!gate.shouldDeliver(failure))
    #expect(throws: (any Error).self) {
        try gate.finishStartup()
    }
}

@Test func serviceStartupGateForwardsFailuresAfterStartupCompletes() throws {
    let gate = CaptureStartupFailureGate()
    try gate.finishStartup()

    #expect(gate.shouldDeliver(
        AudioCaptureError.systemAudioCaptureFailed("Test runtime failure")
    ))
}

@Test func serviceRetriesPreservedSystemCaptureCleanupBeforeStartingAgain() async throws {
    let retainedHAL = RecordingCoreAudioHAL(failingOnceAt: .removeIO)
    let retainedCapture = CoreAudioSystemCapture(hal: retainedHAL)
    try retainedCapture.start { _, _ in }

    let replacementHAL = RecordingCoreAudioHAL(failingAt: .currentProcess)
    let service = AudioCaptureService(
        systemCapture: retainedCapture,
        systemCaptureFactory: { CoreAudioSystemCapture(hal: replacementHAL) }
    )
    await #expect(throws: (any Error).self) {
        try await service.stop()
    }

    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("ears-capture-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    await #expect(throws: (any Error).self) {
        try await service.start(
            microphoneURL: directory.appendingPathComponent("microphone.caf"),
            systemURL: directory.appendingPathComponent("system.caf"),
            handler: { _ in },
            failureHandler: { _ in }
        )
    }

    #expect(retainedHAL.operations.filter { $0 == .removeIO }.count == 2)
    #expect(retainedHAL.operations.suffix(2) == [.destroyAggregate, .destroyTap])
}

@Test(arguments: [
    TestHALOperation.stopIO,
    TestHALOperation.removeIO,
    TestHALOperation.removeMonitoring,
    TestHALOperation.destroyAggregate,
    TestHALOperation.destroyTap,
])
private func failedSystemCaptureCleanupCanBeRetried(failingOnceAt operation: TestHALOperation) throws {
    let hal = RecordingCoreAudioHAL(failingOnceAt: operation)
    let capture = CoreAudioSystemCapture(hal: hal)

    try capture.start { _, _ in }
    #expect(throws: (any Error).self) {
        try capture.stop()
    }
    try capture.stop()

    #expect(hal.operations.filter { $0 == operation }.count == 2)
    #expect(hal.operations.last == .destroyTap)
}

@Test func coreAudioPermissionFailureBecomesCapturePermissionError() {
    let error = CoreAudioHALFailure(
        operation: "Start system audio capture",
        status: kAudioDevicePermissionsError
    ).captureError

    guard case .systemAudioPermissionDenied = error else {
        Issue.record("Expected system-audio permission error, got \(error)")
        return
    }
}

@Test(arguments: [kAudioHardwareUnspecifiedError, OSStatus(-50), OSStatus(12345)])
func coreAudioFailurePreservesOperationAndStatus(status: OSStatus) {
    let error = CoreAudioHALFailure(operation: "Start system audio capture", status: status).captureError
    guard case .systemAudioCaptureFailed(let message) = error else {
        Issue.record("Expected system-audio capture failure, got \(error)")
        return
    }
    #expect(message == "Start system audio capture failed (OSStatus \(status))")
}

@Test @MainActor func permissionRecoveryLinksToSystemAudioRecordingSettings() {
    #expect(PermissionManager.systemAudioRecordingSettingsURL.absoluteString.contains("Privacy_AudioCapture"))
    #expect(!PermissionManager.systemAudioRecordingSettingsURL.absoluteString.contains("Privacy_ScreenCapture"))
}

@Test(arguments: [false, true])
func coreAudioBufferCopyPreservesStereoSamples(interleaved: Bool) throws {
    let format = try #require(AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 48_000,
        channels: 2,
        interleaved: interleaved
    ))
    let source = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
    source.frameLength = 4
    let sourceBuffers = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
    for bufferIndex in sourceBuffers.indices {
        let values = try #require(
            sourceBuffers[bufferIndex].mData?.assumingMemoryBound(to: Float.self)
        )
        let sampleCount = Int(sourceBuffers[bufferIndex].mDataByteSize) / MemoryLayout<Float>.size
        for sampleIndex in 0..<sampleCount {
            values[sampleIndex] = Float(bufferIndex * 10 + sampleIndex) + 0.25
        }
    }

    let copy = try #require(CoreAudioSystemCapture.copy(source.audioBufferList, format: format))
    let copiedBuffers = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)

    #expect(copy.frameLength == source.frameLength)
    #expect(copiedBuffers.count == sourceBuffers.count)
    for bufferIndex in sourceBuffers.indices {
        let sourceValues = try #require(
            sourceBuffers[bufferIndex].mData?.assumingMemoryBound(to: Float.self)
        )
        let copiedValues = try #require(
            copiedBuffers[bufferIndex].mData?.assumingMemoryBound(to: Float.self)
        )
        let sampleCount = Int(sourceBuffers[bufferIndex].mDataByteSize) / MemoryLayout<Float>.size
        #expect((0..<sampleCount).allSatisfy { sourceValues[$0] == copiedValues[$0] })
    }
}

@Test func systemAudioTimestampsNeverMoveBackward() {
    var clock = SystemAudioTimestampClock()
    let start = AVAudioTime.hostTime(forSeconds: 100)
    let later = AVAudioTime.hostTime(forSeconds: 101)
    let earlier = AVAudioTime.hostTime(forSeconds: 100.5)

    let first = clock.timestamp(for: start)
    let second = clock.timestamp(for: later)
    let third = clock.timestamp(for: earlier)

    #expect(first == 0)
    #expect(abs(second - 1) < 0.001)
    #expect(third == second)
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.withLock { count += 1 }
    }

    var value: Int { lock.withLock { count } }
}

private final class RecordingCoreAudioHAL: CoreAudioHAL, @unchecked Sendable {
    private let lock = NSLock()
    private let failingAt: TestHALOperation?
    private let failingOnceAt: TestHALOperation?
    private let runtimeFailureDuringStart: Bool
    private var didFailOnce = false
    private var callback: CoreAudioBufferHandler?
    private var runtimeFailureHandler: (@Sendable (Error) -> Void)?
    private(set) var operations: [TestHALOperation] = []

    init(
        failingAt: TestHALOperation? = nil,
        failingOnceAt: TestHALOperation? = nil,
        runtimeFailureDuringStart: Bool = false
    ) {
        self.failingAt = failingAt
        self.failingOnceAt = failingOnceAt
        self.runtimeFailureDuringStart = runtimeFailureDuringStart
    }

    func currentProcessObjectID() throws -> AudioObjectID? {
        try record(.currentProcess)
        return 99
    }

    func createTap(description: CATapDescription) throws -> CoreAudioTap {
        try record(.createTap)
        return CoreAudioTap(id: 10, uid: "tap", format: testFormat)
    }

    func createAggregateDevice(tapUID: String, aggregateUID: String) throws -> AudioObjectID {
        try record(.createAggregate)
        return 20
    }

    func installIO(on deviceID: AudioObjectID, handler: @escaping CoreAudioBufferHandler) throws {
        try record(.installIO)
        callback = handler
    }

    func installFailureMonitoring(
        on deviceID: AudioObjectID,
        failureHandler: @escaping @Sendable (Error) -> Void
    ) throws {
        try record(.installMonitoring)
        runtimeFailureHandler = failureHandler
    }

    func startIO(on deviceID: AudioObjectID) throws {
        try record(.startIO)
        if runtimeFailureDuringStart { emitRuntimeFailure() }
    }

    func stopIO(on deviceID: AudioObjectID) throws {
        try record(.stopIO)
    }

    func removeIO(from deviceID: AudioObjectID) throws {
        try record(.removeIO)
    }

    func removeFailureMonitoring(from deviceID: AudioObjectID) throws {
        try record(.removeMonitoring)
    }

    func destroyAggregateDevice(_ deviceID: AudioObjectID) throws {
        try record(.destroyAggregate)
    }

    func destroyTap(_ tapID: AudioObjectID) throws {
        try record(.destroyTap)
    }

    func emitBuffer() {
        let buffer = AVAudioPCMBuffer(pcmFormat: testFormat, frameCapacity: 16)!
        buffer.frameLength = 16
        lock.withLock { callback }?(buffer, 1)
    }

    func emitRuntimeFailure() {
        lock.withLock { runtimeFailureHandler }?(
            AudioCaptureError.systemAudioCaptureFailed("Test Core Audio failure")
        )
    }

    private func record(_ operation: TestHALOperation) throws {
        operations.append(operation)
        if operation == failingAt {
            throw CoreAudioHALFailure(operation: "test", status: kAudioHardwareUnspecifiedError)
        }
        if operation == failingOnceAt, !didFailOnce {
            didFailOnce = true
            throw CoreAudioHALFailure(operation: "test", status: kAudioHardwareUnspecifiedError)
        }
    }

    private var testFormat: AVAudioFormat {
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        )!
    }
}

private enum TestHALOperation: Equatable {
    case currentProcess
    case createTap
    case createAggregate
    case installIO
    case installMonitoring
    case startIO
    case stopIO
    case removeMonitoring
    case removeIO
    case destroyAggregate
    case destroyTap
}

private enum StartupFailurePoint: CaseIterable {
    case currentProcess
    case createTap
    case createAggregate
    case installIO
    case installMonitoring
    case startIO

    var operation: TestHALOperation {
        switch self {
        case .currentProcess: .currentProcess
        case .createTap: .createTap
        case .createAggregate: .createAggregate
        case .installIO: .installIO
        case .installMonitoring: .installMonitoring
        case .startIO: .startIO
        }
    }

    var expectedCleanup: [TestHALOperation] {
        switch self {
        case .currentProcess, .createTap: []
        case .createAggregate: [.destroyTap]
        case .installIO: [.destroyAggregate, .destroyTap]
        case .installMonitoring: [.removeMonitoring, .removeIO, .destroyAggregate, .destroyTap]
        case .startIO: [.removeMonitoring, .removeIO, .destroyAggregate, .destroyTap]
        }
    }
}
