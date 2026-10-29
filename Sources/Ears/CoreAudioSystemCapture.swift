@preconcurrency import AVFoundation
@preconcurrency import CoreAudio
import Foundation

typealias CoreAudioBufferHandler = @Sendable (AVAudioPCMBuffer, UInt64) -> Void

struct CoreAudioTap {
    let id: AudioObjectID
    let uid: String
    let format: AVAudioFormat
}

struct CoreAudioHALFailure: LocalizedError {
    let operation: String
    let status: OSStatus

    var captureError: AudioCaptureError {
        if status == kAudioDevicePermissionsError {
            return .systemAudioPermissionDenied
        }
        // AudioHardwareError is marked macOS 15 in newer SDKs, but its Swift
        // symbols are absent on macOS 15.5. Even an error-only reference causes
        // dyld to abort at launch. Preserve the raw status without that overlay.
        return .systemAudioCaptureFailed("\(operation) failed (OSStatus \(status))")
    }

    var errorDescription: String? { captureError.errorDescription }
}

protocol CoreAudioHAL: AnyObject {
    func currentProcessObjectID() throws -> AudioObjectID?
    func createTap(description: CATapDescription) throws -> CoreAudioTap
    func createAggregateDevice(tapUID: String, aggregateUID: String) throws -> AudioObjectID
    func installIO(on deviceID: AudioObjectID, handler: @escaping CoreAudioBufferHandler) throws
    func installFailureMonitoring(
        on deviceID: AudioObjectID,
        failureHandler: @escaping @Sendable (Error) -> Void
    ) throws
    func startIO(on deviceID: AudioObjectID) throws
    func stopIO(on deviceID: AudioObjectID) throws
    func removeFailureMonitoring(from deviceID: AudioObjectID) throws
    func removeIO(from deviceID: AudioObjectID) throws
    func destroyAggregateDevice(_ deviceID: AudioObjectID) throws
    func destroyTap(_ tapID: AudioObjectID) throws
}

final class CoreAudioSystemCapture: @unchecked Sendable {
    private struct Resources {
        var tapID: AudioObjectID?
        var aggregateID: AudioObjectID?
        var ioInstalled = false
        var monitoringInstalled = false
        var ioStarted = false

        var isEmpty: Bool {
            tapID == nil && aggregateID == nil
                && !ioInstalled && !monitoringInstalled && !ioStarted
        }
    }

    private let hal: any CoreAudioHAL
    private let lock = NSLock()
    private var resources = Resources()
    private var callbackGeneration: UInt64 = 0
    private var acceptingCallbacks = false
    private var failureDelivered = false
    private var startupInProgress = false
    private var startupFailure: Error?

    init(hal: any CoreAudioHAL = CoreAudioHALAdapter()) {
        self.hal = hal
    }

