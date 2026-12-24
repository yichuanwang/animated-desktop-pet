import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var engine: PetEngine!
    private lazy var hotKeyRecorder = HotKeyRecorderWindowController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        engine = PetEngine()
        engine.menuProvider = self

        // Restore saved preferences
        let defaults = UserDefaults.standard
        if let savedSize = defaults.string(forKey: "ZhumiPetSize"),
           let preset = PetSizePreset(rawValue: savedSize) {
            engine.sizePreset = preset
        }
        if defaults.object(forKey: "ZhumiAlwaysClickThrough") != nil {
            engine.alwaysClickThroughEnabled = defaults.bool(forKey: "ZhumiAlwaysClickThrough")
        }
        if defaults.object(forKey: "ZhumiAllowWindowPerching") != nil {
            engine.allowWindowPerching = defaults.bool(forKey: "ZhumiAllowWindowPerching")
        }
        if let savedSkin = defaults.string(forKey: "ZhumiPetSkin"),
           let skin = PetSkin(rawValue: savedSkin) {
            engine.currentSkin = skin
        }
        // Chase-cursor entry is hidden for now; ensure stale saved state stays off.
        engine.chaseCursorEnabled = false

        setupStatusBar()
        setupGlobalHotKey()
        engine.start()
    }

    private func setupGlobalHotKey() {
        GlobalHotKeyManager.shared.onToggleTriggered = { [weak self] in
            self?.togglePetVisibility()
        }
        GlobalHotKeyManager.shared.onShortcutChanged = { [weak self] _ in
            self?.rebuildStatusMenu()
        }
    }

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            if let sym = NSImage(systemSymbolName: "cat.fill", accessibilityDescription: "猪咪") {
                sym.isTemplate = true
                button.image = sym
            } else {
                button.title = "🐱"
            }
            button.toolTip = "猪咪桌宠"
        }
        rebuildStatusMenu()
    }

    private func rebuildStatusMenu() {
        statusItem.menu = buildActionMenu()
        statusItem.button?.appearsDisabled = engine.isHidden
    }

    func buildActionMenu() -> NSMenu {
        let menu = NSMenu()

        let toggleTitle = engine.isHidden ? "🐱 唤出" : "🙈 隐藏"
        let shortcut = GlobalHotKeyManager.shared.currentShortcut
        let toggleItem = NSMenuItem(
            title: toggleTitle,
            action: #selector(togglePetVisibility),
            keyEquivalent: shortcut?.menuKeyEquivalent ?? ""
        )
        if let shortcut, !shortcut.menuKeyEquivalent.isEmpty {
            toggleItem.keyEquivalentModifierMask = shortcut.modifierFlags
        }
        toggleItem.target = self
        menu.addItem(toggleItem)

        menu.addItem(.separator())

        let speakItem = NSMenuItem(title: "🗣️ 喵一声", action: #selector(speakMeow), keyEquivalent: "t")
        speakItem.target = self
        menu.addItem(speakItem)

        let perchItem = NSMenuItem(title: "🪟 趴窗口", action: #selector(perchOnFrontWindow), keyEquivalent: "p")
        perchItem.target = self
        menu.addItem(perchItem)

        let walkItem = NSMenuItem(title: "🐾 散步", action: #selector(walkAround), keyEquivalent: "w")
        walkItem.target = self
        menu.addItem(walkItem)

        let runItem = NSMenuItem(title: "💨 跑酷", action: #selector(runZoomies), keyEquivalent: "r")
        runItem.target = self
        menu.addItem(runItem)

        let napItem = NSMenuItem(title: "😴 打盹", action: #selector(takeNap), keyEquivalent: "s")
        napItem.target = self
        menu.addItem(napItem)

        let groomItem = NSMenuItem(title: "🛁 理毛", action: #selector(groomNow), keyEquivalent: "g")
        groomItem.target = self
        menu.addItem(groomItem)

        let bellyItem = NSMenuItem(title: "💗 翻肚皮", action: #selector(bellyNow), keyEquivalent: "b")
        bellyItem.target = self
        menu.addItem(bellyItem)

        let ipadItem = NSMenuItem(title: "📱 刷平板", action: #selector(watchTablet), keyEquivalent: "i")
        ipadItem.target = self
        menu.addItem(ipadItem)

        let pigItem = NSMenuItem(title: "🐷 小猪头套", action: #selector(togglePigHat), keyEquivalent: "h")
        pigItem.target = self
        pigItem.state = engine.isWearingPigHat ? .on : .off
        menu.addItem(pigItem)

        let summonItem = NSMenuItem(title: "🎯 回到中央", action: #selector(summonCenter), keyEquivalent: "c")
        summonItem.target = self
        menu.addItem(summonItem)

        menu.addItem(.separator())

        let ghostToggle = NSMenuItem(title: "鼠标穿透", action: #selector(toggleAlwaysClickThrough), keyEquivalent: "")
        ghostToggle.target = self
        ghostToggle.state = engine.alwaysClickThroughEnabled ? .on : .off
        ghostToggle.toolTip = "默认关闭（随时可直接点击、拎起、右键）；开启后鼠标靠近即半透明穿透，按住 ⌥ Option 仍可拎起/右键"
        menu.addItem(ghostToggle)

        let windowToggle = NSMenuItem(title: "跳上窗口", action: #selector(toggleWindowPerching), keyEquivalent: "")
        windowToggle.target = self
        windowToggle.state = engine.allowWindowPerching ? .on : .off
        menu.addItem(windowToggle)

        // Size submenu
        let sizeMenu = NSMenu()
        for preset in PetSizePreset.allCases {
            let item = NSMenuItem(title: preset.displayTitle, action: #selector(selectSize(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.rawValue
            item.state = engine.sizePreset == preset ? .on : .off
            sizeMenu.addItem(item)
        }
        let sizeRoot = NSMenuItem(title: "体型大小", action: nil, keyEquivalent: "")
        sizeRoot.submenu = sizeMenu
        menu.addItem(sizeRoot)

        let shortcutHint = shortcut?.displayString ?? "未设置"
        let hotKeyItem = NSMenuItem(
            title: "快捷键…",
            action: #selector(openHotKeySettings),
            keyEquivalent: ""
        )
        hotKeyItem.target = self
        hotKeyItem.toolTip = "设置全局唤出/隐藏快捷键（当前：\(shortcutHint)）"
        menu.addItem(hotKeyItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    @objc private func togglePetVisibility() {
        engine.toggleVisibility()
        rebuildStatusMenu()
    }

    @objc private func openHotKeySettings() {
        hotKeyRecorder.present()
    }

    @objc private func speakMeow() {
        engine.speakMeowNow()
        rebuildStatusMenu()
    }

    @objc private func perchOnFrontWindow() {
        engine.perchOnFrontmostWindow()
        rebuildStatusMenu()
    }

    @objc private func walkAround() {
        engine.triggerPlayfulWalk()
        rebuildStatusMenu()
    }

    @objc private func runZoomies() {
        engine.triggerZoomiesRun()
        rebuildStatusMenu()
    }

    @objc private func toggleChaseCursor() {
        engine.chaseCursorEnabled.toggle()
        UserDefaults.standard.set(engine.chaseCursorEnabled, forKey: "ZhumiChaseCursor")
        rebuildStatusMenu()
    }

    @objc private func takeNap() {
        engine.napNow()
        rebuildStatusMenu()
    }

    @objc private func groomNow() {
        engine.groomNow()
        rebuildStatusMenu()
    }

    @objc private func bellyNow() {
        engine.bellyKneadNow()
        rebuildStatusMenu()
    }

    @objc private func watchTablet() {
        engine.watchTabletNow()
        rebuildStatusMenu()
    }

    func syncSkinPreference() {
        UserDefaults.standard.set(engine.currentSkin.rawValue, forKey: "ZhumiPetSkin")
        rebuildStatusMenu()
    }

    @objc private func togglePigHat() {
        engine.togglePigHat()
        syncSkinPreference()
    }

    @objc private func summonCenter() {
        engine.summonToScreenCenter()
        rebuildStatusMenu()
    }

    @objc private func toggleAlwaysClickThrough() {
        engine.alwaysClickThroughEnabled.toggle()
        UserDefaults.standard.set(engine.alwaysClickThroughEnabled, forKey: "ZhumiAlwaysClickThrough")
        rebuildStatusMenu()
    }

    @objc private func toggleWindowPerching() {
        engine.allowWindowPerching.toggle()
        UserDefaults.standard.set(engine.allowWindowPerching, forKey: "ZhumiAllowWindowPerching")
        rebuildStatusMenu()
    }

    @objc private func selectSize(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let preset = PetSizePreset(rawValue: raw) else { return }
        engine.sizePreset = preset
        UserDefaults.standard.set(preset.rawValue, forKey: "ZhumiPetSize")
        rebuildStatusMenu()
    }

    @objc private func quitApp() {
        engine.stop()
        NSApplication.shared.terminate(nil)
    }
}
