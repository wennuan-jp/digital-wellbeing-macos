#!/usr/bin/env swift

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation

// MARK: - Configuration

struct Config {
    var matchKeywords: [String] = ["mount", "blade", "warband", "bannerlord"]
    var matchAnyWindow: Bool = false
    var intervalMs: Int = 80
    var holdMs: Int = 12
    var debug: Bool = false
}

func parseArgs() -> Config {
    var config = Config()
    var customMatches: [String] = []
    let args = Array(CommandLine.arguments.dropFirst())
    var i = 0

    while i < args.count {
        switch args[i] {
        case "--match", "-m":
            if i + 1 < args.count {
                customMatches.append(args[i + 1].lowercased())
                i += 1
            }
        case "--any", "-a":
            config.matchAnyWindow = true
        case "--interval", "-i":
            if i + 1 < args.count, let val = Int(args[i + 1]), val >= 20 {
                config.intervalMs = val
                i += 1
            }
        case "--hold":
            if i + 1 < args.count, let val = Int(args[i + 1]), val >= 5 {
                config.holdMs = val
                i += 1
            }
        case "--debug", "-d":
            config.debug = true
        case "--help", "-h":
            print("""
            Mount & Blade Cheat Auto-Presser (macOS)

            Usage:
              swift scripts/mb_cheat.swift [options]

            How it works:
              1. Focus the Mount & Blade game window.
              2. Press Cmd + Ctrl + <key> (e.g. Cmd + Ctrl + X) to start.
              3. Release Cmd + Ctrl + <key>: the script repeatedly presses Ctrl + <key>.
              4. Click any mouse button or press any key (or switch windows) to stop.

            Options:
              -m, --match <text>    Window/app name substring to match (repeatable).
                                    Default: mount, blade, warband, bannerlord
              -a, --any             Allow triggering in any focused window.
              -i, --interval <ms>   Delay between presses in ms (default: 80, min: 20).
                  --hold <ms>       Key hold duration in ms (default: 12, min: 5).
              -d, --debug           Print focused window/app info on trigger attempts.
              -h, --help            Show this help message.
            """)
            exit(0)
        default:
            fputs("Unknown argument: \(args[i]) (use --help for usage)\n", stderr)
            exit(1)
        }
        i += 1
    }

    if !customMatches.isEmpty {
        config.matchKeywords = customMatches
    }
    return config
}

// MARK: - Window Focus Detection

struct FocusedWindowInfo {
    let appName: String
    let bundleId: String
    let windowTitle: String
}

func getFocusedWindowInfo() -> FocusedWindowInfo {
    guard let app = NSWorkspace.shared.frontmostApplication else {
        return FocusedWindowInfo(appName: "", bundleId: "", windowTitle: "")
    }

    let appName = app.localizedName ?? ""
    let bundleId = app.bundleIdentifier ?? ""
    let pid = app.processIdentifier
    var windowTitle = ""

    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    if let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] {
        for window in windowList {
            guard let ownerPID = window[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID == pid,
                  let layer = window[kCGWindowLayer as String] as? Int,
                  layer == 0 else {
                continue
            }
            if let title = window[kCGWindowName as String] as? String, !title.isEmpty {
                windowTitle = title
                break
            }
        }
    }

    return FocusedWindowInfo(appName: appName, bundleId: bundleId, windowTitle: windowTitle)
}

func isTargetWindowFocused(config: Config) -> (Bool, FocusedWindowInfo) {
    let info = getFocusedWindowInfo()
    if config.matchAnyWindow {
        return (true, info)
    }

    let haystack = "\(info.appName) \(info.bundleId) \(info.windowTitle)".lowercased()
    let matched = config.matchKeywords.contains { haystack.contains($0) }
    return (matched, info)
}

// MARK: - Key Name Helper

func keyName(for keyCode: CGKeyCode) -> String {
    let known: [CGKeyCode: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
        8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
        16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6",
        23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0",
        31: "O", 32: "U", 34: "I", 35: "P", 37: "L", 38: "J", 40: "K",
        45: "N", 46: "M", 49: "Space", 53: "Esc",
        96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8",
        101: "F9", 109: "F10", 103: "F11", 111: "F12",
        118: "F4", 120: "F2", 122: "F1",
    ]
    return known[keyCode] ?? "keyCode(\(keyCode))"
}

// MARK: - Auto-Presser Engine

final class CheatPresser: @unchecked Sendable {
    static let syntheticTag: Int64 = 0x4D42_4348_5431 // "MBCHT1"

