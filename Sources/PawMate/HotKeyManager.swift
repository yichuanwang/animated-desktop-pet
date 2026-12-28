import AppKit
import Carbon

/// Represents a persisted global keyboard shortcut using hardware Carbon virtual keyCode + Cocoa modifier flags.
struct HotKeyShortcut: Equatable {
    let keyCode: UInt32
    let modifierFlags: NSEvent.ModifierFlags

    /// Default global shortcut: ⌥⌘Z (Option + Command + Z)
    static let defaultToggle = HotKeyShortcut(
        keyCode: UInt32(kVK_ANSI_Z),
        modifierFlags: [.option, .command]
    )

    var carbonModifiers: UInt32 {
        var mask: UInt32 = 0
        if modifierFlags.contains(.command) { mask |= UInt32(cmdKey) }
        if modifierFlags.contains(.option)  { mask |= UInt32(optionKey) }
        if modifierFlags.contains(.control) { mask |= UInt32(controlKey) }
        if modifierFlags.contains(.shift)   { mask |= UInt32(shiftKey) }
        return mask
    }

    var displayString: String {
        var s = ""
        if modifierFlags.contains(.control) { s += "⌃" }
        if modifierFlags.contains(.option)  { s += "⌥" }
        if modifierFlags.contains(.shift)   { s += "⇧" }
        if modifierFlags.contains(.command) { s += "⌘" }
        s += Self.keyDisplayName(for: keyCode)
        return s
    }

    /// Key equivalent string suitable for display in NSMenuItem (best effort for printable keys).
    var menuKeyEquivalent: String {
        Self.menuKeyMap[keyCode] ?? ""
    }

    static func keyDisplayName(for keyCode: UInt32) -> String {
        if let name = keyNameMap[keyCode] { return name }
        return "Key\(keyCode)"
    }

    private static let keyNameMap: [UInt32: String] = [
        UInt32(kVK_ANSI_A): "A", UInt32(kVK_ANSI_B): "B", UInt32(kVK_ANSI_C): "C", UInt32(kVK_ANSI_D): "D",
        UInt32(kVK_ANSI_E): "E", UInt32(kVK_ANSI_F): "F", UInt32(kVK_ANSI_G): "G", UInt32(kVK_ANSI_H): "H",
        UInt32(kVK_ANSI_I): "I", UInt32(kVK_ANSI_J): "J", UInt32(kVK_ANSI_K): "K", UInt32(kVK_ANSI_L): "L",
        UInt32(kVK_ANSI_M): "M", UInt32(kVK_ANSI_N): "N", UInt32(kVK_ANSI_O): "O", UInt32(kVK_ANSI_P): "P",
        UInt32(kVK_ANSI_Q): "Q", UInt32(kVK_ANSI_R): "R", UInt32(kVK_ANSI_S): "S", UInt32(kVK_ANSI_T): "T",
        UInt32(kVK_ANSI_U): "U", UInt32(kVK_ANSI_V): "V", UInt32(kVK_ANSI_W): "W", UInt32(kVK_ANSI_X): "X",
        UInt32(kVK_ANSI_Y): "Y", UInt32(kVK_ANSI_Z): "Z",
        UInt32(kVK_ANSI_0): "0", UInt32(kVK_ANSI_1): "1", UInt32(kVK_ANSI_2): "2", UInt32(kVK_ANSI_3): "3",
        UInt32(kVK_ANSI_4): "4", UInt32(kVK_ANSI_5): "5", UInt32(kVK_ANSI_6): "6", UInt32(kVK_ANSI_7): "7",
        UInt32(kVK_ANSI_8): "8", UInt32(kVK_ANSI_9): "9",
        UInt32(kVK_Space): "Space", UInt32(kVK_Return): "↩", UInt32(kVK_Tab): "⇥",
        UInt32(kVK_Delete): "⌫", UInt32(kVK_ForwardDelete): "⌦",
        UInt32(kVK_LeftArrow): "←", UInt32(kVK_RightArrow): "→", UInt32(kVK_UpArrow): "↑", UInt32(kVK_DownArrow): "↓",
        UInt32(kVK_ANSI_Minus): "-", UInt32(kVK_ANSI_Equal): "=",
        UInt32(kVK_ANSI_LeftBracket): "[", UInt32(kVK_ANSI_RightBracket): "]",
        UInt32(kVK_ANSI_Semicolon): ";", UInt32(kVK_ANSI_Quote): "'",
        UInt32(kVK_ANSI_Comma): ",", UInt32(kVK_ANSI_Period): ".", UInt32(kVK_ANSI_Slash): "/",
        UInt32(kVK_ANSI_Backslash): "\\", UInt32(kVK_ANSI_Grave): "`",
        UInt32(kVK_F1): "F1", UInt32(kVK_F2): "F2", UInt32(kVK_F3): "F3", UInt32(kVK_F4): "F4",
        UInt32(kVK_F5): "F5", UInt32(kVK_F6): "F6", UInt32(kVK_F7): "F7", UInt32(kVK_F8): "F8",
        UInt32(kVK_F9): "F9", UInt32(kVK_F10): "F10", UInt32(kVK_F11): "F11", UInt32(kVK_F12): "F12"
    ]

