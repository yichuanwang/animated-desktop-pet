import Darwin
import Foundation
import Network

/// A single TCP NDJSON connection between two Macs for one LAN or Tailscale visit session.
/// Supports both outbound `NWConnection` links (Bonjour endpoints / Tailscale host:port) and
/// kernel-accepted POSIX TCP sockets (avoiding macOS `NWListener` hangs on Tailscale `utun` interfaces).
/// All callbacks (`onReady`, `onMessage`, `onClose`) execute on the main queue.
final class VisitLink {
    var onReady: (() -> Void)?
    var onMessage: ((VisitMessage) -> Void)?
    var onClose: (() -> Void)?

    private(set) var didConnect = false
    private var readBuffer = Data()
    private var closed = false

    // Outbound NWConnection backend
    private let connection: NWConnection?
    private var waitingWorkItem: DispatchWorkItem?

    // Inbound kernel POSIX socket backend (reliable on lo0, LAN en*, AND Tailscale utun*)
    private var socketFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var writeBuffer = Data()
    private var writeCompletions: [(endOffset: Int, handler: (Bool) -> Void)] = []
    private var totalSocketBytesQueued: Int = 0
    private var totalSocketBytesWritten: Int = 0
    private var closeAfterWriteFlush = false

    init(connection: NWConnection) {
        self.connection = connection
    }

    init(acceptedFD: Int32) {
        self.connection = nil
        self.socketFD = acceptedFD
        Self.configureAcceptedSocket(acceptedFD)
    }

    deinit {
        if socketFD >= 0 && readSource == nil && writeSource == nil {
            Darwin.close(socketFD)
            socketFD = -1
        }
    }

