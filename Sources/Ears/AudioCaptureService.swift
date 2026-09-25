@preconcurrency import AVFoundation
import EarsCore
import Foundation

struct AudioChunk: Sendable {
    let source: AudioSource
    let samples: [Float]
    let timestamp: TimeInterval
}

struct SystemAudioTimestampClock {
    private(set) var startedAtHostTime: UInt64?
    private var lastTimestamp: TimeInterval = 0

    mutating func timestamp(for hostTime: UInt64) -> TimeInterval {
        if startedAtHostTime == nil { startedAtHostTime = hostTime }
        let start = startedAtHostTime ?? hostTime
        let elapsed = max(
            0,
            AVAudioTime.seconds(forHostTime: hostTime)
                - AVAudioTime.seconds(forHostTime: start)
        )
        lastTimestamp = max(lastTimestamp, elapsed)
        return lastTimestamp
    }
}

enum AudioCaptureError: LocalizedError {
    case noMicrophone
    case captureStopped
    case invalidAudioFormat
    case conversionFailed
    case systemAudioPermissionDenied
    case systemAudioCaptureFailed(String)

    var errorDescription: String? {
        switch self {
        case .noMicrophone: "The default microphone does not provide a usable audio format."
        case .captureStopped: "Microphone capture was stopped before the restart could complete."
        case .invalidAudioFormat: "Audio capture returned an unsupported audio format."
        case .conversionFailed: "Audio could not be converted to the transcription format."
        case .systemAudioPermissionDenied:
            "System Audio Recording permission is required. Grant Ears access in System Settings, then try again."
        case let .systemAudioCaptureFailed(message): message
        }
    }
}

final class CaptureStartupFailureGate: @unchecked Sendable {
    private enum Phase {
        case starting
        case active
        case cancelled
    }

    private let lock = NSLock()
    private var phase: Phase = .starting
    private var pendingFailure: Error?

    func shouldDeliver(_ error: Error) -> Bool {
        lock.withLock {
            switch phase {
            case .starting:
                if pendingFailure == nil { pendingFailure = error }
                return false
            case .active:
                return true
            case .cancelled:
                return false
            }
        }
    }

    func finishStartup() throws {
        let failure = lock.withLock { () -> Error? in
            if let pendingFailure {
                phase = .cancelled
                return pendingFailure
            }
            guard phase == .starting else { return nil }
            phase = .active
            return nil
        }
        if let failure { throw failure }
    }

    func cancel() {
        lock.withLock { phase = .cancelled }
    }
}

/// The capture operations AppModel drives, so tests can run a recording without audio
/// hardware.
protocol AudioCapturing: Sendable {
    func start(
        microphoneURL: URL,
        systemURL: URL,
        handler: @escaping @Sendable (AudioChunk) -> Void,
        failureHandler: @escaping @Sendable (String) -> Void,
        eventHandler: @escaping @Sendable (AudioCaptureDiagnosticEvent) -> Void
    ) async throws
    func stop() async throws
    /// Seconds between the system track's first captured sample and the microphone's,
    /// once both have arrived. `stop()` resets it, so read it before stopping.
    var microphoneStartDelay: TimeInterval? { get }
}

extension AudioCaptureService: AudioCapturing {}

final class AudioCaptureService: @unchecked Sendable {
    typealias ChunkHandler = @Sendable (AudioChunk) -> Void
    typealias CaptureEventHandler = @Sendable (AudioCaptureDiagnosticEvent) -> Void
    typealias SystemCaptureFactory = @Sendable () -> CoreAudioSystemCapture

    private static let maxRestartAttempts: Int = 2
    private static let callbackWatchdogInterval: TimeInterval = 0.5
    private static let callbackWatchdogThreshold: TimeInterval = 1.8
    private static let restartBackoffNanoseconds: UInt64 = 150_000_000

