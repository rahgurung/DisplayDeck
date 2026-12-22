import AppKit
import Observation

enum BrightnessSource { case apple, ddc, gamma }

/// How a monitor's brightness follows the built-in display's: a line from 0 to 0 and from 100% to 100% that bends
/// through one point, where the user last set the monitor. Unlike a fixed offset it spans the monitor's full range, so a
/// monitor set dimmer still reaches 100% when the built-in display does. A point set with the built-in display within 5%
/// of an end isn't pulled to that end: the user chose that level there, and the line would be nearly vertical.
struct FollowCurve: Equatable {
    let builtin: Double
    let monitor: Double

    static let identity = FollowCurve(builtin: 0.5, monitor: 0.5)
    private static let endMargin = 0.05

    var isIdentity: Bool { abs(builtin - monitor) < 0.005 }

    func monitorLevel(for level: Double) -> Double {
        let x = min(1, max(0, level)), b = min(1, max(0, builtin)), m = min(1, max(0, monitor))
        let y: Double
        if x <= b {
            y = b < Self.endMargin ? m : m * x / b
        } else {
            y = b > 1 - Self.endMargin ? m : m + (1 - m) * (x - b) / (1 - b)
        }
        return min(1, max(0, y))  // Rounding can land a hair past 1.
    }
}

@Observable
final class Display: Identifiable {
    let id: CGDirectDisplayID
    let name: String
    let isBuiltin: Bool
    let ddc: DDCChannel?

    var source: BrightnessSource
    var brightness: Double = 1
    var contrast: Double?
    var volume: Double?
    var inputs: [InputSource] = []
    var currentInput: InputSource?
    /// Names the user gave this monitor's inputs, by input value.
    private(set) var inputNames: [UInt8: String] = [:]
    var probing: Bool
    /// Done reading the monitor after connecting: brightness, contrast, volume and then its inputs (a couple of seconds
    /// after `probing` ends). Shortcuts actions wait for this.
    @ObservationIgnored private(set) var settled = false
    var modes: [ModeOption] = []
    var currentMode: ModeOption?

    private var maxValues: [VCP: UInt16] = [:]

    init(id: CGDirectDisplayID, name: String, ddc: DDCChannel?) {
        self.id = id
        self.name = name
        self.isBuiltin = CGDisplayIsBuiltin(id) != 0
        self.ddc = ddc
        if isBuiltin || AppleBrightness.get(id) != nil {
            source = .apple
            brightness = Double(AppleBrightness.get(id) ?? 1)
            probing = false
        } else {
            source = ddc == nil ? .gamma : .ddc
            probing = ddc != nil
        }
        settled = source != .ddc
        reloadModes()
        // Turned off before a reload (wake, hot-plug): a monitor in standby stays so, and is probed once it's woken.
        if let standby = Self.turnedOff[monitorKey] {
            isOff = true
            if !standby { GammaDimmer.blackOut(id) }
        }
        if Self.turnedOff[monitorKey] != true { probeDDC() }
        inputNames = (Self.savedInputNames[monitorKey] ?? [:]).reduce(into: [:]) { names, entry in
            if let value = UInt8(entry.key) { names[value] = entry.value }
        }
    }

    var sourceLabel: String {
        switch source {
        case .apple: return isBuiltin ? "Built-in" : "Apple display"
        case .ddc: return probing ? "Connecting over DDC…" : "Hardware (DDC)"
        case .gamma: return "Software dimming"
        }
    }

