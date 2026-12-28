import Foundation

/// Safety guardrails and deterministic file layout rules for peer-to-peer PetPack sync over LAN / Tailscale.
enum VisitPackSyncRules {
    static let maxPackBytes: Int = 180 * 1024 * 1024       // 180 MB total cap
    static let maxSingleFileBytes: Int = 25 * 1024 * 1024  // 25 MB single file cap
    static let maxFileCount: Int = 120
    static let chunkByteSize: Int = 32 * 1024              // 32 KB raw -> ~43.7 KB Base64 NDJSON line

    private static let allowedAudioExts: Set<String> = ["m4a", "wav", "mp3", "aiff", "caf"]

    static func isValidPackID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 48 else { return false }
        for scalar in id.unicodeScalars {
            let v = scalar.value
            let isAlpha = (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
            let isDigit = (v >= 0x30 && v <= 0x39)
            let isSafeSym = (v == 0x2D || v == 0x5F) // '-' or '_'
            if !(isAlpha || isDigit || isSafeSym) { return false }
        }
        return true
    }

    private static func isSafeFilename(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 96 else { return false }
        guard !name.hasPrefix("."), !name.contains(".."), !name.contains("/"), !name.contains("\\") else {
            return false
        }
        for scalar in name.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) || scalar.value == 0 {
                return false
            }
        }
        return true
    }

    /// Strict whitelist of relative paths permitted inside a synced PetPack.
    static func isAllowedRelativePath(_ path: String) -> Bool {
        if path == "manifest.json" { return true }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let dir = String(parts[0])
        let file = String(parts[1])
        guard isSafeFilename(file) else { return false }
        let ext = (file as NSString).pathExtension.lowercased()
        switch dir {
        case "Clips":   return ext == "mov"
        case "Sprites": return ext == "png"
        case "Sounds":  return allowedAudioExts.contains(ext)
        default:        return false
        }
    }

    static func enumeratePackFiles(at rootURL: URL) -> [(relativePath: String, url: URL, size: Int)] {
        let fm = FileManager.default
        var out: [(String, URL, Int)] = []

        let manifestURL = rootURL.appendingPathComponent("manifest.json")
        if let attrs = try? fm.attributesOfItem(atPath: manifestURL.path),
           let sz = attrs[.size] as? Int, sz > 0, sz <= maxSingleFileBytes {
            out.append(("manifest.json", manifestURL, sz))
        }

        for dirName in ["Clips", "Sprites", "Sounds"] {
            let subURL = rootURL.appendingPathComponent(dirName, isDirectory: true)
            guard let files = try? fm.contentsOfDirectory(
                at: subURL,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for file in files {
                let rel = "\(dirName)/\(file.lastPathComponent)"
                guard isAllowedRelativePath(rel) else { continue }
                let vals = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard vals?.isRegularFile == true,
                      let sz = vals?.fileSize,
                      sz > 0,
                      sz <= maxSingleFileBytes else { continue }
                out.append((rel, file, sz))
            }
        }

        out.sort { $0.0 < $1.0 }
        return out
    }
}

/// Streams a local PetPack over an active `VisitLink` with kernel TCP backpressure (constant ~128 KB RAM).
final class VisitPackSender {
    private let pack: PetPack
    private let fingerprint: String
    private weak var link: VisitLink?
    private let ioQueue = DispatchQueue(label: "com.personal.PawMate.packSender", qos: .utility)

    private var cancelled = false
    private var files: [(relativePath: String, url: URL, size: Int)] = []
    private var totalBytes: Int = 0
    private var sentBytes: Int = 0
    private var fileIndex: Int = 0
    private var currentHandle: FileHandle?
    private var currentOffset: Int = 0

    var onProgress: ((Int, Int) -> Void)?
    var onFinished: ((Result<Void, Error>) -> Void)?

    init(pack: PetPack, fingerprint: String, link: VisitLink) {
        self.pack = pack
        self.fingerprint = fingerprint
        self.link = link
    }