    private static func configureAcceptedSocket(_ fd: Int32) {
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    func start() {
        if let connection {
            startNWConnection(connection)
        } else if socketFD >= 0 {
            startAcceptedSocket()
        }
    }

    func send(_ message: VisitMessage, thenClose: Bool = false) {
        send(message, thenClose: thenClose, completion: nil)
    }

    func send(_ message: VisitMessage, thenClose: Bool = false, completion: ((Bool) -> Void)?) {
        guard !closed, let data = message.encodedLine() else {
            completion?(false)
            if thenClose { close() }
            return
        }
        if let connection {
            connection.send(content: data, completion: .contentProcessed { [weak self] error in
                DispatchQueue.main.async {
                    guard let self else {
                        completion?(false)
                        return
                    }
                    let ok = (error == nil) && !self.closed
                    completion?(ok)
                    if error != nil || thenClose {
                        self.close()
                    }
                }
            })
        } else if socketFD >= 0 {
            writeBuffer.append(data)
            totalSocketBytesQueued += data.count
            if let completion {
                writeCompletions.append((endOffset: totalSocketBytesQueued, handler: completion))
            }
            if thenClose {
                closeAfterWriteFlush = true
            }
            flushSocketWrites()
        } else {
            completion?(false)
        }
    }

    func close() {
        guard !closed else { return }
        connection?.cancel()
        finish()
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        waitingWorkItem?.cancel()
        waitingWorkItem = nil

        if let ws = writeSource {
            writeSource = nil
            ws.cancel()
        }
        if let rs = readSource {
            readSource = nil
            rs.cancel()
        } else if socketFD >= 0 {
            Darwin.close(socketFD)
            socketFD = -1
        }
        writeBuffer.removeAll(keepingCapacity: false)
        let pendingCompletions = writeCompletions
        writeCompletions.removeAll()
        for item in pendingCompletions {
            item.handler(false)
        }

        onReady = nil
        onMessage = nil
        let handler = onClose
        onClose = nil
        handler?()
    }

    // MARK: - NWConnection Backend (Outbound)

    private func startNWConnection(_ conn: NWConnection) {
        conn.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async {
                guard let self, !self.closed else { return }
                switch state {
                case .ready:
                    self.waitingWorkItem?.cancel()
                    self.waitingWorkItem = nil
                    let firstReady = !self.didConnect
                    self.didConnect = true
                    if firstReady {
                        self.onReady?()
                    }
                case .waiting:
                    // Give L3 VPNs (Tailscale tunnel wakeup / MagicDNS resolution) a brief grace window
                    // before failing fast on unreachable hosts or blocked firewalls.
                    if self.waitingWorkItem == nil {
                        let work = DispatchWorkItem { [weak self] in
                            guard let self, !self.closed, !self.didConnect else { return }
                            self.close()
                        }
                        self.waitingWorkItem = work
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8, execute: work)
                    }
                case .failed, .cancelled:
                    self.finish()
                default:
                    break
                }
            }
        }
        conn.start(queue: .main)
        nwReceiveLoop(conn)
    }

    private func nwReceiveLoop(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            DispatchQueue.main.async {
                guard let self, !self.closed else { return }
                if let data, !data.isEmpty {
                    self.readBuffer.append(data)
                    for msg in VisitMessage.drain(&self.readBuffer) {
                        self.onMessage?(msg)
                        if self.closed { return }
                    }
                }
                if isComplete || error != nil {
                    self.finish()
                } else {
                    self.nwReceiveLoop(conn)
                }
            }
        }
    }

    // MARK: - Kernel POSIX Socket Backend (Inbound)

    private func startAcceptedSocket() {
        let fd = socketFD
        let rs = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        rs.setEventHandler { [weak self] in
            self?.handleSocketReadable()
        }
        rs.setCancelHandler { [weak self] in
            if let self, self.socketFD >= 0 {
                Darwin.close(self.socketFD)
                self.socketFD = -1
            } else if fd >= 0 {
                Darwin.close(fd)
            }
        }
        readSource = rs
        didConnect = true
        rs.resume()

        DispatchQueue.main.async { [weak self] in
            guard let self, !self.closed else { return }
            self.onReady?()
        }
    }

    private func handleSocketReadable() {
        guard !closed, socketFD >= 0 else { return }
        var tmp = [UInt8](repeating: 0, count: 64 * 1024)
        while !closed && socketFD >= 0 {
            let n = Darwin.read(socketFD, &tmp, tmp.count)
            if n > 0 {
                readBuffer.append(contentsOf: tmp.prefix(n))
                for msg in VisitMessage.drain(&readBuffer) {
                    onMessage?(msg)
                    if closed { return }
                }
            } else if n == 0 {
                finish()
                return
            } else {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK {
                    return
                }
                if err == EINTR {
                    continue
                }
                finish()
                return
            }
        }
    }

    private func flushSocketWrites() {
        guard !closed, socketFD >= 0 else { return }
        while !writeBuffer.isEmpty {
            let written: Int = writeBuffer.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.write(socketFD, base, writeBuffer.count)
            }
            if written > 0 {
                writeBuffer.removeFirst(written)
                totalSocketBytesWritten += written
                while let first = writeCompletions.first, totalSocketBytesWritten >= first.endOffset {
                    writeCompletions.removeFirst()
                    first.handler(true)
                    if closed { return }
                }
            } else if written < 0 {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK {
                    armWriteSourceIfNeeded()
                    return
                }
                finish()
                return
            } else {
                break
            }
        }
        if let ws = writeSource {
            writeSource = nil
            ws.cancel()
        }
        if writeBuffer.isEmpty && closeAfterWriteFlush {
            finish()
        }
    }

    private func armWriteSourceIfNeeded() {
        guard writeSource == nil, !closed, socketFD >= 0 else { return }
        let ws = DispatchSource.makeWriteSource(fileDescriptor: socketFD, queue: .main)
        ws.setEventHandler { [weak self] in
            self?.flushSocketWrites()
        }
        writeSource = ws
        ws.resume()
    }
}

/// Discovered colleague Mac running PawMate on the same LAN via Bonjour `_zhumipet._tcp`.
struct VisitPeer: Equatable {
    let id: String
    let petName: String
    let ownerName: String
    let packID: String
    let door: VisitDoorMode
    let version: Int
    let isGuestOnlyHost: Bool
    let endpoint: NWEndpoint

    var canVisit: Bool {
        door != .dnd
    }

    var menuTitle: String {
        let base: String
        if isGuestOnlyHost {
            base = "\(ownerName)（待客中）"
        } else if ownerName.isEmpty || ownerName == petName {
            base = petName
        } else {
            base = "\(ownerName)（\(petName)）"
        }
        switch door {
        case .open:  return base
        case .knock: return "\(base) · 需敲门"
        case .dnd:   return "\(base) · 勿扰"
        }
    }
}

