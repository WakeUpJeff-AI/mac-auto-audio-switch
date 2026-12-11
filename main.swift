// Auto Audio Switch: a macOS menu bar app.
//
// Pick which audio device is your headset. When it connects, sound (and optionally the
// microphone) moves to it; when it disconnects, both go back to the devices you chose.
// The menu also shows where sound is going and lets you change output, input, volume
// and mic mute by hand.
//
// Most headsets (Bluetooth, USB, wired) appear and disappear as audio devices, and that is
// what drives the switch. Some 2.4 GHz wireless headsets keep a USB receiver plugged in, so
// macOS never sees them leave. For those the receiver has to be asked directly; see
// `knownReceivers` below.
import AppKit
import AudioToolbox
import CoreAudio
import IOKit.hid
import ServiceManagement

let appName = "Auto Audio Switch"
let projectPage = "https://github.com/WakeUpJeff-AI/mac-auto-audio-switch"

// MARK: - Language (Chinese when the system prefers it, English otherwise)

let useChinese = (Locale.preferredLanguages.first ?? "").hasPrefix("zh")
func L(_ zh: String, _ en: String) -> String { useChinese ? zh : en }

// MARK: - Settings

enum Pref {
    static let autoSwitch = "autoSwitchEnabled"
    static let headsetUID = "headsetUID"
    static let headsetName = "headsetName"
    static let alsoSwitchInput = "alsoSwitchInput"
    static let backOutputUID = "switchBackOutputUID"     // empty = whatever was in use before
    static let backInputUID = "switchBackInputUID"
    static let previousOutputUID = "previousOutputUID"   // in use right before the headset took over
    static let previousInputUID = "previousInputUID"
    static let iconOnly = "menuBarIconOnly"
}

// MARK: - Receivers that stay plugged in

/// A wireless headset whose USB receiver is always connected. The audio device never
/// disappears, so the receiver's own status reports tell us when the headset turns on or off.
struct Receiver {
    let vendorID: Int
    let productID: Int
    /// Part of the headset's audio device name, used to recognise it.
    let audioNameHint: String
    /// Some receivers only send status reports while the maker's background helper runs.
    let helperPath: String?
    let helperProcess: String?
    let helperLauncherProcess: String?
    /// true / false when the report says the headset turned on / off, nil for other reports.
    let parse: (UnsafePointer<UInt8>, Int) -> Bool?
}

let knownReceivers: [Receiver] = [
    // Logitech G522 LIGHTSPEED: report "50 23 05 00 03 00 00 xx", xx = 01 on, 00 off.
    // The receiver only sends it after Logitech G HUB's agent has set it up.
    Receiver(vendorID: 0x046d, productID: 0x0b18, audioNameHint: "G522",
             helperPath: "/Applications/lghub.app/Contents/MacOS/lghub_system_tray",
             helperProcess: "lghub_agent", helperLauncherProcess: "lghub_system_tray") { r, n in
        guard n >= 8, r[0] == 0x50, r[1] == 0x23, r[2] == 0x05, r[4] == 0x03 else { return nil }
        return r[7] == 0x01
    },
]

// MARK: - Log (~/Library/Logs/AutoAudioSwitch.log)

let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/AutoAudioSwitch.log")

func log(_ message: String) {
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let line = "\(f.string(from: Date())) \(message)\n"
    if let h = try? FileHandle(forWritingTo: logURL) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.write(to: logURL, atomically: true, encoding: .utf8)
    }
}

/// Keep the log small: start a fresh file once it passes 1 MB.
func trimLog() {
    let size = ((try? FileManager.default.attributesOfItem(atPath: logURL.path))?[.size] as? Int) ?? 0
    if size > 1_000_000 { try? FileManager.default.removeItem(at: logURL) }
}

// MARK: - Core Audio helpers

struct AudioDevice {
    let id: AudioObjectID
    let name: String
    let uid: String
}

