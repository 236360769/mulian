import CoreAudio
import Foundation

/// Temporarily mutes the Mac's default output device while casting audio to
/// the TV, then restores whatever state the user had before.
final class SystemAudioController {
    private let lock = NSLock()
    private var mutedDevice: AudioDeviceID?
    private var savedMute: UInt32?
    private var savedVolumes: [(element: UInt32, value: Float32)] = []

    func mute() {
        lock.lock()
        defer { lock.unlock() }
        guard mutedDevice == nil else { return }
        guard let device = Self.defaultOutputDevice() else { return }

        var muteAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        if AudioObjectHasProperty(device, &muteAddress),
           AudioObjectIsPropertySettable(device, &muteAddress, &settable) == noErr,
           settable.boolValue {
            var current: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(device, &muteAddress, 0, nil, &size, &current) == noErr {
                var one: UInt32 = 1
                if AudioObjectSetPropertyData(device, &muteAddress, 0, nil, size, &one) == noErr {
                    mutedDevice = device
                    savedMute = current
                    savedVolumes = []
                    return
                }
            }
        }

        // Some outputs (e.g. certain USB/HDMI devices) cannot be muted directly;
        // fall back to saving and zeroing the volume.
        var volumes: [(element: UInt32, value: Float32)] = []
        let elements: [UInt32] = [kAudioObjectPropertyElementMain, 1, 2]
        for element in elements {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: element
            )
            var isSettable: DarwinBoolean = false
            guard AudioObjectHasProperty(device, &address),
                  AudioObjectIsPropertySettable(device, &address, &isSettable) == noErr,
                  isSettable.boolValue else { continue }
            var value: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { continue }
            var zero: Float32 = 0
            if AudioObjectSetPropertyData(device, &address, 0, nil, size, &zero) == noErr {
                volumes.append((element, value))
                if element == kAudioObjectPropertyElementMain { break }
            }
        }
        if !volumes.isEmpty {
            mutedDevice = device
            savedVolumes = volumes
            savedMute = nil
        }
    }

    func restore() {
        lock.lock()
        defer { lock.unlock() }
        guard let device = mutedDevice else { return }

        if let savedMute {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var value = savedMute
            let size = UInt32(MemoryLayout<UInt32>.size)
            AudioObjectSetPropertyData(device, &address, 0, nil, size, &value)
        }
        for entry in savedVolumes {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: entry.element
            )
            var value = entry.value
            let size = UInt32(MemoryLayout<Float32>.size)
            AudioObjectSetPropertyData(device, &address, 0, nil, size, &value)
        }
        mutedDevice = nil
        savedMute = nil
        savedVolumes = []
    }

    private static func defaultOutputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        guard status == noErr, device != 0 else { return nil }
        return device
    }
}