    func start() {
        ioQueue.async { [weak self] in
            guard let self, !self.cancelled else { return }
            let enumerated = VisitPackSyncRules.enumeratePackFiles(at: self.pack.rootURL)
            let total = enumerated.reduce(0) { $0 + $1.size }
            guard !enumerated.isEmpty,
                  enumerated.count <= VisitPackSyncRules.maxFileCount,
                  total > 0,
                  total <= VisitPackSyncRules.maxPackBytes else {
                self.finishOnMain(.failure(SyncError.invalidOrTooLarge))
                return
            }
            self.files = enumerated
            self.totalBytes = total
            self.sentBytes = 0
            self.fileIndex = 0
            self.currentOffset = 0

            let startMsg = VisitMessage.packStart(
                packID: self.pack.id,
                fingerprint: self.fingerprint,
                totalBytes: total,
                fileCount: enumerated.count
            )
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.cancelled, let link = self.link else { return }
                link.send(startMsg) { [weak self] ok in
                    guard let self else { return }
                    if !ok {
                        self.finishOnMain(.failure(SyncError.linkClosed))
                        return
                    }
                    self.pumpNextChunk()
                }
            }
        }
    }

    func cancel() {
        cancelled = true
        ioQueue.async { [weak self] in
            try? self?.currentHandle?.close()
            self?.currentHandle = nil
        }
    }

    private func pumpNextChunk() {
        ioQueue.async { [weak self] in
            guard let self, !self.cancelled else { return }

            // Finished all files -> emit `.packComplete`
            if self.fileIndex >= self.files.count {
                try? self.currentHandle?.close()
                self.currentHandle = nil
                let doneMsg = VisitMessage.packComplete(packID: self.pack.id, fingerprint: self.fingerprint)
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.cancelled, let link = self.link else { return }
                    link.send(doneMsg) { [weak self] ok in
                        self?.finishOnMain(ok ? .success(()) : .failure(SyncError.linkClosed))
                    }
                }
                return
            }

            let file = self.files[self.fileIndex]
            if self.currentHandle == nil {
                do {
                    self.currentHandle = try FileHandle(forReadingFrom: file.url)
                    self.currentOffset = 0
                } catch {
                    self.finishOnMain(.failure(error))
                    return
                }
            }

            guard let handle = self.currentHandle else { return }
            let data = (try? handle.read(upToCount: VisitPackSyncRules.chunkByteSize)) ?? Data()
            let offset = self.currentOffset
            let nextOffset = offset + data.count
            let isEOF = data.isEmpty || nextOffset >= file.size
            self.currentOffset = nextOffset
            self.sentBytes += data.count

            if isEOF {
                try? handle.close()
                self.currentHandle = nil
                self.fileIndex += 1
                self.currentOffset = 0
            }

            let chunkMsg = VisitMessage.packChunk(
                path: file.relativePath,
                offset: offset,
                data: data.base64EncodedString(),
                eof: isEOF
            )
            let progressSent = self.sentBytes
            let progressTotal = self.totalBytes

            DispatchQueue.main.async { [weak self] in
                guard let self, !self.cancelled, let link = self.link else { return }
                self.onProgress?(progressSent, progressTotal)
                link.send(chunkMsg) { [weak self] ok in
                    guard let self else { return }
                    if !ok {
                        self.finishOnMain(.failure(SyncError.linkClosed))
                        return
                    }
                    self.pumpNextChunk()
                }
            }
        }
    }

    private func finishOnMain(_ result: Result<Void, Error>) {
        ioQueue.async { [weak self] in
            try? self?.currentHandle?.close()
            self?.currentHandle = nil
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.cancelled else { return }
            let cb = self.onFinished
            self.onFinished = nil
            cb?(result)
        }
    }

    enum SyncError: Error {
        case invalidOrTooLarge
        case linkClosed
    }
}

/// Receives a streamed PetPack into an isolated staging folder, validates every path & manifest,
/// and atomically installs it into `VisitorCache/<packID>/` off the main thread.
final class VisitPackReceiver {
    let expectedPackID: String
    let sessionID: String
    private let cacheRoot: URL
    private let stagingURL: URL
    private let ioQueue = DispatchQueue(label: "com.personal.PawMate.packReceiver", qos: .utility)

    private var cancelled = false
    private var started = false
    private var expectedTotalBytes = 0
    private var expectedFileCount = 0
    private var receivedTotalBytes = 0
    private var receivedFiles: Set<String> = []
    private var activePath: String?
    private var activeHandle: FileHandle?
    private var activeOffset: Int = 0

    var onProgress: ((Int, Int) -> Void)?
    var onInstalled: ((URL, String) -> Void)?
    var onFailed: ((String) -> Void)?

    init(expectedPackID: String, sessionID: String, cacheRoot: URL) {
        self.expectedPackID = expectedPackID
        self.sessionID = sessionID
        self.cacheRoot = cacheRoot
        self.stagingURL = cacheRoot.appendingPathComponent(".staging-\(sessionID)", isDirectory: true)
    }

    func handleStart(packID: String, fingerprint: String, totalBytes: Int, fileCount: Int) {
        ioQueue.async { [weak self] in
            guard let self, !self.cancelled else { return }
            guard !self.started else {
                self.fail("duplicate_start")
                return
            }
            guard packID == self.expectedPackID,
                  VisitPackSyncRules.isValidPackID(packID),
                  !fingerprint.isEmpty,
                  totalBytes > 0,
                  totalBytes <= VisitPackSyncRules.maxPackBytes,
                  fileCount > 0,
                  fileCount <= VisitPackSyncRules.maxFileCount else {
                self.fail("invalid_header")
                return
            }
            do {
                let fm = FileManager.default
                try? fm.removeItem(at: self.stagingURL)
                try fm.createDirectory(at: self.stagingURL, withIntermediateDirectories: true)
                self.started = true
                self.expectedTotalBytes = totalBytes
                self.expectedFileCount = fileCount
                self.receivedTotalBytes = 0
                self.receivedFiles.removeAll()
            } catch {
                self.fail("io_error")
            }
        }
    }