    private static let menuKeyMap: [UInt32: String] = [
        UInt32(kVK_ANSI_A): "a", UInt32(kVK_ANSI_B): "b", UInt32(kVK_ANSI_C): "c", UInt32(kVK_ANSI_D): "d",
        UInt32(kVK_ANSI_E): "e", UInt32(kVK_ANSI_F): "f", UInt32(kVK_ANSI_G): "g", UInt32(kVK_ANSI_H): "h",
        UInt32(kVK_ANSI_I): "i", UInt32(kVK_ANSI_J): "j", UInt32(kVK_ANSI_K): "k", UInt32(kVK_ANSI_L): "l",
        UInt32(kVK_ANSI_M): "m", UInt32(kVK_ANSI_N): "n", UInt32(kVK_ANSI_O): "o", UInt32(kVK_ANSI_P): "p",
        UInt32(kVK_ANSI_Q): "q", UInt32(kVK_ANSI_R): "r", UInt32(kVK_ANSI_S): "s", UInt32(kVK_ANSI_T): "t",
        UInt32(kVK_ANSI_U): "u", UInt32(kVK_ANSI_V): "v", UInt32(kVK_ANSI_W): "w", UInt32(kVK_ANSI_X): "x",
        UInt32(kVK_ANSI_Y): "y", UInt32(kVK_ANSI_Z): "z",
        UInt32(kVK_ANSI_0): "0", UInt32(kVK_ANSI_1): "1", UInt32(kVK_ANSI_2): "2", UInt32(kVK_ANSI_3): "3",
        UInt32(kVK_ANSI_4): "4", UInt32(kVK_ANSI_5): "5", UInt32(kVK_ANSI_6): "6", UInt32(kVK_ANSI_7): "7",
        UInt32(kVK_ANSI_8): "8", UInt32(kVK_ANSI_9): "9",
        UInt32(kVK_Space): " ",
        UInt32(kVK_Return): "\r",
        UInt32(kVK_Tab): "\t",
        UInt32(kVK_Delete): "\u{08}",
        UInt32(kVK_ForwardDelete): String(UnicodeScalar(NSDeleteFunctionKey)!),
        UInt32(kVK_LeftArrow): String(UnicodeScalar(NSLeftArrowFunctionKey)!),
        UInt32(kVK_RightArrow): String(UnicodeScalar(NSRightArrowFunctionKey)!),
        UInt32(kVK_UpArrow): String(UnicodeScalar(NSUpArrowFunctionKey)!),
        UInt32(kVK_DownArrow): String(UnicodeScalar(NSDownArrowFunctionKey)!),
        UInt32(kVK_ANSI_Minus): "-", UInt32(kVK_ANSI_Equal): "=",
        UInt32(kVK_ANSI_LeftBracket): "[", UInt32(kVK_ANSI_RightBracket): "]",
        UInt32(kVK_ANSI_Semicolon): ";", UInt32(kVK_ANSI_Quote): "'",
        UInt32(kVK_ANSI_Comma): ",", UInt32(kVK_ANSI_Period): ".", UInt32(kVK_ANSI_Slash): "/",
        UInt32(kVK_ANSI_Backslash): "\\", UInt32(kVK_ANSI_Grave): "`",
        UInt32(kVK_F1): String(UnicodeScalar(NSF1FunctionKey)!),
        UInt32(kVK_F2): String(UnicodeScalar(NSF2FunctionKey)!),
        UInt32(kVK_F3): String(UnicodeScalar(NSF3FunctionKey)!),
        UInt32(kVK_F4): String(UnicodeScalar(NSF4FunctionKey)!),
        UInt32(kVK_F5): String(UnicodeScalar(NSF5FunctionKey)!),
        UInt32(kVK_F6): String(UnicodeScalar(NSF6FunctionKey)!),
        UInt32(kVK_F7): String(UnicodeScalar(NSF7FunctionKey)!),
        UInt32(kVK_F8): String(UnicodeScalar(NSF8FunctionKey)!),
        UInt32(kVK_F9): String(UnicodeScalar(NSF9FunctionKey)!),
        UInt32(kVK_F10): String(UnicodeScalar(NSF10FunctionKey)!),
        UInt32(kVK_F11): String(UnicodeScalar(NSF11FunctionKey)!),
        UInt32(kVK_F12): String(UnicodeScalar(NSF12FunctionKey)!)
    ]