    private let outputQueue = DispatchQueue(label: "com.ears.capture.output", qos: .userInitiated)
    private let eventQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.ears.capture.events"
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    private let diagnosticsQueue = DispatchQueue(label: "com.ears.capture.diagnostics", qos: .utility)
    private let systemCaptureFactory: SystemCaptureFactory
    private let lock = NSLock()
    private var systemCapture: CoreAudioSystemCapture?
    private var microphoneEngine: AVAudioEngine?
    private var converters: [AudioSource: AVAudioConverter] = [:]
    private var recoveryFiles: [AudioSource: AVAudioFile] = [:]
    private var handler: ChunkHandler?
    private var eventHandler: CaptureEventHandler?
    private var systemTimestampClock = SystemAudioTimestampClock()
    private var hasStreamStarted = false
    private var microphoneStartedAt: AVAudioFramePosition?
    private var microphoneFrameOffset: AVAudioFramePosition = 0
    private var microphoneStartedHostTime: UInt64?
    private var microphoneHostOffsetSeconds: TimeInterval = 0
    private var microphoneLastHostTime: UInt64?
    private var microphoneLastSampleTime: AVAudioFramePosition?
    private var microphoneLastFrameLength: AVAudioFrameCount = 0
    private var microphoneLastSampleRate: Double = 0
    private var failureHandler: (@Sendable (String) -> Void)?
    private var isStopping = false
    private var isRestarting = false
    private var restartFailureCount = 0
    private var restartTask: Task<Void, Never>?
    private var configurationChangeObserver: NSObjectProtocol?
    private var watchdog: DispatchSourceTimer?
    private var watchdogWarningObserved = false
    private var lastMicrophoneCallbackAt = Date()

    init(
        systemCapture: CoreAudioSystemCapture? = nil,
        systemCaptureFactory: @escaping SystemCaptureFactory = { CoreAudioSystemCapture() }
    ) {
        self.systemCapture = systemCapture
        self.systemCaptureFactory = systemCaptureFactory
    }

