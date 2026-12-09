import AppKit
import ApplicationServices
import Darwin
import Foundation

public struct RuleStatus: Identifiable, Equatable {
    public var id: String { name }
    public let name: String
    public let mode: String
    public let alwaysBlock: Bool
    public let blockedNow: Bool
    public let bypassActive: Bool
    public let targetPids: [pid_t]

    public init(
        name: String,
        mode: String,
        alwaysBlock: Bool,
        blockedNow: Bool,
        bypassActive: Bool,
        targetPids: [pid_t]
    ) {
        self.name = name
        self.mode = mode
        self.alwaysBlock = alwaysBlock
        self.blockedNow = blockedNow
        self.bypassActive = bypassActive
        self.targetPids = targetPids
    }
}

public final class WithIntentGuard {
    public let configPath: String
    public let dryRun: Bool
    private let logger = Logger()
    public private(set) var config = Config()
    private var lastConfigMtime: Date?
    private var timer: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []
    private var currentInterval: Double = 0
    private var activeBypassRules: Set<String> = []
    private var activeColorFilterRules: Set<String> = []
    private var savedKeyboardBrightness: [UInt64: Float] = [:]
    private var loggedScriptFallback: Set<String> = []
    private var appleScriptUnsupportedPids: Set<pid_t> = []
    private var loggedHideFailures: Set<pid_t> = []

    public init(configPath: String, dryRun: Bool = false) {
        self.configPath = (configPath as NSString).expandingTildeInPath
        self.dryRun = dryRun
        reloadConfigIfNeeded(force: true)
    }