    static func makeTapDescription(excludingProcess processID: AudioObjectID?) -> CATapDescription {
        let excludedProcesses = processID.map { [$0] } ?? []
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excludedProcesses)
        description.name = "Ears System Audio"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        return description
    }

    static func makeAggregateDescription(
        tapUID: String,
        aggregateUID: String
    ) -> [String: Any] {
        [
            kAudioAggregateDeviceNameKey: "Ears System Audio",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            // Starting must not wait indefinitely for the first audible system sample.
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: tapUID,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
    }

    func start(
        handler: @escaping CoreAudioBufferHandler,
        failureHandler: @escaping @Sendable (Error) -> Void = { _ in }
    ) throws {
        let generation = try lock.withLock { () throws -> UInt64 in
            guard resources.isEmpty else {
                throw AudioCaptureError.systemAudioCaptureFailed("System audio capture is already running.")
            }
            callbackGeneration &+= 1
            failureDelivered = false
            startupInProgress = true
            startupFailure = nil
            return callbackGeneration
        }

        var pending = Resources()
        do {
            let processID = try hal.currentProcessObjectID()
            let tap = try hal.createTap(
                description: Self.makeTapDescription(excludingProcess: processID)
            )
            pending.tapID = tap.id

            let aggregateUID = "com.jonathan.ears.system-audio.\(UUID().uuidString)"
            let aggregateID = try hal.createAggregateDevice(
                tapUID: tap.uid,
                aggregateUID: aggregateUID
            )
            pending.aggregateID = aggregateID

            try hal.installIO(on: aggregateID) { [weak self] buffer, hostTime in
                guard let self else { return }
                let shouldDeliver = self.lock.withLock {
                    self.acceptingCallbacks && self.callbackGeneration == generation
                }
                guard shouldDeliver else { return }
                handler(buffer, hostTime)
            }
            pending.ioInstalled = true

            pending.monitoringInstalled = true
            lock.withLock { acceptingCallbacks = true }
            try hal.installFailureMonitoring(on: aggregateID) { [weak self] error in
                guard let self else { return }
                let shouldDeliver = self.lock.withLock { () -> Bool in
                    guard self.acceptingCallbacks,
                          self.callbackGeneration == generation,
                          !self.failureDelivered else { return false }
                    self.failureDelivered = true
                    self.acceptingCallbacks = false
                    if self.startupInProgress {
                        self.startupFailure = error
                        return false
                    }
                    return true
                }
                guard shouldDeliver else { return }
                failureHandler(error)
            }
            if let startupFailure = lock.withLock({ self.startupFailure }) {
                throw startupFailure
            }
            do {
                try hal.startIO(on: aggregateID)
                pending.ioStarted = true
            } catch {
                lock.withLock { acceptingCallbacks = false }
                throw error
            }

            let startupFailure = lock.withLock { () -> Error? in
                startupInProgress = false
                if self.startupFailure == nil { resources = pending }
                return self.startupFailure
            }
            if let startupFailure { throw startupFailure }
        } catch {
            lock.withLock {
                acceptingCallbacks = false
                startupInProgress = false
            }
            let result = cleanup(pending)
            lock.withLock {
                resources = result.remaining
                startupFailure = nil
            }
            throw error
        }
    }

    func stop() throws {
        let captured = lock.withLock { () -> Resources in
            acceptingCallbacks = false
            return resources
        }
        guard !captured.isEmpty else { return }
        let result = cleanup(captured)
        lock.withLock { resources = result.remaining }
        if let error = result.error { throw error }
    }

    private func cleanup(_ captured: Resources) -> (remaining: Resources, error: Error?) {
        var remaining = captured
        var firstError: Error?
        if remaining.ioStarted, let aggregateID = remaining.aggregateID {
            do {
                try hal.stopIO(on: aggregateID)
                remaining.ioStarted = false
            } catch {
                firstError = firstError ?? error
            }
        }
        if remaining.monitoringInstalled, let aggregateID = remaining.aggregateID {
            do {
                try hal.removeFailureMonitoring(from: aggregateID)
                remaining.monitoringInstalled = false
            } catch {
                firstError = firstError ?? error
            }
        }
        if !remaining.ioStarted,
           remaining.ioInstalled,
           let aggregateID = remaining.aggregateID {
            do {
                try hal.removeIO(from: aggregateID)
                remaining.ioInstalled = false
                remaining.ioStarted = false
            } catch {
                firstError = firstError ?? error
            }
        }
        if !remaining.ioStarted,
           !remaining.ioInstalled,
           !remaining.monitoringInstalled,
           let aggregateID = remaining.aggregateID {
            do {
                try hal.destroyAggregateDevice(aggregateID)
                remaining.aggregateID = nil
            } catch {
                firstError = firstError ?? error
            }
        }
        if remaining.aggregateID == nil, let tapID = remaining.tapID {
            do {
                try hal.destroyTap(tapID)
                remaining.tapID = nil
            } catch {
                firstError = firstError ?? error
            }
        }
        return (remaining, firstError)
    }
}

private final class CoreAudioHALAdapter: CoreAudioHAL, @unchecked Sendable {
    private let callbackQueue = DispatchQueue(label: "com.ears.capture.system-audio", qos: .userInitiated)
    private var ioProcID: AudioDeviceIOProcID?
    private var tapFormat: AVAudioFormat?
    private var deviceAliveListenerInstalled = false
    private var serviceRestartListenerInstalled = false
    private let listenerLock = NSLock()
    private var runtimeFailureHandler: (@Sendable (Error) -> Void)?

