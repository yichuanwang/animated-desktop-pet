import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var engine: PetEngine?
    private var visitCoordinator: VisitCoordinator!
    private var isGuestOnlyMode: Bool = false
    private var hostSizePreset: PetSizePreset = .medium
    private var hostAlwaysClickThrough: Bool = false
    private var hostAllowWindowPerching: Bool = true
    private lazy var hotKeyRecorder = HotKeyRecorderWindowController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let plistGuest = (Bundle.main.object(forInfoDictionaryKey: "PawMateGuestOnlyMode") as? Bool)
            ?? (Bundle.main.object(forInfoDictionaryKey: "ZhumiGuestOnlyMode") as? Bool)
            ?? false
        isGuestOnlyMode = plistGuest || CommandLine.arguments.contains("--guest-only")

        // Restore shared display preferences (with seamless one-time fallback from legacy ZhumiPet bundle ID)
        let defaults = UserDefaults.standard
        let legacyDefaults = UserDefaults(suiteName: "com.personal.ZhumiPet")
        if let savedSize = defaults.string(forKey: "ZhumiPetSize") ?? legacyDefaults?.string(forKey: "ZhumiPetSize"),
           let preset = PetSizePreset(rawValue: savedSize) {
            hostSizePreset = preset
        }
        if defaults.object(forKey: "ZhumiAlwaysClickThrough") != nil {
            hostAlwaysClickThrough = defaults.bool(forKey: "ZhumiAlwaysClickThrough")
        }
        if defaults.object(forKey: "ZhumiAllowWindowPerching") != nil {
            hostAllowWindowPerching = defaults.bool(forKey: "ZhumiAllowWindowPerching")
        }

        if !isGuestOnlyMode {
            let resident = PetEngine()
            resident.menuProvider = self
            resident.sizePreset = hostSizePreset
            resident.alwaysClickThroughEnabled = hostAlwaysClickThrough
            resident.allowWindowPerching = hostAllowWindowPerching
            if let savedPack = defaults.string(forKey: "ZhumiPetPackID")
                ?? defaults.string(forKey: "ZhumiPetSkin")
                ?? legacyDefaults?.string(forKey: "ZhumiPetPackID") {
                resident.selectPetPack(id: savedPack, announce: false)
            }
            // Chase-cursor entry is hidden for now; ensure stale saved state stays off.
            resident.chaseCursorEnabled = false
            engine = resident
        }

        visitCoordinator = VisitCoordinator(residentEngine: engine)
        visitCoordinator.syncHostDisplaySettings(
            sizePreset: hostSizePreset,
            alwaysClickThrough: hostAlwaysClickThrough,
            allowWindowPerching: hostAllowWindowPerching
        )
        visitCoordinator.onStateChanged = { [weak self] in
            self?.rebuildStatusMenu()
        }

        setupStatusBar()
        if !isGuestOnlyMode {
            setupGlobalHotKey()
            engine?.start()
        }
        visitCoordinator.start()

        AppUpdater.shared.configure(isGuestOnlyMode: isGuestOnlyMode)
        AppUpdater.shared.onStateChanged = { [weak self] in
            self?.rebuildStatusMenu()
        }
        AppUpdater.shared.onToast = { [weak self] msg, dur in
            self?.visitCoordinator?.showToast(msg, duration: dur)
        }
        AppUpdater.shared.canSilentlyRelaunchNow = { [weak self] in
            guard let self else { return false }
            if !self.visitCoordinator.activeVisitors.isEmpty { return false }
            if self.visitCoordinator.isResidentAway || self.visitCoordinator.isResidentKnocking { return false }
            if let resident = self.engine, !resident.isSafeForAutoRelaunch { return false }
            return true
        }
        AppUpdater.shared.scheduleAutomaticCheckIfNeeded()

        if isGuestOnlyMode {
            NSLog("[PawMate] Running in Guest-Only Hosting Mode (no resident pet spawned)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self else { return }
                if let addr = self.visitCoordinator.localAddresses.shareableAddress {
                    self.visitCoordinator.showToast("🐾 萌爪串门版已就绪！你的地址：\(addr)（点右上角图标复制）", duration: 4.8)
                } else {
                    self.visitCoordinator.showToast("🐾 萌爪串门版已就绪！等待小伙伴宠物来串门~", duration: 3.8)
                }
            }
        }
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
        if isGuestOnlyMode {
            if let sym = NSImage(systemSymbolName: "pawprint.fill", accessibilityDescription: "萌爪串门版") {
                sym.isTemplate = true
                button.image = sym
                button.title = ""
            } else {
                button.image = nil
                button.title = "🐾"
            }
            let visitors = visitCoordinator?.activeVisitors ?? []
            if visitors.isEmpty {
                button.toolTip = "萌爪串门版 · 等待来访中"
            } else {
                button.toolTip = "萌爪串门版 · \(visitors.map(\.profile.petName).joined(separator: "、"))正在做客"
            }
            button.appearsDisabled = !(visitCoordinator?.isEnabled ?? true) || (visitCoordinator?.doorMode == .dnd)
            return
        }

        guard let engine else { return }
        let ui = engine.currentPack.manifest.ui
        if let sym = NSImage(systemSymbolName: ui.statusBarSymbol, accessibilityDescription: "萌爪桌宠") {
            sym.isTemplate = true
            button.image = sym
            button.title = ""
        } else {
            button.image = nil
            button.title = ui.statusBarEmoji
        }
        if let awayStatus = visitCoordinator?.outgoingStatusSummary {
            button.toolTip = "萌爪桌宠 · \(awayStatus)"
        } else {
            button.toolTip = "萌爪桌宠"
        }
        button.appearsDisabled = engine.isHidden || (visitCoordinator?.isResidentAway ?? false)
    }

    private func rebuildStatusMenu() {
        updateStatusBarAppearance()
        statusItem.menu = isGuestOnlyMode ? buildGuestOnlyMenu() : buildStatusBarMenu()
    }

    private func buildGuestOnlyMenu() -> NSMenu {
        let menu = NSMenu()
        guard let vc = visitCoordinator else { return menu }

        let visitors = vc.activeVisitors
        if !vc.isEnabled {
            let offItem = NSMenuItem(title: "串门接待已暂停", action: nil, keyEquivalent: "")
            offItem.isEnabled = false
            menu.addItem(offItem)
        } else if visitors.isEmpty {
            let statusText: String
            switch vc.doorMode {
            case .open:  statusText = "等待小伙伴宠物来串门（开门欢迎）"
            case .knock: statusText = "等待小伙伴宠物来串门（需先敲门）"
            case .dnd:   statusText = "勿扰中（暂不接待串门）"
            }
            let waitItem = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
            waitItem.isEnabled = false
            menu.addItem(waitItem)
        } else {
            let header = NSMenuItem(title: "正在你家做客", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            for visitor in visitors {
                let packEmoji = PetPackStore.shared.pack(id: visitor.profile.packID).manifest.ui.statusBarEmoji
                let guestItem = NSMenuItem(title: "\(packEmoji) \(visitor.profile.badgeText)", action: nil, keyEquivalent: "")
                let guestMenu = NSMenu()

                let petAct = NSMenuItem(title: "摸摸头", action: #selector(treatVisitorPet(_:)), keyEquivalent: "")
                petAct.target = self
                petAct.representedObject = visitor.sessionID
                guestMenu.addItem(petAct)

                let feedLabel = visitor.profile.treatLabel
                    ?? PetPackStore.shared.pack(id: visitor.profile.packID).manifest.treat.label
                let feedAct = NSMenuItem(title: feedLabel, action: #selector(treatVisitorFeed(_:)), keyEquivalent: "")
                feedAct.target = self
                feedAct.representedObject = visitor.sessionID
                guestMenu.addItem(feedAct)

                guestMenu.addItem(.separator())

                let homeAct = NSMenuItem(title: "送它回家", action: #selector(treatVisitorSendHome(_:)), keyEquivalent: "")
                homeAct.target = self
                homeAct.representedObject = visitor.sessionID
                guestMenu.addItem(homeAct)

                guestItem.submenu = guestMenu
                menu.addItem(guestItem)
            }
        }

        menu.addItem(.separator())

        // One-click copy local Tailscale / LAN address so friend can send it to pet owner
        let addrs = vc.localAddresses
        let copyTitle: String
        if let addr = addrs.shareableAddress {
            let prefix = addrs.isTailscalePreferred ? "Tailscale" : "局域网"
            copyTitle = "复制我的\(prefix)地址（\(addr)）"
        } else {
            copyTitle = "复制我的串门地址"
        }
        let copyAddrItem = NSMenuItem(title: copyTitle, action: #selector(copyMyVisitAddress), keyEquivalent: "c")
        copyAddrItem.target = self
        copyAddrItem.isEnabled = vc.isEnabled && addrs.shareableAddressWithPort != nil
        menu.addItem(copyAddrItem)

        let doorMenu = NSMenu()
        for mode in VisitDoorMode.allCases {
            let item = NSMenuItem(title: mode.displayTitle, action: #selector(selectDoorMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = vc.doorMode == mode ? .on : .off
            doorMenu.addItem(item)
        }
        let doorRoot = NSMenuItem(title: "门锁模式（\(vc.doorMode.shortBadge)）", action: nil, keyEquivalent: "")
        doorRoot.submenu = doorMenu
        doorRoot.isEnabled = vc.isEnabled
        menu.addItem(doorRoot)

        let nameItem = NSMenuItem(
            title: "我的称呼（\(vc.ownerName)）…",
            action: #selector(editVisitIdentity),
            keyEquivalent: ""
        )
        nameItem.target = self
        menu.addItem(nameItem)

        let enableItem = NSMenuItem(title: "开启串门接待", action: #selector(toggleVisitEnabled), keyEquivalent: "")
        enableItem.target = self
        enableItem.state = vc.isEnabled ? .on : .off
        menu.addItem(enableItem)

        menu.addItem(.separator())

        let ghostToggle = NSMenuItem(title: "访客鼠标穿透", action: #selector(toggleAlwaysClickThrough), keyEquivalent: "")
        ghostToggle.target = self
        ghostToggle.state = hostAlwaysClickThrough ? .on : .off
        menu.addItem(ghostToggle)

        let windowToggle = NSMenuItem(title: "允许访客跳上窗口", action: #selector(toggleWindowPerching), keyEquivalent: "")
        windowToggle.target = self
        windowToggle.state = hostAllowWindowPerching ? .on : .off
        menu.addItem(windowToggle)

        let sizeMenu = NSMenu()
        for preset in PetSizePreset.allCases {
            let item = NSMenuItem(title: preset.displayTitle, action: #selector(selectSize(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.rawValue
            item.state = hostSizePreset == preset ? .on : .off
            sizeMenu.addItem(item)
        }
        let sizeRoot = NSMenuItem(title: "访客体型大小", action: nil, keyEquivalent: "")
        sizeRoot.submenu = sizeMenu
        menu.addItem(sizeRoot)

        menu.addItem(.separator())

        menu.addItem(buildUpdateMenuItem())
        menu.addItem(buildAutoUpdateToggleItem())

        let quitItem = NSMenuItem(title: "退出萌爪串门版", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    /// Top menu bar menu: app controls, pet switcher, visiting management, preferences, updates & quit (NO pet interaction actions!).
    private func buildStatusBarMenu() -> NSMenu {
        guard let engine else { return buildGuestOnlyMenu() }
        let menu = NSMenu()
        let manifest = engine.currentPack.manifest
        let caps = manifest.capabilities

        let toggleTitle: String
        if engine.isAwayVisiting {
            toggleTitle = "叫它回家"
        } else {
            toggleTitle = engine.isHidden ? "唤出" : "隐藏"
        }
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

        let summonItem = NSMenuItem(title: "回到中央", action: #selector(summonCenter), keyEquivalent: "c")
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
        let nextPackItem = NSMenuItem(title: "切换下一只", action: #selector(cycleNextPack), keyEquivalent: "h")
        nextPackItem.target = self
        packMenu.addItem(nextPackItem)

        let openPacksItem = NSMenuItem(title: "打开宠物包目录…", action: #selector(openUserPetsFolder), keyEquivalent: "")
        openPacksItem.target = self
        packMenu.addItem(openPacksItem)

        let reloadPacksItem = NSMenuItem(title: "重新加载宠物包", action: #selector(reloadPetPacks), keyEquivalent: "")
        reloadPacksItem.target = self
        packMenu.addItem(reloadPacksItem)

        let packRoot = NSMenuItem(title: "切换宠物（\(manifest.shortName)）", action: nil, keyEquivalent: "")
        packRoot.submenu = packMenu
        menu.addItem(packRoot)

        // Full LAN / Tailscale visiting management submenu
        if let visitMenuRoot = buildVisitSubmenu(includeSettings: true) {
            menu.addItem(visitMenuRoot)
        }

        menu.addItem(.separator())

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

        menu.addItem(buildUpdateMenuItem())
        menu.addItem(buildAutoUpdateToggleItem())

        let quitItem = NSMenuItem(title: "退出", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    /// Right-click context menu on the desktop pet: ONLY direct pet interactions and visiting actions!
    func buildPetContextMenu() -> NSMenu {
        guard let engine else { return NSMenu() }
        let menu = NSMenu()
        let manifest = engine.currentPack.manifest
        let actions = manifest.ui.actions
        let caps = manifest.capabilities

        if let vc = visitCoordinator, vc.canTriggerSocialBeat {
            let interactItem = NSMenuItem(title: "来一段双宠互动", action: #selector(triggerDualPetInteraction), keyEquivalent: "")
            interactItem.target = self
            menu.addItem(interactItem)
            menu.addItem(.separator())
        }

        let speakItem = NSMenuItem(title: actions.speak, action: #selector(speakVoice), keyEquivalent: "")
        speakItem.target = self
        menu.addItem(speakItem)

        if engine.hasTreatClip {
            let treatItem = NSMenuItem(title: manifest.treat.label, action: #selector(feedResidentTreat), keyEquivalent: "")
            treatItem.target = self
            menu.addItem(treatItem)
        }

        if caps.windowPerch {
            let perchItem = NSMenuItem(title: actions.perch, action: #selector(perchOnFrontWindow), keyEquivalent: "")
            perchItem.target = self
            menu.addItem(perchItem)
        }

        let walkItem = NSMenuItem(title: actions.walk, action: #selector(walkAround), keyEquivalent: "")
        walkItem.target = self
        menu.addItem(walkItem)

        let runItem = NSMenuItem(title: actions.run, action: #selector(runZoomies), keyEquivalent: "")
        runItem.target = self
        menu.addItem(runItem)

        let napItem = NSMenuItem(title: actions.nap, action: #selector(takeNap), keyEquivalent: "")
        napItem.target = self
        menu.addItem(napItem)

        // Species-specific custom actions (e.g. Songshu's army_crawl, Zhumi's pighat / ipad)
        for custom in engine.availableCustomActions() {
            let item = NSMenuItem(
                title: custom.title,
                action: #selector(triggerCustomAction(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = custom.id
            menu.addItem(item)
        }

        if let visitMenuRoot = buildVisitSubmenu(includeSettings: false) {
            menu.addItem(.separator())
            menu.addItem(visitMenuRoot)
        }

        return menu
    }

    @objc private func togglePetVisibility() {
        engine?.toggleVisibility()
        rebuildStatusMenu()
    }

    @objc private func openHotKeySettings() {
        hotKeyRecorder.present()
    }

    @objc private func speakVoice() {
        engine?.speakMeowNow()
        rebuildStatusMenu()
    }

    @objc private func perchOnFrontWindow() {
        engine?.perchOnFrontmostWindow()
        rebuildStatusMenu()
    }

    @objc private func walkAround() {
        engine?.triggerPlayfulWalk()
        rebuildStatusMenu()
    }

    @objc private func runZoomies() {
        engine?.triggerZoomiesRun()
        rebuildStatusMenu()
    }

    @objc private func takeNap() {
        engine?.napNow()
        rebuildStatusMenu()
    }

    @objc private func triggerCustomAction(_ sender: NSMenuItem) {
        guard let actionID = sender.representedObject as? String else { return }
        engine?.triggerCustomAction(id: actionID)
        rebuildStatusMenu()
    }

    @objc private func feedResidentTreat() {
        engine?.feedTreatNow()
        rebuildStatusMenu()
    }

    @objc private func summonCenter() {
        engine?.summonToScreenCenter()
        rebuildStatusMenu()
    }

    func syncPackPreference() {
        guard let engine else { return }
        UserDefaults.standard.set(engine.currentPackID, forKey: "ZhumiPetPackID")
        visitCoordinator?.refreshAdvertisement()
        rebuildStatusMenu()
    }

    @objc private func selectPetPack(_ sender: NSMenuItem) {
        guard let engine, let packID = sender.representedObject as? String else { return }
        engine.selectPetPack(id: packID, announce: true)
        syncPackPreference()
    }

    @objc private func cycleNextPack() {
        guard let engine else { return }
        engine.cycleToNextPetPack()
        syncPackPreference()
    }

    @objc private func openUserPetsFolder() {
        let dir = PetPackStore.shared.userPetsDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    @objc private func reloadPetPacks() {
        guard let engine else { return }
        engine.reloadPetPacks()
        syncPackPreference()
    }

    @objc private func toggleAlwaysClickThrough() {
        hostAlwaysClickThrough.toggle()
        engine?.alwaysClickThroughEnabled = hostAlwaysClickThrough
        UserDefaults.standard.set(hostAlwaysClickThrough, forKey: "ZhumiAlwaysClickThrough")
        visitCoordinator?.syncHostDisplaySettings(
            sizePreset: hostSizePreset,
            alwaysClickThrough: hostAlwaysClickThrough,
            allowWindowPerching: hostAllowWindowPerching
        )
        rebuildStatusMenu()
    }

    @objc private func toggleWindowPerching() {
        hostAllowWindowPerching.toggle()
        engine?.allowWindowPerching = hostAllowWindowPerching
        UserDefaults.standard.set(hostAllowWindowPerching, forKey: "ZhumiAllowWindowPerching")
        visitCoordinator?.syncHostDisplaySettings(
            sizePreset: hostSizePreset,
            alwaysClickThrough: hostAlwaysClickThrough,
            allowWindowPerching: hostAllowWindowPerching
        )
        rebuildStatusMenu()
    }

    @objc private func selectSize(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let preset = PetSizePreset(rawValue: raw) else { return }
        hostSizePreset = preset
        engine?.sizePreset = preset
        UserDefaults.standard.set(preset.rawValue, forKey: "ZhumiPetSize")
        visitCoordinator?.syncHostDisplaySettings(
            sizePreset: hostSizePreset,
            alwaysClickThrough: hostAlwaysClickThrough,
            allowWindowPerching: hostAllowWindowPerching
        )
        rebuildStatusMenu()
    }

    // MARK: - LAN / Tailscale Visiting Menu & Actions

    private func buildVisitSubmenu(includeSettings: Bool) -> NSMenuItem? {
        guard let vc = visitCoordinator else { return nil }
        let sub = NSMenu()

        let peers = vc.peers
        let directFriends = vc.directFriends
        let visitors = vc.activeVisitors
        let baseLabel = includeSettings ? "联机串门" : "去串门"
        let rootTitle: String
        if let status = vc.outgoingStatusSummary {
            rootTitle = "\(baseLabel)（\(status)）"
        } else if !visitors.isEmpty {
            rootTitle = "\(baseLabel)（\(visitors.count) 只来做客）"
        } else if vc.isEnabled && !peers.isEmpty {
            rootTitle = "\(baseLabel)（\(peers.count) 位在线）"
        } else {
            rootTitle = baseLabel
        }

        // 1. Outgoing status & recall
        if let status = vc.outgoingStatusSummary {
            let statusItem = NSMenuItem(title: status, action: nil, keyEquivalent: "")
            statusItem.isEnabled = false
            sub.addItem(statusItem)

            let recallItem = NSMenuItem(title: "叫它回家", action: #selector(recallVisitingPet), keyEquivalent: "")
            recallItem.target = self
            sub.addItem(recallItem)
            sub.addItem(.separator())
        }

        // 2. Active visiting guest pets on our desktop
        if !visitors.isEmpty {
            let guestHeader = NSMenuItem(title: "正在你家做客", action: nil, keyEquivalent: "")
            guestHeader.isEnabled = false
            sub.addItem(guestHeader)

            for visitor in visitors {
                let packEmoji = PetPackStore.shared.pack(id: visitor.profile.packID).manifest.ui.statusBarEmoji
                let guestItem = NSMenuItem(title: "\(packEmoji) \(visitor.profile.badgeText)", action: nil, keyEquivalent: "")
                let guestMenu = NSMenu()

                let petAct = NSMenuItem(title: "摸摸头", action: #selector(treatVisitorPet(_:)), keyEquivalent: "")
                petAct.target = self
                petAct.representedObject = visitor.sessionID
                guestMenu.addItem(petAct)

                let feedLabel = visitor.profile.treatLabel
                    ?? PetPackStore.shared.pack(id: visitor.profile.packID).manifest.treat.label
                let feedAct = NSMenuItem(title: feedLabel, action: #selector(treatVisitorFeed(_:)), keyEquivalent: "")
                feedAct.target = self
                feedAct.representedObject = visitor.sessionID
                guestMenu.addItem(feedAct)

                guestMenu.addItem(.separator())

                let homeAct = NSMenuItem(title: "送它回家", action: #selector(treatVisitorSendHome(_:)), keyEquivalent: "")
                homeAct.target = self
                homeAct.representedObject = visitor.sessionID
                guestMenu.addItem(homeAct)

                guestItem.submenu = guestMenu
                sub.addItem(guestItem)
            }

            if vc.canTriggerSocialBeat {
                let interactItem = NSMenuItem(title: "来一段双宠互动", action: #selector(triggerDualPetInteraction), keyEquivalent: "")
                interactItem.target = self
                sub.addItem(interactItem)
            }
            sub.addItem(.separator())
        }

        // 2b. Local dual-pet companion visiting (summon another installed pet onto this Mac)
        if let resident = engine, !resident.isAwayVisiting {
            let visitingPackIDs = Set(visitors.map { $0.profile.packID })
            let inviteCandidates = PetPackStore.shared.packs.filter {
                $0.id != resident.currentPackID && !visitingPackIDs.contains($0.id)
            }
            if !inviteCandidates.isEmpty {
                let localMenu = NSMenu()
                for pack in inviteCandidates {
                    let item = NSMenuItem(
                        title: pack.manifest.displayName,
                        action: #selector(inviteLocalPetToVisit(_:)),
                        keyEquivalent: ""
                    )
                    item.target = self
                    item.representedObject = pack.id
                    localMenu.addItem(item)
                }
                let localRoot = NSMenuItem(title: "喊另一只宠物来串门", action: nil, keyEquivalent: "")
                localRoot.submenu = localMenu
                sub.addItem(localRoot)
            }
            if vc.hasLocalVisitor {
                let dismissLocal = NSMenuItem(title: "送本地串门宠回家", action: #selector(dismissLocalVisitors), keyEquivalent: "")
                dismissLocal.target = self
                sub.addItem(dismissLocal)
            }
            sub.addItem(.separator())
        }

        // 3. Discovered LAN peers (Bonjour) & Saved Direct Friends (Tailscale / IP)
        if vc.isEnabled {
            if !peers.isEmpty {
                let peerHeader = NSMenuItem(title: "同局域网在线（Bonjour）", action: nil, keyEquivalent: "")
                peerHeader.isEnabled = false
                sub.addItem(peerHeader)

                for peer in peers {
                    let item = NSMenuItem(
                        title: "去 \(peer.menuTitle) 家",
                        action: #selector(visitPeer(_:)),
                        keyEquivalent: ""
                    )
                    item.target = self
                    item.representedObject = peer.id
                    item.isEnabled = peer.canVisit && !vc.isResidentAway && !vc.isResidentKnocking
                    sub.addItem(item)
                }
            }

            if !directFriends.isEmpty {
                if !peers.isEmpty { sub.addItem(.separator()) }
                let directHeader = NSMenuItem(title: "Tailscale / 直连好友", action: nil, keyEquivalent: "")
                directHeader.isEnabled = false
                sub.addItem(directHeader)

                for friend in directFriends {
                    let item = NSMenuItem(
                        title: "去 \(friend.menuTitle) 家",
                        action: #selector(visitDirectFriend(_:)),
                        keyEquivalent: ""
                    )
                    item.target = self
                    item.representedObject = friend.id
                    item.isEnabled = !vc.isResidentAway && !vc.isResidentKnocking
                    sub.addItem(item)
                }
            }

            if peers.isEmpty && directFriends.isEmpty {
                let emptyItem = NSMenuItem(
                    title: includeSettings ? "暂未发现同局域网小伙伴（可添加 Tailscale 直连）" : "暂未发现同局域网在线好友",
                    action: nil,
                    keyEquivalent: ""
                )
                emptyItem.isEnabled = false
                sub.addItem(emptyItem)
            }

            if includeSettings {
                sub.addItem(.separator())

                // Direct-connect management & local Tailscale address copy
                let addDirectItem = NSMenuItem(
                    title: "添加直连好友（Tailscale / IP）…",
                    action: #selector(addDirectFriend),
                    keyEquivalent: ""
                )
                addDirectItem.target = self
                sub.addItem(addDirectItem)

                let addrs = vc.localAddresses
                let copyTitle: String
                if let addr = addrs.shareableAddress {
                    let prefix = addrs.isTailscalePreferred ? "Tailscale" : "局域网"
                    copyTitle = "复制我的\(prefix)地址（\(addr)）"
                } else {
                    copyTitle = "复制我的串门地址"
                }
                let copyAddrItem = NSMenuItem(title: copyTitle, action: #selector(copyMyVisitAddress), keyEquivalent: "")
                copyAddrItem.target = self
                copyAddrItem.isEnabled = addrs.shareableAddressWithPort != nil
                sub.addItem(copyAddrItem)

                if !directFriends.isEmpty {
                    let manageMenu = NSMenu()
                    for friend in directFriends {
                        let del = NSMenuItem(
                            title: "删除 \(friend.menuTitle)",
                            action: #selector(removeDirectFriend(_:)),
                            keyEquivalent: ""
                        )
                        del.target = self
                        del.representedObject = friend.id
                        manageMenu.addItem(del)
                    }
                    let manageRoot = NSMenuItem(title: "管理直连好友", action: nil, keyEquivalent: "")
                    manageRoot.submenu = manageMenu
                    sub.addItem(manageRoot)
                }

                sub.addItem(.separator())
            }
        }

        if includeSettings {
            // 4. Settings: enable, auto-visit, door policy, identity
            let enableItem = NSMenuItem(title: "开启联机串门", action: #selector(toggleVisitEnabled), keyEquivalent: "")
            enableItem.target = self
            enableItem.state = vc.isEnabled ? .on : .off
            sub.addItem(enableItem)

            let autoItem = NSMenuItem(title: "闲着自己去局域网串门", action: #selector(toggleAutoVisit), keyEquivalent: "")
            autoItem.target = self
            autoItem.state = vc.autoVisitEnabled ? .on : .off
            autoItem.isEnabled = vc.isEnabled
            sub.addItem(autoItem)

            let doorMenu = NSMenu()
            for mode in VisitDoorMode.allCases {
                let item = NSMenuItem(title: mode.displayTitle, action: #selector(selectDoorMode(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = mode.rawValue
                item.state = vc.doorMode == mode ? .on : .off
                doorMenu.addItem(item)
            }
            let doorRoot = NSMenuItem(title: "门锁模式（\(vc.doorMode.shortBadge)）", action: nil, keyEquivalent: "")
            doorRoot.submenu = doorMenu
            doorRoot.isEnabled = vc.isEnabled
            sub.addItem(doorRoot)

            let profileBadge = vc.currentProfile().badgeText
            let identityItem = NSMenuItem(
                title: "名片设置（\(profileBadge)）…",
                action: #selector(editVisitIdentity),
                keyEquivalent: ""
            )
            identityItem.target = self
            sub.addItem(identityItem)
        }

        while sub.items.last?.isSeparatorItem == true {
            sub.removeItem(at: sub.items.count - 1)
        }
        guard !sub.items.isEmpty else { return nil }
        let root = NSMenuItem(title: rootTitle, action: nil, keyEquivalent: "")
        root.submenu = sub
        return root
    }

    @objc private func visitPeer(_ sender: NSMenuItem) {
        guard let peerID = sender.representedObject as? String,
              let peer = visitCoordinator.peers.first(where: { $0.id == peerID }) else { return }
        visitCoordinator.sendResidentToVisit(peer: peer, manual: true)
    }

    @objc private func inviteLocalPetToVisit(_ sender: NSMenuItem) {
        guard let packID = sender.representedObject as? String else { return }
        visitCoordinator?.inviteLocalPetToVisit(packID: packID)
    }

    @objc private func dismissLocalVisitors() {
        visitCoordinator?.dismissLocalVisitors()
    }

    @objc private func triggerDualPetInteraction() {
        visitCoordinator?.triggerSocialBeatNow()
    }

    @objc private func visitDirectFriend(_ sender: NSMenuItem) {
        guard let friendID = sender.representedObject as? String,
              let friend = visitCoordinator.directFriends.first(where: { $0.id == friendID }) else { return }
        visitCoordinator.sendResidentToDirectFriend(friend, manual: true)
    }

    @objc private func addDirectFriend() {
        visitCoordinator.presentAddDirectFriendDialog()
    }

    @objc private func copyMyVisitAddress() {
        visitCoordinator.copyMyVisitAddress()
    }

    @objc private func removeDirectFriend(_ sender: NSMenuItem) {
        guard let friendID = sender.representedObject as? String else { return }
        visitCoordinator.removeDirectFriend(id: friendID)
    }

    @objc private func recallVisitingPet() {
        visitCoordinator.recallResident(silent: false)
    }

    @objc private func toggleVisitEnabled() {
        visitCoordinator.isEnabled.toggle()
    }

    @objc private func toggleAutoVisit() {
        visitCoordinator.autoVisitEnabled.toggle()
    }

    @objc private func selectDoorMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = VisitDoorMode(rawValue: raw) else { return }
        visitCoordinator.doorMode = mode
    }

    @objc private func editVisitIdentity() {
        visitCoordinator.presentIdentityEditor()
    }

    @objc private func treatVisitorPet(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        visitCoordinator.performHostAction(.pet, onSessionID: id)
    }

    @objc private func treatVisitorFeed(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        visitCoordinator.performHostAction(.feed, onSessionID: id)
    }

    @objc private func treatVisitorSendHome(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        visitCoordinator.performHostAction(.sendHome, onSessionID: id)
    }

    private func buildUpdateMenuItem() -> NSMenuItem {
        let item = NSMenuItem(
            title: AppUpdater.shared.menuItemTitle(),
            action: #selector(checkForUpdatesAction),
            keyEquivalent: ""
        )
        item.target = self
        if case .checking = AppUpdater.shared.state {
            item.isEnabled = false
        }
        return item
    }

    private func buildAutoUpdateToggleItem() -> NSMenuItem {
        let item = NSMenuItem(
            title: "自动更新",
            action: #selector(toggleAutoUpdateAction),
            keyEquivalent: ""
        )
        item.target = self
        item.state = AppUpdater.shared.autoCheckEnabled ? .on : .off
        return item
    }

    @objc private func checkForUpdatesAction() {
        AppUpdater.shared.handleMenuAction()
    }

    @objc private func toggleAutoUpdateAction() {
        AppUpdater.shared.autoCheckEnabled.toggle()
        rebuildStatusMenu()
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppUpdater.shared.applyStagedUpdateOnQuitIfPossible()
        visitCoordinator?.stop()
        engine?.stop()
    }

    @objc private func quitApp() {
        visitCoordinator?.stop()
        engine?.stop()
        NSApplication.shared.terminate(nil)
    }
}