    public func reloadConfigIfNeeded(force: Bool = false) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: configPath) else {
            if force {
                logger.log("Config not found at \(configPath), using built-in defaults.")
            }
            return
        }

        let attrs = try? fm.attributesOfItem(atPath: configPath)
        let mtime = attrs?[.modificationDate] as? Date
        if !force, let mtime = mtime, mtime == lastConfigMtime {
            return
        }

        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: configPath))
            let decoded = try JSONDecoder().decode(Config.self, from: data)
            self.config = decoded
            self.lastConfigMtime = mtime
            self.logger.logFilePath = decoded.logFile
            self.logger.maxLogBytes = decoded.maxLogBytes ?? 1_048_576
            logger.log("Loaded config from \(configPath) (rules=\(decoded.effectiveRules.count)).")
        } catch {
            logger.log("Failed to parse config at \(configPath): \(error). Keeping previous config.")
        }
    }

    public func currentStatuses(now: Date = Date()) -> [RuleStatus] {
        reloadConfigIfNeeded(force: true)
        let procs = listUserProcesses()
        return config.effectiveRules.map { rule in
            let bypassRunning = !rule.allowProcesses.isEmpty && procs.contains { matchesProcess($0, patterns: rule.allowProcesses) }
            let targetPids = procs.filter { matchesProcess($0, patterns: rule.targetProcesses) }.map { $0.pid }
            let blocked = isWithinBlockedSchedule(
                alwaysBlock: rule.alwaysBlock,
                allowedWindows: rule.allowedWindows,
                blockedWindows: rule.blockedWindows,
                now: now
            )
            return RuleStatus(
                name: rule.name,
                mode: rule.mode,
                alwaysBlock: rule.alwaysBlock,
                blockedNow: blocked,
                bypassActive: bypassRunning,
                targetPids: targetPids
            )
        }
    }

    public func printStatus() {
        let statuses = currentStatuses()
        print("With Intent Status (config: \(configPath))")
        for status in statuses {
            print("  Rule: \(status.name)")
            print("    Mode:            \(status.mode)")
            print("    Always block:    \(status.alwaysBlock)")
            print("    Blocked now:     \(status.blockedNow)")
            print("    Bypass active:   \(status.bypassActive)")
            print("    Target PIDs:     \(status.targetPids.isEmpty ? "none" : status.targetPids.map(String.init).joined(separator: ", "))")
        }
    }

    /// Evaluates all rules against current processes and returns the recommended next polling interval.
    @discardableResult
    public func evaluateOnce() -> Double {
        reloadConfigIfNeeded()

        let procs = listUserProcesses()
        let livePids = Set(procs.map(\.pid))
        appleScriptUnsupportedPids.formIntersection(livePids)
        loggedHideFailures.formIntersection(livePids)

        var nextInterval = config.effectiveIdleHeartbeat

        let rules = config.effectiveRules
        let orderedRules = rules.filter(\.isSystemRule) + rules.filter { !$0.isSystemRule }
        for rule in orderedRules {
            let interval = evaluateRule(rule, procs: procs)
            nextInterval = min(nextInterval, interval)
        }
        return nextInterval
    }

    private func evaluateRule(_ rule: GuardRule, procs: [ProcessInfoEntry]) -> Double {
        let bypassActive = !rule.allowProcesses.isEmpty && procs.contains { matchesProcess($0, patterns: rule.allowProcesses) }
        if bypassActive {
            if !activeBypassRules.contains(rule.name) {
                logger.log("[\(rule.name)] Bypass process active (\(rule.allowProcesses.joined(separator: "/"))). Allowing without interruption.")
                activeBypassRules.insert(rule.name)
            }
            if rule.isSystemRule {
                evaluateColorFilterRule(rule, shouldEnable: false)
            }
            return min(5.0, config.effectiveIdleHeartbeat)
        } else if activeBypassRules.contains(rule.name) {
            logger.log("[\(rule.name)] Bypass process ended.")
            activeBypassRules.remove(rule.name)
        }

        let mode = rule.mode.lowercased()
        if rule.isSystemRule {
            let blocked = isWithinBlockedSchedule(
                alwaysBlock: rule.alwaysBlock,
                allowedWindows: rule.allowedWindows,
                blockedWindows: rule.blockedWindows
            )
            evaluateColorFilterRule(rule, shouldEnable: blocked)
            return config.effectiveIdleHeartbeat
        }

        let targets = procs.filter { matchesProcess($0, patterns: rule.targetProcesses) }
        guard !targets.isEmpty else {
            return config.effectiveIdleHeartbeat
        }

        let blocked = isWithinBlockedSchedule(
            alwaysBlock: rule.alwaysBlock,
            allowedWindows: rule.allowedWindows,
            blockedWindows: rule.blockedWindows
        )
        guard blocked else {
            return config.effectiveIdleHeartbeat
        }

        switch mode {
        case "kill":
            var killTargets = targets
            if let extra = rule.alsoKillProcesses, !extra.isEmpty {
                killTargets.append(contentsOf: procs.filter { matchesProcess($0, patterns: extra) })
            }
            for proc in killTargets {
                if dryRun {
                    logger.log("[\(rule.name)] [DRY-RUN] Would terminate \(proc.name) (pid=\(proc.pid))")
                } else {
                    terminateProcess(pid: proc.pid, name: proc.name)
                }
            }
            return config.effectiveActivePollInterval
        case "minimize":
            var tookAction = false
            for proc in targets {
                if dryRun {
                    logger.log("[\(rule.name)] [DRY-RUN] Would minimize windows of \(proc.name) (pid=\(proc.pid))")
                    tookAction = true
                } else if minimizeWindows(pid: proc.pid, name: proc.name, ruleName: rule.name) {
                    tookAction = true
                }
            }
            return tookAction ? config.effectiveActivePollInterval : min(5.0, config.effectiveIdleHeartbeat)
        case "close_windows", "close-windows", "closewindows":
            var tookAction = false
            for proc in targets {
                if dryRun {
                    logger.log("[\(rule.name)] [DRY-RUN] Would close windows of \(proc.name) (pid=\(proc.pid))")
                    tookAction = true
                } else if closeWindows(pid: proc.pid, name: proc.name, ruleName: rule.name) {
                    tookAction = true
                }
            }
            return tookAction ? config.effectiveActivePollInterval : min(5.0, config.effectiveIdleHeartbeat)
        default:
            var tookAction = false
            for proc in targets {
                if dryRun {
                    logger.log("[\(rule.name)] [DRY-RUN] Would hide \(proc.name) (pid=\(proc.pid))")
                    tookAction = true
                } else if hideProcess(pid: proc.pid, name: proc.name) {
                    tookAction = true
                }
            }
            return tookAction ? config.effectiveActivePollInterval : min(5.0, config.effectiveIdleHeartbeat)
        }
    }

    private func evaluateColorFilterRule(_ rule: GuardRule, shouldEnable: Bool) {
        let currentlyEnabled = DisplayColorFilter.isEnabled()
        if shouldEnable {
            if currentlyEnabled != true {
                if dryRun {
                    logger.log("[\(rule.name)] [DRY-RUN] Would enable display Color Filter.")
                } else if DisplayColorFilter.setEnabled(true) {
                    logger.log("[\(rule.name)] Enabled display Color Filter.")
                } else {
                    logger.log("[\(rule.name)] Failed to enable display Color Filter (MediaAccessibility API unavailable).")
                }
            }
            enforceZeroKeyboardBacklight(ruleName: rule.name)
            activeColorFilterRules.insert(rule.name)
        } else if activeColorFilterRules.contains(rule.name) {
            if currentlyEnabled == true {
                if dryRun {
                    logger.log("[\(rule.name)] [DRY-RUN] Would disable display Color Filter.")
                } else if DisplayColorFilter.setEnabled(false) {
                    logger.log("[\(rule.name)] Disabled display Color Filter (schedule ended).")
                }
            }
            restoreKeyboardBacklight(ruleName: rule.name)
            activeColorFilterRules.remove(rule.name)
        }
    }

    private func enforceZeroKeyboardBacklight(ruleName: String) {
        for id in KeyboardBacklight.keyboardIDs() {
            guard let current = KeyboardBacklight.brightness(for: id), current > 0.001 else { continue }
            if savedKeyboardBrightness[id] == nil {
                savedKeyboardBrightness[id] = current
            }
            if dryRun {
                logger.log("[\(ruleName)] [DRY-RUN] Would set keyboard backlight (id=\(id)) to 0.")
            } else if KeyboardBacklight.setBrightness(0.0, for: id) {
                logger.log("[\(ruleName)] Set keyboard backlight (id=\(id)) to 0.")
            }
        }
    }

    private func restoreKeyboardBacklight(ruleName: String) {
        guard !savedKeyboardBrightness.isEmpty else { return }
        if dryRun {
            logger.log("[\(ruleName)] [DRY-RUN] Would restore keyboard backlight.")
            savedKeyboardBrightness.removeAll()
            return
        }
        for (id, prev) in savedKeyboardBrightness {
            _ = KeyboardBacklight.setBrightness(prev, for: id)
        }
        logger.log("[\(ruleName)] Restored keyboard backlight (schedule ended).")
        savedKeyboardBrightness.removeAll()
    }

    @discardableResult
    private func closeWindows(pid: pid_t, name: String, ruleName: String) -> Bool {
        let (count, fellBackToHide) = runWindowAppleScript(pid: pid, name: name, ruleName: ruleName) { target in
            """
            tell \(target)
                set winCount to count of windows
                if winCount > 0 then
                    close every window
                end if
                return winCount
            end tell
            """
        }
        if let count = count, count > 0 {
            logger.log("[\(ruleName)] Closed \(count) window(s) of \(name) (pid=\(pid)).")
            return true
        }
        return fellBackToHide
    }

    @discardableResult
    private func minimizeWindows(pid: pid_t, name: String, ruleName: String) -> Bool {
        if let minimizedCount = minimizeWindowsViaAX(pid: pid) {
            if minimizedCount > 0 {
                logger.log("[\(ruleName)] Minimized \(minimizedCount) window(s) of \(name) (pid=\(pid)) via Accessibility.")
                return true
            }
            return false
        }

        let (count, fellBackToHide) = runWindowAppleScript(pid: pid, name: name, ruleName: ruleName) { target in
            """
            tell \(target)
                set minCount to 0
                repeat with w in windows
                    if miniaturized of w is false then
                        set miniaturized of w to true
                        set minCount to minCount + 1
                    end if
                end repeat
                return minCount
            end tell
            """
        }
        if let count = count, count > 0 {
            logger.log("[\(ruleName)] Minimized \(count) window(s) of \(name) (pid=\(pid)).")
            return true
        }
        return fellBackToHide
    }

    /// Minimizes all unminimized windows of `pid` using the macOS Accessibility API (works for Electron and native apps).
    /// Returns nil if Accessibility permission is not granted or windows could not be queried.
    private func minimizeWindowsViaAX(pid: pid_t) -> Int? {
        guard AXIsProcessTrusted() else { return nil }
        let appElement = AXUIElementCreateApplication(pid)
        var windowsValue: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsValue)
        guard err == .success, let windows = windowsValue as? [AXUIElement] else {
            return nil
        }

        var minimizedCount = 0
        for window in windows {
            var isMinimizedRef: CFTypeRef?
            let getErr = AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &isMinimizedRef)
            if getErr == .success, let isMin = isMinimizedRef as? Bool, isMin {
                continue
            }
            let setErr = AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            if setErr == .success {
                minimizedCount += 1
            }
        }
        return minimizedCount
    }

    private func runWindowAppleScript(pid: pid_t, name: String, ruleName: String, buildScript: (String) -> String) -> (Int?, Bool) {
        if appleScriptUnsupportedPids.contains(pid) {
            let hid = hideProcess(pid: pid, name: name)
            return (nil, hid)
        }

        let app = NSRunningApplication(processIdentifier: pid)
            ?? NSWorkspace.shared.runningApplications.first { $0.processIdentifier == pid }
        let targetExpr: String
        if let bundleId = app?.bundleIdentifier, !bundleId.isEmpty {
            let escaped = bundleId.replacingOccurrences(of: "\"", with: "\\\"")
            targetExpr = "application id \"\(escaped)\""
        } else {
            let appName = (app?.localizedName ?? name).replacingOccurrences(of: "\"", with: "\\\"")
            targetExpr = "application \"\(appName)\""
        }

        let source = """
        with timeout of 2 seconds
        \(buildScript(targetExpr))
        end timeout
        """
        guard let script = NSAppleScript(source: source) else {
            logger.log("[\(ruleName)] Failed to initialize AppleScript for \(name) (pid=\(pid)); falling back to hide.")
            let hid = hideProcess(pid: pid, name: name)
            return (nil, hid)
        }

        var errorInfo: NSDictionary?
        let result = script.executeAndReturnError(&errorInfo)
        if let errorInfo = errorInfo {
            let errNum = errorInfo[NSAppleScript.errorNumber] as? Int ?? 0
            let errMsg = errorInfo[NSAppleScript.errorMessage] as? String ?? "unknown error"
            if errNum == -1708 || errNum == -1743 {
                appleScriptUnsupportedPids.insert(pid)
            }
            let fallbackKey = "\(ruleName):\(pid):\(errNum)"
            if !loggedScriptFallback.contains(fallbackKey) {
                loggedScriptFallback.insert(fallbackKey)
                if errNum == -1743 {
                    logger.log("[\(ruleName)] Automation permission denied for \(name) (-1743). Grant access in System Settings > Privacy & Security > Automation. Falling back to hide.")
                } else if errNum == -1708 {
                    logger.log("[\(ruleName)] \(name) (pid=\(pid)) does not support AppleScript window commands (-1708). Grant Accessibility permission to ~/.local/bin/with-intent in System Settings > Privacy & Security > Accessibility to minimize Electron/non-scriptable apps. Falling back to hide.")
                } else {
                    logger.log("[\(ruleName)] AppleScript error for \(name) (pid=\(pid), code=\(errNum)): \(errMsg). Falling back to hide.")
                }
            }
            let hid = hideProcess(pid: pid, name: name)
            return (nil, hid)
        }
        return (Int(result.int32Value), false)
    }

    @discardableResult
    private func hideProcess(pid: pid_t, name: String) -> Bool {
        let app = NSRunningApplication(processIdentifier: pid)
            ?? NSWorkspace.shared.runningApplications.first { $0.processIdentifier == pid }
        guard let app = app else { return false }
        guard !app.isHidden else { return false }

        let ok = app.hide()
        if ok {
            loggedHideFailures.remove(pid)
            logger.log("Hid \(name) (pid=\(pid), success=true).")
        } else if !loggedHideFailures.contains(pid) {
            loggedHideFailures.insert(pid)
            logger.log("Hid \(name) (pid=\(pid), success=false).")
        }
        return ok
    }

    private func terminateProcess(pid: pid_t, name: String) {
        if let app = NSRunningApplication(processIdentifier: pid) {
            let ok = app.forceTerminate()
            logger.log("Force-terminated \(name) via NSRunningApplication (pid=\(pid), success=\(ok)).")
            if ok { return }
        }
        let rc = Darwin.kill(pid, SIGTERM)
        if rc == 0 {
            logger.log("Sent SIGTERM to \(name) (pid=\(pid)).")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if Darwin.kill(pid, 0) == 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                    self.logger.log("Sent SIGKILL to \(name) (pid=\(pid)).")
                }
            }
        } else {
            logger.log("Failed to terminate \(name) (pid=\(pid), errno=\(errno)).")
        }
    }

    public func startDaemon() {
        stopDaemon()
        logger.log("With Intent daemon started (pid=\(getpid()), dryRun=\(dryRun)).")

        let nc = NSWorkspace.shared.notificationCenter
        let trigger: (Notification) -> Void = { [weak self] _ in
            guard let self = self else { return }
            let nextInterval = self.evaluateOnce()
            self.rescheduleTimer(interval: nextInterval)
        }

        observers = [
            nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main, using: trigger),
            nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main, using: trigger),
            nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main, using: trigger)
        ]

        let initialInterval = evaluateOnce()
        rescheduleTimer(interval: initialInterval)
    }

    public func stopDaemon() {
        timer?.cancel()
        timer = nil
        currentInterval = 0
        let nc = NSWorkspace.shared.notificationCenter
        for obs in observers {
            nc.removeObserver(obs)
        }
        observers.removeAll()
    }

    private func rescheduleTimer(interval: Double) {
        let clamped = max(0.25, interval)
        if abs(clamped - currentInterval) < 0.05, timer != nil {
            return
        }
        currentInterval = clamped
        timer?.cancel()

        let newTimer = DispatchSource.makeTimerSource(queue: .main)
        newTimer.schedule(deadline: .now() + clamped, repeating: clamped, leeway: .milliseconds(100))
        newTimer.setEventHandler { [weak self] in
            guard let self = self else { return }
            let next = self.evaluateOnce()
            self.rescheduleTimer(interval: next)
        }
        newTimer.resume()
        self.timer = newTimer
    }
}

