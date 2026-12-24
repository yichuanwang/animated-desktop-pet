import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var engine: PetEngine!
    private lazy var hotKeyRecorder = HotKeyRecorderWindowController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        engine = PetEngine()
        engine.menuProvider = self

        // Restore saved preferences (seamlessly migrating legacy `ZhumiPetSkin` -> `ZhumiPetPackID`)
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
        if let savedPack = defaults.string(forKey: "ZhumiPetPackID") ?? defaults.string(forKey: "ZhumiPetSkin") {
            engine.selectPetPack(id: savedPack, announce: false)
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
        updateStatusBarAppearance()
        rebuildStatusMenu()
    }

    private func updateStatusBarAppearance() {
        guard let button = statusItem?.button else { return }
        let ui = engine.currentPack.manifest.ui
        if let sym = NSImage(systemSymbolName: ui.statusBarSymbol, accessibilityDescription: engine.currentPack.manifest.shortName) {
            sym.isTemplate = true
            button.image = sym
            button.title = ""
        } else {
            button.image = nil
            button.title = ui.statusBarEmoji
        }
        button.toolTip = "\(engine.currentPack.manifest.shortName)桌宠"
        button.appearsDisabled = engine.isHidden
    }

    private func rebuildStatusMenu() {
        updateStatusBarAppearance()
        statusItem.menu = buildActionMenu()
    }

    func buildActionMenu() -> NSMenu {
        let menu = NSMenu()
        let manifest = engine.currentPack.manifest
        let actions = manifest.ui.actions
        let caps = manifest.capabilities

        let toggleTitle = engine.isHidden ? "\(manifest.ui.statusBarEmoji) 唤出" : "🙈 隐藏"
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

        let speakItem = NSMenuItem(title: actions.speak, action: #selector(speakVoice), keyEquivalent: "t")
        speakItem.target = self
        menu.addItem(speakItem)

        if caps.windowPerch {
            let perchItem = NSMenuItem(title: actions.perch, action: #selector(perchOnFrontWindow), keyEquivalent: "p")
            perchItem.target = self
            menu.addItem(perchItem)
        }

        let walkItem = NSMenuItem(title: actions.walk, action: #selector(walkAround), keyEquivalent: "w")
        walkItem.target = self
        menu.addItem(walkItem)

        let runItem = NSMenuItem(title: actions.run, action: #selector(runZoomies), keyEquivalent: "r")
        runItem.target = self
        menu.addItem(runItem)

        let napItem = NSMenuItem(title: actions.nap, action: #selector(takeNap), keyEquivalent: "s")
        napItem.target = self
        menu.addItem(napItem)

        if caps.groom {
            let groomItem = NSMenuItem(title: actions.groom, action: #selector(groomNow), keyEquivalent: "g")
            groomItem.target = self
            menu.addItem(groomItem)
        }

        if caps.belly {
            let bellyItem = NSMenuItem(title: actions.belly, action: #selector(bellyNow), keyEquivalent: "b")
            bellyItem.target = self
            menu.addItem(bellyItem)
        }

        if caps.tablet && ClipStore.shared.url(for: .ipad, packID: engine.currentPackID) != nil {
            let ipadItem = NSMenuItem(title: actions.tablet, action: #selector(watchTablet), keyEquivalent: "i")
            ipadItem.target = self
            menu.addItem(ipadItem)
        }

        let summonItem = NSMenuItem(title: "🎯 回到中央", action: #selector(summonCenter), keyEquivalent: "c")
        summonItem.target = self
        menu.addItem(summonItem)

        menu.addItem(.separator())

        // Dynamic Pet Pack switcher (all bundled + user drop-in packs!)
        let packMenu = NSMenu()
        for pack in PetPackStore.shared.packs {
            let item = NSMenuItem(title: pack.manifest.displayName, action: #selector(selectPetPack(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = pack.id
            item.state = (pack.id == engine.currentPackID) ? .on : .off
            packMenu.addItem(item)
        }
        packMenu.addItem(.separator())
        let nextPackItem = NSMenuItem(title: "🔀 切换下一只", action: #selector(cycleNextPack), keyEquivalent: "h")
        nextPackItem.target = self
        packMenu.addItem(nextPackItem)

        let openPacksItem = NSMenuItem(title: "📂 打开宠物包目录…", action: #selector(openUserPetsFolder), keyEquivalent: "")
        openPacksItem.target = self
        packMenu.addItem(openPacksItem)

        let reloadPacksItem = NSMenuItem(title: "🔄 重新加载宠物包", action: #selector(reloadPetPacks), keyEquivalent: "")
        reloadPacksItem.target = self
        packMenu.addItem(reloadPacksItem)

        let packRoot = NSMenuItem(title: "🐾 切换宠物（\(manifest.shortName)）", action: nil, keyEquivalent: "")
        packRoot.submenu = packMenu
        menu.addItem(packRoot)

        let ghostToggle = NSMenuItem(title: "鼠标穿透", action: #selector(toggleAlwaysClickThrough), keyEquivalent: "")
        ghostToggle.target = self
        ghostToggle.state = engine.alwaysClickThroughEnabled ? .on : .off
        ghostToggle.toolTip = "默认关闭（随时可直接点击、拎起、右键）；开启后鼠标靠近即半透明穿透，按住 ⌥ Option 仍可拎起/右键"
        menu.addItem(ghostToggle)

        if caps.windowPerch {
            let windowToggle = NSMenuItem(title: "跳上窗口", action: #selector(toggleWindowPerching), keyEquivalent: "")
            windowToggle.target = self
            windowToggle.state = engine.allowWindowPerching ? .on : .off
            menu.addItem(windowToggle)
        }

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

    @objc private func speakVoice() {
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

    @objc private func summonCenter() {
        engine.summonToScreenCenter()
        rebuildStatusMenu()
    }

    func syncPackPreference() {
        UserDefaults.standard.set(engine.currentPackID, forKey: "ZhumiPetPackID")
        rebuildStatusMenu()
    }

    @objc private func selectPetPack(_ sender: NSMenuItem) {
        guard let packID = sender.representedObject as? String else { return }
        engine.selectPetPack(id: packID, announce: true)
        syncPackPreference()
    }

    @objc private func cycleNextPack() {
        engine.cycleToNextPetPack()
        syncPackPreference()
    }

    @objc private func openUserPetsFolder() {
        let dir = PetPackStore.shared.userPetsDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    @objc private func reloadPetPacks() {
        engine.reloadPetPacks()
        syncPackPreference()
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
