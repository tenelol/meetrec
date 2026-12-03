import CoreAudio
import Foundation
import Synchronization

/// Captures system audio and the default microphone through one private aggregate device.
///
/// The microphone is the aggregate's clock source and the system-wide process tap is added
/// as a drift-compensated sub-tap, so both arrive in the same IO callback with the same
/// timestamps. That keeps them in sync for any recording length without our own resampling.
public final class CoreAudioCaptureSession: CaptureSession, @unchecked Sendable {
    public let processor: CaptureProcessor

    private struct Resources {
        var tap = AudioObjectID(kAudioObjectUnknown)
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        var ioProc: AudioDeviceIOProcID?
        var running = false
        var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
        var listenerQueue: DispatchQueue?
        var stopped = false
    }

    // Guarded by `lock`. Not a Mutex because the Core Audio handles are not Sendable.
    private var resources = Resources()
    private let lock = NSLock()
    private let microphone: AudioObjectID
    private let onDeviceChange: @Sendable () -> Void
    private let changeReported = Atomic<Bool>(false)
    private let listenerQueue = DispatchQueue(label: "meetrec.device-listener")

    /// Opens the default input device and a system-audio tap, and starts IO.
    public static func open(onDeviceChange: @escaping @Sendable () -> Void) throws(MeetrecError) -> any CaptureSession {
        var resources = Resources()
        let session: CoreAudioCaptureSession
        do {
            let (processor, microphone) = try createDevices(&resources)
            session = CoreAudioCaptureSession(processor: processor, microphone: microphone, onDeviceChange: onDeviceChange)
        } catch {
            release(&resources)
            throw error
        }
        // From here on the session owns the Core Audio objects and stop() releases them.
        session.withResources { $0 = resources }
        do {
            try session.startIO()
        } catch {
            session.stop()
            throw error
        }
        return session
    }

    private init(processor: CaptureProcessor, microphone: AudioObjectID, onDeviceChange: @escaping @Sendable () -> Void) {
        self.processor = processor
        self.microphone = microphone
        self.onDeviceChange = onDeviceChange
    }

    deinit {
        stop()
    }

    public func stop() {
        withResources { resources in
            guard !resources.stopped else { return }
            resources.stopped = true
            Self.release(&resources)
        }
    }

