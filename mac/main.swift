import Cocoa
import AVFoundation
import CoreAudio
import ServiceManagement

// MARK: - CoreAudio output devices

struct OutDev {
    let id: AudioDeviceID
    let name: String
}

func outputDevices() -> [OutDev] {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    let sys = AudioObjectID(kAudioObjectSystemObject)
    guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr else { return [] }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return [] }
    return ids.compactMap { id in
        guard outputChannels(id) > 0 else { return nil }
        return OutDev(id: id, name: deviceName(id))
    }
}

func outputChannels(_ id: AudioDeviceID) -> Int {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreamConfiguration,
        mScope: kAudioObjectPropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
    let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    return list.reduce(0) { $0 + Int($1.mNumberChannels) }
}

func deviceName(_ id: AudioDeviceID) -> String {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioObjectPropertyName,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var name: CFString = "" as CFString
    var size = UInt32(MemoryLayout<CFString>.size)
    let st = withUnsafeMutablePointer(to: &name) {
        AudioObjectGetPropertyData(id, &addr, 0, nil, &size, $0)
    }
    return st == noErr ? (name as String) : "Device \(id)"
}

func defaultOutputDevice() -> AudioDeviceID {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var id: AudioDeviceID = 0
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
    return id
}

// MARK: - Ring buffer between capture thread and playback thread

final class Ring {
    private let cap = 48000 * 2
    private var l: [Float]
    private var r: [Float]
    private var rd = 0, wr = 0, fill = 0
    private var primed = false
    private let lock: UnsafeMutablePointer<os_unfair_lock>

    // latency control, in frames at 48 kHz
    private let prime = 1920      // 40 ms before playback starts
    private let maxFill = 6720    // 140 ms: drop oldest audio beyond this

    init() {
        l = [Float](repeating: 0, count: cap)
        r = [Float](repeating: 0, count: cap)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }
    deinit { lock.deallocate() }

    func reset() {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        rd = 0; wr = 0; fill = 0; primed = false
    }

    func write(_ a: UnsafePointer<Float>, _ b: UnsafePointer<Float>, _ n: Int) {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        for i in 0..<n {
            l[wr] = a[i]; r[wr] = b[i]
            wr += 1; if wr == cap { wr = 0 }
        }
        fill += n
        if fill > maxFill {               // clocks drifted: skip ahead
            let drop = fill - prime
            rd = (rd + drop) % cap
            fill = prime
        }
    }

    func read(_ a: UnsafeMutablePointer<Float>, _ b: UnsafeMutablePointer<Float>, _ n: Int) {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        if !primed {
            if fill >= prime { primed = true } else {
                for i in 0..<n { a[i] = 0; b[i] = 0 }
                return
            }
        }
        let have = min(n, fill)
        for i in 0..<have {
            a[i] = l[rd]; b[i] = r[rd]
            rd += 1; if rd == cap { rd = 0 }
        }
        fill -= have
        if have < n {                     // underrun: pad with silence and re-prime
            for i in have..<n { a[i] = 0; b[i] = 0 }
            primed = false
        }
    }
}

// MARK: - Monitor: capture device -> headphones

struct MonitorError: LocalizedError {
    let msg: String
    var errorDescription: String? { msg }
}

