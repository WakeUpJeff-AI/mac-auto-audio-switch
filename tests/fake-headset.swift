// Test helper: makes a pretend headset appear and disappear, so the auto-switch can be
// checked without plugging anything in. It creates a temporary audio device called
// "Fake Headset" (an aggregate that wraps a real output), keeps it for a few seconds,
// removes it, and prints the default output at each step.
//
//   swiftc tests/fake-headset.swift -o /tmp/fake-headset && /tmp/fake-headset 6
//
// To use it: start Auto Audio Switch, run this once and choose "Fake Headset" under
// "Which device is the headset" while it exists, then run it again and watch the output change.
import CoreAudio
import Foundation

let fakeUID = "auto-audio-switch-test-headset"
let system = AudioObjectID(kAudioObjectSystemObject)

func addr(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func string(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String {
    var a = addr(sel); var s: Unmanaged<CFString>?; var n = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &n, &s) == noErr, let v = s else { return "" }
    return v.takeRetainedValue() as String
}

func allDevices() -> [AudioObjectID] {
    var a = addr(kAudioHardwarePropertyDevices); var n: UInt32 = 0
    AudioObjectGetPropertyDataSize(system, &a, 0, nil, &n)
    var ids = [AudioObjectID](repeating: 0, count: Int(n) / 4)
    AudioObjectGetPropertyData(system, &a, 0, nil, &n, &ids)
    return ids
}

func hasOutput(_ id: AudioObjectID) -> Bool {
    var a = addr(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput); var n: UInt32 = 0
    return AudioObjectGetPropertyDataSize(id, &a, 0, nil, &n) == noErr && n > 0
}

func transport(_ id: AudioObjectID) -> UInt32 {
    var a = addr(kAudioDevicePropertyTransportType); var v = UInt32(0); var n = UInt32(4)
    AudioObjectGetPropertyData(id, &a, 0, nil, &n, &v)
    return v
}

func defaultOutputName() -> String {
    var a = addr(kAudioHardwarePropertyDefaultOutputDevice); var id = AudioObjectID(0); var n = UInt32(4)
    AudioObjectGetPropertyData(system, &a, 0, nil, &n, &id)
    return string(id, kAudioObjectPropertyName)
}

func pause(_ seconds: Double) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

let hold = Double(CommandLine.arguments.dropFirst().first ?? "6") ?? 6

// Wrap a real output: built-in speakers if there are any, otherwise any simple output.
let outputs = allDevices().filter(hasOutput)
let simple = outputs.filter { ![kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeVirtual].contains(transport($0)) }
guard let real = simple.first(where: { transport($0) == kAudioDeviceTransportTypeBuiltIn }) ?? simple.first else {
    print("no real output device to wrap"); exit(1)
}
let realUID = string(real, kAudioDevicePropertyDeviceUID)

var originalAddress = addr(kAudioHardwarePropertyDefaultOutputDevice)
var original = AudioObjectID(0); var originalSize = UInt32(4)
AudioObjectGetPropertyData(system, &originalAddress, 0, nil, &originalSize, &original)

print("before:  \(defaultOutputName())")
let description: [String: Any] = [
    kAudioAggregateDeviceNameKey: "Fake Headset",
    kAudioAggregateDeviceUIDKey: fakeUID,
    kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: realUID]],
    kAudioAggregateDeviceMainSubDeviceKey: realUID,
    kAudioAggregateDeviceIsPrivateKey: 0,
]
var fake = AudioObjectID(0)
let created = AudioHardwareCreateAggregateDevice(description as CFDictionary, &fake)
guard created == noErr else { print("couldn't create the fake headset (error \(created))"); exit(1) }
print("fake headset connected (wraps \"\(string(real, kAudioObjectPropertyName))\")")
pause(hold)
print("during:  \(defaultOutputName())")
AudioHardwareDestroyAggregateDevice(fake)
print("fake headset disconnected")
pause(hold)
print("after:   \(defaultOutputName())")

// With --restore, put the default output back to what it was before the test.
if CommandLine.arguments.contains("--restore") {
    for sel in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice] {
        var a = addr(sel); var id = original
        AudioObjectSetPropertyData(system, &a, 0, nil, UInt32(4), &id)
    }
    pause(1)
    print("restored: \(defaultOutputName())")
}
