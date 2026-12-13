import CoreAudio
import Foundation
import MacMuteCore

/// Mutes every input device through the CoreAudio HAL.
///
/// This is the layer that actually guarantees silence: no permission, about 1.5 ms of
/// writes for a typical set of devices, and it cannot be undone by whichever app is
/// capturing. Teams rewrites input *volume* when it joins a meeting (measured: 0.88 to
/// 1.00) but leaves the mute property alone, which is why mute is preferred, why the
/// volume fallback re-asserts itself, and why every write is confirmed by reading back.
///
/// The decisions live in `MuteEngine`; this type is the CoreAudio half — device
/// discovery, property access, and the listeners that keep the icon current without
/// polling anything.
final class AudioController: AudioBackend {

    private static let baselineKey = "muteBaseline"
    private static let deafKey = "devicesIgnoringWrites"

    private lazy var engine = MuteEngine(backend: self)

    /// Fires when any input device starts or stops being captured, and when the set of
    /// devices changes. This is what turns the menu bar icon green.
    var onInputActivityChange: (() -> Void)?

    /// Fires when a device that nothing was capturing from starts being captured. That
    /// edge is what a meeting starting looks like from here, and it is the moment worth
    /// asking Teams what it thinks its own mute state is.
    ///
    /// Separate from `onInputActivityChange`, which also fires for capture stopping and
    /// for the device list changing, and which stays true throughout when a second app
    /// joins a microphone that was already open.
    var onCaptureStarted: (() -> Void)?

    /// Fires when a device lost the mute we put on it and neither the mute property nor
    /// the volume could close it again. The app is then wrong about the microphone, and
    /// the user has to be told rather than left believing the icon.
    var onMuteLost: (() -> Void)?

    /// Fires when a microphone something is listening through lost the mute we put on
    /// it, once the mute is back on. Teams is usually what took it off — it writes its
    /// own mute into the device, so unmuting inside Teams clears ours — and whether that
    /// was the user is for whoever can ask Teams to find out.
    var onReopenedWhileMuted: (() -> Void)?

    /// Asked before the mute goes back on a microphone in use that lost it. Returning true
    /// takes the decision over and leaves the device open meanwhile, and `decided` must
    /// then be called, shortly: it puts the mute back unless the app has gone live.
    var onReopening: ((_ decided: @escaping () -> Void) -> Bool)?

    /// Fires when a microphone something is listening through reads muted while the app
    /// says live: muted from inside Teams, which writes that into the device too, or
    /// left muted by something else on the device a call has just started using.
    var onSilencedWhileLive: (() -> Void)?

    /// What each device can do, resolved once per device-list change. Probing this on
    /// every keypress cost tens of milliseconds against about 1.5 ms for the writes.
    private struct CachedDevice {
        var info: AudioDeviceInfo
        var name: String
        var volumeTargets: [VolumeTarget]
    }

    /// Where a device's input level can be written. Some devices expose no writable
    /// `VolumeScalar` channel but do accept the AudioHardwareService virtual main
    /// volume, so both are probed before a device is declared unmutable.
    private struct VolumeTarget {
        var selector: AudioObjectPropertySelector
        var element: UInt32
    }

    /// kAudioHardwareServiceDeviceProperty_VirtualMainVolume, not exposed to Swift.
    private static let virtualMainVolume: AudioObjectPropertySelector = 0x766d7663  // 'vmvc'

    private let deferQueue = DispatchQueue(label: "com.tuanbt.macmute.audio.deferred",
                                           qos: .userInitiated)
    private var cache: [UInt32: CachedDevice] = [:]
    private var order: [UInt32] = []
    private var activityListeners: [AudioDeviceID: AudioObjectPropertyListenerBlock] = [:]
    private var volumeGuards: [AudioDeviceID: (block: AudioObjectPropertyListenerBlock,
                                               address: AudioObjectPropertyAddress)] = [:]
    private var muteListeners: [AudioDeviceID: AudioObjectPropertyListenerBlock] = [:]
    /// Microphones left open for a moment while Teams is asked who opened them.
    private var undecided: Set<UInt32> = []
    private var micSwitch = MicSwitch()

