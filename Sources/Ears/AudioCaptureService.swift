@preconcurrency import AVFoundation
import CoreMedia
import EarsCore
import Foundation
import ScreenCaptureKit

struct AudioChunk: Sendable {
    let source: AudioSource
    let samples: [Float]
    let timestamp: TimeInterval
}

enum AudioCaptureError: LocalizedError {
    case noDisplay
    case noMicrophone
    case captureStopped
    case invalidAudioFormat
    case conversionFailed

    var errorDescription: String? {
        switch self {
        case .noDisplay: "No display is available for system-audio capture."
        case .noMicrophone: "The default microphone does not provide a usable audio format."
        case .captureStopped: "Microphone capture was stopped before the restart could complete."
        case .invalidAudioFormat: "ScreenCaptureKit returned an unsupported audio format."
        case .conversionFailed: "Audio could not be converted to the transcription format."
        }
    }
}

final class AudioCaptureService: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    typealias ChunkHandler = @Sendable (AudioChunk) -> Void
    typealias CaptureEventHandler = @Sendable (AudioCaptureDiagnosticEvent) -> Void

    // Keep microphone capture independent: ScreenCaptureKit can terminate its
    // microphone session immediately for an active Bluetooth default device.
    static let screenCaptureOutputTypes: [SCStreamOutputType] = [.audio]
    private static let maxRestartAttempts: Int = 2
    private static let callbackWatchdogInterval: TimeInterval = 0.5
    private static let callbackWatchdogThreshold: TimeInterval = 1.8
    private static let restartBackoffNanoseconds: UInt64 = 150_000_000

    static func makeStreamConfiguration() -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.captureMicrophone = false
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        return configuration
    }

    private let outputQueue = DispatchQueue(label: "com.ears.capture.output", qos: .userInitiated)
    private let eventQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.ears.capture.events"
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    private let controlQueue = DispatchQueue(label: "com.ears.capture.control", qos: .userInitiated)
    private let diagnosticsQueue = DispatchQueue(label: "com.ears.capture.diagnostics", qos: .utility)
    private let lock = NSLock()
    private var microphoneOutputURL: URL?
    private var systemOutputURL: URL?
    private var stream: SCStream?
    private var microphoneEngine: AVAudioEngine?
    private var converters: [AudioSource: AVAudioConverter] = [:]
    private var recoveryFiles: [AudioSource: AVAudioFile] = [:]
    private var handler: ChunkHandler?
    private var eventHandler: CaptureEventHandler?
    private var startedAt: CMTime?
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
    private var restartStreamStoppedUnexpectedly = false
    private var restartTask: Task<Void, Never>?
    private var intentionallyStoppedStreamIds: Set<ObjectIdentifier> = []
    private var configurationChangeObserver: NSObjectProtocol?
    private var watchdog: DispatchSourceTimer?
    private var watchdogWarningObserved = false
    private var lastMicrophoneCallbackAt = Date()

    func start(
        microphoneURL: URL,
        systemURL: URL,
        handler: @escaping ChunkHandler,
        failureHandler: @escaping @Sendable (String) -> Void,
        eventHandler: @escaping @Sendable (AudioCaptureDiagnosticEvent) -> Void = { _ in }
    ) async throws {
        try await resetAndStartCapture(
            microphoneURL: microphoneURL,
            systemURL: systemURL,
            handler: handler,
            failureHandler: failureHandler,
            eventHandler: eventHandler,
            isRestart: false
        )
    }

    private func resetAndStartCapture(
        microphoneURL: URL,
        systemURL: URL,
        handler: @escaping ChunkHandler,
        failureHandler: @escaping @Sendable (String) -> Void,
        eventHandler: @escaping @Sendable (AudioCaptureDiagnosticEvent) -> Void,
        isRestart: Bool
    ) async throws {
        lock.withLock {
            microphoneOutputURL = microphoneURL
            systemOutputURL = systemURL
            if !isRestart {
                isStopping = false
            }
            if !isRestart {
                isRestarting = false
            }
            hasStreamStarted = true
            if !isRestart {
                startedAt = nil
                microphoneStartedAt = nil
                microphoneFrameOffset = 0
                microphoneStartedHostTime = nil
                microphoneHostOffsetSeconds = 0
                microphoneLastHostTime = nil
                microphoneLastSampleTime = nil
                microphoneLastFrameLength = 0
                microphoneLastSampleRate = 0
            }
            lastMicrophoneCallbackAt = Date()
            watchdogWarningObserved = false
            restartFailureCount = 0
            self.handler = handler
            self.eventHandler = eventHandler
            self.failureHandler = failureHandler
            self.converters.removeAll()
            if !isRestart {
                self.recoveryFiles.removeAll()
            }
        }
        guard lock.withLock({ hasStreamStarted && !isStopping }) else { return }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else { throw AudioCaptureError.noDisplay }
        let ownApplication = content.applications.first { $0.processID == getpid() }
        let filter = SCContentFilter(
            display: display,
            excludingApplications: ownApplication.map { [$0] } ?? [],
            exceptingWindows: []
        )

        let configuration = Self.makeStreamConfiguration()

        let recoveryFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false)!
        let microphoneRecoveryFile: AVAudioFile?
        let systemRecoveryFile: AVAudioFile?
        if !isRestart {
            microphoneRecoveryFile = try AVAudioFile(
                forWriting: microphoneURL,
                settings: recoveryFormat.settings,
                commonFormat: .pcmFormatInt16,
                interleaved: false
            )
            systemRecoveryFile = try AVAudioFile(
                forWriting: systemURL,
                settings: recoveryFormat.settings,
                commonFormat: .pcmFormatInt16,
                interleaved: false
            )
        } else {
            microphoneRecoveryFile = nil
            systemRecoveryFile = nil
        }

        let captureStream = SCStream(filter: filter, configuration: configuration, delegate: self)
        for outputType in Self.screenCaptureOutputTypes {
            try captureStream.addStreamOutput(self, type: outputType, sampleHandlerQueue: outputQueue)
        }
        lock.withLock {
            stream = captureStream
            if let microphoneRecoveryFile, let systemRecoveryFile {
                recoveryFiles[.me] = microphoneRecoveryFile
                recoveryFiles[.others] = systemRecoveryFile
            }
        }
        guard lock.withLock({ hasStreamStarted && !isStopping }) else {
            try? await captureStream.stopCapture()
            return
        }

        try await captureStream.startCapture()
        startWatchdog()
        let engine = try startMicrophoneCapture()
        registerCaptureObservers(for: engine)
    }

    func stop() async throws {
        defer { clearCaptureState() }
        let pendingRestartTask = lock.withLock {
            isStopping = true
            hasStreamStarted = false
            restartFailureCount = 0
            isRestarting = false
            intentionallyStoppedStreamIds.removeAll()
            restartStreamStoppedUnexpectedly = false
            let task = restartTask
            restartTask = nil
            return task
        }
        pendingRestartTask?.cancel()
        if let pendingRestartTask {
            await pendingRestartTask.value
        }

        let microphoneEngine: AVAudioEngine? = lock.withLock {
            let currentEngine = self.microphoneEngine
            self.microphoneEngine = nil
            isStopping = true
            hasStreamStarted = false
            restartFailureCount = 0
            return currentEngine
        }
        let streamToStop: SCStream? = lock.withLock {
            if let currentStream = stream {
                intentionallyStoppedStreamIds.insert(ObjectIdentifier(currentStream))
            }
            let currentStream = stream
            stream = nil
            return currentStream
        }
        microphoneEngine?.inputNode.removeTap(onBus: 0)
        microphoneEngine?.stop()
        controlQueue.sync {}
        var stopError: Error?
        do {
            if let streamToStop { try await streamToStop.stopCapture() }
        } catch {
            stopError = error
        }
        outputQueue.sync {}
        if let stopError { throw stopError }
    }

    private func clearCaptureState() {
        stopWatchdog()
        removeCaptureObservers()
        lock.withLock {
            intentionallyStoppedStreamIds.removeAll()
            restartStreamStoppedUnexpectedly = false
        }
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
            self.stream = nil
            self.handler = nil
            self.eventHandler = nil
            self.failureHandler = nil
            self.converters.removeAll()
            self.recoveryFiles.removeAll()
            self.startedAt = nil
            self.hasStreamStarted = false
            self.microphoneOutputURL = nil
            self.systemOutputURL = nil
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

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        emitCaptureEvent(
            .init(
                kind: .engineStopped,
                severity: .warning,
                details: "System capture stream stopped: \(error.localizedDescription)"
            )
        )

        enum StreamStopAction {
            case ignore
            case restart
        }
        let action = lock.withLock { () -> StreamStopAction? in
            guard let currentStream = self.stream, currentStream === stream else { return nil }
            let streamIdentifier = ObjectIdentifier(stream)
            if intentionallyStoppedStreamIds.contains(streamIdentifier) {
                intentionallyStoppedStreamIds.remove(streamIdentifier)
                return nil
            }
            if isRestarting {
                restartStreamStoppedUnexpectedly = true
                return nil
            }
            if !hasStreamStarted || isStopping {
                return nil
            }
            return .restart
        }

        guard let action else { return }
        if action == .restart {
            restartCapture(reason: "audio stream stopped")
            return
        }
        let shouldFail: (@Sendable (String) -> Void)? = lock.withLock {
            guard let currentStream = self.stream, currentStream === stream, !isStopping && !isRestarting else { return nil }
            return self.failureHandler
        }
        shouldFail?(error.localizedDescription)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        guard lock.withLock({ hasStreamStarted && !isStopping }) else { return }
        let source: AudioSource
        switch type {
        case .audio: source = .others
        case .microphone: source = .me
        default: return
        }
        let handler = lock.withLock { self.handler }
        let failureHandler = lock.withLock { self.failureHandler }

        do {
            let timestamp = sampleBuffer.presentationTimeStamp
            let sessionStart = lock.withLock { () -> CMTime in
                if startedAt == nil { startedAt = timestamp }
                return startedAt!
            }
            let samples = try convert(sampleBuffer, source: source)
            guard !samples.isEmpty else { return }
            let seconds = max(0, CMTimeGetSeconds(timestamp - sessionStart))
            handler?(AudioChunk(source: source, samples: samples, timestamp: seconds))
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
            guard
                let microphoneOutputURL,
                let systemOutputURL,
                let handler,
                let eventHandler,
                let failureHandler
            else {
                emitCaptureEvent(
                    .init(
                        kind: .restartFailed,
                        severity: .error,
                        details: "Microphone capture could not be restarted: capture session metadata is unavailable."
                    )
                )
                return
            }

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
                        try await self.teardownCaptureAndRestart(
                            microphoneURL: microphoneOutputURL,
                            systemURL: systemOutputURL,
                            handler: handler,
                            failureHandler: failureHandler,
                            eventHandler: eventHandler
                        )
                        let stoppedDuringRestart = self.lock.withLock {
                            defer { self.restartStreamStoppedUnexpectedly = false }
                            return self.restartStreamStoppedUnexpectedly
                        }
                        if stoppedDuringRestart {
                            throw AudioCaptureError.captureStopped
                        }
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

    private func teardownCaptureAndRestart(
        microphoneURL: URL,
        systemURL: URL,
        handler: @escaping ChunkHandler,
        failureHandler: @escaping @Sendable (String) -> Void,
        eventHandler: @escaping @Sendable (AudioCaptureDiagnosticEvent) -> Void
    ) async throws {
        stopWatchdog()
        let streamToStop = lock.withLock {
            let current = stream
            if let current {
                intentionallyStoppedStreamIds.insert(ObjectIdentifier(current))
            }
            stream = nil
            return current
        }
        if let streamToStop {
            do { try await streamToStop.stopCapture() } catch {
                emitCaptureEvent(
                    .init(
                        kind: .engineStopped,
                        severity: .warning,
                        details: "Microphone stream stop failed before restart: \(error.localizedDescription)"
                    )
                )
            }
        }

        let microphoneEngineToStop = lock.withLock {
            let current = microphoneEngine
            microphoneEngine = nil
            return current
        }
        microphoneEngineToStop?.inputNode.removeTap(onBus: 0)
        microphoneEngineToStop?.stop()
        outputQueue.sync {}
        removeCaptureObservers()

        try await resetAndStartCapture(
            microphoneURL: microphoneURL,
            systemURL: systemURL,
            handler: handler,
            failureHandler: failureHandler,
            eventHandler: eventHandler,
            isRestart: true
        )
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

    private func convert(_ sampleBuffer: CMSampleBuffer, source: AudioSource) throws -> [Float] {
        guard let description = sampleBuffer.formatDescription,
              let input = AVAudioPCMBuffer(
                pcmFormat: AVAudioFormat(cmAudioFormatDescription: description),
                frameCapacity: AVAudioFrameCount(sampleBuffer.numSamples)
              ) else { throw AudioCaptureError.invalidAudioFormat }
        input.frameLength = input.frameCapacity
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(sampleBuffer.numSamples),
            into: input.mutableAudioBufferList
        )
        guard status == noErr else { throw AudioCaptureError.conversionFailed }

        return try convert(input, source: source)
    }

    private func convert(_ input: AVAudioPCMBuffer, source: AudioSource) throws -> [Float] {
        let sourceFormat = input.format

        let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let converter = try lock.withLock { () throws -> AVAudioConverter in
            if let existing = converters[source], existing.inputFormat == sourceFormat { return existing }
            guard let created = AVAudioConverter(from: sourceFormat, to: outputFormat) else {
                throw AudioCaptureError.conversionFailed
            }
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
