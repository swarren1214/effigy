import AudioToolbox
import AVFoundation
import CoreAudio
import EffigyKit
import Foundation

/// The dialogue mic on the Mac: a live level meter all the time, and a WAV per take while
/// recording. Audio thread callbacks only touch locked state.
final class AudioCapture: @unchecked Sendable {
    struct InputDevice: Identifiable, Hashable {
        var id: String          // CoreAudio device UID
        var name: String
    }

    struct Level: Sendable {
        var peakDB: Float
        var rmsDB: Float
        var clipping: Bool
    }

    var onLevel: (@Sendable (Level) -> Void)?
    private(set) var running = false
    private(set) var lastError: String?

    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var fileStartMac: Double?
    private var lastLevel: Double = 0
    private var clipUntil: Double = 0

    // MARK: Devices

    static func inputDevices() -> [InputDevice] {
        var size: UInt32 = 0
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard inputChannels(id) > 0, let uid = stringProperty(id, kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(id, kAudioObjectPropertyName) else { return nil }
            return InputDevice(id: uid, name: name)
        }
    }

    private static func inputChannels(_ id: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                              mScope: kAudioDevicePropertyScopeInput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let v = value else { return nil }
        return v.takeRetainedValue() as String
    }

    private static func deviceID(forUID uid: String) -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return nil }
        return ids.first { stringProperty($0, kAudioDevicePropertyDeviceUID) == uid }
    }

    // MARK: Running

    /// Starts metering from the chosen input (the system default when `deviceUID` is empty).
    func start(deviceUID: String) {
        stop()
        lastError = nil
        let input = engine.inputNode
        if !deviceUID.isEmpty, let dev = Self.deviceID(forUID: deviceUID), let unit = input.audioUnit {
            var id = dev
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            if status != noErr { lastError = "Couldn't switch to that input (\(status)); using the default." }
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            lastError = "No audio input available. Check System Settings → Privacy → Microphone."
            return
        }
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            self?.process(buffer)
        }
        do {
            try engine.start()
            running = true
        } catch {
            input.removeTap(onBus: 0)
            lastError = error.localizedDescription
        }
    }

    func stop() {
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
        _ = finishFile()
    }

    /// Starts writing a WAV (24-bit PCM at the input's rate).
    func beginFile(_ url: URL) {
        let format = engine.inputNode.outputFormat(forBus: 0)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        let f = try? AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        lock.withLock {
            file = f
            fileStartMac = nil
        }
        if f == nil { lastError = "Couldn't create the audio file." }
    }

    /// Closes the WAV and returns when its first sample was captured (Mac clock).
    func finishFile() -> Double? {
        lock.withLock {
            let start = fileStartMac
            file = nil
            fileStartMac = nil
            return start
        }
    }

    private func process(_ buffer: AVAudioPCMBuffer) {
        let now = monotonicNow()
        lock.withLock {
            if let f = file {
                if fileStartMac == nil {
                    // The tap delivers a buffer after it's captured; its first sample is one
                    // buffer-length earlier.
                    fileStartMac = now - Double(buffer.frameLength) / buffer.format.sampleRate
                }
                try? f.write(from: buffer)
            }
        }
        guard let data = buffer.floatChannelData else { return }
        var peak: Float = 0, sum: Float = 0
        let n = Int(buffer.frameLength)
        for ch in 0..<Int(buffer.format.channelCount) {
            for i in 0..<n {
                let v = abs(data[ch][i])
                peak = max(peak, v)
                sum += v * v
            }
        }
        let rms = sqrt(sum / Float(max(1, n * Int(buffer.format.channelCount))))
        if peak >= 0.99 { clipUntil = now + 2 }
        guard now - lastLevel > 0.05 else { return }
        lastLevel = now
        let db: (Float) -> Float = { 20 * log10(max($0, 1e-5)) }
        onLevel?(Level(peakDB: db(peak), rmsDB: db(rms), clipping: now < clipUntil))
    }
}