    init() {
        refreshCache()
        refreshInputActivity()
        engine.onLog = { Log.write($0) }
        engine.onBaselineChange = { [weak self] baseline in self?.persist(baseline) }
        engine.seedDeafDevices(Set(UserDefaults.standard.stringArray(forKey: Self.deafKey) ?? []))
        engine.onDeafDevicesChange = { uids in
            Log.write("devices ignoring writes: \(uids.sorted())")
            // Per-process aggregates carry the client's pid in their UID, so they never
            // recur and remembering one helps nobody. Left in, the list grew by a few
            // entries every session and was never read usefully again.
            let durable = uids.filter { !MuteEngine.isEphemeral($0) }
            UserDefaults.standard.set(durable.sorted(), forKey: Self.deafKey)
        }
        recoverFromCrashIfNeeded()
        observeDeviceList()
        refreshActivityListeners()
        logSnapshot("launch")
    }

    // MARK: - Public surface

    var isMuted: Bool { engine.isMuted }

    @discardableResult
    func setMuted(_ muted: Bool) -> Bool { engine.setMuted(muted) }

    /// Clears a mute something else left on a microphone in use, for when the app and
    /// Teams both say live. Returns what it opened.
    func openCapturingDevices() -> [String] { engine.openCapturingDevices() }

    /// True while any app is capturing from any input device — the same signal behind
    /// the orange dot macOS shows in the menu bar.
    ///
    /// Stored rather than probed. Asking the HAL costs a round trip per device, a
    /// Bluetooth headset answers slowly, and this is read several times per redraw.
    /// The listeners below already tell us exactly when it changes.
    private(set) var isInputActive = false

    /// True while the call is moving from one microphone to another.
    var isSwitchingMicrophone: Bool {
        micSwitch.isSwitching(at: ProcessInfo.processInfo.systemUptime)
    }

    func callBegan() {
        micSwitch.begin(capturing: capturingDevices, at: ProcessInfo.processInfo.systemUptime)
    }

    func callEnded() { micSwitch.end() }

    private var capturingDevices: Set<UInt32> = []

    private func refreshInputActivity() {
        let previous = capturingDevices
        capturingDevices = Set(order.filter { isRunning($0) })
        isInputActive = !capturingDevices.isEmpty
        let started = capturingDevices.subtracting(previous)
        let stopped = previous.subtracting(capturingDevices)
        if !started.isEmpty || !stopped.isEmpty {
            let (on, off, now) = (names(started), names(stopped), names(capturingDevices))
            Log.write("capture: started \(on) stopped \(off) now \(now), app muted=\(engine.isMuted)")
            micSwitch.changed(started: started, stopped: stopped,
                              at: ProcessInfo.processInfo.systemUptime)
        }
        if !started.isEmpty {
            // What each device actually holds at the moment a call opens it is the one
            // reading that can tell a mute that never landed from one undone later.
            logSnapshot("capture started")
            onCaptureStarted?()
            // A call opening on a device that something else left muted, with the app
            // saying live: the icon goes green over a microphone nobody can hear.
            if !engine.isMuted, started.contains(where: { mute(of: $0) == true }) {
                onSilencedWhileLive?()
            }
        }
    }

    private func names(_ ids: Set<UInt32>) -> [String] {
        order.filter(ids.contains).map { cache[$0]?.name ?? "#\($0)" }
    }

    /// Called on quit and from the signal handlers. A HAL mute outlives the process
    /// that set it, so skipping this leaves the microphone dead with nothing in the
    /// macOS UI to explain it.
    func restoreOnExit() {
        Log.write("exit: muted=\(engine.isMuted) baseline=\(engine.baseline.keys.sorted())")
        // `isMuted` is not the question. A device can be wearing a mute of ours while
        // the app believes the microphone is live, and that is precisely the state that
        // must not be allowed to outlive the process. A baseline still holding entries
        // means a restore is owed, whatever the flag says.
        guard engine.isMuted || !engine.baseline.isEmpty else { return }
        engine.setMuted(false)
    }

