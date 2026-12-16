import AppKit
import AVFoundation
import Foundation
import os
import ServiceManagement

/// Central object: owns the settings, sound engine, speaker, hotkeys and every feature,
/// and re-applies configuration whenever settings change.
@MainActor
final class AppController {
    static let shared = AppController()

    let log = Logger(subsystem: "com.maccesshub.app", category: "app")
    let settings = SettingsStore()
    let library = SoundpackLibrary()
    let engine = SoundEngine()
    let speaker = Speaker()
    /// Chooses among an event's variants so the same file never plays twice running.
    let variants = VariantPicker()
    let hotkeys = HotKeyCenter()
    /// Previews for the Sound Processing page.
    lazy var busPreviewer = BusPreviewer(app: self)

    let audioSwitch: AudioSwitchFeature
    let systemInfo: SystemInfoFeature
    let appInfo: AppInfoFeature
    let positionInfo: PositionInfoFeature
    let menuExtras: MenuExtrasFeature
    let network: NetworkInfoFeature
    let processInfo: ProcessInfoFeature
    let diskSounds: DiskSoundsFeature
    let keyClicks = KeyClickMonitor()
    let focusMonitor = FocusMonitor()
    private var focusMonitorRunning = false
    let indentMonitor = IndentMonitor()
    private var indentMonitorRunning = false
    let progressMonitor = ProgressMonitor()
    private var progressMonitorRunning = false
    /// Last reported percent per bar identity, for beeps and speech separately.
    private var spokenProgress: [String: Int] = [:]
    private var lastBeepProgress: [String: Int] = [:]
    /// Last percent per bar, for Progress Pulse's start, halfway and finish sounds.
    private var pulseProgress: [String: Int] = [:]

    /// The app in front and its sound rule, kept up to date from activation
    /// notifications so a key press never has to ask the system.
    private var frontmostPID: pid_t = 0
    private var frontmostBundleID: String?
    private var frontRule: AppSoundRule?
    private var activationObserver: NSObjectProtocol?

    private let workspaceMonitor = WorkspaceMonitor()
    private let folderMonitor = FolderMonitor()
    private let eventMonitors: [EventMonitor]
    private var monitorsRunning = false
    /// Bluetooth and USB sounds stay quiet until this uptime. Devices drop and
    /// reconnect in a burst around sleep, and the sounds would pile up on wake.
    private var deviceSoundsQuietUntil: TimeInterval = 0
    /// Between `willSleep` and `didWake` (dark wakes included, which post neither).
    private var isAsleep = false
    private var lastWake: TimeInterval = 0
    /// Wi-Fi drops for sleep and reconnects a few seconds after waking; those
    /// transitions are expected, not news.
    private let networkSettleAfterWake: TimeInterval = 10

    private var doublePressInterval = 0.35
    private var pendingPress: (action: HotKeyAction, work: DispatchWorkItem)?

    private var healthTimer: Timer?
    private var wasTrusted = AccessibilityPermission.isTrusted
    private var lastTapAttempt: TimeInterval = 0

    /// Set by the settings UI while a shortcut is being recorded.
    var isRecordingShortcut = false {
        didSet { isRecordingShortcut ? hotkeys.suspend() : hotkeys.resume() }
    }

    var scheme: SoundScheme { SoundScheme(settings: settings.data, library: library) }

