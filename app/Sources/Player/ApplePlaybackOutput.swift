import Combine
import AVFoundation
#if os(macOS)
import CoreAudio
#endif

/// Describe the route by transport type only. Device names and UIDs can identify
/// the viewer. Reading the current route must never configure or activate audio.
@MainActor enum ApplePlaybackOutput {
    /// Two outputs can have identical transport labels and rates. Invalidate
    /// the visible history on a switch without learning either device's name.
    static func observeChanges(_ changed: @escaping @MainActor () -> Void) -> AnyCancellable? {
        #if os(macOS)
        // The default device is already polled below.
        return nil
        #else
        return NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { _ in changed() }
        #endif
    }

    static func rows(_ routeChanged: (Int) -> Void = { _ in }) -> [(String, String)] {
        #if os(macOS)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout.size(ofValue: device))
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
              &size, &device) == noErr, device != kAudioObjectUnknown else { return [] }
        // Only a process-local comparison survives the read. Never publish
        // the temporary audio object handle or a hardware identifier.
        routeChanged(device.hashValue)
        address.mSelector = kAudioDevicePropertyTransportType
        var transport: UInt32 = 0
        size = UInt32(MemoryLayout.size(ofValue: transport))
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return [] }
        let type: String
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: type = String(localized: "Built-in")
        case kAudioDeviceTransportTypeHDMI: type = "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: type = "DisplayPort"
        case kAudioDeviceTransportTypeUSB: type = "USB"
        case kAudioDeviceTransportTypeAirPlay: type = "AirPlay"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: type = "Bluetooth"
        case kAudioDeviceTransportTypeVirtual: type = String(localized: "Virtual device")
        case kAudioDeviceTransportTypeAggregate: type = String(localized: "Aggregate device")
        case kAudioDeviceTransportTypeThunderbolt: type = "Thunderbolt"
        default: return []
        }
        // The system default need not be an engine's explicitly chosen audio device.
        var rows = [("System output", type)]
        address.mSelector = kAudioDevicePropertyNominalSampleRate
        var rate: Float64 = 0
        size = UInt32(MemoryLayout.size(ofValue: rate))
        if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr,
           let text = PlaybackInfo.audioFormat(channels: nil, rate: rate) { rows.append(("Device rate", text)) }
        return rows
        #else
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs.compactMap { output -> String? in
            switch output.portType {
            case .builtInSpeaker: return String(localized: "Built-in speaker")
            case .builtInReceiver: return String(localized: "Receiver")
            case .headphones: return String(localized: "Headphones")
            case .airPlay: return "AirPlay"
            case .HDMI: return "HDMI"
            case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: return "Bluetooth"
            case .usbAudio: return "USB"
            case .lineOut: return String(localized: "Line out")
            case .carAudio: return String(localized: "Car audio")
            default: return nil
            }
        }
        guard !outputs.isEmpty else { return [] }
        var rows = [("Output route", outputs.joined(separator: " · "))]
        if let text = PlaybackInfo.audioFormat(channels: session.outputNumberOfChannels, rate: session.sampleRate) {
            rows.append(("Session format", text))
        }
        return rows
        #endif
    }
}