    /// Clears the mute on every input device, whatever put it there, and forgets the
    /// devices that only ever ignored us. The escape hatch for a microphone that is
    /// silent with nothing in the macOS UI to explain it.
    func forceUnmuteEverything() {
        Log.write("force unmute everything")
        engine.setMuted(false)
        for id in order {
            stopVolumeGuard(id)
            _ = setMute(id, false)
            if let level = volume(of: id), level <= 0.0001 { _ = setVolume(id, 1.0) }
        }
    }

    // MARK: - AudioBackend

    func inputDevices() -> [AudioDeviceInfo] { order.compactMap { cache[$0]?.info } }

    func mute(of id: UInt32) -> Bool? { Self.readMute(id) }

    private static func readMute(_ id: UInt32) -> Bool? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
                                                 mScope: kAudioDevicePropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(id, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr
        else { return nil }
        return value != 0
    }

    func setMute(_ id: UInt32, _ muted: Bool) -> Bool {
        guard cache[id]?.info.muteSettable == true else { return false }
        var address = muteAddress()
        var value: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(id, &address, 0, nil,
                                          UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    func volume(of id: UInt32) -> Float? { Self.readVolume(id, cache[id]?.volumeTargets ?? []) }

    private static func readVolume(_ id: UInt32, _ targets: [VolumeTarget]) -> Float? {
        for target in targets {
            var address = AudioObjectPropertyAddress(mSelector: target.selector,
                                                     mScope: kAudioDevicePropertyScopeInput,
                                                     mElement: target.element)
            var value: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr {
                return value
            }
        }
        return nil
    }

    func setVolume(_ id: UInt32, _ volume: Float) -> Bool {
        var applied = false
        for target in cache[id]?.volumeTargets ?? [] {
            var address = volumeAddress(target)
            var value = Float32(volume)
            if AudioObjectSetPropertyData(id, &address, 0, nil,
                                          UInt32(MemoryLayout<Float32>.size), &value) == noErr {
                applied = true
            }
        }
        return applied
    }

    /// Keeps a volume-muted device at zero, because Teams raises input gain when it
    /// joins a meeting and would otherwise quietly reopen the microphone.
    ///
    /// Our own write fires this notification too, so the test has to be "is the level
    /// above zero" and never "did something change". The strike count is the backstop
    /// for a device that never settles: after a few failed corrections the guard
    /// removes itself instead of spinning against coreaudiod.
    func startVolumeGuard(_ id: UInt32) {
        guard volumeGuards[id] == nil, let targets = cache[id]?.volumeTargets,
              let first = targets.first else { return }
        var strikes = 0
        var address = volumeAddress(first)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.engine.isMuted else { return }
            guard let value = self.volume(of: id), value > 0.0001 else {
                strikes = 0
                return
            }
            strikes += 1
            let name = self.cache[id]?.name ?? "#\(id)"
            guard strikes <= 5 else {
                // The one way this guard can leave a microphone open behind a red icon.
                Log.write("⚠︎ volume guard: \(name) keeps rising (\(value)), GIVING UP — device is live")
                self.stopVolumeGuard(id)
                return
            }
            Log.write("volume guard: \(name) raised to \(value) while muted, back to 0 (strike \(strikes))")
            _ = self.setVolume(id, 0)
        }
        if AudioObjectAddPropertyListenerBlock(id, &address, DispatchQueue.main, block) == noErr {
            volumeGuards[id] = (block, address)
        }
    }

    /// Read from the same listener-maintained set as `isInputActive`. Probing the HAL
    /// here would put a round trip per device back onto the keypress.
    func isCapturing(_ id: UInt32) -> Bool { capturingDevices.contains(id) }

    /// The devices nobody is listening through are silenced just after the keypress
    /// returns instead of during it. Writing to a Bluetooth or virtual device costs
    /// many times what the built-in microphone does, and none of it affects whether
    /// you are audible right now.
    func deferWork(_ work: @escaping () -> Void) {
        deferQueue.async(execute: work)
    }

    func stopVolumeGuard(_ id: UInt32) {
        // The address is kept alongside the block. Looking it up in the cache again
        // failed for any device that had already left the cache, and because the entry
        // was removed first the listener then stayed registered for good — bound to an
        // id CoreAudio is free to hand to a different device.
        guard let guarded = volumeGuards.removeValue(forKey: id) else { return }
        var address = guarded.address
        AudioObjectRemovePropertyListenerBlock(id, &address, DispatchQueue.main, guarded.block)
    }

    // MARK: - Persistence

    /// Stored as a plain property list rather than JSON. This runs inside the keypress
    /// — the baseline has to reach disk before the device is written, or a crash in
    /// between leaves a mute nothing will undo — and JSONEncoder measured about a
    /// millisecond even for a single entry.
    private func persist(_ baseline: [String: MuteEngine.Baseline]) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        defer {
            Timing.note(String(format: "    persist %.2f ms (%d devices)",
                               Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6,
                               baseline.count))
        }
        guard !baseline.isEmpty else {
            UserDefaults.standard.removeObject(forKey: Self.baselineKey)
            return
        }
        var plist: [String: [String: Any]] = [:]
        for (uid, entry) in baseline {
            var fields: [String: Any] = ["m": entry.muted]
            if let volume = entry.volume { fields["v"] = Double(volume) }
            plist[uid] = fields
        }
        UserDefaults.standard.set(plist, forKey: Self.baselineKey)
    }