    private func probeDDC() {
        guard let ddc, source == .ddc else { return }
        ddc.read(.brightness) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                if let result {
                    self.maxValues[.brightness] = result.max
                    Self.answeredDDC.insert(self.monitorKey)
                    self.brightness = Double(result.current) / Double(result.max)
                    // Still at its minimum after a wake or reconnect: carry on dimming below it as before.
                    if self.brightness == 0, Self.dimsBelowMinimum, let level = Self.belowMinimum[self.monitorKey] {
                        self.applyBrightness(level)
                    }
                    self.probeInputs()
                } else {
                    self.source = .gamma  // Monitor didn't answer; fall back to software dimming.
                    self.settled = true
                }
                self.probing = false
                // If following the built-in display, start now rather than at the next check, so a key press right
                // after connecting isn't undone by it.
                NotificationCenter.default.post(name: Self.followNow, object: self)
            }
        }
        ddc.read(.powerMode) { [weak self] result in
            DispatchQueue.main.async { self?.supportsStandby = result.map { (1...5).contains($0.current) } ?? false }
        }
        for code in [VCP.volume, .contrast] {
            ddc.read(code) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self, let result else { return }
                    self.maxValues[code] = result.max
                    let value = Double(result.current) / Double(result.max)
                    if code == .volume { self.volume = value } else { self.contrast = value }
                }
            }
        }
    }

    /// Reads the current input, then the inputs the monitor lists in its capabilities string. Falls back to the
    /// common connectors when the monitor reports an input but doesn't list them.
    private func probeInputs() {
        guard let ddc else { return }
        let key = monitorKey
        ddc.read(.inputSource) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                if let input = self.input(from: result) {
                    self.currentInput = input
                    // Only the first reading counts: a later reload may happen while the monitor shows another device.
                    if Self.macInputs[key] == nil { Self.macInputs[key] = input }
                }
                if let listed = Self.listedInputs[key] {
                    self.setInputs(listed)
                } else if Self.capabilityWaiters[key] == nil {
                    self.setInputs([])  // The capabilities read failed.
                }
            }
        }
        // The capabilities string takes a couple of seconds to read and holds up other DDC commands meanwhile, so it's
        // read once per monitor rather than on every reload. A reload during the read (common on wake or hot-plug)
        // waits for it instead of starting a second one: two reads at once garble each other's replies.
        guard Self.listedInputs[key] == nil else { return }
        let apply: ([InputSource]) -> Void = { [weak self] listed in self?.setInputs(listed) }
        guard Self.capabilityWaiters[key] == nil else {
            Self.capabilityWaiters[key]?.append(apply)
            return
        }
        Self.capabilityWaiters[key] = [apply]
        let vendor = vendor
        ddc.readCapabilities { capabilities in
            let listed = capabilities.map { InputSource.parse(capabilities: $0, vendor: vendor) } ?? []
            DispatchQueue.main.async {
                if capabilities != nil { Self.listedInputs[key] = listed }
                Self.capabilityWaiters.removeValue(forKey: key)?.forEach { $0(listed) }
            }
        }
    }

    /// Decodes a VCP 0x60 reply; some monitors put junk in the high byte, and 0 means no answer.
    private func input(from result: (current: UInt16, max: UInt16)?) -> InputSource? {
        guard let value = result.map({ UInt8($0.current & 0xFF) }), value != 0 else { return nil }
        return InputSource(value: value, vendor: vendor)
    }

    private var vendor: UInt32 { CGDisplayVendorNumber(id) }

    /// The input the monitor was on when DisplayDeck first found it this session, which is the one this Mac is on.
    private var macInput: InputSource? { Self.macInputs[monitorKey] }

    func label(for input: InputSource) -> String {
        inputNames[input.value]?.trimmingCharacters(in: .whitespaces) ?? defaultName(for: input)
    }

    /// The connector name where the code is known. Otherwise "This Mac" for the input the Mac is on, and
    /// "Other input" for the rest, numbered when there's more than one.
    func defaultName(for input: InputSource) -> String {
        if let name = input.knownName { return name }
        if input == macInput { return "This Mac" }
        let others = inputs.filter { $0.knownName == nil && $0 != macInput }
        guard others.count > 1, let index = others.firstIndex(of: input) else { return "Other input" }
        return "Other input \(index + 1)"
    }

    /// Called on every keystroke, so the name is only trimmed when shown. An empty name goes back to the default.
    func renameInput(_ input: InputSource, to name: String) {
        inputNames[input.value] = name.trimmingCharacters(in: .whitespaces).isEmpty ? nil : name
        saveInputNames()
    }

    /// Goes back to the default name for every input on this monitor.
    func resetInputNames() {
        inputNames = [:]
        saveInputNames()
    }

    private func saveInputNames() {
        var saved = Self.savedInputNames
        saved[monitorKey] = inputNames.isEmpty ? nil : Dictionary(uniqueKeysWithValues: inputNames.map { (String($0.key), $0.value) })
        UserDefaults.standard.set(saved, forKey: "inputNames")
    }

    /// Identifies the monitor across reconnects. Two of the same model are told apart by serial number, except on
    /// monitors that report serial 0, which then share input names.
    /// Identifies this monitor across reloads and reconnections, for settings kept per monitor.
    var monitorKey: String { "\(vendor)-\(CGDisplayModelNumber(id))-\(CGDisplaySerialNumber(id))" }

    /// Monitors that have answered DDC on this Mac. One of them on software dimming most likely wasn't ready yet.
    static var answeredDDC: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "ddcMonitors") ?? []) }
        set { UserDefaults.standard.set(newValue.sorted(), forKey: "ddcMonitors") }
    }

    /// On software dimming although it has answered DDC before.
    var fellBack: Bool { source == .gamma && !isOff && Self.answeredDDC.contains(monitorKey) }

    private static var savedInputNames: [String: [String: String]] {
        UserDefaults.standard.dictionary(forKey: "inputNames") as? [String: [String: String]] ?? [:]
    }

    // Per monitor, for the rest of the session; Display objects are rebuilt on every reload.
    private static var listedInputs: [String: [InputSource]] = [:]
    private static var capabilityWaiters: [String: [([InputSource]) -> Void]] = [:]
    private static var macInputs: [String: InputSource] = [:]

    private func setInputs(_ listed: [InputSource]) {
        var inputs = listed.isEmpty && currentInput != nil ? InputSource.common(vendor: vendor) : listed
        if let current = currentInput, !inputs.contains(current) { inputs.append(current) }
        self.inputs = inputs
        settled = true  // The last reading after connecting; contrast and volume were answered before it.
    }

    func reloadModes() {
        modes = DisplayModes.all(for: id)
        currentMode = DisplayModes.current(for: id)
    }

    /// Reads the level back from a display macOS also changes, with its brightness keys and auto-brightness, so its
    /// slider matches. Only the built-in display and Apple displays; the rest change only through DisplayDeck.
    func refreshBrightness() {
        guard source == .apple, let level = AppleBrightness.get(id).map(Double.init), abs(level - brightness) >= 0.005 else { return }
        brightness = level
    }

    /// A change the user made, from the slider or the brightness keys. While following the built-in display it also
    /// becomes the point this monitor's curve passes through.
    func setBrightness(_ value: Double) {
        applyBrightness(value)
        if let followedLevel { saveCurve(FollowCurve(builtin: followedLevel, monitor: brightness)) }
        // Monitors following this one catch up right away rather than at the next check.
        if isBuiltin { NotificationCenter.default.post(name: Self.followNow, object: self) }
    }

    /// Asks DisplayManager to follow the built-in display now instead of at its next check: posted when the built-in
    /// slider moves and when a monitor finishes connecting.
    static let followNow = Notification.Name("DisplayDeck.followNow")

    private func applyBrightness(_ value: Double) {
        // A command could wake a monitor in standby, and a blacked-out display would light up again.
        guard !isOff else { return }
        let previous = brightness
        brightness = min(1, max(minBrightness, value))
        switch source {
        case .apple: AppleBrightness.set(id, Float(brightness))
        case .ddc:
            // Below 0 the monitor stays at its minimum and the rest is software dimming, so there's nothing new to send.
            if brightness > 0 || previous > 0 { send(.brightness, max(0, brightness)) }
            if brightness < 0 {
                GammaDimmer.set(id, 1 + brightness / Self.belowMinimumRange * 0.75)  // A quarter of normal at the bottom.
            } else {
                GammaDimmer.restore(id)
            }
            Self.belowMinimum[monitorKey] = brightness < 0 ? brightness : nil
        case .gamma: GammaDimmer.set(id, brightness)
        }
    }

    // MARK: Turning off

    /// Turned off from the menu: in DDC standby, or blacked out in software.
    private(set) var isOff = false
    /// Turning on a monitor in standby, which takes a few seconds.
    private(set) var isWaking = false
    /// Answers DDC power-mode requests, so turning it off puts it in standby rather than blacking it out.
    @ObservationIgnored private var supportsStandby = false
    /// Displays turned off, by monitor, and whether they're in standby (rather than blacked out). Kept across reloads,
    /// which rebuild every Display.
    private static var turnedOff: [String: Bool] = [:]

    func turnOff() {
        guard !isOff else { return }
        let standby = source == .ddc && supportsStandby
        if standby { ddc?.set(.powerMode, 4) } else { GammaDimmer.blackOut(id) }
        isOff = true
        Self.turnedOff[monitorKey] = standby
        Telemetry.send("Display.turnedOff", payload: ["method": standby ? "standby" : "blackout"])
    }

    func turnOn() {
        guard isOff, !isWaking else { return }
        if Self.turnedOff.removeValue(forKey: monitorKey) == true { return wake(attempt: 1) }
        isOff = false
        GammaDimmer.restore(id)
        // Dimmed in software before it was turned off: dim it again.
        if source == .gamma || brightness < 0 { applyBrightness(brightness) }
        NotificationCenter.default.post(name: Self.followNow, object: self)
    }

    /// Monitors take a few seconds to wake and may not answer meanwhile, so ask again until it says it's on.
    private func wake(attempt: Int) {
        isWaking = true
        ddc?.set(.powerMode, 1)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.ddc?.read(.powerMode) { result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if result?.current == 1 || attempt >= 4 { self.finishWaking() } else { self.wake(attempt: attempt + 1) }
                }
            }
        }
    }

    private func finishWaking() {
        isWaking = false
        isOff = false
        if probing { probeDDC() }  // Not probed while it was in standby after a reload.
        NotificationCenter.default.post(name: Self.followNow, object: self)
    }

    /// Called when the menu opens: a monitor in standby may have been turned on with its own power button.
    func refreshPower() {
        guard isOff, !isWaking, Self.turnedOff[monitorKey] == true else { return }
        ddc?.read(.powerMode) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, result?.current == 1, self.isOff, !self.isWaking else { return }
                Self.turnedOff[self.monitorKey] = nil
                self.finishWaking()
            }
        }
    }

    /// On quit, wakes a monitor in standby without waiting to hear back. Blacked-out displays are put back by macOS.
    func turnOnBeforeQuitting() {
        guard Self.turnedOff[monitorKey] == true, let ddc else { return }
        // A monitor still going to sleep can ignore the first request; the test monitor needed a second.
        ddc.set(.powerMode, 1)
        ddc.flush()
        Thread.sleep(forTimeInterval: 0.5)
        ddc.set(.powerMode, 1)
        ddc.flush()
    }

    // MARK: Dimming below the minimum

    /// How far below 0 a monitor's brightness goes when dimming below its minimum is on: the slider then starts at −40.
    static let belowMinimumRange = 0.4
    static var dimsBelowMinimum: Bool { UserDefaults.standard.bool(forKey: "dimBelowMinimum") }

    /// Below 0 only for monitors controlled over DDC: displays without it are dimmed in software anyway, and Apple
    /// displays go dark enough by themselves.
    var minBrightness: Double { source == .ddc && Self.dimsBelowMinimum ? -Self.belowMinimumRange : 0 }

    /// Back within range after dimming below the minimum is turned off.
    func clampBrightness() {
        if brightness < minBrightness { applyBrightness(minBrightness) }
    }

    /// Levels below the minimum, by monitor, so a reload (which rebuilds every Display) keeps them.
    private static var belowMinimum: [String: Double] = [:]

    // MARK: Following the built-in display

    /// Built-in displays and Apple displays manage their own brightness; the rest can follow the built-in one.
    var canFollowBuiltin: Bool { !isBuiltin && source != .apple && !probing }

    /// The built-in display's brightness this monitor last followed, or nil while not following.
    @ObservationIgnored private(set) var followedLevel: Double?

    /// Matches the built-in display's brightness through this monitor's curve (the same percentage until the user adjusts
    /// it). Only sends a command when the value changes, since the built-in level is checked twice a second.
    func follow(_ level: Double) {
        guard !isOff else { return }  // Catches up once it's turned on again.
        if Self.needsPoint.remove(monitorKey) != nil { return startFollowing(level) }
        followedLevel = level
        let target = (Self.curves[monitorKey] ?? .identity).monitorLevel(for: level)
        if abs(target - brightness) >= 0.005 { applyBrightness(target) }
    }

    /// Starts following without changing anything: the current levels become the point the curve passes through.
    func startFollowing(_ level: Double) {
        followedLevel = level
        saveCurve(FollowCurve(builtin: level, monitor: brightness))
    }

    /// For when following is switched on but this monitor's level can't be read yet (still connecting over DDC, or no
    /// built-in display with the lid closed): it takes its point from the levels at its first follow instead.
    func learnPointWhenFollowing() { Self.needsPoint.insert(monitorKey) }

    func stopFollowing() {
        followedLevel = nil
        Self.needsPoint.remove(monitorKey)
    }

    private func saveCurve(_ curve: FollowCurve) {
        // Following stays within the monitor's own range; dimming below it is only by hand.
        let curve = FollowCurve(builtin: curve.builtin, monitor: max(0, curve.monitor))
        Self.curves[monitorKey] = curve.isIdentity ? nil : curve
        UserDefaults.standard.set(Self.curves.mapValues { [$0.builtin, $0.monitor] }, forKey: "brightnessCurves")
    }

    // Per monitor and shared across reloads, which rebuild every Display. Loaded once; slider drags update them often.
    private static var curves: [String: FollowCurve] = {
        let saved = UserDefaults.standard.dictionary(forKey: "brightnessCurves") as? [String: [Double]] ?? [:]
        return saved.compactMapValues { $0.count == 2 ? FollowCurve(builtin: $0[0], monitor: $0[1]) : nil }
    }()
    private static var needsPoint: Set<String> = []

    func setVolume(_ value: Double) {
        volume = min(1, max(0, value))
        send(.volume, volume!)
    }

    func setContrast(_ value: Double) {
        contrast = min(1, max(0, value))
        send(.contrast, contrast!)
    }

    /// Switching to an input connected to another device usually makes this display disappear from the Mac;
    /// the reconfiguration callback in DisplayManager then reloads the list. If the input has no signal, the monitor
    /// hunts for one that does, which can take a while, so keep reading the input back until it settles.
    func setInput(_ input: InputSource) {
        guard !isOff else { return }
        currentInput = input
        ddc?.set(.inputSource, UInt16(input.value))
        Telemetry.send("Input.switched")
        inputSwitch += 1
        let attempt = inputSwitch
        for delay in [3.0, 6.0, 10.0, 15.0, 20.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.inputSwitch == attempt else { return }  // A newer switch is being checked.
                self.refreshInput(attempt: attempt)
            }
        }
    }

    /// Reads the input the monitor is showing now. Called whenever the menu opens, since the input can also change
    /// from the monitor's own buttons or when it switches to a device that turns on.
    func refreshInput() { refreshInput(attempt: inputSwitch) }

    private func refreshInput(attempt: Int) {
        guard source == .ddc, !probing, !isOff, !inputs.isEmpty else { return }
        ddc?.read(.inputSource) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.inputSwitch == attempt, let current = self.input(from: result) else { return }
                self.currentInput = current
                if !self.inputs.contains(current) { self.inputs.append(current) }
            }
        }
    }

    @ObservationIgnored private var inputSwitch = 0

    private func send(_ code: VCP, _ value: Double) {
        guard !isOff else { return }
        let max = maxValues[code] ?? 100
        ddc?.set(code, UInt16((value * Double(max)).rounded()))
    }

    // MARK: Resolution

    /// One entry per distinct resolution, preferring the current refresh rate.
    var resolutionOptions: [ModeOption] {
        var bySize: [String: ModeOption] = [:]
        var order: [String] = []
        let currentRefresh = currentMode?.refresh ?? 0
        for mode in modes {
            if let existing = bySize[mode.sizeKey] {
                if abs(mode.refresh - currentRefresh) < abs(existing.refresh - currentRefresh) { bySize[mode.sizeKey] = mode }
            } else {
                bySize[mode.sizeKey] = mode
                order.append(mode.sizeKey)
            }
        }
        return order.compactMap { bySize[$0] }
    }

    struct RefreshChoice: Identifiable {
        let mode: ModeOption
        let rate: Int
        /// Reaching this rate means switching between the HiDPI and non-HiDPI variant of the resolution.
        let changesHiDPI: Bool
        var id: Int { rate }
    }

    /// Every refresh rate available at the current resolution, whether or not it needs the other HiDPI variant
    /// (some monitors only offer high rates without HiDPI). Prefers the current variant for each rate.
    var refreshChoices: [RefreshChoice] {
        guard let currentMode else { return [] }
        func rank(_ mode: ModeOption) -> Int {
            mode.sizeKey == currentMode.sizeKey ? 0 : mode.isHiDPI == currentMode.isHiDPI ? 1 : 2
        }
        var byRate: [Int: ModeOption] = [:]
        for mode in modes where mode.width == currentMode.width && mode.height == currentMode.height {
            let rate = Int(mode.refresh.rounded())
            if let existing = byRate[rate], rank(existing) <= rank(mode) { continue }
            byRate[rate] = mode
        }
        return byRate.keys.sorted().map { rate in
            let mode = byRate[rate]!
            return RefreshChoice(mode: mode, rate: rate, changesHiDPI: mode.isHiDPI != currentMode.isHiDPI)
        }
    }

    func apply(_ option: ModeOption) {
        DisplayModes.apply(option, to: id)
        reloadModes()
    }
}

