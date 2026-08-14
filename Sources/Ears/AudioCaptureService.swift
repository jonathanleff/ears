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
    case invalidAudioFormat
    case conversionFailed

    var errorDescription: String? {
        switch self {
        case .noDisplay: "No display is available for system-audio capture."
        case .noMicrophone: "The default microphone does not provide a usable audio format."
        case .invalidAudioFormat: "ScreenCaptureKit returned an unsupported audio format."
        case .conversionFailed: "Audio could not be converted to the transcription format."
        }
    }
}

final class AudioCaptureService: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    typealias ChunkHandler = @Sendable (AudioChunk) -> Void

    // Keep microphone capture independent: ScreenCaptureKit can terminate its
    // microphone session immediately for an active Bluetooth default device.
    static let screenCaptureOutputTypes: [SCStreamOutputType] = [.audio]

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
    private let lock = NSLock()
    private var stream: SCStream?
    private var microphoneEngine: AVAudioEngine?
    private var converters: [AudioSource: AVAudioConverter] = [:]
    private var recoveryFiles: [AudioSource: AVAudioFile] = [:]
    private var handler: ChunkHandler?
    private var startedAt: CMTime?
    private var microphoneStartedAt: AVAudioFramePosition?
    private var failureHandler: (@Sendable (String) -> Void)?

    func start(
        microphoneURL: URL,
        systemURL: URL,
        handler: @escaping ChunkHandler,
        failureHandler: @escaping @Sendable (String) -> Void
    ) async throws {
        self.handler = handler
        self.failureHandler = failureHandler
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
        recoveryFiles[.me] = try AVAudioFile(
            forWriting: microphoneURL,
            settings: recoveryFormat.settings,
            commonFormat: .pcmFormatInt16,
            interleaved: false
        )
        recoveryFiles[.others] = try AVAudioFile(
            forWriting: systemURL,
            settings: recoveryFormat.settings,
            commonFormat: .pcmFormatInt16,
            interleaved: false
        )

        let captureStream = SCStream(filter: filter, configuration: configuration, delegate: self)
        for outputType in Self.screenCaptureOutputTypes {
            try captureStream.addStreamOutput(self, type: outputType, sampleHandlerQueue: outputQueue)
        }
        stream = captureStream
        try await captureStream.startCapture()
        try startMicrophoneCapture()
    }

    func stop() async throws {
        defer { clearCaptureState() }
        let microphoneEngine = lock.withLock { self.microphoneEngine }
        microphoneEngine?.inputNode.removeTap(onBus: 0)
        microphoneEngine?.stop()
        var stopError: Error?
        do {
            if let stream { try await stream.stopCapture() }
        } catch {
            stopError = error
        }
        outputQueue.sync {}
        if let stopError { throw stopError }
    }

    private func clearCaptureState() {
        lock.withLock {
            self.stream = nil
            self.microphoneEngine = nil
            self.handler = nil
            self.failureHandler = nil
            self.converters.removeAll()
            self.recoveryFiles.removeAll()
            self.startedAt = nil
            self.microphoneStartedAt = nil
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        failureHandler?(error.localizedDescription)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        let source: AudioSource
        switch type {
        case .audio: source = .others
        case .microphone: source = .me
        default: return
        }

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