final class Monitor: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    private var session: AVCaptureSession?
    private var engine: AVAudioEngine?
    private let ring = Ring()
    private let queue = DispatchQueue(label: "gsm.capture", qos: .userInteractive)
    private let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                       channels: 2, interleaved: false)!
    private var converter: AVAudioConverter?
    private var converterSrc: AVAudioFormat?
    private(set) var running = false
    var peak: Float = 0   // read from the UI timer; written on the capture queue
    var lastSample = Date.distantPast   // when the capture device last delivered audio (watchdog)
    var startedAt = Date.distantPast    // engine changes and the watchdog are ignored right after a start
    var onEngineChange: (() -> Void)?   // headphones unplugged / output device changed
    private var engineObserver: NSObjectProtocol?

    func setVolume(_ v: Float) { engine?.mainMixerNode.outputVolume = v }
    var outputAlive: Bool { engine?.isRunning ?? false }
    private(set) var outputID: AudioDeviceID = 0

    func start(input: AVCaptureDevice, output: AudioDeviceID, volume: Float) throws {
        stop()
        ring.reset()

        // Playback side: headphones
        let eng = AVAudioEngine()
        var dev = output
        outputID = output
        guard let au = eng.outputNode.audioUnit else { throw MonitorError(msg: "No output unit") }
        let st = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice,
                                      kAudioUnitScope_Global, 0, &dev,
                                      UInt32(MemoryLayout<AudioDeviceID>.size))
        guard st == noErr else { throw MonitorError(msg: "Can't use that output device (error \(st))") }

        let ring = self.ring
        let src = AVAudioSourceNode(format: outFmt) { _, _, frames, abl -> OSStatus in
            let bufs = UnsafeMutableAudioBufferListPointer(abl)
            guard bufs.count >= 2,
                  let a = bufs[0].mData?.assumingMemoryBound(to: Float.self),
                  let b = bufs[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            ring.read(a, b, Int(frames))
            return noErr
        }
        eng.attach(src)
        eng.connect(src, to: eng.mainMixerNode, format: outFmt)
        eng.mainMixerNode.outputVolume = volume
        eng.prepare()
        try eng.start()
        engine = eng
        engineObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: eng, queue: .main) { [weak self] _ in
            // Pointing the engine at the headphones fires one change right after start: ignore those.
            guard let self, Date().timeIntervalSince(self.startedAt) > 4 else { return }
            self.onEngineChange?()
        }
        startedAt = Date()
        lastSample = Date()   // give the device a moment before the watchdog judges it

        // Capture side: USB capture card
        let sess = AVCaptureSession()
        let inp = try AVCaptureDeviceInput(device: input)
        guard sess.canAddInput(inp) else {
            eng.stop(); engine = nil
            throw MonitorError(msg: "Can't read from \(input.localizedName)")
        }
        sess.beginConfiguration()
        sess.addInput(inp)
        let out = AVCaptureAudioDataOutput()
        out.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: true,
            AVLinearPCMIsBigEndianKey: false,
        ]
        out.setSampleBufferDelegate(self, queue: queue)
        if sess.canAddOutput(out) { sess.addOutput(out) }
        sess.commitConfiguration()
        sess.startRunning()
        session = sess
        running = true
    }

    func stop() {
        if let o = engineObserver { NotificationCenter.default.removeObserver(o); engineObserver = nil }
        session?.stopRunning()
        session = nil
        engine?.stop()
        engine = nil
        converter = nil; converterSrc = nil
        running = false
        peak = 0
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        lastSample = Date()
        guard let fd = CMSampleBufferGetFormatDescription(sb),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd) else { return }
        var d = asbd.pointee
        guard let fmt = AVAudioFormat(streamDescription: &d) else { return }
        let n = AVAudioFrameCount(CMSampleBufferGetNumSamples(sb))
        guard n > 0, let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n) else { return }
        pcm.frameLength = n
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sb, at: 0, frameCount: Int32(n), into: pcm.mutableAudioBufferList) == noErr else { return }

        var buf = pcm
        let same = fmt.sampleRate == 48000 && fmt.channelCount == 2
            && fmt.commonFormat == .pcmFormatFloat32 && !fmt.isInterleaved
        if !same {
            if converter == nil || !(converterSrc?.isEqual(fmt) ?? false) {
                converter = AVAudioConverter(from: fmt, to: outFmt)
                converterSrc = fmt
            }
            let cap = AVAudioFrameCount(Double(n) * 48000 / fmt.sampleRate) + 64
            guard let conv = converter,
                  let o = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: cap) else { return }
            var fed = false
            var err: NSError?
            conv.convert(to: o, error: &err) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true; status.pointee = .haveData; return pcm
            }
            if err != nil { return }
            buf = o
        }

        guard let ch = buf.floatChannelData else { return }
        let frames = Int(buf.frameLength)
        let left = ch[0]
        let right = buf.format.channelCount > 1 ? ch[1] : ch[0]
        ring.write(left, right, frames)

        var p: Float = 0
        for i in 0..<frames { p = max(p, abs(left[i]), abs(right[i])) }
        peak = max(p, peak * 0.85)
    }
}