    func start(
        microphoneURL: URL,
        systemURL: URL,
        handler: @escaping ChunkHandler,
        failureHandler: @escaping @Sendable (String) -> Void,
        eventHandler: @escaping @Sendable (AudioCaptureDiagnosticEvent) -> Void = { _ in }
    ) async throws {
        try finishPendingSystemCaptureCleanup()
        let systemCapture = systemCaptureFactory()
        let startupFailureGate = CaptureStartupFailureGate()
        lock.withLock {
            isStopping = false
            isRestarting = false
            hasStreamStarted = true
            systemTimestampClock = SystemAudioTimestampClock()
            microphoneStartedAt = nil
            microphoneFrameOffset = 0
            microphoneStartedHostTime = nil
            microphoneHostOffsetSeconds = 0
            microphoneLastHostTime = nil
            microphoneLastSampleTime = nil
            microphoneLastFrameLength = 0
            microphoneLastSampleRate = 0
            lastMicrophoneCallbackAt = Date()
            watchdogWarningObserved = false
            restartFailureCount = 0
            self.handler = handler
            self.eventHandler = eventHandler
            self.failureHandler = failureHandler
            self.converters.removeAll()
            self.recoveryFiles.removeAll()
        }
        do {
            let recoveryFormat = AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: 16_000,
                channels: 1,
                interleaved: false
            )!
            let microphoneRecoveryFile = try AVAudioFile(
                forWriting: microphoneURL,
                settings: recoveryFormat.settings,
                commonFormat: .pcmFormatInt16,
                interleaved: false
            )
            let systemRecoveryFile = try AVAudioFile(
                forWriting: systemURL,
                settings: recoveryFormat.settings,
                commonFormat: .pcmFormatInt16,
                interleaved: false
            )
            setRecoveryFile(microphoneRecoveryFile, for: .me)
            setRecoveryFile(systemRecoveryFile, for: .others)

            try systemCapture.start(
                handler: { [weak self] buffer, hostTime in
                    guard let self else { return }
                    self.outputQueue.async { [weak self] in
                        self?.processSystemAudio(buffer, hostTime: hostTime)
                    }
                },
                failureHandler: { [weak self] error in
                    guard let self, startupFailureGate.shouldDeliver(error) else { return }
                    let failureHandler = self.lock.withLock { self.failureHandler }
                    failureHandler?(error.localizedDescription)
                }
            )
            lock.withLock { self.systemCapture = systemCapture }
            let engine = try startMicrophoneCapture()
            registerCaptureObservers(for: engine)
            startWatchdog()
            try startupFailureGate.finishStartup()
        } catch {
            startupFailureGate.cancel()
            var systemCleanupFailed = false
            do {
                try systemCapture.stop()
            } catch {
                systemCleanupFailed = true
            }
            let microphoneEngine = lock.withLock { () -> AVAudioEngine? in
                let current = self.microphoneEngine
                self.microphoneEngine = nil
                return current
            }
            microphoneEngine?.inputNode.removeTap(onBus: 0)
            microphoneEngine?.stop()
            outputQueue.sync {}
            if systemCleanupFailed {
                lock.withLock { self.systemCapture = systemCapture }
            }
            clearCaptureState(preservingSystemCapture: systemCleanupFailed)
            throw error
        }
    }

    private func finishPendingSystemCaptureCleanup() throws {
        let pendingCapture = try lock.withLock { () throws -> CoreAudioSystemCapture? in
            guard !hasStreamStarted else {
                throw AudioCaptureError.systemAudioCaptureFailed(
                    "System audio capture is already running."
                )
            }
            return systemCapture
        }
        guard let pendingCapture else { return }
        try pendingCapture.stop()
        lock.withLock {
            if systemCapture === pendingCapture { systemCapture = nil }
        }
    }

    /// Seconds between the system track's first captured sample and the
    /// microphone's, once both have arrived. Each track is timestamped from its
    /// own first buffer, and the system tap starts before the microphone engine,
    /// so this is the gap the speaker-echo filter must correct for. Read it
    /// before `stop()`, which resets both clocks.
    var microphoneStartDelay: TimeInterval? {
        lock.withLock {
            guard let system = systemTimestampClock.startedAtHostTime,
                  let microphone = microphoneStartedHostTime else { return nil }
            return AVAudioTime.seconds(forHostTime: microphone) - AVAudioTime.seconds(forHostTime: system)
        }
    }

    func stop() async throws {
        let pendingRestartTask = lock.withLock {
            isStopping = true
            hasStreamStarted = false
            restartFailureCount = 0
            isRestarting = false
            let task = restartTask
            restartTask = nil
            return task
        }
        pendingRestartTask?.cancel()
        if let pendingRestartTask {
            await pendingRestartTask.value
        }

        stopWatchdog()
        removeCaptureObservers()
        let captures = lock.withLock { () -> (AVAudioEngine?, CoreAudioSystemCapture?) in
            let currentEngine = self.microphoneEngine
            let currentSystemCapture = self.systemCapture
            self.microphoneEngine = nil
            return (currentEngine, currentSystemCapture)
        }
        let microphoneEngine = captures.0
        let systemCapture = captures.1
        microphoneEngine?.inputNode.removeTap(onBus: 0)
        microphoneEngine?.stop()
        var stopError: Error?
        do {
            try systemCapture?.stop()
        } catch {
            stopError = error
        }
        outputQueue.sync {}
        clearCaptureState(preservingSystemCapture: stopError != nil)
        if let stopError { throw stopError }
    }

    private func clearCaptureState(preservingSystemCapture: Bool = false) {
        stopWatchdog()
        removeCaptureObservers()
        let engine = lock.withLock { () -> AVAudioEngine? in
            let currentEngine = microphoneEngine
            microphoneEngine = nil
            return currentEngine
        }
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }

        lock.withLock {
            if !preservingSystemCapture { self.systemCapture = nil }
            self.handler = nil
            self.eventHandler = nil
            self.failureHandler = nil
            self.converters.removeAll()
            self.recoveryFiles.removeAll()
            self.systemTimestampClock = SystemAudioTimestampClock()
            self.hasStreamStarted = false
            self.microphoneStartedAt = nil
            self.microphoneFrameOffset = 0
            self.microphoneStartedHostTime = nil
            self.microphoneHostOffsetSeconds = 0
            self.microphoneLastHostTime = nil
            self.microphoneLastSampleTime = nil
            self.microphoneLastFrameLength = 0
            self.microphoneLastSampleRate = 0
            self.lastMicrophoneCallbackAt = Date()
            self.watchdogWarningObserved = false
            self.isRestarting = false
            self.restartTask = nil
        }
    }

    private func processSystemAudio(_ buffer: AVAudioPCMBuffer, hostTime: UInt64) {
        guard lock.withLock({ hasStreamStarted && !isStopping }) else { return }
        let handler = lock.withLock { self.handler }
        let failureHandler = lock.withLock { self.failureHandler }

        do {
            let samples = try convert(buffer, source: .others)
            guard !samples.isEmpty else { return }
            let seconds = lock.withLock {
                systemTimestampClock.timestamp(for: hostTime)
            }
            handler?(AudioChunk(source: .others, samples: samples, timestamp: seconds))
        } catch {
            failureHandler?(error.localizedDescription)
        }
    }

    private func startMicrophoneCapture() throws -> AVAudioEngine {
        let previousEngine = lock.withLock { () -> AVAudioEngine? in
            let current = microphoneEngine
            microphoneEngine = nil
            return current
        }
        if let previousEngine {
            previousEngine.inputNode.removeTap(onBus: 0)
            previousEngine.stop()
        }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AudioCaptureError.noMicrophone
        }
        guard lock.withLock({ hasStreamStarted && !isStopping }) else { throw AudioCaptureError.captureStopped }

        input.installTap(onBus: 0, bufferSize: 1_024, format: format) { [weak self] buffer, time in
            guard let self, let copiedBuffer = Self.copy(buffer) else { return }
            let sampleTime = time.sampleTime
            let sampleRate = format.sampleRate
            let hostTime = time.hostTime
            self.outputQueue.async { [weak self] in
                self?.processMicrophone(
                    copiedBuffer,
                    sampleTime: sampleTime,
                    sampleRate: sampleRate,
                    hostTime: hostTime
                )
            }
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }

        lock.withLock {
            microphoneEngine = engine
        }

        emitCaptureEvent(
            .init(
                kind: .identitySnapshot,
                severity: .info,
                details: captureIdentity(from: format)
            )
        )
        return engine
    }

    private func processMicrophone(
        _ buffer: AVAudioPCMBuffer,
        sampleTime: AVAudioFramePosition,
        sampleRate: Double,
        hostTime: UInt64
    ) {
        let failureHandler = lock.withLock { self.failureHandler }
        let handler = lock.withLock { self.handler }
        do {
            guard sampleRate > 0 else {
                throw AudioCaptureError.invalidAudioFormat
            }
            let result = lock.withLock { () -> (TimeInterval, AVAudioFramePosition?)? in
                guard hasStreamStarted && !isStopping else { return nil }
                if microphoneStartedAt == nil {
                    microphoneStartedAt = sampleTime
                    microphoneLastSampleRate = sampleRate
                }

                let sessionStart: AVAudioFramePosition = microphoneStartedAt ?? sampleTime
                let isValidHostTime = hostTime > 0
                if let lastSampleTime = microphoneLastSampleTime, sampleTime < lastSampleTime {
                    let delta = (lastSampleTime + AVAudioFramePosition(microphoneLastFrameLength)) - sampleTime
                    if delta > 0 {
                        let referenceRate = max(1, microphoneLastSampleRate)
                        let translatedDelta = (Double(delta) * sampleRate) / referenceRate
                        microphoneFrameOffset += AVAudioFramePosition(translatedDelta.rounded())
                    }
                }

                if isValidHostTime {
                    if microphoneStartedHostTime == nil {
                        microphoneStartedHostTime = hostTime
                    }
                    if let lastHostTime = microphoneLastHostTime, hostTime < lastHostTime {
                        let lastHostSeconds = AVAudioTime.seconds(forHostTime: lastHostTime)
                        let currentHostSeconds = AVAudioTime.seconds(forHostTime: hostTime)
                        let backwardSeconds = lastHostSeconds - currentHostSeconds
                        if backwardSeconds > 0 {
                            microphoneHostOffsetSeconds += backwardSeconds
                        }
                    }
                    microphoneLastHostTime = hostTime
                }

                var warning: AVAudioFramePosition?
                if let lastSampleTime = microphoneLastSampleTime, sampleTime < lastSampleTime {
                    let delta = (lastSampleTime + AVAudioFramePosition(microphoneLastFrameLength)) - sampleTime
                    if delta > 0 {
                        warning = delta
                    }
                }
                microphoneLastSampleTime = sampleTime
                microphoneLastFrameLength = AVAudioFrameCount(buffer.frameLength)
                microphoneLastSampleRate = sampleRate
                lastMicrophoneCallbackAt = Date()
                watchdogWarningObserved = false

                let seconds: TimeInterval
                if isValidHostTime, let startedHostTime = microphoneStartedHostTime {
                    let startedHostSeconds = AVAudioTime.seconds(forHostTime: startedHostTime)
                    let hostSeconds = AVAudioTime.seconds(forHostTime: hostTime)
                    seconds = max(0, hostSeconds - startedHostSeconds + microphoneHostOffsetSeconds)
                } else {
                    let cumulativeSampleTime = sampleTime + microphoneFrameOffset
                    seconds = max(0, Double(cumulativeSampleTime - sessionStart) / sampleRate)
                }
                return (seconds, warning)
            }
            guard let (timestamp, discontinuity) = result else { return }
            if let discontinuity {
                emitCaptureEvent(
                    .init(
                        kind: .timestampDiscontinuity,
                        severity: .warning,
                        details: "Microphone callback timestamp rolled over by \(discontinuity) frames."
                    )
                )
            }
            if sampleRate <= 0 {
                throw AudioCaptureError.invalidAudioFormat
            }

            let samples = try convert(buffer, source: .me)
            guard !samples.isEmpty else { return }

            handler?(AudioChunk(source: .me, samples: samples, timestamp: timestamp))
        } catch {
            failureHandler?(error.localizedDescription)
        }
    }

    private func startWatchdog() {
        stopWatchdog()
        let timer = DispatchSource.makeTimerSource(queue: outputQueue)
        timer.schedule(deadline: .now() + Self.callbackWatchdogInterval, repeating: Self.callbackWatchdogInterval)
        timer.setEventHandler { [weak self] in
            self?.evaluateCaptureWatchdog()
        }
        lock.withLock { watchdog = timer }
        timer.resume()
    }

    private func stopWatchdog() {
        let existing = lock.withLock {
            let current = watchdog
            watchdog = nil
            return current
        }
        existing?.cancel()
        lock.withLock {
            watchdogWarningObserved = false
            lastMicrophoneCallbackAt = Date()
        }
    }

    private func evaluateCaptureWatchdog() {
        let shouldRestart: Bool
        let reason: AudioCaptureDiagnosticEvent.Kind

        let now = Date()
        (shouldRestart, reason) = lock.withLock {
            guard !isStopping && hasStreamStarted && !watchdogWarningObserved else {
                return (false, .callbackStarvation)
            }
            if let engine = microphoneEngine, !engine.isRunning {
                watchdogWarningObserved = true
                return (true, .engineStopped)
            }
            if now.timeIntervalSince(lastMicrophoneCallbackAt) > Self.callbackWatchdogThreshold {
                watchdogWarningObserved = true
                return (true, .callbackStarvation)
            }
            return (false, .callbackStarvation)
        }

        guard shouldRestart else { return }

        let detail: String
        switch reason {
        case .engineStopped:
            detail = "Microphone capture engine stopped without an error."
        case .callbackStarvation:
            detail = "No microphone callbacks for \(Self.callbackWatchdogThreshold) seconds."
        default:
            detail = "Microphone capture appears stalled."
        }

        emitCaptureEvent(
            .init(
                kind: reason,
                severity: .warning,
                details: detail
            )
        )
        restartCapture(reason: detail)
    }

    private func registerCaptureObservers(for engine: AVAudioEngine) {
        removeCaptureObservers()
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: eventQueue
        ) { [weak self] _ in
            guard let self else { return }
            emitCaptureEvent(
                .init(
                    kind: .microphoneRouteChanged,
                    severity: .warning,
                    details: "Audio engine configuration changed; microphone route may have changed."
                )
            )
            restartCapture(reason: "Audio engine configuration change")
        }
        lock.withLock { configurationChangeObserver = observer }
    }

    private func removeCaptureObservers() {
        let observer = lock.withLock {
            let captured = configurationChangeObserver
            configurationChangeObserver = nil
            return captured
        }
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func restartCapture(reason: String) {
        var started = false
        lock.withLock {
            guard hasStreamStarted, !isStopping, !isRestarting else { return }
            isRestarting = true
            restartTask = Task { [weak self] in
                guard let self else { return }
                defer {
                    self.lock.withLock {
                        self.isRestarting = false
                        self.restartTask = nil
                    }
                }
                for attempt in 1...Self.maxRestartAttempts {
                    do {
                        try Task.checkCancellation()
                    } catch { return }

                    let shouldContinue = self.lock.withLock { self.hasStreamStarted && !self.isStopping }
                    guard shouldContinue else { return }

                    self.emitCaptureEvent(
                        .init(
                            kind: .restartAttempt,
                            severity: .warning,
                            details: "\(reason) (attempt \(attempt)/\(Self.maxRestartAttempts))"
                        )
                    )

                    do {
                        try self.teardownMicrophoneAndRestart()
                        self.lock.withLock {
                            self.restartFailureCount = 0
                            self.watchdogWarningObserved = false
                            self.lastMicrophoneCallbackAt = Date()
                        }
                        self.emitCaptureEvent(
                            .init(
                                kind: .restartSucceeded,
                                severity: .info,
                                details: "Microphone capture restarted."
                            )
                        )
                        return
                    } catch {
                        if attempt < Self.maxRestartAttempts {
                            try? await Task.sleep(nanoseconds: Self.restartBackoffNanoseconds)
                        } else {
                            let failureMessage = "Microphone capture could not be restarted: \(error.localizedDescription)"
                            self.emitCaptureEvent(
                                .init(
                                    kind: .restartFailed,
                                    severity: .error,
                                    details: failureMessage
                                )
                            )
                            self.lock.withLock {
                                self.hasStreamStarted = false
                                self.restartFailureCount += 1
                            }
                        }
                    }
                }
            }
            started = true
        }
        guard started else { return }
    }

    private func teardownMicrophoneAndRestart() throws {
        stopWatchdog()
        let microphoneEngineToStop = lock.withLock {
            let current = microphoneEngine
            microphoneEngine = nil
            return current
        }
        microphoneEngineToStop?.inputNode.removeTap(onBus: 0)
        microphoneEngineToStop?.stop()
        outputQueue.sync {}
        removeCaptureObservers()
        try Task.checkCancellation()
        guard lock.withLock({ hasStreamStarted && !isStopping }) else {
            throw AudioCaptureError.captureStopped
        }
        let engine = try startMicrophoneCapture()
        registerCaptureObservers(for: engine)
        startWatchdog()
    }

    private func emitCaptureEvent(_ event: AudioCaptureDiagnosticEvent) {
        guard let handler = lock.withLock({ eventHandler }) else { return }
        diagnosticsQueue.async {
            handler(event)
        }
    }

    private func captureIdentity(from format: AVAudioFormat) -> String {
        "\(Int(format.sampleRate))hz \(format.channelCount)ch \(format.commonFormat)"
    }

    func setRecoveryFile(_ file: AVAudioFile?, for source: AudioSource) {
        lock.withLock { recoveryFiles[source] = file }
    }

    // Called serially on outputQueue; internal so deterministic buffers can
    // exercise the same conversion and recovery boundary without live devices.
    func convert(_ input: AVAudioPCMBuffer, source: AudioSource) throws -> [Float] {
        let sourceFormat = input.format

        let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let converter = try lock.withLock { () throws -> AVAudioConverter in
            if let existing = converters[source], existing.inputFormat == sourceFormat { return existing }
            guard let created = AVAudioConverter(from: sourceFormat, to: outputFormat) else {
                throw AudioCaptureError.conversionFailed
            }
            created.downmix = true
            converters[source] = created
            return created
        }

        let ratio = outputFormat.sampleRate / sourceFormat.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            throw AudioCaptureError.conversionFailed
        }
        let provider = OneShotAudioInput(input)
        var conversionError: NSError?
        let conversionStatus = converter.convert(to: output, error: &conversionError) { _, status in
            guard let buffer = provider.take() else {
                status.pointee = .noDataNow
                return nil
            }
            status.pointee = .haveData
            return buffer
        }
        guard conversionStatus != .error, conversionError == nil, let channel = output.floatChannelData?[0] else {
            throw conversionError ?? AudioCaptureError.conversionFailed
        }

        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
        try writeRecovery(samples, source: source)
        return samples
    }

    private static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else {
            return nil
        }
        copy.frameLength = buffer.frameLength
        let sourceBuffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let destinationBuffers = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for index in 0..<min(sourceBuffers.count, destinationBuffers.count) {
            guard let source = sourceBuffers[index].mData,
                  let destination = destinationBuffers[index].mData else { continue }
            let byteCount = Int(sourceBuffers[index].mDataByteSize)
            memcpy(destination, source, byteCount)
            destinationBuffers[index].mDataByteSize = sourceBuffers[index].mDataByteSize
        }
        return copy
    }

    private func writeRecovery(_ samples: [Float], source: AudioSource) throws {
        guard let file = lock.withLock({ recoveryFiles[source] }) else { return }
        let format = file.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let destination = buffer.int16ChannelData?[0] else { throw AudioCaptureError.conversionFailed }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for index in samples.indices {
            destination[index] = Int16(clamping: Int(samples[index] * Float(Int16.max)))
        }
        try file.write(from: buffer)
    }
}

private final class OneShotAudioInput: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: AVAudioPCMBuffer?

    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }

    func take() -> AVAudioPCMBuffer? {
        lock.withLock {
            defer { buffer = nil }
            return buffer
        }
    }
}
