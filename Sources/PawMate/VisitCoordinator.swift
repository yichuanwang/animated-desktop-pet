import AppKit
import Foundation

/// Lightweight, click-through floating pill toast near the top-right of the active screen.
/// Shows live LAN visiting receipts (e.g. "💗 小明 摸了摸你的桌宠") even while resident pet is away.
final class VisitToastController {
    private var panel: NSPanel?
    private var label: NSTextField?
    private var dismissWorkItem: DispatchWorkItem?

    func show(_ message: String, duration: TimeInterval = 3.6) {
        DispatchQueue.main.async { [weak self] in
            self?.presentOnMain(message, duration: duration)
        }
    }

    func dismissImmediately() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        panel?.orderOut(nil)
    }

    private func presentOnMain(_ message: String, duration: TimeInterval) {
        dismissWorkItem?.cancel()

        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let padX: CGFloat = 18
        let padY: CGFloat = 10
        let screen = NSScreen.main ?? NSScreen.screens.first
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let maxPillWidth = min(560, max(240, vf.width - 36))
        let maxTextWidth = maxPillWidth - padX * 2

        let p: NSPanel
        let tf: NSTextField
        if let existing = panel, let existingLabel = label {
            p = existing
            tf = existingLabel
            tf.stringValue = message
        } else {
            p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 200, height: 36),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.ignoresMouseEvents = true
            p.hidesOnDeactivate = false
            p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 2)
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

            let container = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 36))
            container.wantsLayer = true
            container.layer?.backgroundColor = NSColor(calibratedWhite: 0.10, alpha: 0.86).cgColor
            container.layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.22).cgColor
            container.layer?.borderWidth = 0.75

            tf = NSTextField(labelWithString: message)
            tf.font = font
            tf.textColor = .white
            tf.alignment = .center
            tf.lineBreakMode = .byTruncatingTail
            tf.usesSingleLineMode = true
            tf.maximumNumberOfLines = 1
            container.addSubview(tf)
            p.contentView = container
            p.alphaValue = 0.0
            panel = p
            label = tf
        }

        // Measure via NSTextField's actual cell (accurate for CJK + Color Emoji + AppKit cell margins)
        let measured = tf.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: maxTextWidth, height: 60))
            ?? tf.fittingSize
        let textW = min(maxTextWidth, ceil(measured.width) + 6)
        let textH = ceil(measured.height)
        let width = min(maxPillWidth, max(160, textW + padX * 2))
        let height = max(34, textH + padY * 2)

        let frame = NSRect(
            x: round(vf.maxX - width - 18),
            y: round(vf.maxY - height - 16),
            width: width,
            height: height
        )
        p.setFrame(frame, display: true)
        p.contentView?.frame = NSRect(origin: .zero, size: frame.size)
        tf.frame = NSRect(
            x: padX,
            y: round((height - textH) * 0.5),
            width: width - padX * 2,
            height: textH
        )

        p.contentView?.layer?.cornerRadius = height * 0.5
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            p.animator().alphaValue = 1.0
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self, let panel = self.panel else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.28
                panel.animator().alphaValue = 0.0
            }, completionHandler: { [weak panel] in
                if let panel, panel.alphaValue <= 0.02 {
                    panel.orderOut(nil)
                }
            })
        }
        dismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }
}

/// Orchestrates Phase-1 LAN visiting over Bonjour + TCP NDJSON:
/// - Discovers colleagues on the same Wi-Fi/LAN via `VisitNetwork`
/// - Sends the resident pet across screen edges to visit a peer (and recalls safely on drop/quit)
/// - Hosts up to 2 simultaneous visiting pets via transient `PetEngine(role: .visitor(...))` instances
/// - Echoes real-time host interactions (`pet` / `feed` / `tap` / `sendHome`) back to the pet's owner
final class VisitCoordinator: NSObject {
    private enum Keys {
        static let enabled = "ZhumiVisitEnabled"
        static let autoVisit = "ZhumiVisitAutoEnabled"
        static let doorMode = "ZhumiVisitDoorMode"
        static let petName = "ZhumiVisitPetName"
        static let ownerName = "ZhumiVisitOwnerName"
        static let peerID = "ZhumiVisitPeerID"
        static let directFriends = "ZhumiVisitDirectFriends"
    }

    private enum OutgoingState {
        case idle
        case knocking(targetName: String, link: VisitLink, timeout: DispatchWorkItem)
        case syncingPack(targetName: String, link: VisitLink, sender: VisitPackSender, timeout: DispatchWorkItem)
        case walkingOut(hostName: String, exitRight: Bool, link: VisitLink)
        case away(hostName: String, exitRight: Bool, link: VisitLink, pingTimer: Timer)

        var isIdle: Bool {
            if case .idle = self { return true }
            return false
        }
    }

    final class IncomingSession {
        let id = UUID().uuidString
        let link: VisitLink?
        let isLocalCompanion: Bool
        var profile: VisitPetProfile?
        var protocolVersion: Int = 1
        var accepted = false
        var isSyncingPack = false
        var packReceiver: VisitPackReceiver?
        var entered = false
        var byeAlreadySent = false
        var visitorEngine: PetEngine?
        var handshakeTimer: DispatchWorkItem?
        var pingTimer: Timer?

        init(link: VisitLink) {
            self.link = link
            self.isLocalCompanion = false
        }

        init(localProfile: VisitPetProfile) {
            self.link = nil
            self.isLocalCompanion = true
            self.profile = localProfile
            self.accepted = true
            self.entered = true
            self.byeAlreadySent = true
        }
    }

    static let maxConcurrentVisitors = 2
    /// Autonomous LAN visit cooldown (45–90 min) so pets drop by occasionally without spamming.
    private static let autoVisitCooldownRange: ClosedRange<TimeInterval> = 2700...5400
    /// Default LAN visit stay duration (2–3 min) so infrequent visits have enough time for rich social beats.
    private static let visitorStayDurationRange: ClosedRange<TimeInterval> = 120...180

    private weak var residentEngine: PetEngine?
    private lazy var choreographer = SocialChoreographer(resident: residentEngine)
    let isGuestOnlyMode: Bool
    let network: VisitNetwork
    private let toast = VisitToastController()

    private var outgoing: OutgoingState = .idle
    private var incomingSessions: [String: IncomingSession] = [:]
    private(set) var directFriends: [VisitDirectFriend] = []

    /// Host display preferences applied to incoming visiting pets (used directly in guest-only mode,
    /// and synced from `residentEngine` in owner mode).
    var hostSizePreset: PetSizePreset = .medium
    var hostAlwaysClickThrough: Bool = false
    var hostAllowWindowPerching: Bool = true

    private var lastAutoVisitAt: Date = Date()
    private var nextAutoVisitCooldown: TimeInterval = TimeInterval.random(in: VisitCoordinator.autoVisitCooldownRange)
    private var isAskingKnockPermission = false

