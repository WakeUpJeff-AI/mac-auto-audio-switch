// Test helper: makes a pretend headset appear and disappear, so the auto-switch can be
// checked without plugging anything in. It creates a temporary audio device called
// "Fake Headset" (an aggregate that wraps a real output), keeps it for a few seconds,
// removes it, and prints the default output at each step.
//
//   swiftc tests/fake-headset.swift -o /tmp/fake-headset && /tmp/fake-headset 6
//
// Options: a number = seconds to keep it connected (default 6); --with-mic gives the fake
// headset a microphone too; --restore puts your default devices back afterwards.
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

func hasStreams(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Bool {
    var a = addr(kAudioDevicePropertyStreams, scope); var n: UInt32 = 0
    return AudioObjectGetPropertyDataSize(id, &a, 0, nil, &n) == noErr && n > 0
}
func hasOutput(_ id: AudioObjectID) -> Bool { hasStreams(id, kAudioObjectPropertyScopeOutput) }
func hasInput(_ id: AudioObjectID) -> Bool { hasStreams(id, kAudioObjectPropertyScopeInput) }

func transport(_ id: AudioObjectID) -> UInt32 {
    var a = addr(kAudioDevicePropertyTransportType); var v = UInt32(0); var n = UInt32(4)
    AudioObjectGetPropertyData(id, &a, 0, nil, &n, &v)
    return v
}

func defaultID(_ sel: AudioObjectPropertySelector) -> AudioObjectID {
    var a = addr(sel); var id = AudioObjectID(0); var n = UInt32(4)
    AudioObjectGetPropertyData(system, &a, 0, nil, &n, &id)
    return id
}

func setDefault(_ sel: AudioObjectPropertySelector, _ id: AudioObjectID) {
    var a = addr(sel); var dev = id
    AudioObjectSetPropertyData(system, &a, 0, nil, UInt32(4), &dev)
}

/// "output / input" names of the current default devices.
func defaultOutputName() -> String {
    let out = string(defaultID(kAudioHardwarePropertyDefaultOutputDevice), kAudioObjectPropertyName)
    let inp = string(defaultID(kAudioHardwarePropertyDefaultInputDevice), kAudioObjectPropertyName)
    return "output \"\(out)\", input \"\(inp)\""
}

func pause(_ seconds: Double) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

let hold = CommandLine.arguments.dropFirst().compactMap { Double($0) }.first ?? 6
let withMic = CommandLine.arguments.contains("--with-mic")

// Wrap a real output: built-in speakers if there are any, otherwise any simple output.
let outputs = allDevices().filter(hasOutput)
let simple = outputs.filter { ![kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeVirtual].contains(transport($0)) }
guard let real = simple.first(where: { transport($0) == kAudioDeviceTransportTypeBuiltIn }) ?? simple.first else {
    print("no real output device to wrap"); exit(1)
}
let realUID = string(real, kAudioDevicePropertyDeviceUID)
var subDevices: [[String: Any]] = [[kAudioSubDeviceUIDKey: realUID]]
if withMic {
    let mics = allDevices().filter { hasInput($0) && $0 != real && ![kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeVirtual].contains(transport($0)) }
    guard let mic = mics.first else { print("no real microphone to wrap"); exit(1) }
    subDevices.append([kAudioSubDeviceUIDKey: string(mic, kAudioDevicePropertyDeviceUID)])
    print("fake headset microphone wraps \"\(string(mic, kAudioObjectPropertyName))\"")
}

let originalOutput = defaultID(kAudioHardwarePropertyDefaultOutputDevice)
let originalInput = defaultID(kAudioHardwarePropertyDefaultInputDevice)

print("before:  \(defaultOutputName())")
let description: [String: Any] = [
    kAudioAggregateDeviceNameKey: "Fake Headset",
    kAudioAggregateDeviceUIDKey: fakeUID,
    kAudioAggregateDeviceSubDeviceListKey: subDevices,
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

// With --restore, put the default devices back to what they were before the test.
if CommandLine.arguments.contains("--restore") {
    setDefault(kAudioHardwarePropertyDefaultOutputDevice, originalOutput)
    setDefault(kAudioHardwarePropertyDefaultSystemOutputDevice, originalOutput)
    setDefault(kAudioHardwarePropertyDefaultInputDevice, originalInput)
    pause(1)
    print("restored: \(defaultOutputName())")
}