    let config: Config
    private let lock = NSLock()
    private let workerQueue = DispatchQueue(label: "mb.cheat.worker", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var _isRunning = false
    private var _lockedKeyCode: CGKeyCode = 0
    private var _pressCount: Int = 0
    private var eventTap: CFMachPort?

    init(config: Config) {
        self.config = config
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isRunning
    }

    var lockedKeyCode: CGKeyCode {
        lock.lock()
        defer { lock.unlock() }
        return _lockedKeyCode
    }

    func start(keyCode: CGKeyCode) {
        lock.lock()
        if _isRunning {
            stopLocked(reason: nil)
        }
        _isRunning = true
        _lockedKeyCode = keyCode
        _pressCount = 0

        let timer = DispatchSource.makeTimerSource(queue: workerQueue)
        timer.schedule(
            deadline: .now() + .milliseconds(50),
            repeating: .milliseconds(config.intervalMs),
            leeway: .milliseconds(5)
        )
        timer.setEventHandler { [weak self] in
            self?.tick()
        }
        self.timer = timer
        lock.unlock()

        print("[START] Auto-pressing Ctrl + \(keyName(for: keyCode)) every \(config.intervalMs)ms (click mouse or press any key to stop)")
        fflush(stdout)
        timer.resume()
    }

    func stop(reason: String) {
        lock.lock()
        let wasRunning = _isRunning
        let count = _pressCount
        let key = _lockedKeyCode
        if wasRunning {
            stopLocked(reason: reason)
        }
        lock.unlock()

        if wasRunning {
            print("[STOP]  Stopped Ctrl + \(keyName(for: key)) after \(count) presses (\(reason))")
            fflush(stdout)
        }
    }

    private func stopLocked(reason: String?) {
        _isRunning = false
        timer?.cancel()
        timer = nil
    }

    private func tick() {
        lock.lock()
        guard _isRunning else {
            lock.unlock()
            return
        }
        let keyCode = _lockedKeyCode
        lock.unlock()

        // Wait until user releases the physical Command key from the Cmd+Ctrl+<key> trigger.
        let hidFlags = CGEventSource.flagsState(.hidSystemState)
        if hidFlags.contains(.maskCommand) {
            return
        }

        // Stop automatically if Mount & Blade lost focus.
        let (focused, _) = isTargetWindowFocused(config: config)
        if !focused {
            stop(reason: "target window lost focus")
            return
        }

        sendCtrlKeyCombo(keyCode: keyCode)

        lock.lock()
        if _isRunning {
            _pressCount += 1
        }
        lock.unlock()
    }

    private func sendCtrlKeyCombo(keyCode: CGKeyCode) {
        guard let source = CGEventSource(stateID: .privateState) else { return }
        let ctrlKeyCode: CGKeyCode = CGKeyCode(kVK_Control)

        let ctrlDown = CGEvent(keyboardEventSource: source, virtualKey: ctrlKeyCode, keyDown: true)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        let ctrlUp = CGEvent(keyboardEventSource: source, virtualKey: ctrlKeyCode, keyDown: false)

        for event in [ctrlDown, keyDown, keyUp, ctrlUp] {
            event?.setIntegerValueField(.eventSourceUserData, value: Self.syntheticTag)
        }

        ctrlDown?.type = .flagsChanged
        ctrlDown?.flags = .maskControl
        keyDown?.flags = .maskControl
        keyUp?.flags = .maskControl
        ctrlUp?.type = .flagsChanged
        ctrlUp?.flags = []

        ctrlDown?.post(tap: .cghidEventTap)
        keyDown?.post(tap: .cghidEventTap)
        usleep(useconds_t(config.holdMs * 1000))
        keyUp?.post(tap: .cghidEventTap)
        ctrlUp?.post(tap: .cghidEventTap)
    }

    func handleEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // Re-enable tap if macOS temporarily disabled it.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        // Ignore our own synthetic Ctrl+<key> events.
        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticTag {
            return Unmanaged.passUnretained(event)
        }

        // Stop on any physical mouse click while running.
        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown {
            if isRunning {
                stop(reason: "mouse click")
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown else {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
        let isAutoRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let flags = event.flags

        if isRunning {
            // Ignore key auto-repeat from holding the initial Cmd+Ctrl+<key> slightly long.
            if isAutoRepeat && keyCode == lockedKeyCode && flags.contains(.maskCommand) && flags.contains(.maskControl) {
                return nil
            }
            stop(reason: "key pressed: \(keyName(for: keyCode))")
            return Unmanaged.passUnretained(event)
        }

        // Not running: check for Cmd + Ctrl + <key> trigger.
        let hasCmdAndCtrl = flags.contains(.maskCommand) && flags.contains(.maskControl)
        if hasCmdAndCtrl && !isAutoRepeat {
            let (focused, info) = isTargetWindowFocused(config: config)
            if config.debug {
                print("[DEBUG] Trigger Cmd+Ctrl+\(keyName(for: keyCode)) | focused=\(focused) | app=\"\(info.appName)\" bundle=\"\(info.bundleId)\" title=\"\(info.windowTitle)\"")
                fflush(stdout)
            }
            if focused {
                start(keyCode: keyCode)
                return nil // Consume trigger hotkey so Cmd doesn't leak to the game.
            }
        }

        return Unmanaged.passUnretained(event)
    }

    func run() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [promptKey: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) {
            fputs("""
            [ERROR] Accessibility permission is required.
            Please enable your terminal app in:
              System Settings -> Privacy & Security -> Accessibility
            Then re-run this script.
            \n
            """, stderr)
            exit(1)
        }

        let eventMask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { proxy, type, event, userInfo in
                guard let userInfo else {
                    return Unmanaged.passUnretained(event)
                }
                let presser = Unmanaged<CheatPresser>.fromOpaque(userInfo).takeUnretainedValue()
                return presser.handleEvent(proxy: proxy, type: type, event: event)
            },
            userInfo: selfPtr
        ) else {
            fputs("[ERROR] Failed to create CGEventTap. Make sure Accessibility permission is granted.\n", stderr)
            exit(1)
        }

        self.eventTap = tap
        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        let matchDesc = config.matchAnyWindow ? "ANY window (--any)" : "[\(config.matchKeywords.joined(separator: ", "))]"
        print("Mount & Blade Cheat Auto-Presser ready.")
        print("  Target window match : \(matchDesc)")
        print("  Trigger hotkey      : Cmd + Ctrl + <key> (e.g. Cmd + Ctrl + X)")
        print("  Repeat interval     : \(config.intervalMs)ms")
        print("  Stop on             : any mouse click, any key press, or window focus change")
        print("Press Ctrl + C in this terminal to quit.")
        fflush(stdout)

        CFRunLoopRun()
    }
}

// MARK: - Main

let config = parseArgs()
let presser = CheatPresser(config: config)
presser.run()