    private init() {
        audioSwitch = AudioSwitchFeature(speaker: speaker)
        systemInfo = SystemInfoFeature(speaker: speaker, audio: audioSwitch)
        appInfo = AppInfoFeature(speaker: speaker)
        positionInfo = PositionInfoFeature(speaker: speaker)
        menuExtras = MenuExtrasFeature(speaker: speaker)
        network = NetworkInfoFeature(speaker: speaker)
        processInfo = ProcessInfoFeature(speaker: speaker)
        diskSounds = DiskSoundsFeature(engine: engine)
        eventMonitors = [workspaceMonitor, PowerMonitor(), NetworkMonitor(), USBMonitor(),
                         BluetoothMonitor(), UIEventMonitor(), TrashMonitor(), folderMonitor]

        for monitor in eventMonitors {
            monitor.onEvent = { [weak self] id in self?.handleEvent(id) }
        }
        workspaceMonitor.onWillEndSession = { [weak self] in
            // Give the logout sound a moment before the session is torn down.
            guard let self, let event = SoundEvent.byID["system.logout"],
                  settings.data.eventSounds.enabled, settings.data.isEnabled(event), scheme.url(for: event) != nil
            else { return }
            Thread.sleep(forTimeInterval: 1.5)
        }
        folderMonitor.onChanges = { [weak self] folder, changes in self?.handleFolderChanges(folder, changes) }
        folderMonitor.onUnreadable = { [weak self] folder in
            self?.speaker.speak("MaccessHub can't read \(folder.displayName), so it can't play sounds for it. "
                + "Allow it in System Settings, Privacy & Security, Files and Folders.")
        }
        keyClicks.onKey = { [weak self] category in
            DispatchQueue.main.async { self?.handleKey(category) }
        }
        focusMonitor.onFocus = { [weak self] slot, element, frame in self?.handleFocus(slot, element: element, frame: frame) }
        indentMonitor.onIndent = { [weak self] measurement, element in self?.handleIndent(measurement, element: element) }
        progressMonitor.onUpdate = { [weak self] update in self?.handleProgress(update) }
        hotkeys.handler = { [weak self] action in self?.perform(action) }
        // Feedback sounds for the mute toggle bypass the event-sounds master switch.
        audioSwitch.playSound = { [weak self] id in
            guard let self, let event = SoundEvent.byID[id], let url = scheme.url(for: event) else { return false }
            // Exclusive, so toggling the microphone quickly restarts the sound
            // instead of stacking copies of it on separate voices.
            engine.play(url, volume: Float(settings.data.eventSounds.volume), bus: .events, exclusive: true)
            return true
        }
        settings.onChange = { [weak self] _ in self?.applySettings() }

        if let app = NSWorkspace.shared.frontmostApplication { noteFrontmost(app) }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { self?.noteFrontmost(app) }
        }
        observeSleep()
    }

    private func noteFrontmost(_ app: NSRunningApplication) {
        frontmostPID = app.processIdentifier
        frontmostBundleID = app.bundleIdentifier
        frontRule = settings.data.appRule(for: frontmostBundleID)
    }

    /// The rule for the app that owns a process, if the user made one.
    private func appRule(forPID pid: pid_t?) -> AppSoundRule? {
        guard let pid, !settings.data.appSoundRules.isEmpty else { return nil }
        if pid == frontmostPID { return frontRule }
        return settings.data.appRule(for: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier)
    }

    /// Keeps the audio engine down while the Mac sleeps. Restarting it while
    /// the hardware powers up and down crashed the app, and sounds raised
    /// meanwhile (mostly network ones) queued up and all played at wake.
    private func observeSleep() {
        let wc = NSWorkspace.shared.notificationCenter
        wc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            isAsleep = true
            // Leave the "going to sleep" sound a moment to play.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, isAsleep else { return }
                engine.suspend()
            }
        }
        wc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            isAsleep = false
            lastWake = ProcessInfo.processInfo.systemUptime
            engine.resume()
        }
    }

    // MARK: Lifecycle

    func start() {
        applySettings()
        // Permissions can be granted (or re-granted after an update changes the
        // signing identity) while the app is running. Re-check every few seconds
        // and bring up anything that could not start earlier.
        healthTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.checkHealth() }
        healthTimer?.tolerance = 1
        if settings.data.eventSounds.enabled { play("system.login", ignoreEnabledState: false) }
        log.info("MaccessHub started")
    }

    private func checkHealth() {
        let data = settings.data
        let trusted = AccessibilityPermission.isTrusted
        if trusted != wasTrusted {
            log.info("Accessibility permission changed: \(trusted)")
            wasTrusted = trusted
            if trusted {
                // Observers skipped attaching while untrusted; start them over.
                if focusMonitorRunning { focusMonitor.stop(); focusMonitor.start() }
                if indentMonitorRunning { indentMonitor.stop(); indentMonitor.start() }
                if monitorsRunning { eventMonitors.forEach { $0.stop(); $0.start() } }
                if progressMonitorRunning { progressMonitor.stop(); progressMonitor.start() }
            }
        }
        // A failed tap attempt can trigger the Input Monitoring prompt, so retry sparingly.
        let now = ProcessInfo.processInfo.systemUptime
        if data.keyClicks.enabled, !keyClicks.isRunning, trusted, now - lastTapAttempt > 10 {
            lastTapAttempt = now
            if keyClicks.start() { log.info("Key click tap started after permission became available") }
        }
    }

    func applySettings() {
        let data = settings.data
        frontRule = data.appRule(for: frontmostBundleID)

        speaker.output = data.general.speechOutput
        speaker.rate = data.general.speechRate
        speaker.volume = data.general.speechVolume
        speaker.voiceIdentifier = data.general.speechVoice

        audioSwitch.wrapAround = data.audioDevices.wrapAround
        audioSwitch.speakVolume = data.audioDevices.speakVolume
        audioSwitch.muteFeedback = data.audioDevices.muteFeedback
        systemInfo.clipboardReadLimit = data.systemInfo.clipboardReadLimit
        systemInfo.browsableVolumesOnly = data.systemInfo.browsableVolumesOnly
        systemInfo.topProcessCount = data.systemInfo.topProcessCount
        systemInfo.includeGPUProcesses = data.systemInfo.includeGPUProcesses
        network.topProcessCount = data.systemInfo.topProcessCount
        doublePressInterval = data.general.doublePressInterval

        keyClicks.scope = data.keyClicks.scope
        keyClicks.playOnRepeat = data.keyClicks.playOnRepeat
        keyClicks.ignoreWithCommand = data.keyClicks.ignoreWithCommand
        keyClicks.ignoreWithControl = data.keyClicks.ignoreWithControl
        keyClicks.ignoreWithOption = data.keyClicks.ignoreWithOption
        keyClicks.maskSecureFields = data.keyClicks.maskSecureFields

        if data.keyClicks.enabled {
            if !keyClicks.isRunning, !keyClicks.start() {
                log.error("Key clicks enabled but the event tap could not start")
            }
        } else if keyClicks.isRunning {
            keyClicks.stop()
        }

        folderMonitor.folders = data.eventSounds.watchedFolders
        if data.eventSounds.enabled, !monitorsRunning {
            eventMonitors.forEach { $0.start() }
            monitorsRunning = true
        } else if !data.eventSounds.enabled, monitorsRunning {
            eventMonitors.forEach { $0.stop() }
            monitorsRunning = false
        }

        focusMonitor.keyboardFocus = data.focusSounds.keyboardFocus
        focusMonitor.menuItems = data.focusSounds.menuItems
        focusMonitor.rows = data.focusSounds.rows
        focusMonitor.followVoiceOverCursor = data.focusSounds.followVoiceOverCursor
        engine.setReverb(data.focusSounds.reverb, amount: data.focusSounds.reverbAmount)
        engine.idleTimeout = max(0, data.general.audioIdleTimeout)
        for bus in SoundBus.allCases { engine.configure(bus, with: data.soundProcessing[bus]) }
        if data.focusSounds.enabled, !focusMonitorRunning {
            focusMonitor.start()
            focusMonitorRunning = true
        } else if !data.focusSounds.enabled, focusMonitorRunning {
            focusMonitor.stop()
            focusMonitorRunning = false
        }

        indentMonitor.settings = data.indentBeeper
        if data.indentBeeper.enabled, !indentMonitorRunning {
            indentMonitor.start()
            indentMonitorRunning = true
        } else if !data.indentBeeper.enabled, indentMonitorRunning {
            indentMonitor.stop()
            indentMonitorRunning = false
        }

        diskSounds.configure(data.diskSounds)
        progressMonitor.watchBackgroundApps = data.progress.backgroundApps
        progressMonitor.excludedBundleIDs = Set(data.progress.excludedApps)
        if data.progress.output != .off, !progressMonitorRunning {
            progressMonitor.start()
            progressMonitorRunning = true
        } else if data.progress.output == .off, progressMonitorRunning {
            progressMonitor.stop()
            progressMonitorRunning = false
        }

        hotkeys.apply(bindings: data.activeHotkeys)
        applyLaunchAtLogin(data.general.launchAtLogin)

        // Warm the cache off the main thread so the first sound is instant.
        let urls = scheme.allURLs()
        DispatchQueue.global(qos: .utility).async { [engine] in
            urls.forEach { engine.preload($0) }
            engine.retainOnly(urls)
        }
    }

    private func applyLaunchAtLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        let isRegistered = service.status == .enabled
        guard enabled != isRegistered else { return }
        do {
            if enabled { try service.register() } else { try service.unregister() }
        } catch {
            log.error("Launch at login change failed: \(error.localizedDescription)")
        }
    }

    // MARK: Sounds

    private func handleEvent(_ id: String) {
        guard settings.data.eventSounds.enabled else { return }
        // systemUptime doesn't advance while the Mac sleeps, so the window set
        // at sleep still covers the first seconds after waking, whichever
        // arrives first: the wake notification or the queued device events.
        let now = ProcessInfo.processInfo.systemUptime
        switch id {
        case "system.willSleep":
            deviceSoundsQuietUntil = now + 10
        case "system.didWake":
            deviceSoundsQuietUntil = max(deviceSoundsQuietUntil, now + 5)
        default:
            if now < deviceSoundsQuietUntil, id.hasPrefix("bluetooth.") || id.hasPrefix("usb.") { return }
        }
        if isAsleep, id != "system.willSleep" { return }
        if id.hasPrefix("network."),
           now - lastWake < networkSettleAfterWake { return }
        play(id, ignoreEnabledState: false)
    }

    /// One sound per batch, for the first kind of change that is switched on
    /// (added, removed, renamed, changed), and the details spoken if the
    /// folder asks for that.
    private func handleFolderChanges(_ folder: WatchedFolder, _ changes: FolderChanges) {
        let data = settings.data
        guard data.eventSounds.enabled, !isAsleep else { return }
        let kinds = FolderChanges.Kind.allCases.filter { kind in
            guard changes.count(kind) > 0, let event = SoundEvent.byID[kind.eventID] else { return false }
            return data.isEnabled(event)
        }
        guard let first = kinds.first else { return }
        play(first.eventID, ignoreEnabledState: false)
        if folder.speakChanges, let message = changes.summary(folder: folder.displayName, kinds: Set(kinds)) {
            speaker.speak(message)
        }
    }

    private func handleFocus(_ slot: String, element: AXElement?, frame: CGRect?) {
        let data = settings.data
        // A per-app rule can silence or lower focus sounds while that app is in front.
        var scale = 1.0
        if let rule = frontRule {
            guard let ruleScale = rule.focusScale else { return }
            scale = ruleScale
        }
        guard data.focusSounds.enabled, let event = SoundEvent.byID["focus.\(slot)"],
              data.focusSounds.isEnabled(event), let url = variants.pick(from: scheme.urls(for: event)) else { return }
        let volume = Float(data.focusSounds.volume * scale)
        if data.focusSounds.spatial {
            let position = (frame ?? element?.frame).map { SpatialMapper.position(for: $0) } ?? SpatialMapper.center
            engine.playSpatial(url, volume: volume, at: position, bus: .focus)
        } else {
            engine.play(url, volume: volume, bus: .focus, exclusive: true)
        }
    }

    // MARK: Indent beeps

    private var indentSimulationTimer: Timer?
    private var indentSimulationFinish: (() -> Void)?

    var isIndentSimulationRunning: Bool { indentSimulationTimer != nil }

    private func handleIndent(_ measurement: IndentMeasurement, element: AXElement) {
        let data = settings.data
        guard data.indentBeeper.enabled, !isAsleep else { return }
        let rule = appRule(forPID: element.pid) ?? frontRule
        var scale = 1.0
        if let rule {
            guard let ruleScale = rule.indentScale else { return }
            scale = ruleScale
        }
        let indent = data.indentBeeper
        if indent.output == .beep || indent.output == .both {
            engine.playTone(indent.tone(forColumns: measurement.columns), volume: Float(indent.volume * scale),
                            pan: indent.pan(forColumns: measurement.columns), at: nil, bus: .indent)
        }
        if indent.output == .speak || indent.output == .both {
            speaker.speak(measurement.spoken)
        }
    }

    func playIndentPreview(spaces: Int) {
        let indent = settings.data.indentBeeper
        let columns = max(0, spaces)
        engine.playTone(indent.tone(forColumns: columns), volume: Float(indent.volume),
                        pan: indent.pan(forColumns: columns), at: nil, bus: .indent)
    }

    func playIndentSample() {
        let indent = settings.data.indentBeeper
        let w = max(1, IndentBeeperSettings.clamp(indent.indentWidth, IndentBeeperSettings.indentWidthRange))
        let spacing = max(0.22, indent.tone(forColumns: 0).duration + 0.06)
        for (i, spaces) in [0, w, 2 * w, 3 * w].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * spacing) { [weak self] in
                self?.playIndentPreview(spaces: spaces)
            }
        }
    }

    func startIndentSimulation(onFinish: @escaping () -> Void) {
        stopIndentSimulation()
        indentSimulationFinish = onFinish
        let w = max(1, IndentBeeperSettings.clamp(settings.data.indentBeeper.indentWidth,
                                                  IndentBeeperSettings.indentWidthRange))
        let sequence = [0, w, 2 * w, 3 * w, 2 * w, w, 0]
        var index = 0
        playIndentPreview(spaces: sequence[index])
        index += 1
        indentSimulationTimer = Timer.scheduledTimer(withTimeInterval: 0.28, repeats: true) { [weak self] _ in
            guard let self else { return }
            if index < sequence.count {
                self.playIndentPreview(spaces: sequence[index])
                index += 1
            } else {
                self.stopIndentSimulation()
            }
        }
    }

    func stopIndentSimulation() {
        indentSimulationTimer?.invalidate()
        indentSimulationTimer = nil
        let finish = indentSimulationFinish
        indentSimulationFinish = nil
        finish?()
    }

    func speakLineIndentation() {
        guard AccessibilityPermission.isTrusted else {
            speaker.speak("MaccessHub needs the Accessibility permission to read the focused element.")
            return
        }
        let indent = settings.data.indentBeeper
        guard let measurement = IndentMonitor.currentFocusedMeasurement(tabWidth: indent.tabWidth) else {
            speaker.speak("No text field is focused.")
            return
        }
        if indent.output != .speak {
            engine.playTone(indent.tone(forColumns: measurement.columns), volume: Float(indent.volume),
                            pan: indent.pan(forColumns: measurement.columns), at: nil, bus: .indent)
        }
        speaker.speak("\(measurement.spoken).")
    }

    /// Sweeps the progress beep from 0 to 100 percent in steps of 10, like a bar filling.
    func previewProgressBeeps() {
        playBeepSweep(Array(stride(from: 0, through: 100, by: 10)), spacing: 0.12)
    }

    /// A short rising sample (0, 25, 50, 75, 100 percent) with the current beep settings.
    func playProgressBeepSample() {
        playBeepSweep([0, 25, 50, 75, 100], spacing: 0.2)
    }

    var progressBeepPlacement: BeepPlacement {
        settings.data.progress.placement(spatialFocus: settings.data.focusSounds.spatial)
    }

    /// Plays one progress beep exactly as a real bar would, so previews and
    /// real bars always agree. `frame` is the bar's place on screen; previews
    /// pass nil, which is the middle of the screen.
    func playProgressBeep(percent: Int, frame: CGRect?) {
        let progress = settings.data.progress
        let (pan, position) = progressBeepPlace(percent: percent, frame: frame)
        if progress.beepStyle == .pulse {
            // No step sound chosen: only the start, halfway and finish sounds play.
            if progress.pulseSound.isEmpty { return }
            if let url = ProgressPulse.url(progress.pulseSound) {
                engine.playProgressSound(url, rate: ProgressPulse.rate(percent: percent, semitones: progress.pulsePitch.semitones),
                                         volume: Float(progress.beepVolume), pan: pan, at: position)
                return
            }
        }
        engine.playTone(progress.beepTone(percent: percent), volume: Float(progress.beepVolume),
                        pan: pan, at: position)
    }

    /// Progress Pulse's start, halfway and finish sounds. Call for every new
    /// percentage of a bar (`bar` tells bars apart). Plays the sound at its own
    /// pitch and returns true when one is due and chosen; then the step sound is
    /// skipped. These play whatever "beep every" is set to, as in the add-on.
    @discardableResult
    func playProgressMilestone(percent: Int, frame: CGRect?, bar: String) -> Bool {
        let progress = settings.data.progress
        guard progress.beepStyle == .pulse else { return false }
        let milestone = ProgressPulse.milestone(from: pulseProgress[bar], to: percent)
        pulseProgress[bar] = percent
        if pulseProgress.count > 64 { pulseProgress = [bar: percent] }
        let id: String
        switch milestone {
        case .start: id = progress.pulseStartSound
        case .halfway: id = progress.pulseHalfwaySound
        case .finish: id = progress.pulseFinishSound
        case nil: return false
        }
        guard let url = ProgressPulse.url(id) else { return false }
        let (pan, position) = progressBeepPlace(percent: percent, frame: frame)
        engine.playProgressSound(url, rate: 1, volume: Float(progress.beepVolume), pan: pan, at: position)
        return true
    }

    /// Plays one Progress Pulse sound as chosen in Settings, at its own pitch.
    func previewPulseSound(_ id: String) {
        guard let url = ProgressPulse.url(id) else { return }
        let (pan, position) = progressBeepPlace(percent: 50, frame: nil)
        engine.playProgressSound(url, rate: 1, volume: Float(settings.data.progress.beepVolume), pan: pan, at: position)
    }

    /// Plays a step of a preview the way a real bar would, milestones included.
    func playPreviewProgress(percent: Int) {
        if !playProgressMilestone(percent: percent, frame: nil, bar: "preview") {
            playProgressBeep(percent: percent, frame: nil)
        }
    }

    /// Left/right pan, and the 3D position when there is one, for a beep.
    private func progressBeepPlace(percent: Int, frame: CGRect?) -> (Float, AVAudio3DPoint?) {
        let progress = settings.data.progress
        let placement = progressBeepPlacement
        let pan = progress.pan(percent: percent, placement: placement)
        let position: AVAudio3DPoint?
        if placement == .screen {
            position = frame.map { SpatialMapper.position(for: $0) } ?? SpatialMapper.center
        } else if settings.data.focusSounds.spatial {
            // With 3D audio on, the other placements go through the 3D path too,
            // at the matching spot on an arc in front of the listener, so they
            // get the same room reverb as every other placed sound.
            let angle = Double(pan) * .pi / 2
            position = AVAudio3DPoint(x: Float(sin(angle)), y: 0, z: Float(-cos(angle)))
        } else {
            position = nil
        }
        return (pan, position)
    }

    private var simulationTimer: Timer?
    private var simulationFinish: (() -> Void)?

    var isProgressSimulationRunning: Bool { simulationTimer != nil }

    /// Pretends a bar fills from 0 to 100 percent over about four seconds,
    /// beeping as a real one would (honouring "beep every N percent").
    /// `onFinish` runs on the main thread when it ends or is stopped.
    func startProgressSimulation(onFinish: @escaping () -> Void) {
        stopProgressSimulation()
        simulationFinish = onFinish
        var percent = 0
        var lastBeep: Int?
        simulationTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            guard let self else { return }
            let progress = self.settings.data.progress
            if self.playProgressMilestone(percent: percent, frame: nil, bar: "preview") {
                lastBeep = percent
            } else if lastBeep == nil || percent - lastBeep! >= max(1, progress.beepEvery) || percent == 100 {
                lastBeep = percent
                self.playProgressBeep(percent: percent, frame: nil)
            }
            percent += 1
            if percent > 100 { self.stopProgressSimulation() }
        }
    }

    func stopProgressSimulation() {
        simulationTimer?.invalidate()
        simulationTimer = nil
        pulseProgress["preview"] = nil
        let finish = simulationFinish
        simulationFinish = nil
        finish?()
    }

    private func playBeepSweep(_ percents: [Int], spacing: TimeInterval) {
        let progress = settings.data.progress
        let spacing = max(spacing, progress.beepTone(percent: 0).duration + 0.04)
        for (i, percent) in percents.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * spacing) { [weak self] in
                self?.playPreviewProgress(percent: percent)
            }
        }
    }

    /// Plays the button sound at the left, centre and right of the desktop so the
    /// user can check that HRTF placement is audible.
    func previewSpatialPositions() {
        guard let event = SoundEvent.byID["focus.button"], let url = scheme.url(for: event) else { return }
        let desktop = SpatialMapper.desktopBounds()
        let volume = Float(settings.data.focusSounds.volume)
        let spots: [(CGFloat, CGFloat)] = [(0.05, 0.9), (0.5, 0.5), (0.95, 0.1)]
        for (i, spot) in spots.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.5) { [engine] in
                let frame = CGRect(x: desktop.minX + desktop.width * spot.0, y: desktop.minY + desktop.height * spot.1,
                                   width: 1, height: 1)
                engine.playSpatial(url, volume: volume, at: SpatialMapper.position(for: frame, in: desktop),
                                   bus: .focus, exclusive: false)
            }
        }
    }

    // MARK: Progress bars

    private func handleProgress(_ update: ProgressMonitor.Update) {
        let data = settings.data
        let progress = data.progress
        guard progress.output != .off else { return }
        if !update.inFrontmostApp && !progress.backgroundApps { return }
        if !update.inFocusedWindow && !progress.backgroundWindows && update.inFrontmostApp { return }
        // A per-app rule can turn off reports for bars that belong to that app.
        if appRule(forPID: update.element.pid)?.progress == .off { return }
        log.debug("progress \(update.percent, privacy: .public)% focusedWindow=\(update.inFocusedWindow, privacy: .public) frontmost=\(update.inFrontmostApp, privacy: .public)")

        // NVDA reports when the change since the last report reaches the interval,
        // tracking beeps and speech separately per bar (keyed by position).
        let key = "\(update.element.pid ?? 0):\(Int(update.frame?.minX ?? 0)),\(Int(update.frame?.minY ?? 0))"
        if progress.output == .beep || progress.output == .both {
            let last = lastBeepProgress[key]
            if playProgressMilestone(percent: update.percent, frame: update.frame, bar: key) {
                lastBeepProgress[key] = update.percent
            } else if last == nil || abs(update.percent - last!) >= max(1, progress.beepEvery) {
                lastBeepProgress[key] = update.percent
                playProgressBeep(percent: update.percent, frame: update.frame)
            }
        }
        if progress.output == .speak || progress.output == .both {
            let last = spokenProgress[key]
            if last == nil || abs(update.percent - last!) >= max(1, progress.speakEvery) {
                spokenProgress[key] = update.percent
                speaker.speak("\(update.percent) percent")
            }
        }
        if lastBeepProgress.count > 64 { lastBeepProgress.removeAll() }
        if spokenProgress.count > 64 { spokenProgress.removeAll() }
    }

    private func handleKey(_ category: KeyCategory) {
        let data = settings.data
        // A per-app rule can silence or lower key clicks while that app is in front.
        var scale = 1.0
        if let rule = frontRule {
            guard let ruleScale = rule.keyClickScale else { return }
            scale = ruleScale
        }
        guard data.keyClicks.enabled, let event = SoundEvent.byID[category.eventID],
              data.keyClicks.isEnabled(event), let url = variants.pick(from: scheme.urls(for: event)) else {
            log.debug("key click skipped: enabled=\(data.keyClicks.enabled, privacy: .public) event=\(category.eventID, privacy: .public)")
            return
        }
        log.debug("key click play \(url.lastPathComponent, privacy: .public)")
        engine.play(url, volume: Float(data.keyClicks.volume * scale), bus: .keys, exclusive: true)
    }

    /// Plays the event's sound. `ignoreEnabledState` is used by the preview buttons.
    @discardableResult
    func play(_ id: String, ignoreEnabledState: Bool) -> Bool {
        guard let event = SoundEvent.byID[id] else { return false }
        let data = settings.data
        if !ignoreEnabledState, !data.isEnabled(event) { return false }
        guard let url = variants.pick(from: scheme.urls(for: event)) else { return false }
        let volume: Double
        let bus: SoundBus
        switch event.group {
        case .keys: volume = data.keyClicks.volume; bus = .keys
        case .focus: volume = data.focusSounds.volume; bus = .focus
        default: volume = data.eventSounds.volume; bus = .events
        }
        // Exclusive for every group: a burst of the same event (Bluetooth
        // devices reconnecting after wake, say) restarts one copy of the sound
        // instead of stacking copies on separate voices until it clips.
        engine.play(url, volume: Float(volume), bus: bus, exclusive: true)
        return true
    }

    func preview(_ event: SoundEvent) {
        if !play(event.id, ignoreEnabledState: true) {
            speaker.speak("No sound for \(event.title).")
        }
    }

    // MARK: Pack previews

    /// Bumped to cancel a running preview.
    private var previewGeneration = 0
    private var previewEndsAt: TimeInterval = 0

    /// A short typed phrase, as key events: "Hello world", a slip, a fix, Return.
    private static let typingPhrase: [String] = {
        var keys: [String] = ["key.upper"]
        keys += Array(repeating: "key.lower", count: 4)          // ello
        keys.append("key.space")
        keys += Array(repeating: "key.lower", count: 4)          // worl
        keys.append("key.lower")                                  // a typo
        keys.append("key.delete")
        keys.append("key.lower")                                  // d
        keys.append("key.punctuation")                            // !
        keys.append("key.enter")
        return keys
    }()

    /// Plays a pack's key clicks as if someone typed a short phrase, at a
    /// natural speed with a little jitter (about two seconds). Pressing it
    /// again while it plays stops it. `packID` nil means the key-clicks pack in use.
    /// Returns false when the preview was stopped instead of started.
    @discardableResult
    func previewTyping(packID: String? = nil) -> Bool {
        if stopPreviewIfPlaying() { return false }
        var data = settings.data
        if let packID { data.keyClicks.packID = packID }
        let previewScheme = SoundScheme(settings: data, library: library)
        let volume = Float(data.keyClicks.volume)
        var steps: [(TimeInterval, URL?)] = []
        var time: TimeInterval = 0
        for id in Self.typingPhrase {
            guard let event = SoundEvent.byID[id] else { continue }
            // A pause before and after the space and before Return, like real typing.
            let gap = Double.random(in: 0.09...0.13) + (id == "key.space" || id == "key.enter" ? 0.08 : 0)
            steps.append((time, variants.pick(from: previewScheme.urls(for: event))))
            time += gap
        }
        guard steps.contains(where: { $0.1 != nil }) else {
            speaker.speak("This pack has no key sounds.")
            return false
        }
        return schedulePreview(steps, volume: volume) { [engine] url, volume in
            engine.play(url, volume: volume, bus: .keys, exclusive: false)
        }
    }

    /// Plays each focus sound of a pack in turn, about a third of a second apart.
    @discardableResult
    func previewFocusSounds(packID: String? = nil) -> Bool {
        if stopPreviewIfPlaying() { return false }
        var data = settings.data
        if let packID { data.focusSounds.packID = packID }
        let previewScheme = SoundScheme(settings: data, library: library)
        let urls = SoundEvent.events(in: .focus).compactMap { variants.pick(from: previewScheme.urls(for: $0)) }
        guard !urls.isEmpty else {
            speaker.speak("This pack has no focus sounds.")
            return false
        }
        let steps = urls.enumerated().map { (TimeInterval($0.offset) * 0.35, Optional($0.element)) }
        return schedulePreview(steps, volume: Float(data.focusSounds.volume)) { [engine] url, volume in
            engine.play(url, volume: volume, bus: .focus, exclusive: true)
        }
    }

    private func stopPreviewIfPlaying() -> Bool {
        guard ProcessInfo.processInfo.systemUptime < previewEndsAt else { return false }
        previewGeneration += 1
        previewEndsAt = 0
        return true
    }

    private func schedulePreview(_ steps: [(TimeInterval, URL?)], volume: Float,
                                 play: @escaping (URL, Float) -> Void) -> Bool {
        previewGeneration += 1
        let generation = previewGeneration
        let urls = Set(steps.compactMap(\.1))
        DispatchQueue.global(qos: .userInitiated).async { [engine] in urls.forEach { engine.preload($0) } }
        previewEndsAt = ProcessInfo.processInfo.systemUptime + (steps.last?.0 ?? 0) + 0.3
        for (offset, url) in steps {
            guard let url else { continue }
            DispatchQueue.main.asyncAfter(deadline: .now() + offset) { [weak self] in
                guard let self, self.previewGeneration == generation else { return }
                play(url, volume)
            }
        }
        return true
    }

    // MARK: Hotkeys

    /// Entry point for shortcuts. Actions with a double-press behaviour wait
    /// briefly for a second press; everything else runs immediately.
    func perform(_ action: HotKeyAction) {
        guard action.hasDoublePress else { performSingle(action); return }
        if let pending = pendingPress, pending.action == action {
            pending.work.cancel()
            pendingPress = nil
            performDouble(action)
            return
        }
        // A different shortcut waiting for its second press has had its
        // answer: it was a single press. Run it now rather than dropping it.
        if let pending = pendingPress {
            pending.work.cancel()
            pendingPress = nil
            performSingle(pending.action)
        }
        let work = DispatchWorkItem { [weak self] in
            self?.pendingPress = nil
            self?.performSingle(action)
        }
        pendingPress = (action, work)
        DispatchQueue.main.asyncAfter(deadline: .now() + doublePressInterval, execute: work)
    }

    private func performDouble(_ action: HotKeyAction) {
        log.debug("Double press: \(action.rawValue, privacy: .public)")
        switch action {
        case .cpuUsage: systemInfo.speakTopCPUProcesses()
        case .memoryUsage: systemInfo.speakTopMemoryProcesses()
        case .networkUsage: network.speakTopNetworkProcesses()
        case .diskUsage: systemInfo.speakTopDiskProcesses()
        case .battery: systemInfo.speakBatteryDetails()
        case .processInfo: processInfo.speakDetails()
        default:
            if let index = action.menuExtraIndex { menuExtras.handle(index: index, action: .activate) }
        }
    }

    private func performSingle(_ action: HotKeyAction) {
        log.debug("Single press: \(action.rawValue, privacy: .public)")
        switch action {
        case .previousOutputDevice: audioSwitch.step(.output, by: -1)
        case .nextOutputDevice: audioSwitch.step(.output, by: 1)
        case .previousInputDevice: audioSwitch.step(.input, by: -1)
        case .nextInputDevice: audioSwitch.step(.input, by: 1)
        case .toggleInputMute: audioSwitch.toggleInputMute()
        case .listOutputDevices: audioSwitch.list(.output)
        case .listInputDevices: audioSwitch.list(.input)
        case .cpuUsage: systemInfo.speakCPU()
        case .memoryUsage: systemInfo.speakMemory()
        case .diskUsage: systemInfo.speakDisks()
        case .osVersion: systemInfo.speakOSVersion()
        case .uptime: systemInfo.speakUptime()
        case .battery: systemInfo.speakBattery()
        case .audioDevices: systemInfo.speakAudioDevices()
        case .clipboard: systemInfo.speakClipboard()
        case .deviceBatteries: systemInfo.speakDeviceBatteries()
        case .networkUsage: network.speakNetwork()
        case .processInfo: processInfo.speakSummary()
        case .appInfo: appInfo.speakFrontmostApp()
        case .positionInfo: positionInfo.speakPosition()
        case .lineIndentation: speakLineIndentation()
        case .toggleEventSounds: toggleEventSounds()
        case .toggleKeyClicks: toggleKeyClicks()
        case .toggleFocusSounds: toggleFocusSounds()
        case .toggleIndentBeeps: toggleIndentBeeps()
        case .toggleProgressBeepStyle: toggleProgressBeepStyle()
        case .toggleDiskSounds: toggleDiskSounds()
        case .speakStatus: speakStatus()
        case .openSettings: SettingsWindowController.shared.show()
        default:
            if let index = action.menuExtraIndex { menuExtras.handle(index: index, action: .speak) }
        }
    }

    func toggleEventSounds() {
        settings.data.eventSounds.enabled.toggle()
        speaker.speak(settings.data.eventSounds.enabled ? "Event sounds on" : "Event sounds off")
    }

    func toggleFocusSounds() {
        settings.data.focusSounds.enabled.toggle()
        speaker.speak(settings.data.focusSounds.enabled ? "Focus sounds on" : "Focus sounds off")
    }

    func toggleIndentBeeps() {
        settings.data.indentBeeper.enabled.toggle()
        speaker.speak(settings.data.indentBeeper.enabled ? "Indent beeps on" : "Indent beeps off")
    }

    func toggleKeyClicks() {
        settings.data.keyClicks.enabled.toggle()
        speaker.speak(settings.data.keyClicks.enabled ? "Key clicks on" : "Key clicks off")
    }

    func toggleProgressBeepStyle() {
        let next: ProgressBeepStyle = settings.data.progress.beepStyle == .pleasant ? .classic : .pleasant
        settings.data.progress.beepStyle = next
        speaker.speak(next == .pleasant ? "Pleasant progress beeps" : "Classic progress beeps")
    }

    func toggleDiskSounds() {
        settings.data.diskSounds.enabled.toggle()
        let data = settings.data.diskSounds
        if !data.enabled {
            speaker.speak("Disk sounds off")
        } else if diskSounds.hasAudibleDisk(in: data) {
            speaker.speak("Disk sounds on")
        } else {
            speaker.speak("Disk sounds on, but no connected disk is turned on. Choose disks in Settings, Disk Sounds.")
        }
    }

    /// One sentence covering every sound feature's master switch.
    func speakStatus() {
        let data = settings.data
        let parts = [
            "Event sounds \(data.eventSounds.enabled ? "on" : "off")",
            "key clicks \(data.keyClicks.enabled ? "on" : "off")",
            "focus sounds \(data.focusSounds.enabled ? "on" : "off")",
            "indent beeps \(data.indentBeeper.enabled ? "on" : "off")",
            "progress bars \(data.progress.output.title.lowercased())",
            "disk sounds \(data.diskSounds.enabled ? "on" : "off")",
        ]
        speaker.speak(parts.joined(separator: ", ") + ".")
    }
}
