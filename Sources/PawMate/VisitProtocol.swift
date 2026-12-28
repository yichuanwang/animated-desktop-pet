import Foundation

/// Saved direct-connect friend for L3 VPNs (Tailscale `100.x.y.z` / MagicDNS `*.ts.net`) or cross-subnet LAN IPs.
struct VisitDirectFriend: Codable, Equatable {
    static let defaultPort: UInt16 = 24865

    let id: String
    var name: String
    var host: String
    var port: UInt16

    init(id: String = "direct-\(UUID().uuidString)", name: String, host: String, port: UInt16 = defaultPort) {
        self.id = id
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        self.port = port
        let cleaned = VisitPetProfile.cleanLabel(name, maxLength: 16, fallback: "")
        self.name = cleaned.isEmpty ? self.host : cleaned
    }

    var addressText: String {
        if host.contains(":") && !host.hasPrefix("[") {
            return "[\(host)]:\(port)"
        }
        return port == Self.defaultPort ? host : "\(host):\(port)"
    }

    var menuTitle: String {
        if name == host {
            return addressText
        }
        return "\(name)（\(addressText)）"
    }

    /// Parses user-entered addresses such as:
    /// - `100.66.3.4`
    /// - `100.66.3.4:24865`
    /// - `alice-mac.tail1234.ts.net`
    /// - `alice-mac.tail1234.ts.net:24865`
    /// - `[fd7a:115c:a1e0::1]:24865`
    static func parseAddress(_ raw: String, defaultPort: UInt16 = defaultPort) -> (host: String, port: UInt16)? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        // Strip accidental URL scheme or trailing slash if pasted from browser/CLI
        for prefix in ["tcp://", "http://", "https://", "zhumi://"] {
            if s.lowercased().hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
                break
            }
        }
        if let slash = s.firstIndex(of: "/") {
            s = String(s[..<slash])
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        // Bracketed IPv6: [fd7a:...]:24865 or [fd7a:...]
        if s.hasPrefix("[") {
            guard let closeBracket = s.firstIndex(of: "]") else { return nil }
            let host = String(s[s.index(after: s.startIndex)..<closeBracket])
            guard !host.isEmpty else { return nil }
            let rest = String(s[s.index(after: closeBracket)...])
            if rest.isEmpty {
                return (host, defaultPort)
            }
            guard rest.hasPrefix(":"), let p = UInt16(rest.dropFirst()), p > 0 else { return nil }
            return (host, p)
        }

        // Unbracketed bare IPv6 (contains >= 2 colons)
        let colonCount = s.filter { $0 == ":" }.count
        if colonCount >= 2 {
            return (s, defaultPort)
        }

        // IPv4 or hostname, with optional `:port`
        if let colon = s.lastIndex(of: ":") {
            let host = String(s[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines)
            let portStr = String(s[s.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty, let p = UInt16(portStr), p > 0 else { return nil }
            return (host, p)
        }

        // Reject whitespace inside host
        guard s.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
        return (s, defaultPort)
    }
}

/// Door policy advertised in Bonjour TXT record and enforced by the host when a peer knocks.
enum VisitDoorMode: String, Codable, CaseIterable {
    case open
    case knock
    case dnd

    var displayTitle: String {
        switch self {
        case .open: return "开门欢迎（自动接待）"
        case .knock: return "先敲门（弹窗同意后放行）"
        case .dnd: return "勿扰（暂不接待串门）"
        }
    }

    var shortBadge: String {
        switch self {
        case .open: return "开门"
        case .knock: return "敲门"
        case .dnd: return "勿扰"
        }
    }
}

/// Compact identity card exchanged when a pet visits another Mac on the LAN.
/// Only sends `packID` + content `packFingerprint` (~40 bytes) — if the host already has this pack
/// bundled or cached in `VisitorCache/`, zero media bytes are sent; otherwise the host requests
/// a one-time on-demand TCP stream of the pack before welcoming the pet onto its screen.
struct VisitPetProfile: Codable, Equatable {
    let peerID: String
    let petName: String
    let ownerName: String
    let packID: String
    let sizePreset: String?
    let species: String?
    let treatLabel: String?
    let packFingerprint: String?
    let packByteSize: Int?

    init(
        peerID: String,
        petName: String,
        ownerName: String,
        packID: String,
        sizePreset: String? = nil,
        species: String? = nil,
        treatLabel: String? = nil,
        packFingerprint: String? = nil,
        packByteSize: Int? = nil
    ) {
        self.peerID = peerID
        self.petName = Self.cleanLabel(petName, maxLength: 16, fallback: "小宠")
        self.ownerName = Self.cleanLabel(ownerName, maxLength: 16, fallback: "小伙伴")
        self.packID = packID
        self.sizePreset = sizePreset
        self.species = species
        self.treatLabel = treatLabel
        self.packFingerprint = packFingerprint
        self.packByteSize = packByteSize
    }

    /// Label rendered in the floating pill above a visiting pet's head.
    var badgeText: String {
        if ownerName.isEmpty || ownerName == petName {
            return petName
        }
        return "\(ownerName)'s \(petName)"
    }

    static func cleanLabel(_ raw: String, maxLength: Int, fallback: String) -> String {
        let stripped = String(raw.unicodeScalars.map { scalar in
            CharacterSet.controlCharacters.contains(scalar) ? " " : Character(scalar)
        }).trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = String(stripped.prefix(maxLength)).trimmingCharacters(in: .whitespacesAndNewlines)
        return clipped.isEmpty ? fallback : clipped
    }
}

/// Host-side interactions with a visiting pet, echoed back to the pet's owner in real time.
enum VisitInteractionKind: String, Codable, Equatable {
    case pet
    case feed
    case tap
    case sendHome

    func ownerFeedbackText(petName: String, actorName: String, treat: PetPackManifest.TreatConfig? = nil) -> String {
        switch self {
        case .pet:      return "💗 \(actorName) 摸了摸你的\(petName)"
        case .feed:     return treat?.ownerFeedback(petName: petName, actorName: actorName) ?? "🐟 \(actorName) 给你的\(petName)喂了零食"
        case .tap:      return "✨ \(actorName) 逗了逗你的\(petName)"
        case .sendHome: return "🏠 \(actorName) 送你的\(petName)踏上回家路啦"
        }
    }
}

/// Forward-compatible NDJSON line protocol exchanged over TCP between two Macs on the LAN.
/// Rule: only add optional fields / new cases so newer and older versions can always interoperate cleanly.
enum VisitMessage: Codable, Equatable {
    static let currentProtocolVersion = 2
    static let maxLineBytes = 128 * 1024

    case knock(profile: VisitPetProfile, version: Int)
    case welcome(hostName: String, version: Int)
    case answering
    case busy(reason: String)
    case requestPack(packID: String)
    case packStart(packID: String, fingerprint: String, totalBytes: Int, fileCount: Int)
    case packChunk(path: String, offset: Int, data: String, eof: Bool)
    case packComplete(packID: String, fingerprint: String)
    case packFailed(reason: String)
    case enter(fromRight: Bool)
    case happened(interaction: VisitInteractionKind, actorName: String)
    case recall
    case bye(reason: String)
    case ping
    case pong

    private enum CodingKeys: String, CodingKey {
        case type
        case profile
        case version
        case hostName
        case reason
        case packID
        case fingerprint
        case totalBytes
        case fileCount
        case path
        case offset
        case data
        case eof
        case fromRight
        case interaction
        case actorName
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .knock(let profile, let version):
            try c.encode("knock", forKey: .type)
            try c.encode(profile, forKey: .profile)
            try c.encode(version, forKey: .version)
        case .welcome(let hostName, let version):
            try c.encode("welcome", forKey: .type)
            try c.encode(hostName, forKey: .hostName)
            try c.encode(version, forKey: .version)
        case .answering:
            try c.encode("answering", forKey: .type)
        case .busy(let reason):
            try c.encode("busy", forKey: .type)
            try c.encode(reason, forKey: .reason)
        case .requestPack(let packID):
            try c.encode("request_pack", forKey: .type)
            try c.encode(packID, forKey: .packID)
        case .packStart(let packID, let fingerprint, let totalBytes, let fileCount):
            try c.encode("pack_start", forKey: .type)
            try c.encode(packID, forKey: .packID)
            try c.encode(fingerprint, forKey: .fingerprint)
            try c.encode(totalBytes, forKey: .totalBytes)
            try c.encode(fileCount, forKey: .fileCount)
        case .packChunk(let path, let offset, let data, let eof):
            try c.encode("pack_chunk", forKey: .type)
            try c.encode(path, forKey: .path)
            try c.encode(offset, forKey: .offset)
            try c.encode(data, forKey: .data)
            try c.encode(eof, forKey: .eof)
        case .packComplete(let packID, let fingerprint):
            try c.encode("pack_complete", forKey: .type)
            try c.encode(packID, forKey: .packID)
            try c.encode(fingerprint, forKey: .fingerprint)
        case .packFailed(let reason):
            try c.encode("pack_failed", forKey: .type)
            try c.encode(reason, forKey: .reason)
        case .enter(let fromRight):
            try c.encode("enter", forKey: .type)
            try c.encode(fromRight, forKey: .fromRight)
        case .happened(let interaction, let actorName):
            try c.encode("happened", forKey: .type)
            try c.encode(interaction, forKey: .interaction)
            try c.encode(actorName, forKey: .actorName)
        case .recall:
            try c.encode("recall", forKey: .type)
        case .bye(let reason):
            try c.encode("bye", forKey: .type)
            try c.encode(reason, forKey: .reason)
        case .ping:
            try c.encode("ping", forKey: .type)
        case .pong:
            try c.encode("pong", forKey: .type)
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "knock":
            let profile = try c.decode(VisitPetProfile.self, forKey: .profile)
            let version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
            self = .knock(profile: profile, version: version)
        case "welcome":
            let hostName = try c.decodeIfPresent(String.self, forKey: .hostName) ?? "小伙伴"
            let version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
            self = .welcome(hostName: hostName, version: version)
        case "answering":
            self = .answering
        case "busy":
            let reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? "busy"
            self = .busy(reason: reason)
        case "request_pack":
            let packID = try c.decode(String.self, forKey: .packID)
            self = .requestPack(packID: packID)
        case "pack_start":
            let packID = try c.decode(String.self, forKey: .packID)
            let fingerprint = try c.decodeIfPresent(String.self, forKey: .fingerprint) ?? ""
            let totalBytes = try c.decode(Int.self, forKey: .totalBytes)
            let fileCount = try c.decode(Int.self, forKey: .fileCount)
            self = .packStart(packID: packID, fingerprint: fingerprint, totalBytes: totalBytes, fileCount: fileCount)
        case "pack_chunk":
            let path = try c.decode(String.self, forKey: .path)
            let offset = try c.decode(Int.self, forKey: .offset)
            let data = try c.decode(String.self, forKey: .data)
            let eof = try c.decodeIfPresent(Bool.self, forKey: .eof) ?? false
            self = .packChunk(path: path, offset: offset, data: data, eof: eof)
        case "pack_complete":
            let packID = try c.decode(String.self, forKey: .packID)
            let fingerprint = try c.decodeIfPresent(String.self, forKey: .fingerprint) ?? ""
            self = .packComplete(packID: packID, fingerprint: fingerprint)
        case "pack_failed":
            let reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? "failed"
            self = .packFailed(reason: reason)
        case "enter":
            let fromRight = try c.decodeIfPresent(Bool.self, forKey: .fromRight) ?? false
            self = .enter(fromRight: fromRight)
        case "happened":
            let interaction = try c.decode(VisitInteractionKind.self, forKey: .interaction)
            let actorName = try c.decodeIfPresent(String.self, forKey: .actorName) ?? "小伙伴"
            self = .happened(interaction: interaction, actorName: actorName)
        case "recall":
            self = .recall
        case "bye":
            let reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? "done"
            self = .bye(reason: reason)
        case "ping":
            self = .ping
        case "pong":
            self = .pong
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown VisitMessage type: \(type)")
        }
    }

    func encodedLine() -> Data? {
        guard var data = try? JSONEncoder().encode(self) else { return nil }
        data.append(0x0A) // '\n'
        return data
    }

    /// Extracts all complete newline-delimited JSON messages from `buffer`, safely skipping corrupt lines.
    static func drain(_ buffer: inout Data) -> [VisitMessage] {
        var out: [VisitMessage] = []
        let decoder = JSONDecoder()
        while let newlineIdx = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer[buffer.startIndex..<newlineIdx]
            buffer.removeSubrange(buffer.startIndex...newlineIdx)
            guard !lineData.isEmpty, lineData.count <= maxLineBytes else { continue }
            if let msg = try? decoder.decode(VisitMessage.self, from: Data(lineData)) {
                out.append(msg)
            }
        }
        // Guard against unbounded memory growth from malformed streams without newlines
        if buffer.count > maxLineBytes {
            buffer.removeAll(keepingCapacity: false)
        }
        return out
    }
}
