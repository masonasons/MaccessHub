import AppKit
import ApplicationServices
import os

/// Watches the focused text control's caret line and reports indentation
/// measurements whenever relevant changes occur.
///
/// Uses event-driven AXObservers on the frontmost app (and any secondary
/// process hosting the focused element, such as open/save panels), plus
/// value/selection notifications on the single focused text field itself. Falls
/// back to a light poll only while an app that refuses AXObservers is in front.
final class IndentMonitor {
    /// Called on the main thread when indentation should be reported.
    var onIndent: ((IndentMeasurement, AXElement) -> Void)?
    var settings = IndentBeeperSettings()

    private let log = Logger(subsystem: "com.maccesshub.app", category: "indent")

    private final class Observation {
        let pid: pid_t
        let observer: AXObserver
        let appElement: AXUIElement
        var subscribed = false
        var attempts = 0
        init(pid: pid_t, observer: AXObserver, appElement: AXUIElement) {
            self.pid = pid
            self.observer = observer
            self.appElement = appElement
        }
    }

    private var observations: [pid_t: Observation] = [:]
    private var primaryPID: pid_t = 0
    private var watchedField: (pid: pid_t, element: AXUIElement)?
    private var activationToken: NSObjectProtocol?
    private var pendingCheck: DispatchWorkItem?
    private var fallbackPollTimer: Timer?
    private var running = false
    private var tracker = IndentTracker<FocusSignature>()

    private let systemWide: AXUIElement = {
        let element = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(element, 0.25)
        return element
    }()

    private static let appNotifications: [String] = [
        kAXFocusedUIElementChangedNotification,
        kAXSelectedTextChangedNotification,
        kAXFocusedWindowChangedNotification,
    ]

    private static let fieldNotifications: [String] = [
        kAXValueChangedNotification,
        kAXSelectedTextChangedNotification,
    ]

    private static let retryDelays: [TimeInterval] = [0.5, 1.5, 4.0]
    private static let maxFallbackTextLength = 200_000