    func currentProcessObjectID() throws -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var processID = getpid()
        var objectID = AudioObjectID(kAudioObjectUnknown)
        var objectSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &processID) { qualifier in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<pid_t>.size),
                qualifier,
                &objectSize,
                &objectID
            )
        }
        try check(status, operation: "Find Ears audio process")
        return objectID == kAudioObjectUnknown ? nil : objectID
    }

    func createTap(description: CATapDescription) throws -> CoreAudioTap {
        var tapID = AudioObjectID(kAudioObjectUnknown)
        try check(
            AudioHardwareCreateProcessTap(description, &tapID),
            operation: "Create system audio tap"
        )
        do {
            let uid = try tapUID(for: tapID)
            let format = try audioFormat(for: tapID)
            tapFormat = format
            return CoreAudioTap(id: tapID, uid: uid, format: format)
        } catch {
            _ = AudioHardwareDestroyProcessTap(tapID)
            throw error
        }
    }

    func createAggregateDevice(tapUID: String, aggregateUID: String) throws -> AudioObjectID {
        let description = CoreAudioSystemCapture.makeAggregateDescription(
            tapUID: tapUID,
            aggregateUID: aggregateUID
        )
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        try check(
            AudioHardwareCreateAggregateDevice(description as CFDictionary, &deviceID),
            operation: "Create system audio device"
        )
        return deviceID
    }

    func installIO(on deviceID: AudioObjectID, handler: @escaping CoreAudioBufferHandler) throws {
        guard let tapFormat else { throw AudioCaptureError.invalidAudioFormat }
        var createdIOProc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(
            &createdIOProc,
            deviceID,
            callbackQueue
        ) { _, inputData, inputTime, _, _ in
            guard let buffer = CoreAudioSystemCapture.copy(inputData, format: tapFormat) else { return }
            handler(buffer, inputTime.pointee.mHostTime)
        }
        try check(status, operation: "Install system audio callback")
        guard let createdIOProc else {
            throw AudioCaptureError.systemAudioCaptureFailed(
                "Install system audio callback failed because Core Audio returned no callback token."
            )
        }
        ioProcID = createdIOProc
    }

    func startIO(on deviceID: AudioObjectID) throws {
        guard let ioProcID else {
            throw AudioCaptureError.systemAudioCaptureFailed("System audio callback is not installed.")
        }
        try check(AudioDeviceStart(deviceID, ioProcID), operation: "Start system audio capture")
    }

    func installFailureMonitoring(
        on deviceID: AudioObjectID,
        failureHandler: @escaping @Sendable (Error) -> Void
    ) throws {
        listenerLock.withLock {
            runtimeFailureHandler = failureHandler
        }

        var aliveAddress = Self.deviceAliveAddress
        let clientData = Unmanaged.passUnretained(self).toOpaque()
        let aliveStatus = AudioObjectAddPropertyListener(
            deviceID,
            &aliveAddress,
            Self.propertyListener,
            clientData
        )
        do {
            try check(aliveStatus, operation: "Monitor system audio device")
            listenerLock.withLock { deviceAliveListenerInstalled = true }

            var restartAddress = Self.serviceRestartAddress
            try check(
                AudioObjectAddPropertyListener(
                    AudioObjectID(kAudioObjectSystemObject),
                    &restartAddress,
                    Self.propertyListener,
                    clientData
                ),
                operation: "Monitor Core Audio service"
            )
            listenerLock.withLock { serviceRestartListenerInstalled = true }
        } catch {
            try? removeFailureMonitoring(from: deviceID)
            throw error
        }
    }

    func stopIO(on deviceID: AudioObjectID) throws {
        guard let ioProcID else { return }
        try check(AudioDeviceStop(deviceID, ioProcID), operation: "Stop system audio capture")
        callbackQueue.sync {}
    }

    func removeIO(from deviceID: AudioObjectID) throws {
        guard let ioProcID else { return }
        try check(
            AudioDeviceDestroyIOProcID(deviceID, ioProcID),
            operation: "Remove system audio callback"
        )
        self.ioProcID = nil
    }

    func removeFailureMonitoring(from deviceID: AudioObjectID) throws {
        var firstError: Error?
        let state = listenerLock.withLock {
            (deviceAliveListenerInstalled, serviceRestartListenerInstalled)
        }
        let clientData = Unmanaged.passUnretained(self).toOpaque()

        if state.1 {
            var restartAddress = Self.serviceRestartAddress
            let status = AudioObjectRemovePropertyListener(
                AudioObjectID(kAudioObjectSystemObject),
                &restartAddress,
                Self.propertyListener,
                clientData
            )
            if status == noErr {
                listenerLock.withLock { serviceRestartListenerInstalled = false }
            } else {
                firstError = CoreAudioHALFailure(
                    operation: "Stop monitoring Core Audio service",
                    status: status
                ).captureError
            }
        }

        if state.0 {
            var aliveAddress = Self.deviceAliveAddress
            let status = AudioObjectRemovePropertyListener(
                deviceID,
                &aliveAddress,
                Self.propertyListener,
                clientData
            )
            if status == noErr {
                listenerLock.withLock { deviceAliveListenerInstalled = false }
            } else if firstError == nil {
                firstError = CoreAudioHALFailure(
                    operation: "Stop monitoring system audio device",
                    status: status
                ).captureError
            }
        }

        let monitoringRemains = listenerLock.withLock {
            deviceAliveListenerInstalled || serviceRestartListenerInstalled
        }
        if !monitoringRemains {
            listenerLock.withLock {
                runtimeFailureHandler = nil
            }
        }
        if let firstError { throw firstError }
    }

    func destroyAggregateDevice(_ deviceID: AudioObjectID) throws {
        try check(
            AudioHardwareDestroyAggregateDevice(deviceID),
            operation: "Destroy system audio device"
        )
    }

    func destroyTap(_ tapID: AudioObjectID) throws {
        try check(AudioHardwareDestroyProcessTap(tapID), operation: "Destroy system audio tap")
        tapFormat = nil
    }

    private func tapUID(for tapID: AudioObjectID) throws -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, pointer)
        }
        try check(status, operation: "Read system audio tap identifier")
        return value as String
    }

    private func audioFormat(for tapID: AudioObjectID) throws -> AVAudioFormat {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var description = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(
            AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &description),
            operation: "Read system audio tap format"
        )
        guard let format = AVAudioFormat(streamDescription: &description) else {
            throw AudioCaptureError.invalidAudioFormat
        }
        return format
    }

    private func check(_ status: OSStatus, operation: String) throws {
        guard status == noErr else {
            throw CoreAudioHALFailure(operation: operation, status: status).captureError
        }
    }

    private static let deviceAliveAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceIsAlive,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    private static let serviceRestartAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyServiceRestarted,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    private static let propertyListener: AudioObjectPropertyListenerProc = {
        objectID,
        addressCount,
        addresses,
        clientData in
        guard let clientData else { return noErr }
        let adapter = Unmanaged<CoreAudioHALAdapter>
            .fromOpaque(clientData)
            .takeUnretainedValue()
        adapter.handlePropertyChanges(
            objectID: objectID,
            addressCount: addressCount,
            addresses: addresses
        )
        return noErr
    }

    private func handlePropertyChanges(
        objectID: AudioObjectID,
        addressCount: UInt32,
        addresses: UnsafePointer<AudioObjectPropertyAddress>
    ) {
        for index in 0..<Int(addressCount) {
            switch addresses[index].mSelector {
            case kAudioHardwarePropertyServiceRestarted:
                reportRuntimeFailure(
                    AudioCaptureError.systemAudioCaptureFailed(
                        "Core Audio restarted while system audio was being captured."
                    )
                )
                return
            case kAudioDevicePropertyDeviceIsAlive:
                var address = Self.deviceAliveAddress
                var isAlive: UInt32 = 0
                var size = UInt32(MemoryLayout<UInt32>.size)
                let status = AudioObjectGetPropertyData(
                    objectID,
                    &address,
                    0,
                    nil,
                    &size,
                    &isAlive
                )
                if status != noErr {
                    reportRuntimeFailure(
                        CoreAudioHALFailure(
                            operation: "Check system audio device",
                            status: status
                        ).captureError
                    )
                    return
                }
                if isAlive == 0 {
                    reportRuntimeFailure(
                        AudioCaptureError.systemAudioCaptureFailed(
                            "The system audio capture device became unavailable."
                        )
                    )
                    return
                }
            default:
                continue
            }
        }
    }

    private func reportRuntimeFailure(_ error: Error) {
        listenerLock.withLock { runtimeFailureHandler }?(error)
    }
}

extension CoreAudioSystemCapture {
    static func copy(
        _ sourceList: UnsafePointer<AudioBufferList>,
        format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let sourceBuffers = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: sourceList)
        )
        guard let first = sourceBuffers.first, first.mDataByteSize > 0 else { return nil }
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0 else { return nil }
        let frameCount = AVAudioFrameCount(Int(first.mDataByteSize) / bytesPerFrame)
        guard frameCount > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            return nil
        }
        copy.frameLength = frameCount
        let destinationBuffers = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for index in 0..<min(sourceBuffers.count, destinationBuffers.count) {
            guard let source = sourceBuffers[index].mData,
                  let destination = destinationBuffers[index].mData else { continue }
            let byteCount = min(
                Int(sourceBuffers[index].mDataByteSize),
                Int(destinationBuffers[index].mDataByteSize)
            )
            memcpy(destination, source, byteCount)
            destinationBuffers[index].mDataByteSize = UInt32(byteCount)
        }
        return copy
    }
}