    func handleChunk(path: String, offset: Int, base64Data: String, eof: Bool) {
        ioQueue.async { [weak self] in
            guard let self, !self.cancelled else { return }
            guard self.started else {
                self.fail("not_started")
                return
            }
            guard VisitPackSyncRules.isAllowedRelativePath(path) else {
                self.fail("invalid_path")
                return
            }
            guard let chunkBytes = Data(base64Encoded: base64Data) else {
                self.fail("invalid_base64")
                return
            }

            // Switch file handle if starting a new file
            if self.activePath != path {
                if self.activeHandle != nil {
                    try? self.activeHandle?.close()
                    self.activeHandle = nil
                    self.activePath = nil
                }
                guard offset == 0 else {
                    self.fail("bad_offset")
                    return
                }
                guard !self.receivedFiles.contains(path),
                      self.receivedFiles.count < self.expectedFileCount,
                      self.receivedFiles.count < VisitPackSyncRules.maxFileCount else {
                    self.fail("too_many_files")
                    return
                }
                let fileURL = self.stagingURL.appendingPathComponent(path)
                let parentDir = fileURL.deletingLastPathComponent()
                do {
                    try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
                    guard FileManager.default.createFile(atPath: fileURL.path, contents: nil) else {
                        self.fail("create_file_failed")
                        return
                    }
                    self.activeHandle = try FileHandle(forWritingTo: fileURL)
                    self.activePath = path
                    self.activeOffset = 0
                    self.receivedFiles.insert(path)
                } catch {
                    self.fail("io_error")
                    return
                }
            }

            guard offset == self.activeOffset else {
                self.fail("offset_mismatch")
                return
            }
            guard self.activeOffset + chunkBytes.count <= VisitPackSyncRules.maxSingleFileBytes,
                  self.receivedTotalBytes + chunkBytes.count <= VisitPackSyncRules.maxPackBytes else {
                self.fail("too_large")
                return
            }

            do {
                if !chunkBytes.isEmpty {
                    try self.activeHandle?.write(contentsOf: chunkBytes)
                    self.activeOffset += chunkBytes.count
                    self.receivedTotalBytes += chunkBytes.count
                }
                if eof {
                    try self.activeHandle?.close()
                    self.activeHandle = nil
                    self.activePath = nil
                    self.activeOffset = 0
                }
            } catch {
                self.fail("write_failed")
                return
            }

            let got = self.receivedTotalBytes
            let total = self.expectedTotalBytes
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.cancelled else { return }
                self.onProgress?(got, total)
            }
        }
    }

    func handleComplete(packID: String, fingerprint: String) {
        ioQueue.async { [weak self] in
            guard let self, !self.cancelled else { return }
            try? self.activeHandle?.close()
            self.activeHandle = nil
            self.activePath = nil

            guard self.started,
                  packID == self.expectedPackID,
                  self.receivedTotalBytes > 0,
                  self.receivedTotalBytes == self.expectedTotalBytes else {
                self.fail("incomplete_pack")
                return
            }

            // Validate manifest.json decodes cleanly and matches packID
            let manifestURL = self.stagingURL.appendingPathComponent("manifest.json")
            guard let manifestData = try? Data(contentsOf: manifestURL),
                  let manifest = try? JSONDecoder().decode(PetPackManifest.self, from: manifestData),
                  manifest.id == packID else {
                self.fail("invalid_manifest")
                return
            }

            // Persist sync fingerprint for instant cache hits on future visits
            let fpURL = self.stagingURL.appendingPathComponent(PetPackStore.syncFingerprintFilename)
            try? Data(fingerprint.utf8).write(to: fpURL)

            // Atomically replace VisitorCache/<packID>/
            let finalURL = self.cacheRoot.appendingPathComponent(packID, isDirectory: true)
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: self.cacheRoot, withIntermediateDirectories: true)
                if fm.fileExists(atPath: finalURL.path) {
                    _ = try fm.replaceItemAt(finalURL, withItemAt: self.stagingURL)
                } else {
                    try fm.moveItem(at: self.stagingURL, to: finalURL)
                }
            } catch {
                self.fail("install_failed")
                return
            }

            DispatchQueue.main.async { [weak self] in
                guard let self, !self.cancelled else { return }
                let cb = self.onInstalled
                self.onInstalled = nil
                self.onFailed = nil
                cb?(finalURL, fingerprint)
            }
        }
    }

    func cancel() {
        cancelled = true
        ioQueue.async { [weak self] in
            guard let self else { return }
            try? self.activeHandle?.close()
            self.activeHandle = nil
            self.activePath = nil
            try? FileManager.default.removeItem(at: self.stagingURL)
        }
    }

    private func fail(_ reason: String) {
        try? activeHandle?.close()
        activeHandle = nil
        activePath = nil
        try? FileManager.default.removeItem(at: stagingURL)
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.cancelled else { return }
            self.cancelled = true
            let cb = self.onFailed
            self.onFailed = nil
            self.onInstalled = nil
            cb?(reason)
        }
    }
}