    private func recoverFromCrashIfNeeded() {
        var saved: [String: MuteEngine.Baseline] = [:]
        if let plist = UserDefaults.standard.dictionary(forKey: Self.baselineKey) {
            for (uid, value) in plist {
                guard let fields = value as? [String: Any],
                      let muted = fields["m"] as? Bool else { continue }
                saved[uid] = MuteEngine.Baseline(muted: muted,
                                                 volume: (fields["v"] as? Double).map(Float.init))
            }
        } else if let data = UserDefaults.standard.data(forKey: Self.baselineKey),
                  let legacy = try? JSONDecoder().decode([String: MuteEngine.Baseline].self,
                                                         from: data) {
            // Written by an earlier build; restore it, then it is gone for good.
            saved = legacy
        }
        engine.restore(from: saved)
    }

    // MARK: - Device discovery

    private func refreshCache() {
        var next: [UInt32: CachedDevice] = [:]
        var nextOrder: [UInt32] = []
        for device in enumerateInputDevices() {
            guard let uid = uid(of: device) else { continue }
            let targets = volumeTargets(device)
            next[device] = CachedDevice(
                info: AudioDeviceInfo(id: device, uid: uid,
                                      muteSettable: isMuteSettable(device),
                                      hasWritableVolume: !targets.isEmpty),
                name: name(of: device) ?? uid,
                volumeTargets: targets)
            nextOrder.append(device)
        }
        cache = next
        order = nextOrder
    }