    static func isFunctionKey(_ keyCode: UInt32) -> Bool {
        let fKeys: Set<UInt32> = [
            UInt32(kVK_F1), UInt32(kVK_F2), UInt32(kVK_F3), UInt32(kVK_F4),
            UInt32(kVK_F5), UInt32(kVK_F6), UInt32(kVK_F7), UInt32(kVK_F8),
            UInt32(kVK_F9), UInt32(kVK_F10), UInt32(kVK_F11), UInt32(kVK_F12)
        ]
        return fKeys.contains(keyCode)
    }
}

/// Zero-permission system-wide macOS global hotkey manager powered by Carbon `RegisterEventHotKey`.
final class GlobalHotKeyManager {
    static let shared = GlobalHotKeyManager()

    private let kKeyCode = "ZhumiToggleHotKeyCode"
    private let kModifiers = "ZhumiToggleHotKeyModifiers"
    private let kDisabled = "ZhumiToggleHotKeyDisabled"

    private let signature: OSType = 0x5A484D49 // 'ZHMI'
    private let toggleHotKeyID: UInt32 = 1

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRef: EventHotKeyRef?
    private var isTemporarilySuspended = false

    private(set) var currentShortcut: HotKeyShortcut?
    var onToggleTriggered: (() -> Void)?
    var onShortcutChanged: ((HotKeyShortcut?) -> Void)?

    private init() {
        installCarbonHandler()
        loadAndRegisterSavedShortcut()
    }

    deinit {
        unregisterCurrent()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
        }
    }

    private func installCarbonHandler() {
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData -> OSStatus in
                guard let userData, let eventRef else { return noErr }
                var hotKeyID = EventHotKeyID()
                let err = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard err == noErr else { return err }
                let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                if hotKeyID.signature == manager.signature && hotKeyID.id == manager.toggleHotKeyID {
                    DispatchQueue.main.async {
                        manager.onToggleTriggered?()
                    }
                }
                return noErr
            },
            1,
            &eventSpec,
            selfPtr,
            &eventHandlerRef
        )
        if status != noErr {
            NSLog("[PawMate] InstallEventHandler failed: \(status)")
        }
    }

    private func loadAndRegisterSavedShortcut() {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: kDisabled) {
            currentShortcut = nil
            return
        }
        if defaults.object(forKey: kKeyCode) != nil && defaults.object(forKey: kModifiers) != nil {
            let code = UInt32(defaults.integer(forKey: kKeyCode))
            let mods = NSEvent.ModifierFlags(rawValue: UInt(defaults.integer(forKey: kModifiers)))
                .intersection([.command, .option, .control, .shift])
            let saved = HotKeyShortcut(keyCode: code, modifierFlags: mods)
            _ = register(saved)
        } else {
            _ = register(.defaultToggle)
        }
    }

    @discardableResult
    func setShortcut(_ shortcut: HotKeyShortcut?) -> Bool {
        let defaults = UserDefaults.standard
        guard let shortcut else {
            unregisterCurrent()
            currentShortcut = nil
            defaults.set(true, forKey: kDisabled)
            defaults.removeObject(forKey: kKeyCode)
            defaults.removeObject(forKey: kModifiers)
            onShortcutChanged?(nil)
            return true
        }

        let ok = register(shortcut)
        if ok {
            defaults.set(false, forKey: kDisabled)
            defaults.set(Int(shortcut.keyCode), forKey: kKeyCode)
            defaults.set(Int(shortcut.modifierFlags.rawValue), forKey: kModifiers)
            onShortcutChanged?(shortcut)
        }
        return ok
    }

    /// Temporarily pause global registration while the user is recording a new shortcut.
    func setSuspended(_ suspended: Bool) {
        guard suspended != isTemporarilySuspended else { return }
        isTemporarilySuspended = suspended
        if suspended {
            unregisterCurrent()
        } else if let s = currentShortcut {
            _ = register(s)
        }
    }

    private func register(_ shortcut: HotKeyShortcut, restoringPreviousOnFailure: Bool = true) -> Bool {
        let previous = currentShortcut
        unregisterCurrent()
        let hkID = EventHotKeyID(signature: signature, id: toggleHotKeyID)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            shortcut.keyCode,
            shortcut.carbonModifiers,
            hkID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            hotKeyRef = ref
            currentShortcut = shortcut
            NSLog("[PawMate] Registered global toggle hotkey: \(shortcut.displayString)")
            return true
        }
        NSLog("[PawMate] RegisterEventHotKey failed (\(status)) for \(shortcut.displayString)")
        if restoringPreviousOnFailure, let previous, previous != shortcut, !isTemporarilySuspended {
            _ = register(previous, restoringPreviousOnFailure: false)
        }
        return false
    }

    private func unregisterCurrent() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
    }
}