private enum DisplayColorFilter {
    /// kMADisplayFilterCategoryColor = 1 in MediaAccessibility.framework
    private static let categoryColor: Int32 = 1

    private typealias GetEnabledFn = @convention(c) (Int32) -> DarwinBoolean
    private typealias SetEnabledFn = @convention(c) (Int32, DarwinBoolean) -> Void

    private static let handle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/Frameworks/MediaAccessibility.framework/MediaAccessibility", RTLD_LAZY)
    }()

    private static let getEnabledFn: GetEnabledFn? = {
        guard let h = handle, let sym = dlsym(h, "MADisplayFilterPrefGetCategoryEnabled") else { return nil }
        return unsafeBitCast(sym, to: GetEnabledFn.self)
    }()

    private static let setEnabledFn: SetEnabledFn? = {
        guard let h = handle, let sym = dlsym(h, "MADisplayFilterPrefSetCategoryEnabled") else { return nil }
        return unsafeBitCast(sym, to: SetEnabledFn.self)
    }()

    static func isEnabled() -> Bool? {
        guard let fn = getEnabledFn else { return nil }
        return fn(categoryColor).boolValue
    }

    @discardableResult
    static func setEnabled(_ enabled: Bool) -> Bool {
        guard let fn = setEnabledFn else { return false }
        fn(categoryColor, DarwinBoolean(enabled))
        return true
    }
}