// MARK: - UI

final class AppController: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow!
    private let inPop = NSPopUpButton()
    private let outPop = NSPopUpButton()
    private let slider = NSSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let button = NSButton(title: "Start", target: nil, action: nil)
    private let refresh = NSButton(title: "Refresh devices", target: nil, action: nil)
    private let autoStart = NSButton(checkboxWithTitle: "Start automatically when opened", target: nil, action: nil)
    private let atLogin = NSButton(checkboxWithTitle: "Open at login", target: nil, action: nil)
    private var wantRunning = false        // the user wants sound on; reconnects keep it on
    private var restartPending = false
    private var watchdog: Timer?
    private var stateTimer: Timer?
    private var lastState = ""
    private let level = NSLevelIndicator()
    private let status = NSTextField(labelWithString: "")
    private var inputs: [AVCaptureDevice] = []
    private var outputs: [OutDev] = []
    private let monitor = Monitor()
    private var timer: Timer?
    private let defaults = UserDefaults.standard

    func applicationDidFinishLaunching(_ n: Notification) {
        buildMenu()
        buildWindow()
        reloadDevices()
        slider.doubleValue = defaults.object(forKey: "volume") as? Double ?? 1.0
        autoStart.state = (defaults.object(forKey: "autoStart") as? Bool ?? true) ? .on : .off

        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.level.doubleValue = Double(min(1, sqrt(self.monitor.peak)))
        }

        atLogin.state = SMAppService.mainApp.status == .enabled ? .on : .off

        // Reconnect: USB stick or headphones unplugged and plugged back in, or capture errors.
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scheduleRestart("Device connected, reconnecting…")
        }
        nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, let d = n.object as? AVCaptureDevice, d.uniqueID == self.selectedInput()?.uniqueID else { return }
            self.monitor.stop()
            self.setStatus("\(d.localizedName) unplugged. Waiting for it to come back…", error: true)
        }
        nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scheduleRestart("Capture error, restarting…")
        }
        monitor.onEngineChange = { [weak self] in self?.scheduleRestart("Output changed, reconnecting…") }

        // Watchdog: if the capture device stops delivering audio for 3 s, restart it.
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.wantRunning, !self.restartPending,
                  Date().timeIntervalSince(self.monitor.startedAt) > 6 else { return }
            if !self.monitor.running {
                self.scheduleRestart(self.status.stringValue)   // keep the reason on screen
            } else if !self.monitor.outputAlive {
                self.scheduleRestart("Headphone output stopped, restarting…")
            } else if Date().timeIntervalSince(self.monitor.lastSample) > 3 {
                self.scheduleRestart("No audio from the device, restarting…")
            }
        }

        // A replugged USB device comes back with a new ID: refresh the lists and follow it.
        var devices = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devices, .main) { [weak self] _, _ in
            self?.devicesChanged()
        }

        // Remote control from the USB Hub Manager menu bar app: start / stop / show / volume:0.8
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(remote(_:)),
            name: Notification.Name("com.mubashir.gamesoundmonitor.cmd"), object: nil,
            suspensionBehavior: .deliverImmediately)
        stateTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.publishState() }

        NSApp.activate(ignoringOtherApps: true)
        if autoStart.state == .on { start() }
        publishState()
    }

    @objc private func remote(_ n: Notification) {
        let cmd = n.object as? String ?? ""
        if cmd == "start" { if !wantRunning { start() } }
        else if cmd == "stop" { stop() }
        else if cmd == "show" { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
        else if cmd.hasPrefix("volume:"), let v = Double(cmd.dropFirst(7)) {
            slider.doubleValue = min(1, max(0, v)); volumeChanged()
        }
        publishState()
    }

    /// Lets the menu bar app show what this app is doing (read from our defaults domain).
    private func publishState() {
        let state = !wantRunning ? "stopped" : (monitor.running ? "playing" : "waiting")
        let text = "\(state)|\(Int((slider.doubleValue * 100).rounded()))|\(status.stringValue)"
        if text != lastState { lastState = text; defaults.set(text, forKey: "remoteState") }
    }

    private func scheduleRestart(_ why: String) {
        guard wantRunning, !restartPending else { return }
        restartPending = true
        setStatus(why)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            self.restartPending = false
            guard self.wantRunning else { return }
            self.reloadDevices()
            self.start()
        }
    }

    private func devicesChanged() {
        reloadDevices()
        guard wantRunning else { return }
        if selectedInput() == nil || selectedOutput() == nil {
            monitor.stop()
            showWaiting()
        } else if !monitor.running || monitor.outputID != selectedOutput()?.id {
            scheduleRestart("Device connected, reconnecting…")
        }
    }

    private func showWaiting() {
        var missing: [String] = []
        if selectedInput() == nil { missing.append(defaults.string(forKey: "input") ?? "a game sound input") }
        if selectedOutput() == nil { missing.append(defaults.string(forKey: "output") ?? "your headphones") }
        setStatus("Waiting for \(missing.joined(separator: " and ")). Plug it in, or choose another above.", error: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ n: Notification) { monitor.stop(); defaults.set("stopped|0|", forKey: "remoteState") }

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let m = NSMenu()
        m.addItem(withTitle: "Quit Game Sound Monitor", action: #selector(NSApplication.terminate(_:)),
                  keyEquivalent: "q")
        appItem.submenu = m
        NSApp.mainMenu = main
    }

    private func sponsorRow() -> NSStackView {
        func link(_ title: String, _ action: Selector) -> NSButton {
            let b = NSButton(title: title, target: self, action: action)
            b.isBordered = false
            b.attributedTitle = NSAttributedString(string: title, attributes: [
                .foregroundColor: NSColor.linkColor, .font: NSFont.systemFont(ofSize: 11, weight: .medium)])
            return b
        }
        let row = NSStackView(views: [label("Sponsored by"),
                                      link("mubashirhussain.com", #selector(openSite)),
                                      link("Mubashir Gaming", #selector(openChannel))])
        row.orientation = .horizontal; row.spacing = 8
        return row
    }
    @objc private func openSite() { NSWorkspace.shared.open(URL(string: "https://mubashirhussain.com")!) }
    @objc private func openChannel() { NSWorkspace.shared.open(URL(string: "https://www.youtube.com/@mubashirgaming01")!) }

    private func label(_ s: String) -> NSTextField {
        let t = NSTextField(labelWithString: s)
        t.font = .systemFont(ofSize: 11, weight: .medium)
        t.textColor = .secondaryLabelColor
        return t
    }

    private func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 396),
                          styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Game Sound Monitor"
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.center()

        button.target = self; button.action = #selector(toggle)
        button.bezelStyle = .rounded; button.keyEquivalent = "\r"
        refresh.target = self; refresh.action = #selector(refreshTapped)
        refresh.bezelStyle = .rounded
        slider.target = self; slider.action = #selector(volumeChanged)
        inPop.target = self; inPop.action = #selector(deviceChanged(_:))
        outPop.target = self; outPop.action = #selector(deviceChanged(_:))
        autoStart.target = self; autoStart.action = #selector(autoChanged)
        atLogin.target = self; atLogin.action = #selector(loginChanged)
        level.levelIndicatorStyle = .continuousCapacity
        level.minValue = 0; level.maxValue = 1
        level.warningValue = 0.8; level.criticalValue = 0.95
        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byWordWrapping
        status.maximumNumberOfLines = 2

        let buttons = NSStackView(views: [button, refresh])
        buttons.orientation = .horizontal; buttons.spacing = 8

        let stack = NSStackView(views: [
            label("GAME SOUND (INPUT)"), inPop,
            label("HEADPHONES (OUTPUT)"), outPop,
            label("VOLUME"), slider,
            label("LEVEL"), level,
            buttons, autoStart, atLogin, status, sponsorRow(),
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.setCustomSpacing(14, after: inPop)
        stack.setCustomSpacing(14, after: outPop)
        stack.setCustomSpacing(14, after: slider)
        stack.setCustomSpacing(16, after: level)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = window.contentView!
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            inPop.widthAnchor.constraint(equalTo: stack.widthAnchor),
            outPop.widthAnchor.constraint(equalTo: stack.widthAnchor),
            slider.widthAnchor.constraint(equalTo: stack.widthAnchor),
            level.widthAnchor.constraint(equalTo: stack.widthAnchor),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: devices

    private func reloadDevices() {
        let disc = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        inputs = disc.devices
        outputs = outputDevices()

        inPop.removeAllItems()
        for d in inputs { inPop.addItem(withTitle: d.localizedName) }
        outPop.removeAllItems()
        for d in outputs { outPop.addItem(withTitle: d.name) }

        // A saved choice is never replaced by another device: if it is unplugged, nothing
        // is selected and we wait. Guessing happens only before the first choice.
        let inputIndex: Int?
        if let saved = defaults.string(forKey: "input") {
            inputIndex = inputs.firstIndex { $0.localizedName == saved }
        } else {
            inputIndex = ["USB Digital Audio", "capture", "USB Video", "HDMI"].lazy.compactMap { hint in
                self.inputs.firstIndex { $0.localizedName.localizedCaseInsensitiveContains(hint) }
            }.first
        }
        if let i = inputIndex { inPop.selectItem(at: i) } else { inPop.select(nil) }

        let outputIndex: Int?
        if let saved = defaults.string(forKey: "output") {
            outputIndex = outputs.firstIndex { $0.name == saved }
        } else {
            let current = defaultOutputDevice()
            outputIndex = outputs.firstIndex { $0.id == current }
        }
        if let i = outputIndex { outPop.selectItem(at: i) } else { outPop.select(nil) }
    }

    // MARK: actions

    @objc private func toggle() { wantRunning ? stop() : start() }
    @objc private func loginChanged() {
        do {
            if atLogin.state == .on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            setStatus("Open at login failed: \(error.localizedDescription)", error: true)
        }
        atLogin.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }
    @objc private func refreshTapped() {
        reloadDevices()
        if wantRunning { start() }
    }
    @objc private func volumeChanged() {
        let v = Float(slider.doubleValue)
        monitor.setVolume(v)
        defaults.set(slider.doubleValue, forKey: "volume")
    }
    @objc private func autoChanged() { defaults.set(autoStart.state == .on, forKey: "autoStart") }
    @objc private func deviceChanged(_ sender: NSPopUpButton) {
        if sender === inPop, let d = selectedInput() { defaults.set(d.localizedName, forKey: "input") }
        if sender === outPop, let o = selectedOutput() { defaults.set(o.name, forKey: "output") }
        if wantRunning { start() }
    }

    private func selectedInput() -> AVCaptureDevice? {
        let i = inPop.indexOfSelectedItem
        return inputs.indices.contains(i) ? inputs[i] : nil
    }
    private func selectedOutput() -> OutDev? {
        let i = outPop.indexOfSelectedItem
        return outputs.indices.contains(i) ? outputs[i] : nil
    }

    private func setStatus(_ s: String, error: Bool = false) {
        status.stringValue = s
        status.textColor = error ? .systemRed : .secondaryLabelColor
    }

    private func start() {
        wantRunning = true
        button.title = "Stop"
        guard let inp = selectedInput(), let out = selectedOutput() else {
            monitor.stop(); showWaiting(); return
        }

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] ok in
                DispatchQueue.main.async { ok ? self?.start() : self?.denied() }
            }
            return
        case .denied, .restricted:
            denied(); return
        default: break
        }

        do {
            try monitor.start(input: inp, output: out.id, volume: Float(slider.doubleValue))
            defaults.set(inp.localizedName, forKey: "input")   // remember what actually worked
            defaults.set(out.name, forKey: "output")
            button.title = "Stop"
            setStatus("Playing \(inp.localizedName) in \(out.name).")
        } catch {
            monitor.stop()
            setStatus("Can't start \(out.name). Try a different USB port. Retrying…", error: true)   // the watchdog retries
            NSLog("Game Sound Monitor: start failed: %@", error.localizedDescription)
        }
    }

    private func denied() {
        wantRunning = false
        button.title = "Start"
        setStatus("Microphone access is off. Allow it in System Settings → Privacy & Security → Microphone.",
                  error: true)
    }

    private func stop() {
        wantRunning = false
        monitor.stop()
        button.title = "Start"
        setStatus("Stopped.")
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let controller = AppController()
app.delegate = controller
app.run()