func address(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

let systemObject = AudioObjectID(kAudioObjectSystemObject)
let outputScope = kAudioObjectPropertyScopeOutput
let inputScope = kAudioObjectPropertyScopeInput

func stringProperty(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String {
    var a = address(sel)
    var s: Unmanaged<CFString>?; var n = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &n, &s) == noErr, let v = s else { return "" }
    return v.takeRetainedValue() as String
}

func deviceName(_ id: AudioObjectID) -> String { stringProperty(id, kAudioObjectPropertyName) }
func deviceUID(_ id: AudioObjectID) -> String { stringProperty(id, kAudioDevicePropertyDeviceUID) }

func transportType(_ id: AudioObjectID) -> UInt32 {
    var a = address(kAudioDevicePropertyTransportType); var v = UInt32(0); var n = UInt32(4)
    AudioObjectGetPropertyData(id, &a, 0, nil, &n, &v)
    return v
}

func hasStreams(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Bool {
    var a = address(kAudioDevicePropertyStreams, scope); var n: UInt32 = 0
    return AudioObjectGetPropertyDataSize(id, &a, 0, nil, &n) == noErr && n > 0
}

func devices(_ scope: AudioObjectPropertyScope) -> [AudioDevice] {
    var a = address(kAudioHardwarePropertyDevices); var n: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(systemObject, &a, 0, nil, &n) == noErr else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(n) / 4)
    AudioObjectGetPropertyData(systemObject, &a, 0, nil, &n, &ids)
    return ids.filter { hasStreams($0, scope) }
        .map { AudioDevice(id: $0, name: deviceName($0), uid: deviceUID($0)) }
}

func defaultDevice(_ sel: AudioObjectPropertySelector) -> AudioObjectID {
    var a = address(sel); var id = AudioObjectID(0); var n = UInt32(4)
    AudioObjectGetPropertyData(systemObject, &a, 0, nil, &n, &id)
    return id
}

func currentOutput() -> AudioObjectID { defaultDevice(kAudioHardwarePropertyDefaultOutputDevice) }
func currentInput() -> AudioObjectID { defaultDevice(kAudioHardwarePropertyDefaultInputDevice) }

func setDefault(_ sel: AudioObjectPropertySelector, _ id: AudioObjectID) {
    var a = address(sel); var dev = id
    AudioObjectSetPropertyData(systemObject, &a, 0, nil, UInt32(4), &dev)
}

func setOutput(_ id: AudioObjectID) {
    setDefault(kAudioHardwarePropertyDefaultOutputDevice, id)
    setDefault(kAudioHardwarePropertyDefaultSystemOutputDevice, id)
}

func setInput(_ id: AudioObjectID) {
    setDefault(kAudioHardwarePropertyDefaultInputDevice, id)
}

// Volume and mute; not every device supports them (a Multi-Output Device has no volume).
func volume(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Float? {
    var a = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope)
    guard AudioObjectHasProperty(id, &a) else { return nil }
    var settable: DarwinBoolean = false
    guard AudioObjectIsPropertySettable(id, &a, &settable) == noErr, settable.boolValue else { return nil }
    var v = Float32(0); var n = UInt32(4)
    return AudioObjectGetPropertyData(id, &a, 0, nil, &n, &v) == noErr ? v : nil
}

func setVolume(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope, _ value: Float) {
    var a = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope); var v = Float32(value)
    AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(4), &v)
}

func isMuted(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Bool? {
    var a = address(kAudioDevicePropertyMute, scope)
    guard AudioObjectHasProperty(id, &a) else { return nil }
    var settable: DarwinBoolean = false
    guard AudioObjectIsPropertySettable(id, &a, &settable) == noErr, settable.boolValue else { return nil }
    var v = UInt32(0); var n = UInt32(4)
    return AudioObjectGetPropertyData(id, &a, 0, nil, &n, &v) == noErr ? v != 0 : nil
}

func setMuted(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope, _ muted: Bool) {
    var a = address(kAudioDevicePropertyMute, scope); var v = UInt32(muted ? 1 : 0)
    AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(4), &v)
}

/// Bluetooth devices show up as two devices whose UIDs end in ":output" and ":input".
func uidStem(_ uid: String) -> String {
    for suffix in [":output", ":input"] where uid.hasSuffix(suffix) { return String(uid.dropLast(suffix.count)) }
    return uid
}

