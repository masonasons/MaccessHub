import AppKit
import Foundation
import IOKit.hid

enum Diagnostics {
    /// Whether this app may send Apple Events to `bundleID`, without prompting.
    static func automationStatus(bundleID: String) -> String {
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
        let status = AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false)
        switch Int(status) {
        case 0: return "granted"
        case -1743: return "denied"
        case -1744: return "not determined (will prompt)"
        case -600: return "target not running"
        default: return "status \(status)"
        }
    }

    static func printReports() {
        let speaker = Speaker()
        speaker.sink = { print($0) }
        let audio = AudioSwitchFeature(speaker: speaker)
        let info = SystemInfoFeature(speaker: speaker, audio: audio)
        let library = SoundpackLibrary()

        print("MaccessHub \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")")
        print("Note: run from a terminal, these permission checks reflect the terminal's grants, not the app's.")
        print("Accessibility permission: \(AccessibilityPermission.isTrusted ? "granted" : "not granted")")
        let listen = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        print("Input Monitoring permission: \(listen == kIOHIDAccessTypeGranted ? "granted" : listen == kIOHIDAccessTypeDenied ? "denied" : "not determined")")
        print("Automation (VoiceOver) permission: \(Self.automationStatus(bundleID: "com.apple.VoiceOver"))")
        print("VoiceOver running: \(Speaker.isVoiceOverRunning)")
        print("Settings file: \(SettingsStore.fileURL.path)")
        print("Soundpacks: " + library.packs.map { "\($0.name) (\($0.eventCount) sounds)" }.joined(separator: ", "))
        print("")

        print("[CPU and GPU]"); let group = DispatchGroup(); group.enter()
        info.speakCPU()
        // speakCPU samples asynchronously; wait for it before printing the rest.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { group.leave() }
        // cpuUsage completes on the main queue; pump the run loop until it does.
        while group.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        func waitForSpeech(seconds: Double) {
            group.enter()
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { group.leave() }
            while group.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
            }
        }
        print("[Top CPU and GPU processes]"); info.speakTopCPUProcesses(); waitForSpeech(seconds: 3.5)
        print("[Memory]"); info.speakMemory()
        print("[Top memory processes]"); info.speakTopMemoryProcesses(); waitForSpeech(seconds: 1.5)
        print("[Disks]"); info.speakDisks()
        print("[macOS]"); info.speakOSVersion()
        print("[Uptime]"); info.speakUptime()
        print("[Battery]"); info.speakBattery()
        print("[Battery details]"); info.speakBatteryDetails()
        print("[Top disk processes]"); info.speakTopDiskProcesses(); waitForSpeech(seconds: 1.6)
        print("[Audio devices]"); info.speakAudioDevices()
        print("[Output devices]"); audio.list(.output)
        print("[Input devices]"); audio.list(.input)
        print("[Connected devices]"); info.speakDeviceBatteries(); waitForSpeech(seconds: 3)
        print("[Network]"); print(NetworkInfoFeature(speaker: speaker).describeNetwork())
        print("[Top network processes]")
        let traffic = NetworkInfoFeature.topProcesses(limit: info.topProcessCount)
        print(traffic.isEmpty ? "none" : traffic.map { "\($0.name): in \(NetworkInfoFeature.rate($0.received)), out \(NetworkInfoFeature.rate($0.sent))" }.joined(separator: "; "))
        print("[Clipboard]"); info.speakClipboard()
        print("[Frontmost app]")
        if let app = NSWorkspace.shared.frontmostApplication { print(AppInfoFeature.describe(app)) }
        print("[Process]")
        if let app = NSWorkspace.shared.frontmostApplication {
            let pid = app.processIdentifier
            var parts = ["\(app.localizedName ?? "?") pid \(pid)", ProcessInfoFeature.architecture(of: app)]
            if let m = ProcessInfoFeature.footprint(pid: pid) { parts.append("memory \(SystemStats.bytesToHuman(m))") }
            if let t = ProcessInfoFeature.threadCount(pid: pid) { parts.append("\(t) threads") }
            if let p = ProcessInfoFeature.parentName(pid: pid) { parts.append("parent \(p)") }
            if let c = ProcessInfoFeature.totalCPUTime(pid: pid) { parts.append(String(format: "%.1f s CPU", c)) }
            var gpu: Double?? = nil
            ProcessStats.gpuPercent(pid: pid) { gpu = .some($0) }
            while gpu == nil { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05)) }
            parts.append(gpu!.map { String(format: "GPU %.1f%%", $0) } ?? "GPU: no accelerator client")
            if let d = ProcessInfoFeature.launchDate(pid: pid) { parts.append("launched \(d.formatted(date: .abbreviated, time: .shortened))") }
            print(parts.joined(separator: ", "))
        }
        print("[Position]")
        if !AccessibilityPermission.isTrusted {
            print("needs Accessibility permission")
        } else if let focused = AXElement.focused {
            print(PositionInfoFeature.describe(focused))
        } else { print("nothing focused") }
        print("[Line indentation]")
        if !AccessibilityPermission.isTrusted {
            print("needs Accessibility permission")
        } else {
            print(IndentMonitor.currentFocusedMeasurement(tabWidth: 4)?.spoken ?? "not in a text field")
        }
        print("[Menu extras]")
        if AccessibilityPermission.isTrusted {
            for (i, extra) in MenuExtrasFeature.visibleExtras().enumerated() { print("\(i + 1): \(extra.label)") }
        } else { print("needs Accessibility permission") }
    }
}