@Observable
final class DisplayManager {
    var displays: [Display] = []
    var isMirrored = false
    private var reloadWorkItem: DispatchWorkItem?
    private var reloads = 0
    private var fallbackRetries = 0

    init() {
        reload()
        CGDisplayRegisterReconfigurationCallback({ _, flags, context in
            guard let context, !flags.contains(.beginConfigurationFlag) else { return }
            let manager = Unmanaged<DisplayManager>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { manager.scheduleReload() }
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    private func scheduleReload() {
        reloadWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.reload() }
        reloadWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: item)
    }

    func reload() {
        fallbackRetries = 0
        load()
    }

    private func load() {
        reloads += 1
        let ids = Mirroring.onlineDisplays()
        var channels = DDCChannel.discover()
        let externals = ids.filter { CGDisplayIsBuiltin($0) == 0 }
        let screenNames = Dictionary(NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, String)? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return (number.uint32Value, screen.localizedName)
        }, uniquingKeysWith: { a, _ in a })

        displays = ids.map { id in
            var channel: DDCChannel?
            var productName: String?
            if CGDisplayIsBuiltin(id) == 0, let index = bestChannel(for: id, in: channels, onlyOne: externals.count == 1) {
                channel = channels[index].channel
                productName = channels[index].attributes["ProductName"] as? String
                channels.remove(at: index)
            }
            let name = screenNames[id] ?? productName ?? (CGDisplayIsBuiltin(id) != 0 ? "Built-in Display" : "Display \(id)")
            return Display(id: id, name: name, ddc: channel)
        }
        // Built-in first, then externals.
        displays.sort { ($0.isBuiltin ? 0 : 1) < ($1.isBuiltin ? 0 : 1) }
        isMirrored = Mirroring.isMirrored
        // The new Display objects start following straight away, and the check stops when nothing can follow.
        updateBrightnessSync(learnCurves: false)
        retryIfFellBack(after: reloads)
    }

    /// Right after a wake or reconnect, a monitor can miss DDC (macOS hasn't set up its channel yet, or it doesn't
    /// answer in time) and end up on software dimming until the next reload. Reloads again a few seconds later, up to
    /// three times, as the Refresh button would.
    private func retryIfFellBack(after reload: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, reload == reloads else { return }  // Reloaded since.
            // A monitor turned off from the menu is probed only once it's woken.
            if displays.contains(where: { $0.probing && !$0.isOff }) { return retryIfFellBack(after: reload) }
            guard fallbackRetries < 3, displays.contains(where: \.fellBack) else { return }
            fallbackRetries += 1
            load()
        }
    }

    private func bestChannel(for id: CGDirectDisplayID, in channels: [(attributes: [String: Any], channel: DDCChannel)], onlyOne: Bool) -> Int? {
        func int(_ value: Any?) -> UInt32? { (value as? NSNumber).map { UInt32(truncatingIfNeeded: $0.int64Value) } }
        let scored = channels.enumerated().map { index, entry -> (Int, Int) in
            var score = 0
            if int(entry.attributes["LegacyManufacturerID"]) == CGDisplayVendorNumber(id) { score += 1 }
            if int(entry.attributes["ProductID"]) == CGDisplayModelNumber(id) { score += 1 }
            let serial = CGDisplaySerialNumber(id)
            if serial != 0, int(entry.attributes["SerialNumber"]) == serial { score += 1 }
            return (index, score)
        }
        if let best = scored.max(by: { $0.1 < $1.1 }), best.1 >= 2 { return best.0 }
        return onlyOne && channels.count == 1 ? 0 : nil
    }

    // MARK: Following the built-in display

    static var followsBuiltin: Bool { UserDefaults.standard.bool(forKey: "followBuiltinBrightness") }
    private var syncTimer: Timer?
    private var builtinObserver: NSObjectProtocol?

    /// Starts or stops following the built-in display's brightness, per the setting. Polls rather than waiting for a
    /// notification, since macOS doesn't publish one for brightness changes; reading it is cheap.
    /// - Parameter learnCurves: when the user switches it on, each monitor's current level becomes its curve's point, so it
    ///   doesn't jump to the built-in display's level (or to a curve saved earlier).
    func updateBrightnessSync(learnCurves: Bool) {
        syncTimer?.invalidate()
        syncTimer = nil
        builtinObserver.map(NotificationCenter.default.removeObserver)
        builtinObserver = nil
        guard Self.followsBuiltin else {
            displays.forEach { $0.stopFollowing() }
            return
        }
        if learnCurves {
            let level = builtinLevel()
            for display in displays where !display.isBuiltin && display.source != .apple {
                if let level, display.canFollowBuiltin { display.startFollowing(level) } else { display.learnPointWhenFollowing() }
            }
        }
        // Nothing to do without a built-in display (e.g. lid closed) or a monitor that can follow it. A reload
        // re-evaluates this when displays come and go.
        guard displays.contains(where: \.isBuiltin), displays.contains(where: { !$0.isBuiltin && $0.source != .apple }) else { return }
        // Common modes, so monitors keep following while a slider is being dragged (event tracking mode).
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.followBuiltin() }
        RunLoop.main.add(timer, forMode: .common)
        syncTimer = timer
        builtinObserver = NotificationCenter.default.addObserver(forName: Display.followNow, object: nil,
                                                                 queue: .main) { [weak self] _ in self?.followBuiltin() }
        followBuiltin()
    }

    private func builtinLevel() -> Double? {
        guard let builtin = displays.first(where: \.isBuiltin), let level = AppleBrightness.get(builtin.id) else { return nil }
        return Double(level)
    }

    /// Each monitor tracks the level it last followed, so one that just finished connecting or appeared after a reload
    /// catches up on the next tick.
    private func followBuiltin() {
        guard let level = builtinLevel() else { return }  // No built-in display, e.g. with the lid closed.
        if let builtin = displays.first(where: \.isBuiltin), abs(builtin.brightness - level) >= 0.005 {
            builtin.brightness = level  // Keep its slider in step with auto-brightness and the keys.
        }
        for display in displays where display.canFollowBuiltin {
            if let followed = display.followedLevel, abs(followed - level) < 0.005 { continue }
            display.follow(level)
        }
    }

    func setMirrored(_ on: Bool) {
        Mirroring.setMirrored(on)
        isMirrored = on
        scheduleReload()
    }

    /// The last display you can see can't be turned off, so the menu stays in reach.
    func canTurnOff(_ display: Display) -> Bool {
        displays.contains { $0 !== display && !$0.isOff }
    }

    /// Displays affected by a key press: the one under the mouse plus anything mirroring it.
    func displaysUnderCursor() -> [Display] {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let number = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return [] }
        let id = number.uint32Value
        let primary = CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay ? CGDisplayMirrorsDisplay(id) : id
        return displays.filter { $0.id == primary || CGDisplayMirrorsDisplay($0.id) == primary }
    }
}