    private func enumerateInputDevices() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject),
                                             &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                         &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter { hasInputChannels($0) }
    }

    private func hasInputChannels(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
              size > 0 else { return false }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { buffer.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, buffer) == noErr
        else { return false }
        let list = buffer.assumingMemoryBound(to: AudioBufferList.self)
        var channels: UInt32 = 0
        withUnsafePointer(to: &list.pointee.mBuffers) { pointer in
            for buffer in UnsafeBufferPointer(start: pointer, count: Int(list.pointee.mNumberBuffers)) {
                channels += buffer.mNumberChannels
            }
        }
        return channels > 0
    }

    /// UIDs are stable across reboots; AudioDeviceIDs are not, and the baseline has to
    /// survive in UserDefaults.
    private func uid(of device: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<CFTypeRef?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr,
              let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private func name(of device: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<CFTypeRef?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr,
              let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private func isMuteSettable(_ device: AudioDeviceID) -> Bool {
        var address = muteAddress()
        return isSettable(device, &address)
    }

    /// The master element covers every channel, so stop there when it is writable.
    /// Falls back to the virtual main volume, the only writable level on some USB and
    /// aggregate devices.
    private func volumeTargets(_ device: AudioDeviceID) -> [VolumeTarget] {
        var targets: [VolumeTarget] = []
        for channel: UInt32 in [kAudioObjectPropertyElementMain, 1, 2] {
            var address = volumeAddress(VolumeTarget(selector: kAudioDevicePropertyVolumeScalar,
                                                     element: channel))
            guard isSettable(device, &address) else { continue }
            targets.append(VolumeTarget(selector: kAudioDevicePropertyVolumeScalar,
                                        element: channel))
            if channel == kAudioObjectPropertyElementMain { break }
        }
        guard targets.isEmpty else { return targets }

        var address = AudioObjectPropertyAddress(mSelector: Self.virtualMainVolume,
                                                 mScope: kAudioDevicePropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        if isSettable(device, &address) {
            targets.append(VolumeTarget(selector: Self.virtualMainVolume,
                                        element: kAudioObjectPropertyElementMain))
        }
        return targets
    }

    private func isSettable(_ device: AudioDeviceID,
                            _ address: inout AudioObjectPropertyAddress) -> Bool {
        guard AudioObjectHasProperty(device, &address) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(device, &address, &settable) == noErr
            && settable.boolValue
    }

    // MARK: - Listeners

    private func observeDeviceList() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main
        ) { [weak self] _, _ in
            guard let self else { return }
            self.refreshCache()
            Log.write("device list changed: \(self.order.compactMap { self.cache[$0]?.name })")
            // A device plugged in while muted must be muted too, or it hands back a
            // live microphone the user believes is off.
            self.engine.adoptNewDevices()
            self.refreshActivityListeners()
            self.refreshInputActivity()
            self.onInputActivityChange?()
        }
    }

    private func refreshActivityListeners() {
        let devices = Set(order)
        for (device, block) in activityListeners where !devices.contains(device) {
            var address = runningAddress()
            AudioObjectRemovePropertyListenerBlock(device, &address, DispatchQueue.main, block)
            activityListeners.removeValue(forKey: device)
        }
        for device in devices where activityListeners[device] == nil {
            var address = runningAddress()
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self else { return }
                self.refreshInputActivity()
                self.onInputActivityChange?()
            }
            if AudioObjectAddPropertyListenerBlock(device, &address, DispatchQueue.main, block) == noErr {
                activityListeners[device] = block
            }
        }
        refreshMuteListeners(devices)
    }

    /// Watches the mute property of every input device, and puts back a mute of ours
    /// that something else took off.
    ///
    /// Nothing else here would notice a device losing its mute to someone else — a
    /// driver resetting on a format change, a headset switching profile, another app —
    /// and that is exactly the case where the icon stays red while the microphone is
    /// open. The decision lives in `MuteEngine.reassertMute`; this only relays.
    private func refreshMuteListeners(_ devices: Set<UInt32>) {
        for (device, block) in muteListeners where !devices.contains(device) {
            var address = muteAddress()
            AudioObjectRemovePropertyListenerBlock(device, &address, DispatchQueue.main, block)
            muteListeners.removeValue(forKey: device)
        }
        for device in devices where muteListeners[device] == nil {
            var address = muteAddress()
            guard AudioObjectHasProperty(device, &address) else { continue }
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self else { return }
                let name = self.cache[device]?.name ?? "#\(device)"
                let mute = self.mute(of: device)
                let value: String = mute.map { String($0) } ?? "nil"
                Log.write("mute property: \(name) -> \(value) (app muted=\(self.engine.isMuted))")
                // Already being asked about, and settled when the answer is in.
                guard !self.undecided.contains(device) else { return }
                if self.capturingDevices.contains(device), mute == false, self.engine.isMuted,
                   let ask = self.onReopening {
                    self.undecided.insert(device)
                    let asked = ask { [weak self] in
                        guard let self, self.undecided.remove(device) != nil else { return }
                        self.putBackMute(on: device)
                    }
                    if asked { return }
                    self.undecided.remove(device)
                }
                self.putBackMute(on: device)
            }
            if AudioObjectAddPropertyListenerBlock(device, &address, DispatchQueue.main, block) == noErr {
                muteListeners[device] = block
            }
        }
    }

    private func putBackMute(on device: UInt32) {
        let name = cache[device]?.name ?? "#\(device)"
        let inUse = capturingDevices.contains(device)
        switch engine.reassertMute(device, now: ProcessInfo.processInfo.systemUptime) {
        case .notNeeded:
            // None of our own writes mutes a device in use while the app says live — an
            // unmute opens it, and isMuted is already true by the time a mute's
            // notification lands here — so this came from outside.
            if inUse, !engine.isMuted, mute(of: device) == true { onSilencedWhileLive?() }
        case .remuted, .fellBackToVolume:
            logSnapshot("after putting back the mute on \(name)", after: 0.3)
            if inUse { onReopenedWhileMuted?() }
        case .failed:
            logSnapshot("mute lost on \(name)")
            onMuteLost?()
        }
    }

    // MARK: - Diagnostics

    /// Writes what every input device actually holds right now, read from the HAL rather
    /// than from anything the app remembers. The line to look for is a capturing device
    /// marked LIVE while the app says muted: that is being heard. Its mirror, SILENT
    /// while the app says live, is a call that cannot hear you under a green icon.
    ///
    /// The list is taken here on the main thread, where the cache lives, and the reads
    /// happen elsewhere so a slow Bluetooth device never lands on the keypress.
    func logSnapshot(_ reason: String, after delay: TimeInterval = 0) {
        let devices = order.compactMap { cache[$0] }
        let capturing = capturingDevices
        let muted = engine.isMuted
        let baseline = engine.baseline
        let deaf = engine.deafDevices
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
            var out = "snapshot (\(reason)): app muted=\(muted), capturing=\(!capturing.isEmpty)"
            for device in devices {
                let id = device.info.id
                let mute = Self.readMute(id)
                let volume = Self.readVolume(id, device.volumeTargets)
                let zeroed: Bool = volume.map { $0 <= 0.0001 } ?? false
                let silent = mute == true || zeroed
                var flags: [String] = []
                if capturing.contains(id) { flags.append("CAPTURING") }
                if muted && capturing.contains(id) && !silent { flags.append("⚠︎ LIVE WHILE MUTED") }
                if !muted && capturing.contains(id) && silent { flags.append("⚠︎ SILENT WHILE LIVE") }
                if deaf.contains(device.info.uid) { flags.append("ignores-writes") }
                if baseline[device.info.uid] != nil { flags.append("has-baseline") }
                // Built a piece at a time: as one expression the older compiler on the
                // release runner gives up type-checking it.
                let muteText: String = mute.map { String($0) } ?? "n/a"
                let volumeText: String = volume.map { String(format: "%.3f", $0) } ?? "n/a"
                var line = "\n    [\(id)] \(device.name) uid=\(device.info.uid)"
                line += " mute=\(muteText) volume=\(volumeText)"
                line += " muteSettable=\(device.info.muteSettable)"
                line += " volumeWritable=\(device.info.hasWritableVolume)"
                if !flags.isEmpty { line += " " + flags.joined(separator: " ") }
                out += line
            }
            Log.write(out)
        }
    }

    private func isRunning(_ device: AudioDeviceID) -> Bool {
        var address = runningAddress()
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr
        else { return false }
        return value != 0
    }

    // MARK: - Addresses

    private func muteAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
                                   mScope: kAudioDevicePropertyScopeInput,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private func volumeAddress(_ target: VolumeTarget) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: target.selector,
                                   mScope: kAudioDevicePropertyScopeInput,
                                   mElement: target.element)
    }

    private func runningAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                                   mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }
}