    func start() {
        stop()
        running = true
        activationToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.setPrimary(pid: app.processIdentifier)
        }
        if let app = NSWorkspace.shared.frontmostApplication {
            setPrimary(pid: app.processIdentifier)
        }
    }

    func stop() {
        running = false
        if let activationToken { NSWorkspace.shared.notificationCenter.removeObserver(activationToken) }
        activationToken = nil
        pendingCheck?.cancel()
        pendingCheck = nil
        stopFallbackPoll()
        updateWatchedField(to: nil, pid: nil)
        for pid in Array(observations.keys) { detach(pid: pid) }
        primaryPID = 0
        tracker.reset()
    }

    // MARK: Observers

    private func setPrimary(pid: pid_t) {
        stopFallbackPoll()
        guard running, AccessibilityPermission.isTrusted else { return }
        for other in Array(observations.keys) where other != pid { detach(pid: other) }
        primaryPID = pid
        if let existing = observations[pid], existing.subscribed {
            scheduleCheck()
            return
        }
        attach(pid: pid)
        scheduleCheck()
    }

    private func attach(pid: pid_t) {
        if observations[pid] == nil {
            var observer: AXObserver?
            let callback: AXObserverCallback = { _, _, _, refcon in
                guard let refcon else { return }
                let monitor = Unmanaged<IndentMonitor>.fromOpaque(refcon).takeUnretainedValue()
                monitor.scheduleCheck()
            }
            let status = AXObserverCreate(pid, callback, &observer)
            guard status == .success, let observer else {
                log.debug("AXObserverCreate for pid \(pid, privacy: .public) failed: \(status.rawValue, privacy: .public)")
                if pid == primaryPID { startFallbackPoll() }
                return
            }
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
            observations[pid] = Observation(pid: pid, observer: observer, appElement: AXUIElementCreateApplication(pid))
        }
        subscribe(observations[pid]!)
    }

    private func subscribe(_ observation: Observation) {
        observation.attempts += 1
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var failed = false
        for name in Self.appNotifications {
            let status = AXObserverAddNotification(observation.observer, observation.appElement, name as CFString, refcon)
            if status != .success && status != .notificationAlreadyRegistered { failed = true }
        }
        observation.subscribed = !failed
        let name = NSRunningApplication(processIdentifier: observation.pid)?.localizedName ?? "?"
        if failed {
            if observation.attempts <= Self.retryDelays.count {
                let delay = Self.retryDelays[observation.attempts - 1]
                log.debug("indent subscribe pid \(observation.pid, privacy: .public) (\(name, privacy: .public)) failed; retry in \(delay, privacy: .public)s")
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak observation] in
                    guard let self, self.running, let observation,
                          self.observations[observation.pid] === observation, !observation.subscribed else { return }
                    self.subscribe(observation)
                }
            } else {
                log.debug("pid \(observation.pid, privacy: .public) (\(name, privacy: .public)) refuses AX notifications for indent; using fallback poll while frontmost")
                if observation.pid == primaryPID { startFallbackPoll() }
            }
        } else {
            if observation.pid == primaryPID { stopFallbackPoll() }
            log.debug("observing indent for pid \(observation.pid, privacy: .public) (\(name, privacy: .public))")
        }
    }

    private func detach(pid: pid_t) {
        if watchedField?.pid == pid {
            updateWatchedField(to: nil, pid: nil)
        }
        guard let observation = observations.removeValue(forKey: pid) else { return }
        for name in Self.appNotifications {
            AXObserverRemoveNotification(observation.observer, observation.appElement, name as CFString)
        }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observation.observer), .defaultMode)
    }

    private func attachSecondaryIfNeeded(pid: pid_t) {
        guard pid > 0, pid != primaryPID, observations[pid] == nil,
              pid != ProcessInfo.processInfo.processIdentifier else { return }
        attach(pid: pid)
    }

    private func updateWatchedField(to element: AXElement?, pid: pid_t?) {
        if let current = watchedField {
            if let element, let pid, current.pid == pid, CFEqual(current.element, element.element) {
                return
            }
            if let obs = observations[current.pid] {
                for name in Self.fieldNotifications {
                    AXObserverRemoveNotification(obs.observer, current.element, name as CFString)
                }
            }
            watchedField = nil
        }
        guard let element, let pid, let obs = observations[pid] else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for name in Self.fieldNotifications {
            AXObserverAddNotification(obs.observer, element.element, name as CFString, refcon)
        }
        watchedField = (pid, element.element)
    }

    private func startFallbackPoll() {
        guard fallbackPollTimer == nil, running else { return }
        fallbackPollTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            self?.checkNow()
        }
        fallbackPollTimer?.tolerance = 0.04
    }

    private func stopFallbackPoll() {
        fallbackPollTimer?.invalidate()
        fallbackPollTimer = nil
    }

    private func scheduleCheck() {
        guard running else { return }
        pendingCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pendingCheck = nil
            self?.checkNow()
        }
        pendingCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.015, execute: work)
    }

    // MARK: Line inspection

    private func checkNow() {
        guard running, AccessibilityPermission.isTrusted else { return }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            updateWatchedField(to: nil, pid: nil)
            tracker.reset()
            return
        }
        let focused = AXElement(value as! AXUIElement)
        guard let (lineNumber, line) = Self.readCurrentLine(from: focused) else {
            updateWatchedField(to: nil, pid: nil)
            tracker.reset()
            return
        }
        if let pid = focused.pid {
            attachSecondaryIfNeeded(pid: pid)
            updateWatchedField(to: focused, pid: pid)
        }
        let signature = FocusSignature(focused)
        if let measurement = tracker.update(element: signature, lineNumber: lineNumber, line: line, settings: settings) {
            log.debug("indent \(measurement.columns, privacy: .public) col(s) on line \(lineNumber ?? -1, privacy: .public)")
            onIndent?(measurement, focused)
        }
    }

    static func isSecure(_ element: AXElement) -> Bool {
        element.role == KeyClickMonitor.secureTextFieldRole || element.subrole == KeyClickMonitor.secureTextFieldRole
    }

    static func isTextCandidate(_ element: AXElement) -> Bool {
        if isSecure(element) { return false }
        guard let role = element.role else { return false }
        switch role {
        case kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole, "AXSearchField":
            return true
        default:
            if element.bool("AXEditable") == true { return true }
            if (role == "AXWebArea" || role == kAXGroupRole || role == kAXStaticTextRole),
               element.range(kAXSelectedTextRangeAttribute) != nil,
               element.int(kAXNumberOfCharactersAttribute) != nil {
                return true
            }
            return false
        }
    }

    static func readCurrentLine(from element: AXElement) -> (lineNumber: Int?, line: String)? {
        guard isTextCandidate(element) else { return nil }
        let caretOffset = element.range(kAXSelectedTextRangeAttribute)?.location
        let lineNum = element.int(kAXInsertionPointLineNumberAttribute)
            ?? caretOffset.flatMap { element.parameterizedInt(kAXLineForIndexParameterizedAttribute, parameter: max(0, $0)) }
        if let lineNum,
           let lineRange = element.parameterizedRange(kAXRangeForLineParameterizedAttribute, parameter: lineNum),
           let line = element.parameterizedString(kAXStringForRangeParameterizedAttribute, range: lineRange) {
            return (lineNum, line)
        }
        guard let offset = caretOffset else { return nil }
        if let count = element.int(kAXNumberOfCharactersAttribute), count > maxFallbackTextLength { return nil }
        guard let value = element.string(kAXValueAttribute), value.utf16.count <= maxFallbackTextLength else { return nil }
        let extracted = IndentMeasurement.extractLine(from: value, utf16CaretOffset: offset)
        return (extracted.lineNumber, extracted.line)
    }

    static func currentFocusedMeasurement(tabWidth: Int) -> IndentMeasurement? {
        guard let focused = AXElement.focused, let (_, line) = readCurrentLine(from: focused) else { return nil }
        return IndentMeasurement.measure(line, tabWidth: tabWidth)
    }
}