private enum KeyboardBacklight {
    private typealias CopyIDsFn = @convention(c) (AnyObject, Selector) -> NSArray?
    private typealias GetBrightnessFn = @convention(c) (AnyObject, Selector, UInt64) -> Float
    private typealias SetBrightnessFn = @convention(c) (AnyObject, Selector, Float, UInt64) -> Bool

    private static let handle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY)
    }()

    private static let client: NSObject? = {
        _ = handle
        guard let cls = NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type else { return nil }
        return cls.init()
    }()

    private static let copyIDsSel = NSSelectorFromString("copyKeyboardBacklightIDs")
    private static let getBrightnessSel = NSSelectorFromString("brightnessForKeyboard:")
    private static let setBrightnessSel = NSSelectorFromString("setBrightness:forKeyboard:")

    static func keyboardIDs() -> [UInt64] {
        guard let client = client, client.responds(to: copyIDsSel) else { return [] }
        let fn = unsafeBitCast(client.method(for: copyIDsSel), to: CopyIDsFn.self)
        guard let arr = fn(client, copyIDsSel) as? [NSNumber] else { return [] }
        return arr.map(\.uint64Value)
    }

    static func brightness(for id: UInt64) -> Float? {
        guard let client = client, client.responds(to: getBrightnessSel) else { return nil }
        let fn = unsafeBitCast(client.method(for: getBrightnessSel), to: GetBrightnessFn.self)
        return fn(client, getBrightnessSel, id)
    }

    @discardableResult
    static func setBrightness(_ value: Float, for id: UInt64) -> Bool {
        guard let client = client, client.responds(to: setBrightnessSel) else { return false }
        let fn = unsafeBitCast(client.method(for: setBrightnessSel), to: SetBrightnessFn.self)
        return fn(client, setBrightnessSel, value, id)
    }
}