/// True if a process with exactly this name is running. Asks the system directly instead of
/// starting `pgrep`: this runs on a timer, and starting a program every time was almost all
/// of the app's CPU use.
func isProcessRunning(_ name: String) -> Bool {
    let capacity = Int(proc_listallpids(nil, 0)) + 64
    guard capacity > 64 else { return false }
    var pids = [pid_t](repeating: 0, count: capacity)
    let count = Int(proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size)))
    guard count > 0 else { return false }
    var buffer = [CChar](repeating: 0, count: 64)
    for pid in pids.prefix(min(count, capacity)) where pid > 0 {
        if proc_name(pid, &buffer, UInt32(buffer.count)) > 0, String(cString: buffer) == name { return true }
    }
    return false
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem!
    var hidManager: IOHIDManager?
    var attachedReceiver: Receiver?     // a known always-plugged-in receiver, if one is attached
    var receiverSaysOn: Bool?           // last on/off that receiver reported
    var headsetWasPresent = false       // last seen state of the headset's audio device
    var lastRoutedOn: Bool?             // last direction we switched, to ignore repeats
    var pendingSwitch: DispatchWorkItem?
    let defaults = UserDefaults.standard

    var autoSwitchEnabled: Bool {
        get { defaults.bool(forKey: Pref.autoSwitch) }
        set { defaults.set(newValue, forKey: Pref.autoSwitch) }
    }
    var alsoSwitchInput: Bool {
        get { defaults.bool(forKey: Pref.alsoSwitchInput) }
        set { defaults.set(newValue, forKey: Pref.alsoSwitchInput) }
    }
    var headsetUID: String { defaults.string(forKey: Pref.headsetUID) ?? "" }
    var headsetName: String { defaults.string(forKey: Pref.headsetName) ?? "" }
    var headsetChosen: Bool { !headsetUID.isEmpty }

    func applicationDidFinishLaunching(_ notification: Notification) {
        defaults.register(defaults: [Pref.autoSwitch: true, Pref.alsoSwitchInput: true, Pref.iconOnly: true])
        trimLog()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        headsetWasPresent = headsetPresent
        // If the headset is already connected at launch, treat it as "on" so that its
        // disconnecting later switches back; nothing is changed right now.
        if headsetWasPresent { lastRoutedOn = true }
        rememberCurrentDevices()
        refreshStatus()
        listenForAudioChanges()
        startReceiverMonitor()
        let helperCheck = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.keepReceiverHelperRunning() }
        helperCheck.tolerance = 10      // lets macOS batch this with other wake-ups
        log("started; headset \(headsetChosen ? "\"\(headsetName)\" \(headsetPresent ? "connected" : "not connected")" : "not chosen yet")")
    }

    // MARK: Which device is the headset

    func isHeadset(_ d: AudioDevice) -> Bool {
        guard headsetChosen else { return false }
        return d.uid == headsetUID || uidStem(d.uid) == uidStem(headsetUID) || (!headsetName.isEmpty && d.name == headsetName)
    }

    func headset(_ scope: AudioObjectPropertyScope) -> AudioDevice? { devices(scope).first(where: isHeadset) }

    var headsetPresent: Bool { headset(outputScope) != nil || headset(inputScope) != nil }

    /// True when a known receiver for the chosen headset is attached: it decides on/off, not the device list.
    var receiverDriven: Bool {
        guard let r = attachedReceiver else { return false }
        return headsetName.contains(r.audioNameHint)
    }

    /// Is the headset on right now, as far as we can tell.
    var headsetOn: Bool? {
        if receiverDriven { return receiverSaysOn }
        return headsetPresent
    }

    var headsetStatusText: String {
        if !headsetChosen { return L("还没选，先在下面选「耳机是哪个」", "not chosen yet: pick it below") }
        switch headsetOn {
        case true?: return L("\(headsetName)，已连接", "\(headsetName), connected")
        case false?: return L("\(headsetName)，未连接", "\(headsetName), not connected")
        case nil: return L("\(headsetName)，等它下次开关机才知道状态", "\(headsetName), unknown until it next turns on or off")
        }
    }

    // MARK: Where to go back to

    /// Remember the non-headset devices in use, so "back to what I used before" works.
    func rememberCurrentDevices() {
        guard lastRoutedOn != true, headsetOn != true else { return }
        let out = currentOutput(), inp = currentInput()
        if let d = devices(outputScope).first(where: { $0.id == out }), !isHeadset(d) { defaults.set(d.uid, forKey: Pref.previousOutputUID) }
        if let d = devices(inputScope).first(where: { $0.id == inp }), !isHeadset(d) { defaults.set(d.uid, forKey: Pref.previousInputUID) }
    }

    /// The output/input to return to when the headset goes away: the user's pick if it is
    /// connected, otherwise what was in use before the headset took over. nil = leave it to macOS.
    func switchBackDevice(_ scope: AudioObjectPropertyScope) -> AudioDevice? {
        let isOutput = scope == outputScope
        let list = devices(scope).filter { !isHeadset($0) }
        for key in [isOutput ? Pref.backOutputUID : Pref.backInputUID, isOutput ? Pref.previousOutputUID : Pref.previousInputUID] {
            if let uid = defaults.string(forKey: key), !uid.isEmpty, let d = list.first(where: { $0.uid == uid }) { return d }
        }
        return nil
    }

    // MARK: Menu bar label

    func symbol(forOutput id: AudioObjectID, name: String) -> String {
        if let d = devices(outputScope).first(where: { $0.id == id }), isHeadset(d) { return "headphones" }
        switch transportType(id) {
        case kAudioDeviceTransportTypeBuiltIn:
            if name.contains("MacBook") { return "laptopcomputer" }
            if name.contains("Mac mini") { return "macmini" }
            return "speaker.wave.2"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "display"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return name.localizedCaseInsensitiveContains("pods") ? "airpods" : "hifispeaker"
        default: return "hifispeaker"
        }
    }

    // Update the menu bar label and the hover tooltip.
    func refreshStatus() {
        let outID = currentOutput(), inID = currentInput()
        let outName = deviceName(outID), inName = deviceName(inID)
        let micMuted = isMuted(inID, inputScope) ?? false
        guard let button = statusItem.button else { return }
        let image = NSImage(systemSymbolName: symbol(forOutput: outID, name: outName), accessibilityDescription: outName)
            ?? NSImage(systemSymbolName: "hifispeaker", accessibilityDescription: outName)
        button.image = image
        button.imagePosition = .imageLeading
        let iconOnly = defaults.bool(forKey: Pref.iconOnly)
        let micOff = L("麦克风已静音", "Mic off")
        // Icon only, except a mic-off reminder stays visible while the mic is muted.
        button.title = iconOnly ? (micMuted ? " " + micOff : "") : " " + String(outName.prefix(16)) + (micMuted ? " · " + micOff : "")
        let back = switchBackDevice(outputScope)?.name ?? L("之前在用的设备", "the device used before")
        button.toolTip = [
            L("输出：", "Output: ") + outName,
            L("输入：", "Input: ") + inName + (micMuted ? L("（已静音）", " (muted)") : ""),
            L("耳机：", "Headset: ") + headsetStatusText,
            L("自动切换：", "Auto-switch: ") + (autoSwitchEnabled ? L("开，断开后切回 ", "on, back to ") + back : L("关", "off")),
        ].joined(separator: "\n")
    }

    func listenForAudioChanges() {
        var devicesAddress = address(kAudioHardwarePropertyDevices)
        AudioObjectAddPropertyListenerBlock(systemObject, &devicesAddress, DispatchQueue.main) { [weak self] _, _ in
            self?.deviceListChanged()
        }
        for sel in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice] {
            var a = address(sel)
            AudioObjectAddPropertyListenerBlock(systemObject, &a, DispatchQueue.main) { [weak self] _, _ in
                self?.rememberCurrentDevices()
                self?.refreshStatus()
            }
        }
    }

    // MARK: Headset comes and goes

    func deviceListChanged() {
        let present = headsetPresent
        defer { refreshStatus() }
        guard present != headsetWasPresent else { return }
        headsetWasPresent = present
        log("headset audio device \(present ? "appeared" : "disappeared")")
        if receiverDriven { return }    // the receiver decides, not the device list
        headsetChanged(on: present)
    }

    func headsetChanged(on: Bool) {
        // Debounce: devices can come and go a few times while a link settles.
        pendingSwitch?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.lastRoutedOn != on else { return }
            log("headset \(on ? "ON" : "OFF"), auto-switch \(self.autoSwitchEnabled ? "on" : "off")")
            if self.autoSwitchEnabled { self.route(headsetOn: on) } else { self.lastRoutedOn = on }
            self.refreshStatus()
        }
        pendingSwitch = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    func route(headsetOn: Bool) {
        lastRoutedOn = headsetOn
        if headsetOn {
            if let out = headset(outputScope) { setOutput(out.id) }
            if alsoSwitchInput {
                if let inp = headset(inputScope) { setInput(inp.id) }
            } else {
                keepMicrophoneOffHeadset()
                // macOS sometimes moves the mic to a new headset a moment later; check once more.
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self, self.lastRoutedOn == true, !self.alsoSwitchInput else { return }
                    self.keepMicrophoneOffHeadset()
                }
            }
        } else {
            if let out = switchBackDevice(outputScope) { setOutput(out.id) }
            if let inp = switchBackDevice(inputScope) { setInput(inp.id) }
        }
        log("switched to output \"\(deviceName(currentOutput()))\", input \"\(deviceName(currentInput()))\"")
        refreshStatus()
    }

    func keepMicrophoneOffHeadset() {
        let inp = currentInput()
        guard let d = devices(inputScope).first(where: { $0.id == inp }), isHeadset(d),
              let keep = switchBackDevice(inputScope) else { return }
        setInput(keep.id)
        refreshStatus()
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let outputs = devices(outputScope), inputs = devices(inputScope)
        let outID = currentOutput(), inID = currentInput()

        menu.addItem(disabledItem(L("耳机：", "Headset: ") + headsetStatusText))
        if let r = attachedReceiver, receiverDriven, let helper = r.helperProcess {
            let running = isProcessRunning(helper)
            menu.addItem(disabledItem(L("接收器的后台程序：", "Receiver helper: ") + (running ? L("在运行", "running") : L("没在运行", "not running"))))
        }
        menu.addItem(.separator())

        addSection(L("输出", "Output"), outputs, current: outID, action: #selector(pickOutput(_:)), to: menu)
        if let v = volume(outID, outputScope) {
            menu.addItem(sliderItem(value: v, action: #selector(outputVolumeChanged(_:))))
        }
        menu.addItem(.separator())

        addSection(L("输入", "Input"), inputs, current: inID, action: #selector(pickInput(_:)), to: menu)
        if let muted = isMuted(inID, inputScope) {
            let mute = item(L("麦克风静音", "Mute Microphone"), #selector(toggleMicMute), on: muted)
            mute.indentationLevel = 1
            menu.addItem(mute)
        }
        menu.addItem(.separator())

        menu.addItem(item(L("耳机连上、断开时自动切换", "Switch automatically with the headset"), #selector(toggleAutoSwitch), on: autoSwitchEnabled))

        let which = NSMenuItem(title: L("耳机是哪个", "Which device is the headset"), action: nil, keyEquivalent: "")
        which.submenu = headsetSubmenu(outputs)
        menu.addItem(which)

        let mic = item(L("连上耳机时，麦克风也切到耳机", "Also move the microphone to the headset"), #selector(toggleAlsoSwitchInput), on: alsoSwitchInput)
        mic.isEnabled = headsetChosen
        menu.addItem(mic)

        let backOut = NSMenuItem(title: L("耳机断开后，声音切回", "When the headset disconnects, output to"), action: nil, keyEquivalent: "")
        backOut.submenu = switchBackSubmenu(outputs, key: Pref.backOutputUID, action: #selector(pickBackOutput(_:)))
        backOut.isEnabled = headsetChosen
        menu.addItem(backOut)

        let backIn = NSMenuItem(title: L("耳机断开后，麦克风切回", "When the headset disconnects, input from"), action: nil, keyEquivalent: "")
        backIn.submenu = switchBackSubmenu(inputs, key: Pref.backInputUID, action: #selector(pickBackInput(_:)))
        backIn.isEnabled = headsetChosen
        menu.addItem(backIn)

        let now = item(L("现在切到耳机", "Switch to Headset Now"), #selector(switchToHeadsetNow))
        now.isEnabled = headset(outputScope) != nil
        menu.addItem(now)
        let back = item(L("现在切回", "Switch Back Now"), #selector(switchBackNow))
        back.isEnabled = headsetChosen && (switchBackDevice(outputScope) != nil || switchBackDevice(inputScope) != nil)
        menu.addItem(back)
        menu.addItem(.separator())

        menu.addItem(item(L("菜单栏只显示图标", "Show Icon Only in Menu Bar"), #selector(toggleIconOnly), on: defaults.bool(forKey: Pref.iconOnly)))
        menu.addItem(item(L("登录时打开", "Open at Login"), #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled))
        menu.addItem(item(L("声音设置…", "Sound Settings…"), #selector(openSoundSettings)))
        menu.addItem(item(L("项目主页（GitHub）", "Project Page (GitHub)"), #selector(openProjectPage)))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: L("退出 \(appName)", "Quit \(appName)"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    func item(_ title: String, _ action: Selector, on: Bool = false) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        i.state = on ? .on : .off
        return i
    }

    func disabledItem(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    func addSection(_ title: String, _ list: [AudioDevice], current: AudioObjectID, action: Selector, to menu: NSMenu) {
        menu.addItem(disabledItem(title))
        for d in list {
            let i = item(d.name, action, on: d.id == current)
            i.tag = Int(d.id)
            i.indentationLevel = 1
            menu.addItem(i)
        }
    }

    func headsetSubmenu(_ outputs: [AudioDevice]) -> NSMenu {
        let sub = NSMenu()
        for d in outputs {
            let i = item(d.name, #selector(pickHeadset(_:)), on: isHeadset(d))
            i.representedObject = [d.uid, d.name]
            sub.addItem(i)
        }
        if headsetChosen && !outputs.contains(where: isHeadset) {
            let i = item(L("\(headsetName)（未连接）", "\(headsetName) (not connected)"), #selector(pickHeadset(_:)), on: true)
            i.representedObject = [headsetUID, headsetName]
            sub.addItem(i)
        }
        if headsetChosen {
            sub.addItem(.separator())
            sub.addItem(item(L("不指定耳机", "No headset"), #selector(clearHeadset)))
        }
        return sub
    }

    func switchBackSubmenu(_ list: [AudioDevice], key: String, action: Selector) -> NSMenu {
        let sub = NSMenu()
        let chosen = defaults.string(forKey: key) ?? ""
        let previous = item(L("之前在用的设备", "The device used before"), action, on: chosen.isEmpty)
        previous.representedObject = ""
        sub.addItem(previous)
        sub.addItem(.separator())
        for d in list where !isHeadset(d) {
            let i = item(d.name, action, on: d.uid == chosen)
            i.representedObject = d.uid
            sub.addItem(i)
        }
        return sub
    }

    func sliderItem(value: Float, action: Selector) -> NSMenuItem {
        let slider = NSSlider(value: Double(value), minValue: 0, maxValue: 1, target: self, action: action)
        slider.isContinuous = true
        slider.frame = NSRect(x: 30, y: 4, width: 190, height: 20)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 28))
        container.addSubview(slider)
        let i = NSMenuItem()
        i.view = container
        return i
    }

    @objc func pickOutput(_ sender: NSMenuItem) { setOutput(AudioObjectID(sender.tag)); refreshStatus() }
    @objc func pickInput(_ sender: NSMenuItem) { setInput(AudioObjectID(sender.tag)); refreshStatus() }

    @objc func pickHeadset(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2 else { return }
        setHeadset(uid: pair[0], name: pair[1])
    }

    func setHeadset(uid: String, name: String) {
        defaults.set(uid, forKey: Pref.headsetUID)
        defaults.set(name, forKey: Pref.headsetName)
        headsetWasPresent = headsetPresent
        lastRoutedOn = nil
        log("headset set to \"\(name)\"")
        refreshStatus()
    }

    @objc func clearHeadset() {
        defaults.removeObject(forKey: Pref.headsetUID)
        defaults.removeObject(forKey: Pref.headsetName)
        headsetWasPresent = false
        lastRoutedOn = nil
        log("headset cleared")
        refreshStatus()
    }

    @objc func pickBackOutput(_ sender: NSMenuItem) {
        defaults.set(sender.representedObject as? String ?? "", forKey: Pref.backOutputUID)
        refreshStatus()
    }

    @objc func pickBackInput(_ sender: NSMenuItem) {
        defaults.set(sender.representedObject as? String ?? "", forKey: Pref.backInputUID)
        refreshStatus()
    }

    @objc func outputVolumeChanged(_ sender: NSSlider) {
        setVolume(currentOutput(), outputScope, sender.floatValue)
    }

    @objc func toggleMicMute() {
        let id = currentInput()
        setMuted(id, inputScope, !(isMuted(id, inputScope) ?? false))
        refreshStatus()
    }

    @objc func toggleAutoSwitch() { autoSwitchEnabled.toggle(); refreshStatus() }
    @objc func toggleAlsoSwitchInput() { alsoSwitchInput.toggle(); refreshStatus() }

    @objc func toggleIconOnly() {
        defaults.set(!defaults.bool(forKey: Pref.iconOnly), forKey: Pref.iconOnly)
        refreshStatus()
    }

    @objc func switchToHeadsetNow() { route(headsetOn: true) }
    @objc func switchBackNow() { route(headsetOn: false) }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            let alert = NSAlert()
            alert.messageText = L("没能更改「登录时打开」", "Couldn't change Open at Login")
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    @objc func openSoundSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension")!)
    }

    @objc func openProjectPage() {
        NSWorkspace.shared.open(URL(string: projectPage)!)
    }

    // MARK: Receivers that stay plugged in

    func startReceiverMonitor() {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matches = knownReceivers.map { [kIOHIDVendorIDKey: $0.vendorID, kIOHIDProductIDKey: $0.productID] }
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { ctx, _, _, device in
            guard let ctx else { return }
            let app = Unmanaged<AppDelegate>.fromOpaque(ctx).takeUnretainedValue()
            let vendor = IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? Int ?? 0
            let product = IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int ?? 0
            guard let receiver = knownReceivers.first(where: { $0.vendorID == vendor && $0.productID == product }) else { return }
            if app.attachedReceiver == nil { log("receiver for \(receiver.audioNameHint) found") }
            app.attachedReceiver = receiver
            app.receiverAttached(receiver)
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
            IOHIDDeviceRegisterInputReportCallback(device, buffer, 256, { ctx, _, _, _, _, report, length in
                guard let ctx else { return }
                let app = Unmanaged<AppDelegate>.fromOpaque(ctx).takeUnretainedValue()
                guard let receiver = app.attachedReceiver, let on = receiver.parse(report, length) else { return }
                app.receiverReported(on: on)
            }, ctx)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { ctx, _, _, _ in
            guard let ctx else { return }
            let app = Unmanaged<AppDelegate>.fromOpaque(ctx).takeUnretainedValue()
            guard app.attachedReceiver != nil else { return }
            let wasDriving = app.receiverDriven
            app.attachedReceiver = nil
            app.receiverSaysOn = nil
            log("receiver removed")
            if wasDriving { app.headsetChanged(on: false) }
            app.refreshStatus()
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        hidManager = manager
    }

    /// First time a known receiver shows up and no headset is chosen, pick its headset for the user.
    func receiverAttached(_ receiver: Receiver) {
        if !headsetChosen, let d = devices(outputScope).first(where: { $0.name.contains(receiver.audioNameHint) }) {
            setHeadset(uid: d.uid, name: d.name)
        }
        keepReceiverHelperRunning()
        refreshStatus()
    }

    func receiverReported(on: Bool) {
        receiverSaysOn = on
        guard receiverDriven else { return }
        headsetChanged(on: on)
    }

    /// Some receivers only report on/off while the maker's background helper runs; start it if it isn't.
    func keepReceiverHelperRunning() {
        guard autoSwitchEnabled, receiverDriven, let r = attachedReceiver,
              let path = r.helperPath, let helper = r.helperProcess,
              FileManager.default.isExecutableFile(atPath: path),
              !isProcessRunning(helper), !isProcessRunning(r.helperLauncherProcess ?? helper) else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["--background"]
        do { try p.run(); log("receiver helper was not running; started it") }
        catch { log("couldn't start the receiver helper: \(error.localizedDescription)") }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
