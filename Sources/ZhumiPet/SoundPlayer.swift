import AVFoundation
import Foundation

/// Plays authentic recorded Zhumi sounds (extracted from real Zhumi videos) with gentle rate-limiting.
final class SoundPlayer {
    static let shared = SoundPlayer()

    var isEnabled: Bool = true

    private var meowPlayer: AVAudioPlayer?
    private var lastMeowTime: TimeInterval = 0

    private init() {
        loadSounds()
    }

    private func soundsRootDirectory() -> URL? {
        if let bundleRes = Bundle.main.resourceURL?.appendingPathComponent("Sounds"),
           FileManager.default.fileExists(atPath: bundleRes.path) {
            return bundleRes
        }
        if let modRes = Bundle.module.resourceURL?.appendingPathComponent("Resources/Sounds"),
           FileManager.default.fileExists(atPath: modRes.path) {
            return modRes
        }
        if let modResFlat = Bundle.module.resourceURL?.appendingPathComponent("Sounds"),
           FileManager.default.fileExists(atPath: modResFlat.path) {
            return modResFlat
        }
        return nil
    }

    private func loadSounds() {
        guard let root = soundsRootDirectory() else {
            NSLog("[ZhumiPet] Sounds directory not found")
            return
        }
        let candidates = ["meow.m4a", "meow.wav"]
        for file in candidates {
            let url = root.appendingPathComponent(file)
            if FileManager.default.fileExists(atPath: url.path) {
                do {
                    let player = try AVAudioPlayer(contentsOf: url)
                    player.enableRate = true
                    player.prepareToPlay()
                    meowPlayer = player
                    NSLog("[ZhumiPet] Loaded real Zhumi voice: \(url.lastPathComponent)")
                    break
                } catch {
                    NSLog("[ZhumiPet] Failed loading sound \(file): \(error)")
                }
            }
        }
    }

    /// Plays Zhumi's real meow with subtle organic pitch/volume variation and cooldown so it always feels charming.
    func playMeow(volume: Float = 0.72, minCooldown: TimeInterval = 1.8) {
        guard isEnabled, let player = meowPlayer else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastMeowTime >= minCooldown else { return }
        lastMeowTime = now

        player.stop()
        player.currentTime = 0
        player.rate = Float.random(in: 0.96...1.05)
        player.volume = max(0.15, min(1.0, volume))
        player.play()
    }
}