// MARK: - Native Floating Shortcut Recorder Panel

final class HotKeyRecorderWindowController: NSWindowController, NSWindowDelegate {
    private let recorderField = RecorderPillView()
    private let statusLabel = NSTextField(labelWithString: "")
    private var localKeyMonitor: Any?
    private var isRecording = false

    init() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 224),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "设置萌爪桌宠唤出 / 隐藏快捷键"
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.center()
        super.init(window: panel)
        panel.delegate = self
        buildUI(in: panel)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func buildUI(in window: NSWindow) {
        let root = NSView(frame: window.contentLayoutRect)
        root.autoresizingMask = [.width, .height]
        window.contentView = root

        let titleLabel = NSTextField(labelWithString: "全局唤出 / 隐藏桌面宠物")
        titleLabel.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        titleLabel.frame = NSRect(x: 24, y: 174, width: 332, height: 22)
        root.addSubview(titleLabel)

        let subtitleLabel = NSTextField(labelWithString: "在任意应用或全屏窗口下均可一键呼出或隐藏桌面宠物")
        subtitleLabel.font = NSFont.systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.frame = NSRect(x: 24, y: 150, width: 332, height: 18)
        root.addSubview(subtitleLabel)

        recorderField.frame = NSRect(x: 24, y: 92, width: 332, height: 46)
        recorderField.onClick = { [weak self] in
            self?.toggleRecording()
        }
        root.addSubview(recorderField)

        statusLabel.font = NSFont.systemFont(ofSize: 11.5)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.alignment = .center
        statusLabel.frame = NSRect(x: 24, y: 66, width: 332, height: 18)
        root.addSubview(statusLabel)

        let resetBtn = NSButton(title: "恢复默认 ⌥⌘Z", target: self, action: #selector(resetDefault))
        resetBtn.bezelStyle = .rounded
        resetBtn.frame = NSRect(x: 22, y: 18, width: 132, height: 32)
        root.addSubview(resetBtn)

        let clearBtn = NSButton(title: "清除", target: self, action: #selector(clearShortcut))
        clearBtn.bezelStyle = .rounded
        clearBtn.frame = NSRect(x: 162, y: 18, width: 70, height: 32)
        root.addSubview(clearBtn)

        let doneBtn = NSButton(title: "完成", target: self, action: #selector(closePanel))
        doneBtn.bezelStyle = .rounded
        doneBtn.keyEquivalent = "\r"
        doneBtn.frame = NSRect(x: 282, y: 18, width: 76, height: 32)
        root.addSubview(doneBtn)

        refreshDisplay()
    }

    func present() {
        refreshDisplay()
        window?.center()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        beginRecording()
    }

    private func refreshDisplay(hint: String? = nil) {
        if isRecording {
            recorderField.setDisplay(text: "请按下新的组合快捷键…", recording: true)
            statusLabel.textColor = .systemBlue
            statusLabel.stringValue = hint ?? "需包含 ⌘ / ⌥ / ⌃ 修饰键（或 F1–F12），按 Esc 取消"
        } else {
            let currentText = GlobalHotKeyManager.shared.currentShortcut?.displayString ?? "未设置（点击录制）"
            recorderField.setDisplay(text: currentText, recording: false)
            statusLabel.textColor = .secondaryLabelColor
            statusLabel.stringValue = hint ?? "点击上方快捷键框即可重新录制"
        }
    }

    private func toggleRecording() {
        if isRecording {
            endRecording()
        } else {
            beginRecording()
        }
    }

    private func beginRecording() {
        guard !isRecording else { return }
        isRecording = true
        GlobalHotKeyManager.shared.setSuspended(true)
        refreshDisplay()

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isRecording else { return event }
            self.handleRecordedKeyEvent(event)
            return nil
        }
    }

    private func endRecording(hint: String? = nil) {
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
        isRecording = false
        GlobalHotKeyManager.shared.setSuspended(false)
        refreshDisplay(hint: hint)
    }

    private func handleRecordedKeyEvent(_ event: NSEvent) {
        let code = UInt32(event.keyCode)
        // Esc cancels recording cleanly
        if code == UInt32(kVK_Escape) {
            endRecording(hint: "已取消录制")
            return
        }

        // Ignore bare modifier presses
        let modifierOnlyCodes: Set<UInt32> = [
            UInt32(kVK_Command), UInt32(kVK_RightCommand),
            UInt32(kVK_Shift), UInt32(kVK_RightShift),
            UInt32(kVK_Option), UInt32(kVK_RightOption),
            UInt32(kVK_Control), UInt32(kVK_RightControl),
            UInt32(kVK_CapsLock), UInt32(kVK_Function)
        ]
        if modifierOnlyCodes.contains(code) { return }

        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let hasPrimaryMod = mods.contains(.command) || mods.contains(.option) || mods.contains(.control)
        guard hasPrimaryMod || HotKeyShortcut.isFunctionKey(code) else {
            refreshDisplay(hint: "请至少配合 ⌘、⌥ 或 ⌃（或单独使用 F1–F12）")
            NSSound.beep()
            return
        }

        let candidate = HotKeyShortcut(keyCode: code, modifierFlags: mods)
        endRecording()
        if GlobalHotKeyManager.shared.setShortcut(candidate) {
            refreshDisplay(hint: "已生效：\(candidate.displayString)")
        } else {
            refreshDisplay(hint: "该快捷键已被系统占用，请换一个组合")
            NSSound.beep()
        }
    }

    @objc private func resetDefault() {
        endRecording()
        if GlobalHotKeyManager.shared.setShortcut(.defaultToggle) {
            refreshDisplay(hint: "已恢复默认快捷键 ⌥⌘Z")
        }
    }

    @objc private func clearShortcut() {
        endRecording()
        GlobalHotKeyManager.shared.setShortcut(nil)
        refreshDisplay(hint: "已关闭全局快捷键")
    }

    @objc private func closePanel() {
        endRecording()
        window?.orderOut(nil)
    }

    func windowWillClose(_ notification: Notification) {
        endRecording()
    }
}

private final class RecorderPillView: NSView {
    var onClick: (() -> Void)?
    private let label = NSTextField(labelWithString: "")
    private var recording = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1.5

        label.alignment = .center
        label.font = NSFont.monospacedSystemFont(ofSize: 16, weight: .semibold)
        label.autoresizingMask = [.width, .minYMargin, .maxYMargin]
        addSubview(label)
        updateStyle()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        label.frame = NSRect(x: 12, y: (bounds.height - 24) * 0.5, width: bounds.width - 24, height: 24)
    }

    func setDisplay(text: String, recording: Bool) {
        self.recording = recording
        label.stringValue = text
        updateStyle()
    }

    private func updateStyle() {
        if recording {
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
            layer?.borderColor = NSColor.controlAccentColor.cgColor
            label.textColor = .controlAccentColor
        } else {
            layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
            label.textColor = .labelColor
        }
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }
}