/// Local reachable IPv4 addresses detected from active network interfaces (`utun*` Tailscale CGNAT + Wi-Fi LAN).
struct VisitLocalAddresses: Equatable {
    let tailscaleIP: String?
    let lanIP: String?
    let port: UInt16?

    var preferredHost: String? { tailscaleIP ?? lanIP }
    var isTailscalePreferred: Bool { tailscaleIP != nil }

    var shareableAddress: String? {
        guard let host = preferredHost else { return nil }
        let p = port ?? VisitDirectFriend.defaultPort
        return p == VisitDirectFriend.defaultPort ? host : "\(host):\(p)"
    }

    var shareableAddressWithPort: String? {
        guard let host = preferredHost else { return nil }
        let p = port ?? VisitDirectFriend.defaultPort
        return "\(host):\(p)"
    }
}

/// Zero-configuration LAN discovery (`_zhumipet._tcp`) + dual-stack kernel TCP listener.
/// - Local Wi-Fi / Ethernet: automatic Bonjour discovery (`NetService` advertiser + `NWBrowser`)
/// - Tailscale / L3 VPN / cross-subnet IP: deterministic port (`24865`) kernel TCP socket accepting
///   both IPv4 (`100.x.y.z`, `192.168.x.x`) and IPv6 (`fd7a:115c:a1e0::...`) without `utun` hangs!
final class VisitNetwork: NSObject, NetServiceDelegate {
    static let serviceType = "_zhumipet._tcp"
    static let defaultPort: UInt16 = VisitDirectFriend.defaultPort

    let selfPeerID: String
    let preferredPort: UInt16?
    let isGuestOnlyHost: Bool
    private(set) var peers: [VisitPeer] = []
    private(set) var listeningPort: UInt16?
    private(set) var isRunning: Bool = false

    var onPeersChanged: (([VisitPeer]) -> Void)?
    var onIncomingLink: ((VisitLink) -> Void)?
    var onListeningPortChanged: ((UInt16?) -> Void)?

    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var bonjourService: NetService?
    private var browser: NWBrowser?
    private var currentProfile: VisitPetProfile?
    private var currentDoor: VisitDoorMode = .open

    init(
        selfPeerID: String = UUID().uuidString,
        preferredPort: UInt16? = VisitNetwork.defaultPort,
        isGuestOnlyHost: Bool = false
    ) {
        self.selfPeerID = selfPeerID
        self.preferredPort = preferredPort
        self.isGuestOnlyHost = isGuestOnlyHost
        super.init()
    }

    deinit {
        stop()
    }