    private func withResources<T, E: Error>(_ body: (inout Resources) throws(E) -> T) throws(E) -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(&resources)
    }

    // MARK: - Setup

    private static func createDevices(_ resources: inout Resources) throws(MeetrecError) -> (CaptureProcessor, AudioObjectID) {
        let microphone = try defaultInputDevice()
        let microphoneUID = try stringProperty(microphone, kAudioDevicePropertyDeviceUID, "read microphone UID")
        let microphoneStreams = try inputStreams(of: microphone)
        guard !microphoneStreams.isEmpty else { throw .noInputDevice }

        let tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tapDescription.uuid = UUID()
        tapDescription.name = "meetrec system audio"
        tapDescription.isPrivate = true
        tapDescription.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(tapDescription, &resources.tap), "create system audio tap")

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "meetrec",
            kAudioAggregateDeviceUIDKey: "meetrec-\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: microphoneUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            // Not auto-start: with it, IO would not begin until some app plays audio,
            // so nothing (not even the microphone) would be recorded during silence.
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: microphoneUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: tapDescription.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        try check(AudioHardwareCreateAggregateDevice(description as CFDictionary, &resources.aggregate), "create aggregate device")

        // The aggregate lists the sub-device's input streams first, then the tap's.
        let streams = try inputStreams(of: resources.aggregate)
        guard streams.count == microphoneStreams.count + 1 else {
            throw .unsupportedStreamFormat("expected \(microphoneStreams.count + 1) input streams, got \(streams.count)")
        }
        for stream in streams { try validate(try streamFormat(stream)) }
        let layout = CaptureProcessor.Layout(microphoneBuffer: 0, systemBuffer: microphoneStreams.count)

        var sampleRate: Float64 = 0
        try check(getProperty(resources.aggregate, kAudioDevicePropertyNominalSampleRate, &sampleRate), "read sample rate")
        guard sampleRate > 0 else { throw .unsupportedStreamFormat("sample rate \(sampleRate)") }

        let processor = CaptureProcessor(sampleRate: sampleRate, layout: layout)
        // Runs on the real-time IO thread: only the preallocated processor is touched.
        try check(AudioDeviceCreateIOProcIDWithBlock(&resources.ioProc, resources.aggregate, nil) { _, input, inputTime, _, _ in
            let time = inputTime.pointee
            let sampleTime = time.mFlags.contains(.sampleTimeValid) ? time.mSampleTime : nil
            processor.process(input, sampleTime: sampleTime)
        }, "create IO proc")
        return (processor, microphone)
    }

    private func startIO() throws(MeetrecError) {
        let microphone = self.microphone
        let aggregate = withResources { $0.aggregate }
        // A new default microphone (e.g. AirPods connected) or the current one disappearing.
        listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice) {
            (try? Self.defaultInputDevice()) != microphone
        }
        listen(microphone, kAudioDevicePropertyDeviceIsAlive) { !Self.isAlive(microphone) }
        // The aggregate's rate follows the microphone; the processor assumes a fixed rate.
        listen(aggregate, kAudioDevicePropertyNominalSampleRate) { true }
        listen(aggregate, kAudioDevicePropertyDeviceIsAlive) { !Self.isAlive(aggregate) }

        try withResources { resources throws(MeetrecError) in
            try Self.check(AudioDeviceStart(resources.aggregate, resources.ioProc), "start audio device")
            resources.running = true
        }
    }

    private func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ shouldReport: @escaping @Sendable () -> Bool) {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, shouldReport() else { return }
            // Report once; the recorder replaces this session on the first report.
            if !self.changeReported.exchange(true, ordering: .relaxed) { self.onDeviceChange() }
        }
        guard AudioObjectAddPropertyListenerBlock(object, &address, listenerQueue, block) == noErr else { return }
        withResources {
            $0.listenerQueue = listenerQueue
            $0.listeners.append((object, address, block))
        }
    }

    /// Tears down in reverse order of creation. Each step tolerates partial setup.
    private static func release(_ resources: inout Resources) {
        if resources.running {
            AudioDeviceStop(resources.aggregate, resources.ioProc)
            resources.running = false
        }
        if let ioProc = resources.ioProc {
            AudioDeviceDestroyIOProcID(resources.aggregate, ioProc)
            resources.ioProc = nil
        }
        for (object, address, block) in resources.listeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(object, &address, resources.listenerQueue, block)
        }
        resources.listeners = []
        if resources.aggregate != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(resources.aggregate)
            resources.aggregate = AudioObjectID(kAudioObjectUnknown)
        }
        if resources.tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(resources.tap)
            resources.tap = AudioObjectID(kAudioObjectUnknown)
        }
    }

    // MARK: - Property helpers

    static func defaultInputDevice() throws(MeetrecError) -> AudioObjectID {
        var device = AudioObjectID(kAudioObjectUnknown)
        try check(getProperty(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, &device), "find default input device")
        guard device != kAudioObjectUnknown else { throw .noInputDevice }
        return device
    }

    private static func isAlive(_ device: AudioObjectID) -> Bool {
        var alive: UInt32 = 0
        return getProperty(device, kAudioDevicePropertyDeviceIsAlive, &alive) == noErr && alive != 0
    }

    private static func inputStreams(of device: AudioObjectID) throws(MeetrecError) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size), "list input streams")
        var streams = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        try check(AudioObjectGetPropertyData(device, &address, 0, nil, &size, &streams), "list input streams")
        return Array(streams.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func streamFormat(_ stream: AudioObjectID) throws(MeetrecError) -> AudioStreamBasicDescription {
        var format = AudioStreamBasicDescription()
        try check(getProperty(stream, kAudioStreamPropertyVirtualFormat, &format), "read stream format")
        return format
    }

    /// The IO proc reads every buffer as interleaved Float32.
    static func validate(_ format: AudioStreamBasicDescription) throws(MeetrecError) {
        let isFloat = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let isInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        guard format.mFormatID == kAudioFormatLinearPCM, isFloat, isInterleaved, format.mBitsPerChannel == 32, format.mChannelsPerFrame > 0 else {
            throw .unsupportedStreamFormat("format \(format.mFormatID) flags \(format.mFormatFlags) \(format.mBitsPerChannel) bit \(format.mChannelsPerFrame) ch")
        }
    }

    private static func stringProperty(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ operation: String) throws(MeetrecError) -> String {
        var value: Unmanaged<CFString>?
        try check(getProperty(object, selector, &value), operation)
        guard let value else { throw .coreAudio(operation: operation, status: kAudioHardwareUnspecifiedError) }
        return value.takeRetainedValue() as String
    }

    private static func getProperty<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T) -> OSStatus {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
    }

    private static func check(_ status: OSStatus, _ operation: String) throws(MeetrecError) {
        guard status == noErr else { throw .coreAudio(operation: operation, status: status) }
    }
}
