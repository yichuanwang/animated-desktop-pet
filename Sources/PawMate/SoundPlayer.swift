import AVFoundation
import Foundation

/// Plays per-pack authentic pet voice recordings from each Pet Pack's `Sounds/` folder.
final class SoundPlayer {
    static let shared = SoundPlayer()

    var isEnabled: Bool = true

    private var voicePlayers: [String: AVAudioPlayer] = [:]
    private var lastVoiceTime: TimeInterval = 0

    private init() {
        reload()
    }

    func reload() {
        voicePlayers.removeAll()
        for pack in PetPackStore.shared.allLoadedPacks {
            loadPack(pack)
        }
    }

    /// Hot-loads or refreshes voice audio for a single PetPack without disturbing other packs.
    func loadPack(_ pack: PetPack) {
        let fm = FileManager.default
        voicePlayers.removeValue(forKey: pack.id)
        guard fm.fileExists(atPath: pack.soundsDir.path) else { return }
        var candidates: [String] = []
        if let configured = pack.manifest.sound.voiceFile, !configured.isEmpty {
            candidates.append(configured)
        }
        candidates.append(contentsOf: ["voice.m4a", "voice.wav", "voice.mp3", "meow.m4a", "meow.wav"])

        var matchedURL: URL?
        for name in candidates {
            let url = pack.soundsDir.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path) {
                matchedURL = url
                break
            }
        }
        // Fallback: pick first audio file inside Sounds/
        if matchedURL == nil,
           let entries = try? fm.contentsOfDirectory(at: pack.soundsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            let audioExts: Set<String> = ["m4a", "wav", "mp3", "aiff", "caf"]
            matchedURL = entries.first { audioExts.contains($0.pathExtension.lowercased()) }
        }

        guard let url = matchedURL else { return }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.enableRate = true
            player.prepareToPlay()
            voicePlayers[pack.id] = player
            NSLog("[PawMate] Pack '\(pack.id)': loaded voice \(url.lastPathComponent)")
        } catch {
            NSLog("[PawMate] Pack '\(pack.id)': failed loading sound \(url.lastPathComponent): \(error)")
        }
    }

    /// Plays the active pack's voice with natural pitch/volume variation and cooldown.
    func playVoice(for pack: PetPack, volume: Float? = nil, minCooldown: TimeInterval = 1.8) {
        guard isEnabled, let player = voicePlayers[pack.id] else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastVoiceTime >= minCooldown else { return }
        lastVoiceTime = now

        let soundCfg = pack.manifest.sound
        let resolvedVolume = volume ?? soundCfg.defaultVolume
        player.stop()
        player.currentTime = 0
        player.rate = Float.random(in: soundCfg.pitchClosedRange)
        player.volume = max(0.15, min(1.0, resolvedVolume))
        player.play()
    }
}