    func start(profile: VisitPetProfile, door: VisitDoorMode) {
        currentProfile = profile
        currentDoor = door
        guard !isRunning else {
            updateAdvertisement(profile: profile, door: door)
            return
        }
        isRunning = true
        if startKernelListener(preferredPort: preferredPort) {
            startBonjourAdvertisement(profile: profile, door: door)
        }
        if !isGuestOnlyHost {
            startBrowser()
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false

        bonjourService?.stop()
        bonjourService?.delegate = nil
        bonjourService = nil

        if let src = acceptSource {
            acceptSource = nil
            src.cancel()
        } else if listenFD >= 0 {
            Darwin.close(listenFD)
            listenFD = -1
        }
        if listeningPort != nil {
            listeningPort = nil
            onListeningPortChanged?(nil)
        }

        browser?.browseResultsChangedHandler = nil
        browser?.stateUpdateHandler = nil
        browser?.cancel()
        browser = nil

        if !peers.isEmpty {
            peers = []
            onPeersChanged?([])
        }
        NSLog("[PawMate] VisitNetwork stopped")
    }

    func updateAdvertisement(profile: VisitPetProfile, door: VisitDoorMode) {
        currentProfile = profile
        currentDoor = door
        guard isRunning, let service = bonjourService else { return }
        service.setTXTRecord(makeTXTRecordData(profile: profile, door: door))
    }

    func connect(to peer: VisitPeer) -> VisitLink {
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let conn = NWConnection(to: peer.endpoint, using: params)
        let link = VisitLink(connection: conn)
        link.start()
        return link
    }

    /// Direct L3 TCP connection helper for Tailscale (`100.x.y.z` / `*.ts.net`), cross-subnet LAN IPs, and loopback tests.
    func connectDirect(host: String, port: UInt16) -> VisitLink? {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let link = VisitLink(connection: conn)
        link.start()
        return link
    }

    /// Detects active Tailscale CGNAT IPv4 (`100.64.0.0/10`) and private LAN IPv4 directly via `getifaddrs`
    /// with zero external CLI dependencies.
    func localAddresses() -> VisitLocalAddresses {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return VisitLocalAddresses(tailscaleIP: nil, lanIP: nil, port: listeningPort)
        }
        defer { freeifaddrs(ifaddrPtr) }

        var tailscaleIP: String?
        var primaryLanIP: String?
        var fallbackLanIP: String?

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                var sin = sockaddr_in()
                memcpy(&sin, addr, MemoryLayout<sockaddr_in>.size)
                let hostOrder = UInt32(bigEndian: sin.sin_addr.s_addr)
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var rawAddr = sin.sin_addr
                if inet_ntop(AF_INET, &rawAddr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let ip = String(cString: buf)
                    let ifName = String(cString: current.pointee.ifa_name)
                    // RFC 6598 Tailscale CGNAT range: 100.64.0.0/10
                    if (hostOrder & 0xFFC0_0000) == 0x6440_0000 {
                        if tailscaleIP == nil || ifName.hasPrefix("utun") {
                            tailscaleIP = ip
                        }
                    } else if Self.isPrivateLANIPv4(hostOrder) {
                        if ifName == "en0" || ifName == "en1" {
                            if primaryLanIP == nil { primaryLanIP = ip }
                        } else if fallbackLanIP == nil {
                            fallbackLanIP = ip
                        }
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }

        return VisitLocalAddresses(
            tailscaleIP: tailscaleIP,
            lanIP: primaryLanIP ?? fallbackLanIP,
            port: listeningPort
        )
    }

    private static func isPrivateLANIPv4(_ ip: UInt32) -> Bool {
        if (ip & 0xFF00_0000) == 0x0A00_0000 { return true } // 10.0.0.0/8
        if (ip & 0xFFF0_0000) == 0xAC10_0000 { return true } // 172.16.0.0/12
        if (ip & 0xFFFF_0000) == 0xC0A8_0000 { return true } // 192.168.0.0/16
        return false
    }

    // MARK: - Dual-Stack Kernel TCP Listener

    private func startKernelListener(preferredPort: UInt16?) -> Bool {
        let candidates: [UInt16] = preferredPort.map { [$0, 0] } ?? [0]
        var boundFD: Int32 = -1
        var boundPort: UInt16 = 0

        for candidatePort in candidates {
            if let result = openDualStackListeningSocket(port: candidatePort) {
                boundFD = result.fd
                boundPort = result.port
                break
            } else if candidatePort != 0 {
                NSLog("[PawMate] VisitNetwork port \(candidatePort) busy, falling back to ephemeral port")
            }
        }

        guard boundFD >= 0, boundPort > 0 else {
            NSLog("[PawMate] VisitNetwork failed to bind TCP listening socket")
            return false
        }

        listenFD = boundFD
        listeningPort = boundPort

        let src = DispatchSource.makeReadSource(fileDescriptor: boundFD, queue: .main)
        src.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        src.setCancelHandler { [weak self] in
            if let self, self.listenFD >= 0 {
                Darwin.close(self.listenFD)
                self.listenFD = -1
            } else if boundFD >= 0 {
                Darwin.close(boundFD)
            }
        }
        acceptSource = src
        src.resume()

        let addrs = localAddresses()
        let tsNote = addrs.tailscaleIP.map { " | Tailscale \($0):\(boundPort)" } ?? ""
        NSLog("[PawMate] VisitNetwork listening on port \(boundPort) (Bonjour \(Self.serviceType)\(tsNote))")
        onListeningPortChanged?(boundPort)
        return true
    }

    private func openDualStackListeningSocket(port: UInt16) -> (fd: Int32, port: UInt16)? {
        let fd = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }

        var one: Int32 = 1
        var zero: Int32 = 0
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        // Dual-stack: accept both IPv4 (mapped ::ffff:a.b.c.d) and IPv6 on all interfaces including utun*
        _ = setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = port.bigEndian
        addr.sin6_addr = in6addr_any

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bindResult == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            return nil
        }