    var onStateChanged: (() -> Void)?

    // MARK: - User Preferences

    var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Keys.enabled)
            if isEnabled {
                network.start(profile: currentProfile(), door: doorMode)
            } else {
                recallResident(silent: true)
                dismissAllVisitors(reason: "disabled")
                network.stop()
            }
            onStateChanged?()
        }
    }

    var autoVisitEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoVisitEnabled, forKey: Keys.autoVisit)
            onStateChanged?()
        }
    }

    var doorMode: VisitDoorMode {
        didSet {
            UserDefaults.standard.set(doorMode.rawValue, forKey: Keys.doorMode)
            refreshAdvertisement()
            onStateChanged?()
        }
    }

    /// Empty string means automatically use the active Pet Pack's `shortName` (e.g. "贝果" / "猪咪").
    var customPetName: String {
        didSet {
            UserDefaults.standard.set(customPetName, forKey: Keys.petName)
            refreshAdvertisement()
            onStateChanged?()
        }
    }

    var ownerName: String {
        didSet {
            let cleaned = VisitPetProfile.cleanLabel(ownerName, maxLength: 16, fallback: Self.defaultOwnerName())
            if cleaned != ownerName {
                ownerName = cleaned
                return
            }
            UserDefaults.standard.set(ownerName, forKey: Keys.ownerName)
            refreshAdvertisement()
            onStateChanged?()
        }
    }

    // MARK: - Public Read-Only Status

    var peers: [VisitPeer] { network.peers }

    var isResidentAway: Bool {
        switch outgoing {
        case .away, .walkingOut: return true
        default: return false
        }
    }

    var isResidentKnocking: Bool {
        switch outgoing {
        case .knocking, .syncingPack: return true
        default: return false
        }
    }

    var localAddresses: VisitLocalAddresses { network.localAddresses() }

    var outgoingStatusSummary: String? {
        switch outgoing {
        case .idle:
            return nil
        case .knocking(let targetName, _, _):
            return "正在敲 \(targetName) 的门…"
        case .syncingPack(let targetName, _, _, _):
            return "正在同步宠物形象给 \(targetName)…"
        case .walkingOut(let hostName, _, _):
            return "正出发去 \(hostName) 家串门…"
        case .away(let hostName, _, _, _):
            return "正在 \(hostName) 家串门"
        }
    }

    var activeVisitors: [(sessionID: String, profile: VisitPetProfile)] {
        incomingSessions.values.compactMap { session in
            guard session.entered, let profile = session.profile else { return nil }
            return (session.id, profile)
        }.sorted { $0.profile.badgeText.localizedStandardCompare($1.profile.badgeText) == .orderedAscending }
    }

    var hasLocalVisitor: Bool {
        incomingSessions.values.contains { $0.isLocalCompanion && $0.visitorEngine != nil }
    }

    var canTriggerSocialBeat: Bool {
        guard let resident = residentEngine, resident.isReadyForForcedSocialBeat else { return false }
        return incomingSessions.values.contains { $0.visitorEngine != nil }
    }

    /// Invites another locally installed Pet Pack onto the desktop for dual-pet companion visiting
    /// using the exact same `PetEngine(.visitor)` + `SocialChoreographer` pipeline as LAN/Tailscale visits.
    func inviteLocalPetToVisit(packID: String) {
        guard !isGuestOnlyMode else { return }
        if incomingSessions.values.contains(where: { $0.profile?.packID == packID }) {
            return
        }
        let activeCount = incomingSessions.values.filter { $0.accepted || $0.entered }.count
        if activeCount >= Self.maxConcurrentVisitors {
            if let existingLocal = incomingSessions.values.first(where: { $0.isLocalCompanion }) {
                existingLocal.visitorEngine?.departVisitorNow(bannerText: nil)
            } else {
                return
            }
        }

        let pack = PetPackStore.shared.pack(id: packID)
        let profile = VisitPetProfile(
            peerID: "local-companion-\(pack.id)",
            petName: pack.manifest.shortName,
            ownerName: ownerName,
            packID: pack.id,
            species: pack.manifest.species.rawValue,
            treatLabel: pack.manifest.treat.label
        )
        let session = IncomingSession(localProfile: profile)
        incomingSessions[session.id] = session

        let fromRight: Bool = {
            if let resident = residentEngine {
                let vf = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
                // Prefer whichever edge gives enough room while avoiding a 15-second full-screen trek
                let spaceRight = vf.maxX - resident.currentFootCenter.x
                let spaceLeft = resident.currentFootCenter.x - vf.minX
                if spaceRight >= 300 { return true }
                if spaceLeft >= 300 { return false }
                return spaceRight >= spaceLeft
            }
            return Bool.random()
        }()
        spawnVisitorEngine(for: session, profile: profile, fromRight: fromRight, stayDurationOverride: 180)
    }

    func dismissLocalVisitors() {
        for session in incomingSessions.values where session.isLocalCompanion {
            if let ve = session.visitorEngine {
                ve.departVisitorNow(bannerText: nil)
            } else {
                finishIncomingSession(session, sendBye: false, reason: "local_dismiss")
            }
        }
    }

    func triggerSocialBeatNow() {
        choreographer.triggerSocialBeatNow()
    }

    // MARK: - Init & Lifecycle

    init(residentEngine: PetEngine?) {
        self.residentEngine = residentEngine
        self.isGuestOnlyMode = (residentEngine == nil)

        let defaults = UserDefaults.standard
        let peerID: String
        if let savedID = defaults.string(forKey: Keys.peerID), !savedID.isEmpty {
            peerID = savedID
        } else {
            peerID = UUID().uuidString
            defaults.set(peerID, forKey: Keys.peerID)
        }
        self.network = VisitNetwork(selfPeerID: peerID, isGuestOnlyHost: residentEngine == nil)

        self.isEnabled = (defaults.object(forKey: Keys.enabled) == nil) ? true : defaults.bool(forKey: Keys.enabled)
        self.autoVisitEnabled = (residentEngine == nil)
            ? false
            : ((defaults.object(forKey: Keys.autoVisit) == nil) ? true : defaults.bool(forKey: Keys.autoVisit))
        self.doorMode = VisitDoorMode(rawValue: defaults.string(forKey: Keys.doorMode) ?? "") ?? .open
        self.customPetName = defaults.string(forKey: Keys.petName) ?? ""
        let savedOwner = defaults.string(forKey: Keys.ownerName) ?? ""
        self.ownerName = VisitPetProfile.cleanLabel(savedOwner, maxLength: 16, fallback: Self.defaultOwnerName())
        if let rawFriends = defaults.data(forKey: Keys.directFriends),
           let decoded = try? JSONDecoder().decode([VisitDirectFriend].self, from: rawFriends) {
            self.directFriends = decoded
        }
        if let residentEngine {
            self.hostSizePreset = residentEngine.sizePreset
            self.hostAlwaysClickThrough = residentEngine.alwaysClickThroughEnabled
            self.hostAllowWindowPerching = residentEngine.allowWindowPerching
        }

        super.init()

        network.onPeersChanged = { [weak self] _ in
            self?.onStateChanged?()
        }
        network.onListeningPortChanged = { [weak self] _ in
            self?.onStateChanged?()
        }
        network.onIncomingLink = { [weak self] link in
            self?.handleIncomingLink(link)
        }
        residentEngine?.onRequestRecallFromVisit = { [weak self] in
            self?.recallResident(silent: false)
        }
        residentEngine?.onResidentAutonomousVisitTrigger = { [weak self] in
            self?.maybeStartAutonomousVisit()
        }
        residentEngine?.onResidentHumanInteraction = { [weak self] in
            guard let self, let resident = self.residentEngine else { return }
            self.choreographer.handleHumanInteracted(with: resident)
        }
    }

    func showToast(_ message: String, duration: TimeInterval = 3.8) {
        toast.show(message, duration: duration)
    }

    func start() {
        guard isEnabled else { return }
        network.start(profile: currentProfile(), door: doorMode)
    }

    func stop() {
        choreographer.stopAll()
        recallResident(silent: true, walkBackIn: false)
        dismissAllVisitors(reason: "quit", immediate: true)
        network.stop()
        toast.dismissImmediately()
    }

    func refreshAdvertisement() {
        guard isEnabled else { return }
        network.updateAdvertisement(profile: currentProfile(), door: doorMode)
    }

    func syncHostDisplaySettings(
        sizePreset: PetSizePreset,
        alwaysClickThrough: Bool,
        allowWindowPerching: Bool
    ) {
        let sizeChanged = (hostSizePreset != sizePreset)
        hostSizePreset = sizePreset
        hostAlwaysClickThrough = alwaysClickThrough
        hostAllowWindowPerching = allowWindowPerching
        for session in incomingSessions.values {
            guard let ve = session.visitorEngine else { continue }
            if session.isLocalCompanion || session.profile?.sizePreset == nil || (isGuestOnlyMode && sizeChanged) {
                ve.sizePreset = sizePreset
            }
            ve.alwaysClickThroughEnabled = alwaysClickThrough
            ve.allowWindowPerching = allowWindowPerching
        }
    }

    func currentProfile(includePackFingerprint: Bool = false) -> VisitPetProfile {
        let pack = residentEngine?.currentPack ?? PetPackStore.shared.defaultPack
        let rawPet = customPetName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePet = isGuestOnlyMode ? "待客端" : (rawPet.isEmpty ? pack.manifest.shortName : rawPet)
        let fpInfo: (fingerprint: String, totalBytes: Int)? = (includePackFingerprint && !isGuestOnlyMode)
            ? PetPackStore.shared.packFingerprint(for: pack)
            : nil
        return VisitPetProfile(
            peerID: network.selfPeerID,
            petName: effectivePet,
            ownerName: ownerName,
            packID: pack.id,
            sizePreset: (residentEngine?.sizePreset ?? hostSizePreset).rawValue,
            species: pack.manifest.species.rawValue,
            treatLabel: pack.manifest.treat.label,
            packFingerprint: fpInfo?.fingerprint,
            packByteSize: fpInfo?.totalBytes
        )
    }

    private static func defaultOwnerName() -> String {
        let full = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        if !full.isEmpty {
            let firstToken = full.split(separator: " ").first.map(String.init) ?? full
            return VisitPetProfile.cleanLabel(firstToken, maxLength: 16, fallback: "小伙伴")
        }
        let host = Host.current().localizedName ?? NSUserName()
        return VisitPetProfile.cleanLabel(host, maxLength: 16, fallback: "小伙伴")
    }

    // MARK: - Direct Friends (Tailscale / L3 IP)

    private func saveDirectFriends() {
        if let data = try? JSONEncoder().encode(directFriends) {
            UserDefaults.standard.set(data, forKey: Keys.directFriends)
        }
    }

    @discardableResult
    func addOrUpdateDirectFriend(name: String, rawAddress: String) -> VisitDirectFriend? {
        guard let parsed = VisitDirectFriend.parseAddress(rawAddress) else { return nil }
        if let idx = directFriends.firstIndex(where: {
            $0.host.caseInsensitiveCompare(parsed.host) == .orderedSame && $0.port == parsed.port
        }) {
            let trimmedName = VisitPetProfile.cleanLabel(name, maxLength: 16, fallback: "")
            if !trimmedName.isEmpty {
                directFriends[idx].name = trimmedName
            }
            saveDirectFriends()
            onStateChanged?()
            return directFriends[idx]
        }
        let friend = VisitDirectFriend(name: name, host: parsed.host, port: parsed.port)
        directFriends.append(friend)
        saveDirectFriends()
        onStateChanged?()
        return friend
    }

    func removeDirectFriend(id: String) {
        directFriends.removeAll { $0.id == id }
        saveDirectFriends()
        onStateChanged?()
    }

    func copyMyVisitAddress() {
        let addrs = network.localAddresses()
        guard let addr = addrs.shareableAddressWithPort else {
            toast.show("⚠️ 未检测到可用的 Tailscale 或局域网 IP")
            return
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(addr, forType: .string)
        if addrs.isTailscalePreferred {
            toast.show("📋 已复制 Tailscale 地址：\(addr)")
        } else {
            toast.show("📋 已复制局域网地址：\(addr)（未检测到 Tailscale）")
        }
    }

    func presentAddDirectFriendDialog() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "🌐 添加 Tailscale / 直连好友"
        let myAddr = network.localAddresses().shareableAddressWithPort ?? "未监听"
        alert.informativeText = "支持 Tailscale IP（100.x.y.z）、MagicDNS 域名（*.ts.net）或跨网段 IP，默认端口 \(VisitDirectFriend.defaultPort)。\n你的本机地址：\(myAddr)"
        alert.addButton(withTitle: "添加")
        alert.addButton(withTitle: "取消")

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 74))

        let addrLabel = NSTextField(labelWithString: "对方地址：")
        addrLabel.frame = NSRect(x: 0, y: 44, width: 76, height: 22)
        let addrField = NSTextField(frame: NSRect(x: 80, y: 42, width: 238, height: 24))
        addrField.placeholderString = "例如 100.66.3.4 或 alice.ts.net"

        let nameLabel = NSTextField(labelWithString: "好友备注：")
        nameLabel.frame = NSRect(x: 0, y: 10, width: 76, height: 22)
        let nameField = NSTextField(frame: NSRect(x: 80, y: 8, width: 238, height: 24))
        nameField.placeholderString = "例如 小明（选填）"

        container.addSubview(addrLabel)
        container.addSubview(addrField)
        container.addSubview(nameLabel)
        container.addSubview(nameField)
        alert.accessoryView = container

        if alert.runModal() == .alertFirstButtonReturn {
            if let added = addOrUpdateDirectFriend(name: nameField.stringValue, rawAddress: addrField.stringValue) {
                toast.show("✅ 已添加直连好友：\(added.menuTitle)")
            } else {
                toast.show("⚠️ 地址格式无效，请输入如 100.x.y.z 或 host:port")
            }
        }
    }

    // MARK: - Outgoing Visit Flow (Machine A -> Machine B, Bonjour & Tailscale Direct)

    func sendResidentToVisit(peer: VisitPeer, manual: Bool = true) {
        guard isEnabled else {
            if manual { toast.show("🏠 请先开启「联机串门」") }
            return
        }
        guard outgoing.isIdle else {
            if manual { toast.show("🐾 \(currentProfile().petName)已经在串门路上啦") }
            return
        }
        if peer.door == .dnd {
            if manual { toast.show("🚪 \(peer.ownerName) 正处于勿扰模式") }
            return
        }
        let link = network.connect(to: peer)
        beginOutgoingVisit(targetName: peer.ownerName, link: link, manual: manual)
    }

    func sendResidentToDirectFriend(_ friend: VisitDirectFriend, manual: Bool = true) {
        guard isEnabled else {
            if manual { toast.show("🏠 请先开启「联机串门」") }
            return
        }
        guard outgoing.isIdle else {
            if manual { toast.show("🐾 \(currentProfile().petName)已经在串门路上啦") }
            return
        }
        guard let link = network.connectDirect(host: friend.host, port: friend.port) else {
            if manual { toast.show("⚠️ 无法连接到 \(friend.addressText)") }
            return
        }
        beginOutgoingVisit(targetName: friend.name, link: link, manual: manual)
    }

    private func beginOutgoingVisit(targetName: String, link: VisitLink, manual: Bool) {
        guard let residentEngine else {
            link.close()
            return
        }
        if residentEngine.isHidden {
            residentEngine.showPet(playGreeting: false)
        }

        let timeout = DispatchWorkItem { [weak self, weak link] in
            guard let self, let link else { return }
            guard case .knocking(let name, let currentLink, _) = self.outgoing, currentLink === link else { return }
            self.outgoing = .idle
            link.close()
            if manual {
                self.toast.show("⏱️ 敲 \(name) 的门没有回应")
            }
            self.onStateChanged?()
        }
        outgoing = .knocking(targetName: targetName, link: link, timeout: timeout)
        DispatchQueue.main.asyncAfter(deadline: .now() + 7.5, execute: timeout)
        onStateChanged?()

        let profile = currentProfile(includePackFingerprint: true)
        link.onReady = { [weak link] in
            link?.send(.knock(profile: profile, version: VisitMessage.currentProtocolVersion))
        }
        link.onMessage = { [weak self, weak link] msg in
            guard let self, let link else { return }
            self.handleOutgoingMessage(msg, link: link, manual: manual)
        }
        link.onClose = { [weak self, weak link] in
            guard let self, let link else { return }
            self.handleOutgoingClose(link: link, manual: manual)
        }
    }

    private func handleOutgoingMessage(_ message: VisitMessage, link: VisitLink, manual: Bool) {
        switch message {
        case .answering:
            guard case .knocking(let targetName, let activeLink, let oldTimeout) = outgoing, activeLink === link else { return }
            oldTimeout.cancel()
            let extendedTimeout = DispatchWorkItem { [weak self, weak link] in
                guard let self, let link else { return }
                guard case .knocking(let name, let cur, _) = self.outgoing, cur === link else { return }
                self.outgoing = .idle
                link.close()
                if manual {
                    self.toast.show("⏱️ \(name) 暂时没来开门")
                }
                self.onStateChanged?()
            }
            outgoing = .knocking(targetName: targetName, link: link, timeout: extendedTimeout)
            DispatchQueue.main.asyncAfter(deadline: .now() + 28.0, execute: extendedTimeout)
            if manual {
                toast.show("🔔 正在敲 \(targetName) 的门，等待同意…")
            }

        case .busy(let reason):
            guard case .knocking(let targetName, let activeLink, let timeout) = outgoing, activeLink === link else { return }
            timeout.cancel()
            outgoing = .idle
            link.close()
            if manual {
                switch reason {
                case "self":     toast.show("😄 这是你自己的电脑哦，请填写朋友的地址")
                case "dnd":      toast.show("🚪 \(targetName) 开启了勿扰模式")
                case "declined": toast.show("🚪 \(targetName) 这会儿不太方便接待")
                case "full":     toast.show("🐾 \(targetName) 桌面上已经有好多小伙伴的宠物啦")
                default:         toast.show("🚪 \(targetName) 暂时没法接待串门")
                }
            }
            onStateChanged?()

        case .requestPack(let reqPackID):
            guard let residentEngine,
                  case .knocking(let targetName, let activeLink, let oldTimeout) = outgoing,
                  activeLink === link else { return }
            oldTimeout.cancel()
            let pack = residentEngine.currentPack
            guard reqPackID == pack.id else {
                outgoing = .idle
                link.send(.packFailed(reason: "pack_mismatch"), thenClose: true)
                onStateChanged?()
                return
            }
            let fpInfo = PetPackStore.shared.packFingerprint(for: pack)
            let sender = VisitPackSender(pack: pack, fingerprint: fpInfo.fingerprint, link: link)
            let makeSyncTimeout: () -> DispatchWorkItem = { [weak self, weak link] in
                DispatchWorkItem { [weak self, weak link] in
                    guard let self, let link else { return }
                    guard case .syncingPack(let name, let cur, let curSender, _) = self.outgoing, cur === link else { return }
                    curSender.cancel()
                    self.outgoing = .idle
                    link.close()
                    if manual {
                        self.toast.show("⏱️ 向 \(name) 同步宠物形象超时")
                    }
                    self.onStateChanged?()
                }
            }
            let syncTimeout = makeSyncTimeout()
            outgoing = .syncingPack(targetName: targetName, link: link, sender: sender, timeout: syncTimeout)
            DispatchQueue.main.asyncAfter(deadline: .now() + 30.0, execute: syncTimeout)

            let sizeMB = max(1, (fpInfo.totalBytes + 524_288) / 1_048_576)
            toast.show("📦 首次串门，正在同步 \(currentProfile().petName) 给 \(targetName)（约 \(sizeMB) MB）…", duration: 4.5)
            onStateChanged?()

            var lastWatchdogBump = Date()
            sender.onProgress = { [weak self, weak link] _, _ in
                guard let self, let link else { return }
                let now = Date()
                guard now.timeIntervalSince(lastWatchdogBump) >= 2.0 else { return }
                lastWatchdogBump = now
                guard case .syncingPack(let name, let cur, let curSender, let prevTimeout) = self.outgoing, cur === link else { return }
                prevTimeout.cancel()
                let nextTimeout = makeSyncTimeout()
                self.outgoing = .syncingPack(targetName: name, link: link, sender: curSender, timeout: nextTimeout)
                DispatchQueue.main.asyncAfter(deadline: .now() + 30.0, execute: nextTimeout)
            }
            sender.onFinished = { [weak self, weak link] result in
                guard let self, let link else { return }
                if case .failure = result,
                   case .syncingPack(let name, let cur, _, let curTimeout) = self.outgoing,
                   cur === link {
                    curTimeout.cancel()
                    self.outgoing = .idle
                    link.send(.packFailed(reason: "send_error"), thenClose: true)
                    if manual {
                        self.toast.show("⚠️ 同步宠物形象给 \(name) 失败")
                    }
                    self.onStateChanged?()
                }
            }
            sender.start()

        case .packFailed(let reason):
            switch outgoing {
            case .syncingPack(let targetName, let activeLink, let sender, let timeout) where activeLink === link:
                sender.cancel()
                timeout.cancel()
                outgoing = .idle
                link.close()
                if manual {
                    let detail = (reason == "too_large") ? "素材包超过大小上限" : "对方接收失败"
                    toast.show("⚠️ 同步给 \(targetName) 未成功（\(detail)）")
                }
                onStateChanged?()
            case .knocking(let targetName, let activeLink, let timeout) where activeLink === link:
                timeout.cancel()
                outgoing = .idle
                link.close()
                if manual {
                    toast.show("⚠️ 与 \(targetName) 同步形象失败")
                }
                onStateChanged?()
            default:
                break
            }

        case .welcome(let hostName, _):
            guard let residentEngine else { return }
            let targetName: String
            switch outgoing {
            case .knocking(let name, let activeLink, let timeout) where activeLink === link:
                timeout.cancel()
                targetName = name
            case .syncingPack(let name, let activeLink, let sender, let timeout) where activeLink === link:
                sender.cancel()
                timeout.cancel()
                targetName = name
            default:
                return
            }
            let cleanHost = VisitPetProfile.cleanLabel(hostName, maxLength: 16, fallback: targetName)
            let exitRight = residentEngine.preferredVisitExitRight()
            outgoing = .walkingOut(hostName: cleanHost, exitRight: exitRight, link: link)
            onStateChanged?()

            let petName = currentProfile().petName
            residentEngine.beginWalkOutForVisit(
                exitRight: exitRight,
                bannerText: "🐾 去 \(cleanHost) 家串门啦~"
            ) { [weak self, weak link] in
                guard let self, let link else { return }
                guard case .walkingOut(let curHost, let curExitRight, let curLink) = self.outgoing,
                      curLink === link else { return }
                NSLog("[PawMate] Outgoing pet cleared screen edge (exitRight=\(curExitRight)); sending .enter to \(curHost)")
                // Exited right edge -> enter from left edge on host Mac (and vice versa)
                link.send(.enter(fromRight: !curExitRight))
                let pingTimer = Timer.scheduledTimer(withTimeInterval: 12.0, repeats: true) { [weak link] _ in
                    link?.send(.ping)
                }
                self.outgoing = .away(
                    hostName: curHost,
                    exitRight: curExitRight,
                    link: link,
                    pingTimer: pingTimer
                )
                self.toast.show("🐾 \(petName) 已经到 \(curHost) 家串门啦")
                self.onStateChanged?()
            }

        case .happened(let interaction, let actorName):
            guard case .away(let hostName, _, let activeLink, _) = outgoing, activeLink === link else { return }
            let actor = VisitPetProfile.cleanLabel(actorName, maxLength: 16, fallback: hostName)
            let treat = residentEngine?.currentPack.manifest.treat
            toast.show(interaction.ownerFeedbackText(petName: currentProfile().petName, actorName: actor, treat: treat))

        case .bye:
            switch outgoing {
            case .away(let hostName, let exitRight, let activeLink, let timer) where activeLink === link:
                timer.invalidate()
                outgoing = .idle
                link.close()
                returnResidentHome(fromRight: exitRight, toastText: "🏠 \(currentProfile().petName) 从 \(hostName) 家玩完回来啦~")
            case .walkingOut(_, _, let activeLink) where activeLink === link:
                outgoing = .idle
                link.close()
                residentEngine?.cancelWalkOutIfPossible()
                onStateChanged?()
            default:
                break
            }

        case .ping:
            link.send(.pong)

        case .pong, .knock, .enter, .recall, .packStart, .packChunk, .packComplete:
            break
        }
    }

    private func handleOutgoingClose(link: VisitLink, manual: Bool) {
        switch outgoing {
        case .idle:
            break
        case .knocking(let targetName, let activeLink, let timeout) where activeLink === link:
            timeout.cancel()
            outgoing = .idle
            if manual {
                toast.show("📡 没连上 \(targetName)，请确认对方已打开萌爪桌宠或串门版且网络互通")
            }
            onStateChanged?()
        case .syncingPack(let targetName, let activeLink, let sender, let timeout) where activeLink === link:
            sender.cancel()
            timeout.cancel()
            outgoing = .idle
            if manual {
                toast.show("📡 与 \(targetName) 的连接中断，形象同步已取消")
            }
            onStateChanged?()
        case .walkingOut(_, _, let activeLink) where activeLink === link:
            outgoing = .idle
            residentEngine?.cancelWalkOutIfPossible()
            if manual {
                toast.show("📡 连接中断，\(currentProfile().petName)先留在家里啦")
            }
            onStateChanged?()
        case .away(let hostName, let exitRight, let activeLink, let timer) where activeLink === link:
            timer.invalidate()
            outgoing = .idle
            returnResidentHome(fromRight: exitRight, toastText: "🏠 \(currentProfile().petName) 从 \(hostName) 家回来啦~")
        default:
            break
        }
    }

    func recallResident(silent: Bool = false, walkBackIn: Bool = true) {
        switch outgoing {
        case .idle:
            if (residentEngine?.isAwayVisiting ?? false) && walkBackIn {
                returnResidentHome(fromRight: true, toastText: silent ? nil : "🏠 \(currentProfile().petName)回来啦~")
            }
        case .knocking(_, let link, let timeout):
            timeout.cancel()
            outgoing = .idle
            link.close()
            onStateChanged?()
        case .syncingPack(_, let link, let sender, let timeout):
            sender.cancel()
            timeout.cancel()
            outgoing = .idle
            link.send(.recall, thenClose: true)
            onStateChanged?()
        case .walkingOut(_, _, let link):
            outgoing = .idle
            link.send(.recall, thenClose: true)
            residentEngine?.cancelWalkOutIfPossible()
            onStateChanged?()
        case .away(let hostName, let exitRight, let link, let timer):
            timer.invalidate()
            outgoing = .idle
            link.send(.recall, thenClose: true)
            if walkBackIn {
                returnResidentHome(
                    fromRight: exitRight,
                    toastText: silent ? nil : "🏠 已把 \(currentProfile().petName) 从 \(hostName) 家叫回来啦~"
                )
            } else {
                onStateChanged?()
            }
        }
    }

    private func returnResidentHome(fromRight: Bool, toastText: String?) {
        guard let residentEngine else { return }
        lastAutoVisitAt = Date()
        nextAutoVisitCooldown = TimeInterval.random(in: Self.autoVisitCooldownRange)
        residentEngine.beginWalkInFromVisit(
            fromRight: fromRight,
            bannerText: "🏠 回家啦~"
        )
        if let toastText {
            toast.show(toastText)
        }
        onStateChanged?()
    }

    private func maybeStartAutonomousVisit() {
        guard !isGuestOnlyMode, isEnabled, autoVisitEnabled, outgoing.isIdle, incomingSessions.isEmpty else { return }
        guard Date().timeIntervalSince(lastAutoVisitAt) >= nextAutoVisitCooldown else { return }
        let openPeers = network.peers.filter { $0.door == .open }
        guard !openPeers.isEmpty else { return }

        // Even when cooldown is ready, roll gently so visits feel spontaneous rather than clockwork
        guard Double.random(in: 0...1) < 0.30 else { return }
        lastAutoVisitAt = Date()
        nextAutoVisitCooldown = TimeInterval.random(in: Self.autoVisitCooldownRange)
        if let target = openPeers.randomElement() {
            sendResidentToVisit(peer: target, manual: false)
        }
    }

    // MARK: - Incoming Visitor Hosting (Machine B)

    private func handleIncomingLink(_ link: VisitLink) {
        guard isEnabled else {
            link.send(.busy(reason: "disabled"), thenClose: true)
            return
        }

        let session = IncomingSession(link: link)
        incomingSessions[session.id] = session

        let timer = DispatchWorkItem { [weak self, weak session] in
            guard let self, let session, !session.entered else { return }
            self.finishIncomingSession(session, sendBye: false, reason: "timeout")
        }
        session.handshakeTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 18.0, execute: timer)

        link.onMessage = { [weak self, weak session] msg in
            guard let self, let session else { return }
            self.handleIncomingMessage(msg, session: session)
        }
        link.onClose = { [weak self, weak session] in
            guard let self, let session else { return }
            self.handleIncomingClose(session: session)
        }
    }

    private func handleIncomingMessage(_ message: VisitMessage, session: IncomingSession) {
        switch message {
        case .knock(let profile, let version):
            session.profile = profile
            session.protocolVersion = version
            // Prevent accidentally sending a pet to our own Mac over loopback/Tailscale IP
            if profile.peerID == network.selfPeerID {
                session.link?.send(.busy(reason: "self"), thenClose: true)
                return
            }
            // Reject duplicate visitor from the same peer
            let alreadyHere = incomingSessions.values.contains { other in
                other !== session && other.profile?.peerID == profile.peerID
            }
            if alreadyHere {
                session.link?.send(.busy(reason: "duplicate"), thenClose: true)
                return
            }
            let activeOrAcceptedCount = incomingSessions.values.filter { $0 !== session && ($0.accepted || $0.entered) }.count
            if activeOrAcceptedCount >= Self.maxConcurrentVisitors {
                session.link?.send(.busy(reason: "full"), thenClose: true)
                return
            }

            switch doorMode {
            case .dnd:
                session.link?.send(.busy(reason: "dnd"), thenClose: true)
            case .open:
                acceptIncomingSession(session)
            case .knock:
                if isAskingKnockPermission {
                    session.link?.send(.busy(reason: "busy"), thenClose: true)
                    return
                }
                session.link?.send(.answering)
                session.handshakeTimer?.cancel()
                let extended = DispatchWorkItem { [weak self, weak session] in
                    guard let self, let session, !session.entered else { return }
                    self.finishIncomingSession(session, sendBye: false, reason: "timeout")
                }
                session.handshakeTimer = extended
                DispatchQueue.main.asyncAfter(deadline: .now() + 35.0, execute: extended)
                askHostPermission(for: session, profile: profile)
            }

        case .packStart(let packID, let fingerprint, let totalBytes, let fileCount):
            guard session.isSyncingPack, let receiver = session.packReceiver else { return }
            resetIncomingSyncWatchdog(session)
            receiver.handleStart(packID: packID, fingerprint: fingerprint, totalBytes: totalBytes, fileCount: fileCount)

        case .packChunk(let path, let offset, let data, let eof):
            guard session.isSyncingPack, let receiver = session.packReceiver else { return }
            resetIncomingSyncWatchdog(session)
            receiver.handleChunk(path: path, offset: offset, base64Data: data, eof: eof)

        case .packComplete(let packID, let fingerprint):
            guard session.isSyncingPack, let receiver = session.packReceiver else { return }
            resetIncomingSyncWatchdog(session)
            receiver.handleComplete(packID: packID, fingerprint: fingerprint)

        case .packFailed:
            guard session.isSyncingPack else { return }
            session.packReceiver?.cancel()
            session.packReceiver = nil
            session.isSyncingPack = false
            finishIncomingSession(session, sendBye: false, reason: "pack_failed")

        case .enter(let fromRight):
            guard session.accepted, !session.isSyncingPack, !session.entered, let profile = session.profile else { return }
            NSLog("[PawMate] Incoming .enter(fromRight=\(fromRight)) for \(profile.badgeText) pack=\(profile.packID)")
            session.handshakeTimer?.cancel()
            session.handshakeTimer = nil
            session.entered = true
            spawnVisitorEngine(for: session, profile: profile, fromRight: fromRight)

        case .recall, .bye:
            session.byeAlreadySent = true
            if let ve = session.visitorEngine {
                ve.departVisitorNow(bannerText: nil)
            } else {
                finishIncomingSession(session, sendBye: false, reason: "recalled")
            }

        case .ping:
            session.link?.send(.pong)

        case .pong, .welcome, .answering, .busy, .happened, .requestPack:
            break
        }
    }

    private func resetIncomingSyncWatchdog(_ session: IncomingSession) {
        session.handshakeTimer?.cancel()
        let timer = DispatchWorkItem { [weak self, weak session] in
            guard let self, let session, session.isSyncingPack, !session.entered else { return }
            NSLog("[PawMate] Incoming pack sync timed out for \(session.profile?.packID ?? "?")")
            session.link?.send(.packFailed(reason: "timeout"), thenClose: true)
            self.finishIncomingSession(session, sendBye: false, reason: "sync_timeout")
        }
        session.handshakeTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 30.0, execute: timer)
    }

    private func acceptIncomingSession(_ session: IncomingSession) {
        guard incomingSessions[session.id] != nil else { return }
        session.accepted = true

        // On-demand PetPack auto-sync: if a v2 visitor brings a custom pack not yet bundled or cached locally,
        // stream it once over the same TCP link into `VisitorCache/` before sending `.welcome`!
        if session.protocolVersion >= 2,
           let profile = session.profile,
           VisitPackSyncRules.isValidPackID(profile.packID),
           !PetPackStore.shared.hasPackAvailableForVisitor(id: profile.packID, fingerprint: profile.packFingerprint) {
            let receiver = VisitPackReceiver(
                expectedPackID: profile.packID,
                sessionID: session.id,
                cacheRoot: PetPackStore.shared.visitorCacheDirectory
            )
            session.packReceiver = receiver
            session.isSyncingPack = true
            resetIncomingSyncWatchdog(session)

            receiver.onInstalled = { [weak self, weak session] finalURL, fingerprint in
                guard let self, let session, self.incomingSessions[session.id] != nil else { return }
                session.packReceiver = nil
                session.isSyncingPack = false
                PetPackStore.shared.registerVisitorPack(at: finalURL, fingerprint: fingerprint)
                NSLog("[PawMate] Synced & cached visitor pack '\(profile.packID)' -> sending .welcome")
                self.sendWelcomeAndWaitForEnter(session)
            }
            receiver.onFailed = { [weak self, weak session] reason in
                guard let self, let session, self.incomingSessions[session.id] != nil else { return }
                NSLog("[PawMate] Visitor pack sync failed for '\(profile.packID)': \(reason)")
                session.packReceiver = nil
                session.isSyncingPack = false
                session.link?.send(.packFailed(reason: reason), thenClose: true)
                self.finishIncomingSession(session, sendBye: false, reason: "pack_failed_\(reason)")
            }

            let sizeNote: String = {
                guard let bytes = profile.packByteSize, bytes > 0 else { return "" }
                let mb = max(1, (bytes + 524_288) / 1_048_576)
                return "（约 \(mb) MB）"
            }()
            toast.show("📦 首次接待，正在接收 \(profile.ownerName) 家 \(profile.petName) 的形象包\(sizeNote)…", duration: 4.5)
            session.link?.send(.requestPack(packID: profile.packID))
            return
        }

        sendWelcomeAndWaitForEnter(session)
    }

    private func sendWelcomeAndWaitForEnter(_ session: IncomingSession) {
        guard incomingSessions[session.id] != nil else { return }
        // Give the departing pet plenty of time to wake up, jump off a window, and walk across wide monitors
        session.handshakeTimer?.cancel()
        let enterTimer = DispatchWorkItem { [weak self, weak session] in
            guard let self, let session, !session.entered else { return }
            NSLog("[PawMate] Incoming session timed out waiting for .enter")
            self.finishIncomingSession(session, sendBye: false, reason: "timeout")
        }
        session.handshakeTimer = enterTimer
        DispatchQueue.main.asyncAfter(deadline: .now() + 35.0, execute: enterTimer)
        session.link?.send(.welcome(hostName: ownerName, version: VisitMessage.currentProtocolVersion))
    }

    private func askHostPermission(for session: IncomingSession, profile: VisitPetProfile) {
        isAskingKnockPermission = true
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "🔔 有小伙伴的宠物来敲门啦！"
        alert.informativeText = "\(profile.ownerName) 家的「\(profile.petName)」想来你的桌面串门玩一会儿，放它进来吗？"
        alert.addButton(withTitle: "放它进来")
        alert.addButton(withTitle: "正在忙")
        let response = alert.runModal()
        isAskingKnockPermission = false

        guard incomingSessions[session.id] != nil else { return }
        if response == .alertFirstButtonReturn {
            acceptIncomingSession(session)
        } else {
            session.link?.send(.busy(reason: "declined"), thenClose: true)
            finishIncomingSession(session, sendBye: false, reason: "declined")
        }
    }

    private func spawnVisitorEngine(
        for session: IncomingSession,
        profile: VisitPetProfile,
        fromRight: Bool,
        stayDurationOverride: TimeInterval? = nil
    ) {
        let stayDuration = stayDurationOverride ?? TimeInterval.random(in: Self.visitorStayDurationRange)
        let targetDisplay = residentEngine?.currentDisplayID ?? (NSScreen.main ?? NSScreen.screens.first)?.displayID
        let visitorSize = profile.sizePreset.flatMap(PetSizePreset.init(rawValue:))
            ?? residentEngine?.sizePreset
            ?? hostSizePreset
        let ve = PetEngine(
            role: .visitor(profile: profile, stayDuration: stayDuration),
            initialPackID: profile.packID,
            initialSizePreset: visitorSize,
            targetDisplayID: targetDisplay
        )
        ve.allowWindowPerching = residentEngine?.allowWindowPerching ?? hostAllowWindowPerching
        ve.alwaysClickThroughEnabled = residentEngine?.alwaysClickThroughEnabled ?? hostAlwaysClickThrough

        ve.residentFootCenterProvider = { [weak self] in
            guard let resident = self?.residentEngine, !resident.isHidden, !resident.isAwayVisiting else { return nil }
            return resident.currentFootCenter
        }
        ve.onVisitorArrivedOnScreen = { [weak self, weak ve] visitorX in
            guard let self, let ve else { return }
            self.residentEngine?.greetVisitor(at: visitorX)
            self.choreographer.handleVisitorArrived(ve)
        }
        ve.onVisitorInteraction = { [weak self, weak session, weak ve] kind in
            guard let self, let session else { return }
            self.notifyOwnerOfInteraction(session: session, kind: kind)
            if let ve, (kind == .pet || kind == .feed) {
                self.choreographer.handleHumanInteracted(with: ve)
            }
        }
        ve.onRequestSocialFarewell = { [weak self, weak ve] onReadyToWalkOut in
            guard let self, let ve else { return false }
            return self.choreographer.beginFarewell(for: ve, onReadyToWalkOut: onReadyToWalkOut)
        }
        ve.onVisitorRequestContextMenu = { [weak self, weak session] in
            guard let self, let session else { return NSMenu() }
            return self.buildVisitorContextMenu(for: session)
        }
        ve.onVisitorDeparted = { [weak self, weak session] in
            guard let self, let session else { return }
            self.finishIncomingSession(session, sendBye: !session.byeAlreadySent, reason: "done")
        }

        session.visitorEngine = ve
        choreographer.attachVisitor(ve)
        if session.link != nil {
            session.pingTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak session] _ in
                session?.link?.send(.ping)
            }
        }

        // Step cleanly onto the screen within ~2.5-3.5s so arrival greeting triggers briskly while resident is nearby!
        var targetX: CGFloat?
        if let resident = residentEngine, !resident.isHidden && !resident.isAwayVisiting {
            let vf = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
            let rx = resident.currentFootCenter.x
            let desired = fromRight ? (rx + 185) : (rx - 185)
            // Cap initial edge walk-in to ~340pt from entry bezel so resident & visitor quickly meet in the middle
            let maxWalkIn = fromRight ? max(vf.minX + 180, vf.maxX - 340) : min(vf.maxX - 180, vf.minX + 340)
            targetX = fromRight ? max(desired, maxWalkIn) : min(desired, maxWalkIn)
        }

        ve.beginWalkInFromVisit(
            fromRight: fromRight,
            targetX: targetX,
            bannerText: nil
        )
        if !session.isLocalCompanion {
            toast.show("🐾 \(profile.ownerName) 家的 \(profile.petName) 来串门啦~")
        }
        onStateChanged?()
    }

    private func handleIncomingClose(session: IncomingSession) {
        session.handshakeTimer?.cancel()
        session.handshakeTimer = nil
        session.pingTimer?.invalidate()
        session.pingTimer = nil
        session.packReceiver?.cancel()
        session.packReceiver = nil
        session.isSyncingPack = false
        session.byeAlreadySent = true

        if let ve = session.visitorEngine {
            // Walk smoothly off screen instead of vanishing mid-frame!
            ve.departVisitorNow(bannerText: nil)
        } else {
            incomingSessions.removeValue(forKey: session.id)
            onStateChanged?()
        }
    }

    private func finishIncomingSession(_ session: IncomingSession, sendBye: Bool, reason: String) {
        session.handshakeTimer?.cancel()
        session.handshakeTimer = nil
        session.pingTimer?.invalidate()
        session.pingTimer = nil
        session.packReceiver?.cancel()
        session.packReceiver = nil
        session.isSyncingPack = false

        if sendBye && !session.byeAlreadySent {
            session.byeAlreadySent = true
            session.link?.send(.bye(reason: reason), thenClose: true)
        } else {
            session.link?.close()
        }

        if let ve = session.visitorEngine {
            choreographer.detachVisitor(ve)
            ve.teardown()
        }
        session.visitorEngine = nil
        incomingSessions.removeValue(forKey: session.id)
        onStateChanged?()
    }

    private func dismissAllVisitors(reason: String, immediate: Bool = false) {
        let all = Array(incomingSessions.values)
        for session in all {
            if immediate || session.visitorEngine == nil {
                finishIncomingSession(session, sendBye: true, reason: reason)
            } else {
                session.byeAlreadySent = true
                session.link?.send(.bye(reason: reason), thenClose: true)
                session.visitorEngine?.departVisitorNow(bannerText: nil)
            }
        }
    }

    // MARK: - Host Interactions & Visitor Context Menu

    private func notifyOwnerOfInteraction(session: IncomingSession, kind: VisitInteractionKind) {
        session.link?.send(.happened(interaction: kind, actorName: ownerName))
    }

    func performHostAction(_ kind: VisitInteractionKind, onSessionID sessionID: String) {
        guard let session = incomingSessions[sessionID], let ve = session.visitorEngine else { return }
        notifyOwnerOfInteraction(session: session, kind: kind)
        ve.receiveHostTreat(kind: kind)
        if kind == .pet || kind == .feed {
            choreographer.handleHumanInteracted(with: ve)
        }
    }

    func buildVisitorContextMenu(for session: IncomingSession) -> NSMenu {
        let menu = NSMenu()
        let title = session.profile?.badgeText ?? "串门小宠"
        let emoji = session.visitorEngine?.currentPack.manifest.ui.statusBarEmoji ?? "🐾"
        let header = NSMenuItem(title: "\(emoji) 来访：\(title)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        let petItem = NSMenuItem(title: "摸摸头", action: #selector(menuPetVisitor(_:)), keyEquivalent: "")
        petItem.target = self
        petItem.representedObject = session.id
        menu.addItem(petItem)

        let feedLabel = session.visitorEngine?.currentPack.manifest.treat.label
            ?? session.profile?.treatLabel
            ?? "喂零食"
        let feedItem = NSMenuItem(title: feedLabel, action: #selector(menuFeedVisitor(_:)), keyEquivalent: "")
        feedItem.target = self
        feedItem.representedObject = session.id
        menu.addItem(feedItem)

        menu.addItem(.separator())

        let homeItem = NSMenuItem(title: "送它回家", action: #selector(menuSendVisitorHome(_:)), keyEquivalent: "")
        homeItem.target = self
        homeItem.representedObject = session.id
        menu.addItem(homeItem)

        return menu
    }

    @objc private func menuPetVisitor(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        performHostAction(.pet, onSessionID: id)
    }

    @objc private func menuFeedVisitor(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        performHostAction(.feed, onSessionID: id)
    }

    @objc private func menuSendVisitorHome(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        performHostAction(.sendHome, onSessionID: id)
    }

    // MARK: - Identity Settings Dialog

    func presentIdentityEditor() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        if isGuestOnlyMode {
            alert.messageText = "🏷️ 设置你的称呼"
            alert.informativeText = "你摸摸头或喂零食时，对方电脑会收到互动回执提示。"
            alert.addButton(withTitle: "保存")
            alert.addButton(withTitle: "取消")

            let container = NSView(frame: NSRect(x: 0, y: 0, width: 290, height: 36))
            let ownerLabel = NSTextField(labelWithString: "你的称呼：")
            ownerLabel.frame = NSRect(x: 0, y: 6, width: 78, height: 22)
            let ownerField = NSTextField(frame: NSRect(x: 82, y: 4, width: 206, height: 24))
            ownerField.placeholderString = Self.defaultOwnerName()
            ownerField.stringValue = ownerName
            container.addSubview(ownerLabel)
            container.addSubview(ownerField)
            alert.accessoryView = container

            if alert.runModal() == .alertFirstButtonReturn {
                ownerName = ownerField.stringValue
                toast.show("✅ 已更新称呼：\(ownerName)")
            }
            return
        }

        alert.messageText = "🏷️ 设置串门昵称与主人称呼"
        alert.informativeText = "去小伙伴电脑串门时，对方宠物头顶会显示这里的名字。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 290, height: 74))

        let petLabel = NSTextField(labelWithString: "宠物昵称：")
        petLabel.frame = NSRect(x: 0, y: 44, width: 78, height: 22)
        let petField = NSTextField(frame: NSRect(x: 82, y: 42, width: 206, height: 24))
        petField.placeholderString = residentEngine?.currentPack.manifest.shortName ?? "萌爪"
        petField.stringValue = customPetName

        let ownerLabel = NSTextField(labelWithString: "主人称呼：")
        ownerLabel.frame = NSRect(x: 0, y: 10, width: 78, height: 22)
        let ownerField = NSTextField(frame: NSRect(x: 82, y: 8, width: 206, height: 24))
        ownerField.placeholderString = Self.defaultOwnerName()
        ownerField.stringValue = ownerName

        container.addSubview(petLabel)
        container.addSubview(petField)
        container.addSubview(ownerLabel)
        container.addSubview(ownerField)
        alert.accessoryView = container

        if alert.runModal() == .alertFirstButtonReturn {
            let rawPet = petField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            customPetName = rawPet.isEmpty ? "" : VisitPetProfile.cleanLabel(rawPet, maxLength: 16, fallback: "")
            ownerName = ownerField.stringValue
            toast.show("✅ 已更新串门名片：\(currentProfile().badgeText)")
        }
    }
}
