@preconcurrency import AVFoundation
import EarsCore
import Foundation

struct AudioChunk: Sendable {
    let source: AudioSource
    let samples: [Float]
    let timestamp: TimeInterval
}

struct SystemAudioTimestampClock {
    private var startedAtHostTime: UInt64?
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
    case invalidAudioFormat
    case conversionFailed
    case systemAudioPermissionDenied
    case systemAudioCaptureFailed(String)

    var errorDescription: String? {
        switch self {
        case .noMicrophone: "The default microphone does not provide a usable audio format."
        case .invalidAudioFormat: "Audio capture returned an unsupported audio format."
        case .conversionFailed: "Audio could not be converted to the transcription format."
        case .systemAudioPermissionDenied:
            "System Audio Recording permission is required. Grant Ears access in System Settings, then try again."
        case let .systemAudioCaptureFailed(message): message
        }
    }
}

final class AudioCaptureService: @unchecked Sendable {
    typealias ChunkHandler = @Sendable (AudioChunk) -> Void

    private let outputQueue = DispatchQueue(label: "com.ears.capture.output", qos: .userInitiated)
    private let lock = NSLock()
    private var systemCapture: CoreAudioSystemCapture?
    private var microphoneEngine: AVAudioEngine?
    private var converters: [AudioSource: AVAudioConverter] = [:]
    private var recoveryFiles: [AudioSource: AVAudioFile] = [:]
    private var handler: ChunkHandler?
    private var systemTimestampClock = SystemAudioTimestampClock()
    private var microphoneStartedAt: AVAudioFramePosition?
    private var failureHandler: (@Sendable (String) -> Void)?

    func start(
        microphoneURL: URL,
        systemURL: URL,
        handler: @escaping ChunkHandler,
        failureHandler: @escaping @Sendable (String) -> Void
    ) async throws {
        let systemCapture = CoreAudioSystemCapture()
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
            lock.withLock {
                self.handler = handler
                self.failureHandler = failureHandler
                recoveryFiles[.me] = microphoneRecoveryFile
                recoveryFiles[.others] = systemRecoveryFile
            }

            try systemCapture.start(
                handler: { [weak self] buffer, hostTime in
                    guard let self else { return }
                    self.outputQueue.async { [weak self] in
                        self?.processSystemAudio(buffer, hostTime: hostTime)
                    }
                },
                failureHandler: { [weak self] error in
                    guard let self else { return }
                    let failureHandler = self.lock.withLock { self.failureHandler }
                    failureHandler?(error.localizedDescription)
                }
            )
            lock.withLock { self.systemCapture = systemCapture }
            try startMicrophoneCapture()
        } catch {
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

    func stop() async throws {
        let (microphoneEngine, systemCapture) = lock.withLock {
            let microphone = self.microphoneEngine
            let system = self.systemCapture
            self.microphoneEngine = nil
            return (microphone, system)
        }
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
        lock.withLock {
            if !preservingSystemCapture { self.systemCapture = nil }
            self.microphoneEngine = nil
            self.handler = nil
            self.failureHandler = nil
            self.converters.removeAll()
            self.recoveryFiles.removeAll()
            self.systemTimestampClock = SystemAudioTimestampClock()
            self.microphoneStartedAt = nil
        }
    }

    private func processSystemAudio(_ buffer: AVAudioPCMBuffer, hostTime: UInt64) {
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

    private func startMicrophoneCapture() throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AudioCaptureError.noMicrophone
        }

        input.installTap(onBus: 0, bufferSize: 1_024, format: format) { [weak self] buffer, time in
            guard let self, let copiedBuffer = Self.copy(buffer) else { return }
            let sampleTime = time.sampleTime
            let sampleRate = format.sampleRate
            self.outputQueue.async { [weak self] in
                self?.processMicrophone(copiedBuffer, sampleTime: sampleTime, sampleRate: sampleRate)
            }
        }
        engine.prepare()
        lock.withLock { microphoneEngine = engine }
        try engine.start()
    }

    private func processMicrophone(
        _ buffer: AVAudioPCMBuffer,
        sampleTime: AVAudioFramePosition,
        sampleRate: Double
    ) {
        do {
            let start = lock.withLock { () -> AVAudioFramePosition in
                if microphoneStartedAt == nil { microphoneStartedAt = sampleTime }
                return microphoneStartedAt!
            }
            let samples = try convert(buffer, source: .me)
            guard !samples.isEmpty else { return }
            let seconds = max(0, Double(sampleTime - start) / sampleRate)
            handler?(AudioChunk(source: .me, samples: samples, timestamp: seconds))
        } catch {
            failureHandler?(error.localizedDescription)
        }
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