        var actualAddr = sockaddr_in6()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let nameRes = withUnsafeMutablePointer(to: &actualAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &actualLen)
            }
        }
        guard nameRes == 0 else {
            Darwin.close(fd)
            return nil
        }
        let actualPort = UInt16(bigEndian: actualAddr.sin6_port)
        return (fd, actualPort)
    }

    private func acceptPendingConnections() {
        guard isRunning, listenFD >= 0 else { return }
        while isRunning && listenFD >= 0 {
            var storage = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFD = withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &len)
                }
            }
            if clientFD < 0 {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK {
                    return
                }
                if err == EINTR {
                    continue
                }
                return
            }
            let link = VisitLink(acceptedFD: clientFD)
            onIncomingLink?(link)
            link.start()
        }
    }

    // MARK: - Bonjour Advertising & Discovery

    private func makeTXTRecordData(profile: VisitPetProfile, door: VisitDoorMode) -> Data {
        let dict: [String: Data] = [
            "id": Data(selfPeerID.utf8),
            "pet": Data(profile.petName.utf8),
            "owner": Data(profile.ownerName.utf8),
            "pack": Data(profile.packID.utf8),
            "door": Data(door.rawValue.utf8),
            "role": Data((isGuestOnlyHost ? "guest" : "owner").utf8),
            "v": Data("\(VisitMessage.currentProtocolVersion)".utf8),
        ]
        return NetService.data(fromTXTRecord: dict)
    }

    private func startBonjourAdvertisement(profile: VisitPetProfile, door: VisitDoorMode) {
        guard let port = listeningPort else { return }
        let shortTag = String(selfPeerID.prefix(6))
        let service = NetService(
            domain: "",
            type: "\(Self.serviceType).",
            name: "PawMate-\(shortTag)",
            port: Int32(port)
        )
        service.includesPeerToPeer = true
        service.delegate = self
        service.setTXTRecord(makeTXTRecordData(profile: profile, door: door))
        service.publish()
        bonjourService = service
    }

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        NSLog("[PawMate] VisitNetwork Bonjour publish error: \(errorDict)")
    }

    private func startBrowser() {
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: Self.serviceType, domain: nil)
        let newBrowser = NWBrowser(for: descriptor, using: params)
        newBrowser.stateUpdateHandler = { state in
            if case .failed(let err) = state {
                NSLog("[PawMate] VisitNetwork browser failed: \(err)")
            }
        }
        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            DispatchQueue.main.async {
                self?.handleBrowseResults(results)
            }
        }
        newBrowser.start(queue: .main)
        self.browser = newBrowser
    }

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>) {
        var foundByID: [String: VisitPeer] = [:]
        for result in results {
            guard case .bonjour(let txt) = result.metadata else { continue }
            guard let peerID = txt["id"], !peerID.isEmpty, peerID != selfPeerID else { continue }
            let petName = VisitPetProfile.cleanLabel(txt["pet"] ?? "萌爪", maxLength: 16, fallback: "萌爪")
            let ownerName = VisitPetProfile.cleanLabel(txt["owner"] ?? "小伙伴", maxLength: 16, fallback: "小伙伴")
            let packID = txt["pack"] ?? "zhumi"
            let door = VisitDoorMode(rawValue: txt["door"] ?? "open") ?? .open
            let version = Int(txt["v"] ?? "1") ?? 1
            let isGuestHost = (txt["role"] == "guest")
            foundByID[peerID] = VisitPeer(
                id: peerID,
                petName: petName,
                ownerName: ownerName,
                packID: packID,
                door: door,
                version: version,
                isGuestOnlyHost: isGuestHost,
                endpoint: result.endpoint
            )
        }
        let sorted = foundByID.values.sorted { lhs, rhs in
            if lhs.door != rhs.door {
                return (lhs.door == .dnd ? 1 : 0) < (rhs.door == .dnd ? 1 : 0)
            }
            return lhs.menuTitle.localizedStandardCompare(rhs.menuTitle) == .orderedAscending
        }
        if sorted != peers {
            peers = sorted
            NSLog("[PawMate] VisitNetwork peers updated (\(sorted.count)): \(sorted.map(\.menuTitle).joined(separator: ", "))")
            onPeersChanged?(sorted)
        }
    }
}
