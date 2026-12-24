import AppKit
import AVFoundation
import QuartzCore

final class PetPanel: NSPanel {
    static let canvasAspect: CGFloat = 1.5

    init(height: CGFloat) {
        let width = round(height * PetPanel.canvasAspect)
        super.init(
            contentRect: NSRect(x: 300, y: 300, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        acceptsMouseMovedEvents = true
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

protocol PetInteractionDelegate: AnyObject {
    func petDidTap()
    func petDidDoubleTap()
    func petDidBeginDrag(atScreenPoint point: NSPoint)
    func petDidDrag(toScreenPoint point: NSPoint)
    func petDidEndDrag(velocity: CGVector)
    func petContextMenu() -> NSMenu
}

/// Hardware-accelerated A/B dual-deck video switcher + sprite compositor.
/// Eliminates blank-frame flashes during mode transitions by pre-decoding the incoming clip
/// on the standby deck until `isReadyForDisplay == true`, then running a solid cross-dissolve.
final class PetCanvasView: NSView {
    private final class VideoDeck {
        let layer = AVPlayerLayer()
        var player: AVQueuePlayer?
        var looper: AVPlayerLooper?
        var url: URL?
        var clipName: String?
        var loops: Bool = true
        var readyObserver: NSKeyValueObservation?
        var isFadingOut: Bool = false

        func teardown() {
            readyObserver?.invalidate()
            readyObserver = nil
            player?.pause()
            player?.removeAllItems()
            looper?.disableLooping()
            looper = nil
            player = nil
            url = nil
            clipName = nil
            loops = true
            isFadingOut = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAllAnimations()
            layer.player = nil
            layer.opacity = 0.0
            layer.isHidden = true
            CATransaction.commit()
        }
    }

    weak var interactionDelegate: PetInteractionDelegate?

    private let shadowLayer = CAGradientLayer()
    private let spriteLayer = CALayer()
    private let decks: [VideoDeck] = [VideoDeck(), VideoDeck()]
    private let effectLayer = CALayer()

    private var activeDeckIndex: Int = 0
    private var activeDeck: VideoDeck { decks[activeDeckIndex] }
    private var standbyDeck: VideoDeck { decks[1 - activeDeckIndex] }

    private var assetCache: [URL: AVURLAsset] = [:]
    private var targetVideoURL: URL?
    private var targetVideoLoops: Bool = true
    private var showingSprite: Bool = true
    private var transitionGeneration: Int = 0

    private(set) var currentPose: PetPose = .idle
    private(set) var currentSkin: PetSkin = .default
    private(set) var facingRight: Bool = true
    private(set) var activeVideoClipName: String?

    private var isDragging = false
    private var dragStartScreenPoint: NSPoint = .zero
    private var dragMoved = false
    private var dragSamples: [(point: NSPoint, time: TimeInterval)] = []

    private var currentScaleX: CGFloat = 1.0
    private var currentScaleY: CGFloat = 1.0
    private var currentRotation: CGFloat = 0.0
    private var currentOffsetY: CGFloat = 0.0
    private var currentAnchorTop: Bool = false
    private var smoothedShadowAlpha: Float = 1.0

    private var sizeScale: CGFloat {
        max(0.5, bounds.height / 175.0)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        setupLayers()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setupLayers() {
        guard let root = layer else { return }

        shadowLayer.type = .radial
        shadowLayer.colors = [
            NSColor(white: 0, alpha: 0.24).cgColor,
            NSColor(white: 0, alpha: 0.09).cgColor,
            NSColor(white: 0, alpha: 0.0).cgColor
        ]
        shadowLayer.locations = [0.0, 0.55, 1.0]
        shadowLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        shadowLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        shadowLayer.zPosition = 0
        root.addSublayer(shadowLayer)

        spriteLayer.contentsGravity = .resizeAspect
        spriteLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        spriteLayer.magnificationFilter = .trilinear
        spriteLayer.minificationFilter = .trilinear
        spriteLayer.anchorPoint = CGPoint(x: 0.5, y: 0.0)
        spriteLayer.shadowColor = NSColor.black.cgColor
        spriteLayer.shadowOpacity = 0.22
        spriteLayer.shadowRadius = 4.5
        spriteLayer.shadowOffset = CGSize(width: 0, height: -2)
        spriteLayer.zPosition = 2
        root.addSublayer(spriteLayer)

        for deck in decks {
            let vl = deck.layer
            vl.videoGravity = .resizeAspect
            vl.backgroundColor = NSColor.clear.cgColor
            vl.isOpaque = false
            vl.pixelBufferAttributes = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
            vl.anchorPoint = CGPoint(x: 0.5, y: 0.0)
            vl.shadowColor = NSColor.black.cgColor
            vl.shadowOpacity = 0.22
            vl.shadowRadius = 4.5
            vl.shadowOffset = CGSize(width: 0, height: -2)
            vl.opacity = 0.0
            vl.isHidden = true
            vl.zPosition = 1
            root.addSublayer(vl)
        }

        effectLayer.masksToBounds = false
        effectLayer.zPosition = 10
        root.addSublayer(effectLayer)

        layoutSublayers()
    }

    override func layout() {
        super.layout()
        layoutSublayers()
    }

    private func spriteMetrics() -> (width: CGFloat, height: CGFloat, bottomMargin: CGFloat) {
        let h = bounds.height
        let w = bounds.width
        let spriteH = min(h * 0.88, (w * 0.96) / PetPanel.canvasAspect)
        let spriteW = spriteH * PetPanel.canvasAspect
        let bottomMargin = h * 0.04
        return (spriteW, spriteH, bottomMargin)
    }

    private func layoutSublayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let m = spriteMetrics()
        let contentBounds = CGRect(x: 0, y: 0, width: m.width, height: m.height)
        spriteLayer.bounds = contentBounds
        for deck in decks {
            deck.layer.bounds = contentBounds
        }
        updateMediaPositionAndTransform(metrics: m, incomingURL: targetVideoURL)

        let shW = m.width * currentPose.shadowWidthRatio * max(0.6, min(1.2, currentScaleX))
        let shH = max(8, m.height * 0.11)
        shadowLayer.frame = CGRect(
            x: (bounds.width - shW) * 0.5,
            y: m.bottomMargin - shH * 0.18,
            width: shW,
            height: shH
        )
        shadowLayer.opacity = currentPose.showsGroundShadow ? smoothedShadowAlpha : 0.0
        effectLayer.frame = bounds

        CATransaction.commit()
    }

    private func computeMediaTransform(metrics m: (width: CGFloat, height: CGFloat, bottomMargin: CGFloat)) -> (anchor: CGPoint, pos: CGPoint, transform: CATransform3D) {
        let midX = bounds.width * 0.5
        let anchor: CGPoint
        let pos: CGPoint
        if currentAnchorTop {
            anchor = CGPoint(x: 0.5, y: 0.90)
            pos = CGPoint(x: midX, y: bounds.height * 0.87 + currentOffsetY)
        } else {
            anchor = CGPoint(x: 0.5, y: 0.0)
            pos = CGPoint(x: midX, y: m.bottomMargin + currentOffsetY)
        }

        let flip: CGFloat = facingRight ? 1.0 : -1.0
        var t = CATransform3DIdentity
        t = CATransform3DRotate(t, currentRotation, 0, 0, 1)
        t = CATransform3DScale(t, flip * currentScaleX, currentScaleY, 1.0)
        return (anchor, pos, t)
    }

    private func updateMediaPositionAndTransform(
        metrics m: (width: CGFloat, height: CGFloat, bottomMargin: CGFloat),
        incomingURL: URL?
    ) {
        let xform = computeMediaTransform(metrics: m)

        // Freeze outgoing spriteLayer while a new video clip is staging to replace it
        if incomingURL == nil {
            spriteLayer.anchorPoint = xform.anchor
            spriteLayer.position = xform.pos
            spriteLayer.transform = xform.transform
        }

        for deck in decks where !deck.isFadingOut {
            // Strictly freeze outgoing activeDeck's transform while a different clip (or sprite)
            // is staging/pre-decoding on standbyDeck — eliminates 1-2 frame backward mirror flashes
            // (e.g. `turn -> walk`) and pre-swap scale/anchor pops (`idle -> perch`, `drag -> fall`).
            if deck === activeDeck, deck.url != incomingURL {
                continue
            }
            deck.layer.anchorPoint = xform.anchor
            deck.layer.position = xform.pos
            deck.layer.transform = xform.transform
        }
    }

    // MARK: - Video Control & Loop-Seam Inspection

    func resetVideoCache() {
        transitionGeneration += 1
        targetVideoURL = nil
        activeVideoClipName = nil
        showingSprite = true
        assetCache.removeAll()
        for deck in decks {
            deck.teardown()
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spriteLayer.removeAllAnimations()
        spriteLayer.opacity = 1.0
        spriteLayer.isHidden = false
        spriteLayer.zPosition = 2
        CATransaction.commit()
    }

    func restartActiveVideo() {
        guard let player = activeDeck.player else { return }
        player.seek(to: .zero)
        player.play()
    }

    func setPlaybackPaused(_ paused: Bool) {
        if paused {
            for deck in decks {
                deck.player?.pause()
            }
        } else if !showingSprite, let p = activeDeck.player {
            p.play()
        }
    }

    func activeVideoLoopDuration() -> TimeInterval? {
        guard !showingSprite,
              activeDeck.loops,
              let item = activeDeck.player?.currentItem else {
            return nil
        }
        let dur = CMTimeGetSeconds(item.duration)
        return (dur.isFinite && dur > 0.3) ? dur : nil
    }

    /// Returns the live GPU-synced playback timestamp of the currently visible video clip (if matching `clipName`),
    /// allowing Root-Motion translation to stay phase-locked to the exact frame shown on screen.
    func activeVideoPlaybackTime(forClip clipName: String) -> (time: TimeInterval, duration: TimeInterval)? {
        guard !showingSprite,
              activeDeck.clipName == clipName,
              let item = activeDeck.player?.currentItem else {
            return nil
        }
        let dur = CMTimeGetSeconds(item.duration)
        let cur = CMTimeGetSeconds(item.currentTime())
        guard dur.isFinite, dur > 0.05, cur.isFinite, cur >= 0 else { return nil }
        let t = activeDeck.loops ? cur.truncatingRemainder(dividingBy: dur) : min(cur, dur)
        return (t, dur)
    }

    /// Returns true if no looping video is active, OR the currently playing looping clip
    /// is right near its canonical Start/End neutral pose (`within tolerance` seconds of seam).
    func isActiveLoopNearSeam(tolerance: TimeInterval = 0.22) -> Bool {
        guard !showingSprite,
              activeDeck.loops,
              let item = activeDeck.player?.currentItem else {
            return true
        }
        let dur = CMTimeGetSeconds(item.duration)
        let cur = CMTimeGetSeconds(item.currentTime())
        guard dur.isFinite, dur > 0.4, cur.isFinite, cur >= 0 else { return true }
        let modCur = cur.truncatingRemainder(dividingBy: dur)
        return modCur <= tolerance || (dur - modCur) <= tolerance
    }

    private func cachedAsset(for url: URL) -> AVURLAsset {
        if let existing = assetCache[url] {
            return existing
        }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        assetCache[url] = asset
        return asset
    }

    private func transitionToVideo(url: URL, clipName: String, loop: Bool, fadeDuration: CFTimeInterval) {
        // Already playing or loading this exact clip?
        if targetVideoURL == url && targetVideoLoops == loop {
            if !showingSprite, activeDeck.url == url, let p = activeDeck.player, loop && p.rate == 0 {
                p.play()
            }
            return
        }

        transitionGeneration += 1
        let gen = transitionGeneration
        targetVideoURL = url
        targetVideoLoops = loop
        activeVideoClipName = clipName

        // Stage incoming clip on standbyDeck while activeDeck (or spriteLayer) keeps rendering uninterrupted!
        let incoming = standbyDeck
        incoming.teardown()

        let asset = cachedAsset(for: url)
        let item = AVPlayerItem(asset: asset)
        let player = AVQueuePlayer(playerItem: item)
        player.isMuted = true
        player.automaticallyWaitsToMinimizeStalling = false

        if loop {
            player.actionAtItemEnd = .none
            incoming.looper = AVPlayerLooper(player: player, templateItem: item)
        } else {
            player.actionAtItemEnd = .pause
            incoming.looper = nil
        }

        incoming.player = player
        incoming.url = url
        incoming.clipName = clipName
        incoming.loops = loop
        incoming.isFadingOut = false

        let m = spriteMetrics()
        let xform = computeMediaTransform(metrics: m)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        incoming.layer.bounds = CGRect(x: 0, y: 0, width: m.width, height: m.height)
        incoming.layer.anchorPoint = xform.anchor
        incoming.layer.position = xform.pos
        incoming.layer.transform = xform.transform
        incoming.layer.opacity = 0.0
        incoming.layer.isHidden = false
        incoming.layer.zPosition = 4
        incoming.layer.player = player
        CATransaction.commit()

        player.play()

        // Observe when the GPU compositor actually has frame 0 decoded (ZERO blank-frame flash!)
        var committed = false
        let commitOnce = { [weak self] in
            guard let self, !committed, self.transitionGeneration == gen else { return }
            committed = true
            incoming.readyObserver?.invalidate()
            incoming.readyObserver = nil
            self.commitDeckSwap(incoming: incoming, generation: gen, fadeDuration: fadeDuration)
        }

        if incoming.layer.isReadyForDisplay {
            commitOnce()
        } else {
            incoming.readyObserver = incoming.layer.observe(\.isReadyForDisplay, options: [.new]) { layer, _ in
                if layer.isReadyForDisplay {
                    DispatchQueue.main.async { commitOnce() }
                }
            }
            // Safety ceiling so a clip can never stall waiting for KVO
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                commitOnce()
            }
        }
    }

    private func commitDeckSwap(incoming: VideoDeck, generation gen: Int, fadeDuration: CFTimeInterval) {
        let outgoing = activeDeck
        let wasShowingSprite = showingSprite

        // Promote incoming to activeDeck
        activeDeckIndex = (incoming === decks[0]) ? 0 : 1
        showingSprite = false

        let dur = max(0.05, fadeDuration)
        let outDur = dur * 1.25

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        incoming.layer.zPosition = 3
        outgoing.layer.zPosition = 2
        spriteLayer.zPosition = wasShowingSprite ? 2 : 1
        incoming.layer.isHidden = false
        incoming.layer.opacity = 1.0
        CATransaction.commit()

        // Solid-first cross-dissolve: incoming fades 0->1 ON TOP before outgoing fades 1->0 -> zero ghostly alpha dip!
        let fadeIn = CABasicAnimation(keyPath: "opacity")
        fadeIn.fromValue = 0.0
        fadeIn.toValue = 1.0
        fadeIn.duration = dur
        fadeIn.timingFunction = CAMediaTimingFunction(name: .easeOut)
        incoming.layer.add(fadeIn, forKey: "deckFadeIn")

        if !wasShowingSprite && outgoing.player != nil {
            outgoing.isFadingOut = true
            let fadeOut = CAKeyframeAnimation(keyPath: "opacity")
            fadeOut.values = [1.0, 1.0, 0.0]
            fadeOut.keyTimes = [0.0, 0.45, 1.0]
            fadeOut.duration = outDur
            fadeOut.fillMode = .forwards
            fadeOut.isRemovedOnCompletion = false

            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                guard let self, self.transitionGeneration == gen else { return }
                outgoing.teardown()
            }
            outgoing.layer.add(fadeOut, forKey: "deckFadeOut")
            CATransaction.commit()
        } else if wasShowingSprite {
            let fadeOut = CAKeyframeAnimation(keyPath: "opacity")
            fadeOut.values = [1.0, 1.0, 0.0]
            fadeOut.keyTimes = [0.0, 0.45, 1.0]
            fadeOut.duration = outDur
            fadeOut.fillMode = .forwards
            fadeOut.isRemovedOnCompletion = false

            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                guard let self, self.transitionGeneration == gen else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.spriteLayer.removeAllAnimations()
                self.spriteLayer.isHidden = true
                self.spriteLayer.opacity = 0.0
                CATransaction.commit()
            }
            spriteLayer.add(fadeOut, forKey: "spriteFadeOut")
            CATransaction.commit()
        }
    }

    private func transitionToSprite(cgImage: CGImage?, poseChanged: Bool, softPoseSwap: Bool, fadeDuration: CFTimeInterval) {
        if showingSprite && targetVideoURL == nil {
            if poseChanged || spriteLayer.contents == nil {
                if poseChanged && softPoseSwap && spriteLayer.contents != nil {
                    let fade = CATransition()
                    fade.type = .fade
                    fade.duration = 0.075
                    spriteLayer.add(fade, forKey: "softPoseSwap")
                }
                spriteLayer.contents = cgImage
            }
            spriteLayer.isHidden = false
            spriteLayer.opacity = 1.0
            return
        }

        // Switching from Video -> Sprite smoothly with zero blank frame!
        transitionGeneration += 1
        let gen = transitionGeneration
        targetVideoURL = nil
        activeVideoClipName = nil
        showingSprite = true
        standbyDeck.teardown()

        let outgoing = activeDeck
        let dur = max(0.06, fadeDuration)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spriteLayer.removeAllAnimations()
        spriteLayer.contents = cgImage
        spriteLayer.zPosition = 4
        outgoing.layer.zPosition = 2
        spriteLayer.isHidden = false
        spriteLayer.opacity = 1.0
        CATransaction.commit()

        let fadeIn = CABasicAnimation(keyPath: "opacity")
        fadeIn.fromValue = 0.0
        fadeIn.toValue = 1.0
        fadeIn.duration = dur
        fadeIn.timingFunction = CAMediaTimingFunction(name: .easeOut)
        spriteLayer.add(fadeIn, forKey: "spriteFadeIn")

        if outgoing.player != nil {
            outgoing.isFadingOut = true
            let fadeOut = CAKeyframeAnimation(keyPath: "opacity")
            fadeOut.values = [1.0, 1.0, 0.0]
            fadeOut.keyTimes = [0.0, 0.45, 1.0]
            fadeOut.duration = dur * 1.25
            fadeOut.fillMode = .forwards
            fadeOut.isRemovedOnCompletion = false

            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                guard let self, self.transitionGeneration == gen else { return }
                outgoing.teardown()
            }
            outgoing.layer.add(fadeOut, forKey: "deckFadeOut")
            CATransaction.commit()
        }
    }

    func render(
        pose: PetPose,
        skin: PetSkin,
        videoClipName: String? = nil,
        videoLoop: Bool = true,
        crossfadeDuration: CFTimeInterval = 0.18,
        facingRight: Bool,
        scaleX: CGFloat = 1.0,
        scaleY: CGFloat = 1.0,
        rotation: CGFloat = 0.0,
        offsetY: CGFloat = 0.0,
        anchorTop: Bool = false,
        shadowAlpha: Float = 1.0
    ) {
        let resolvedVideoURL: URL? = videoClipName.flatMap { ClipStore.shared.url(named: $0, skin: skin) }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let poseChanged = (pose != currentPose || skin != currentSkin)
        currentPose = pose
        currentSkin = skin
        self.facingRight = facingRight
        self.currentScaleX = scaleX
        self.currentScaleY = scaleY
        self.currentRotation = rotation
        self.currentOffsetY = offsetY
        self.currentAnchorTop = anchorTop

        let m = spriteMetrics()
        if abs(spriteLayer.bounds.width - m.width) > 0.5 || abs(spriteLayer.bounds.height - m.height) > 0.5 {
            let contentBounds = CGRect(x: 0, y: 0, width: m.width, height: m.height)
            spriteLayer.bounds = contentBounds
            for deck in decks {
                deck.layer.bounds = contentBounds
            }
            effectLayer.frame = bounds
        }
        updateMediaPositionAndTransform(metrics: m, incomingURL: resolvedVideoURL)

        let airborneShrink = max(0.70, 1.0 - max(0, offsetY) / (48.0 * sizeScale))
        let shW = m.width * pose.shadowWidthRatio * scaleX * airborneShrink
        let shH = max(8, m.height * 0.11 * airborneShrink)
        shadowLayer.frame = CGRect(
            x: (bounds.width - shW) * 0.5,
            y: m.bottomMargin - shH * 0.18,
            width: shW,
            height: shH
        )
        let targetShadow: Float = pose.showsGroundShadow ? (shadowAlpha * Float(airborneShrink)) : 0.0
        smoothedShadowAlpha += (targetShadow - smoothedShadowAlpha) * 0.22
        shadowLayer.opacity = smoothedShadowAlpha

        CATransaction.commit()

        // Drive A/B dual-deck crossfade OUTSIDE setDisableActions so animations glide seamlessly!
        if let url = resolvedVideoURL, let clipName = videoClipName {
            transitionToVideo(url: url, clipName: clipName, loop: videoLoop, fadeDuration: crossfadeDuration)
        } else {
            let img = SpriteStore.shared.cgImage(for: pose, skin: skin)
            transitionToSprite(
                cgImage: img,
                poseChanged: poseChanged,
                softPoseSwap: pose.prefersSoftTransition,
                fadeDuration: crossfadeDuration
            )
        }
    }

    // MARK: - Size-Aware Particle Effects

    func spawnDustPuff(movingRight: Bool) {
        let s = sizeScale
        let puff = CALayer()
        let size = CGFloat.random(in: 8...14) * s
        let startX = bounds.midX + (movingRight ? -bounds.width * 0.24 : bounds.width * 0.24)
        let startY = bounds.height * 0.08 + CGFloat.random(in: 0...6) * s
        puff.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        puff.cornerRadius = size * 0.5
        puff.backgroundColor = NSColor(calibratedWhite: 0.94, alpha: 0.72).cgColor
        puff.position = CGPoint(x: startX, y: startY)
        effectLayer.addSublayer(puff)

        let driftX: CGFloat = (movingRight ? -1 : 1) * CGFloat.random(in: 14...28) * s
        let move = CABasicAnimation(keyPath: "position")
        move.fromValue = NSValue(point: NSPoint(x: startX, y: startY))
        move.toValue = NSValue(point: NSPoint(x: startX + driftX, y: startY + CGFloat.random(in: 8...18) * s))

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.55
        scale.toValue = 1.65

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.78
        fade.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [move, scale, fade]
        group.duration = 0.42
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false

        CATransaction.begin()
        CATransaction.setCompletionBlock { puff.removeFromSuperlayer() }
        puff.add(group, forKey: "dustPuff")
        CATransaction.commit()
    }

    func spawnHeartParticles(count: Int = 3) {
        let symbols = ["♥", "♡", "♥"]
        let s = sizeScale
        for i in 0..<count {
            let delay = Double(i) * 0.11
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.spawnFloatingBadge(
                    text: symbols[i % symbols.count],
                    fontSize: CGFloat.random(in: 14...20) * s,
                    color: NSColor(calibratedRed: 1.0, green: 0.42, blue: 0.56, alpha: 1.0),
                    startX: self.bounds.midX + CGFloat.random(in: -26...26) * s,
                    startY: self.bounds.height * 0.68,
                    rise: CGFloat.random(in: 34...54) * s,
                    driftX: CGFloat.random(in: -20...20) * s,
                    duration: 1.05
                )
            }
        }
    }

    func spawnMeowBubble() {
        let s = sizeScale
        let text = ["喵~", "喵♡", "咪~"].randomElement() ?? "喵~"
        spawnFloatingBadge(
            text: text,
            fontSize: CGFloat.random(in: 14...17) * s,
            color: NSColor(calibratedRed: 0.96, green: 0.44, blue: 0.54, alpha: 1.0),
            startX: bounds.midX + (facingRight ? 34 : -34) * s,
            startY: bounds.height * 0.68,
            rise: 42 * s,
            driftX: (facingRight ? 14 : -14) * s,
            duration: 1.35
        )
    }

    func spawnSleepZ() {
        let s = sizeScale
        spawnFloatingBadge(
            text: ["z", "Z", "zZ"].randomElement() ?? "z",
            fontSize: CGFloat.random(in: 12...17) * s,
            color: NSColor(calibratedRed: 0.52, green: 0.62, blue: 0.82, alpha: 0.92),
            startX: bounds.midX + (facingRight ? 26 : -26) * s,
            startY: bounds.height * 0.54,
            rise: 46 * s,
            driftX: (facingRight ? 18 : -18) * s,
            duration: 1.85
        )
    }

    private func spawnFloatingBadge(
        text: String,
        fontSize: CGFloat,
        color: NSColor,
        startX: CGFloat,
        startY: CGFloat,
        rise: CGFloat,
        driftX: CGFloat,
        duration: CFTimeInterval
    ) {
        let badge = CATextLayer()
        badge.string = text
        badge.font = NSFont.systemFont(ofSize: fontSize, weight: .bold)
        badge.fontSize = fontSize
        badge.foregroundColor = color.cgColor
        badge.alignmentMode = .center
        badge.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        let boxSize = max(28, fontSize * 1.8)
        badge.bounds = CGRect(x: 0, y: 0, width: boxSize, height: boxSize)
        badge.position = CGPoint(x: startX, y: startY)
        badge.shadowColor = NSColor.white.cgColor
        badge.shadowOpacity = 0.85
        badge.shadowRadius = 2.0
        badge.shadowOffset = .zero
        effectLayer.addSublayer(badge)

        let move = CABasicAnimation(keyPath: "position")
        move.fromValue = NSValue(point: NSPoint(x: startX, y: startY))
        move.toValue = NSValue(point: NSPoint(x: startX + driftX, y: startY + rise))

        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = [0.4, 1.15, 0.95]
        scale.keyTimes = [0, 0.35, 1.0]

        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0.0, 1.0, 1.0, 0.0]
        fade.keyTimes = [0.0, 0.18, 0.65, 1.0]

        let group = CAAnimationGroup()
        group.animations = [move, scale, fade]
        group.duration = duration
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false

        CATransaction.begin()
        CATransaction.setCompletionBlock { badge.removeFromSuperlayer() }
        badge.add(group, forKey: "floatUp")
        CATransaction.commit()
    }

    // MARK: - Pixel-Accurate Transparent Click-Through (Both Video & Sprite!)

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }

        let m = spriteMetrics()
        let xform = computeMediaTransform(metrics: m)
        let sx = max(0.25, currentScaleX)
        let sy = max(0.25, currentScaleY)
        let nx = xform.anchor.x + (local.x - xform.pos.x) / (m.width * sx)
        let ny = xform.anchor.y + (local.y - xform.pos.y) / (m.height * sy)
        guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return nil }

        if let clipName = activeVideoClipName, !showingSprite {
            let hit = ClipStore.shared.hitTest(
                clipName: clipName,
                skin: currentSkin,
                normalizedX: nx,
                normalizedYFromBottom: ny,
                flippedX: !facingRight
            )
            return hit ? self : nil
        }

        let hit = SpriteStore.shared.hitTest(
            pose: currentPose,
            skin: currentSkin,
            normalizedX: nx,
            normalizedYFromBottom: ny,
            flippedX: !facingRight
        )
        return hit ? self : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    // MARK: - Mouse Drag / Tap / Right-Click

    private(set) var isContextMenuOpen: Bool = false
    var isPointerTracking: Bool { isDragging || isContextMenuOpen }

    override func mouseDown(with event: NSEvent) {
        let screenPt = NSEvent.mouseLocation
        isDragging = true
        dragMoved = false
        dragStartScreenPoint = screenPt
        dragSamples = [(screenPt, ProcessInfo.processInfo.systemUptime)]
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        let screenPt = NSEvent.mouseLocation
        let now = ProcessInfo.processInfo.systemUptime

        if !dragMoved {
            let dist = hypot(screenPt.x - dragStartScreenPoint.x, screenPt.y - dragStartScreenPoint.y)
            if dist >= 5 {
                dragMoved = true
                interactionDelegate?.petDidBeginDrag(atScreenPoint: screenPt)
            }
        }
        if dragMoved {
            dragSamples.append((screenPt, now))
            if dragSamples.count > 6 {
                dragSamples.removeFirst(dragSamples.count - 6)
            }
            interactionDelegate?.petDidDrag(toScreenPoint: screenPt)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false

        if dragMoved {
            let velocity = computeReleaseVelocity()
            interactionDelegate?.petDidEndDrag(velocity: velocity)
        } else {
            if event.clickCount >= 2 {
                interactionDelegate?.petDidDoubleTap()
            } else {
                interactionDelegate?.petDidTap()
            }
        }
        dragSamples.removeAll()
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = interactionDelegate?.petContextMenu() else { return }
        isContextMenuOpen = true
        defer { isContextMenuOpen = false }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    private func computeReleaseVelocity() -> CGVector {
        guard let first = dragSamples.first, let last = dragSamples.last else { return .zero }
        let dt = last.time - first.time
        guard dt > 0.008 else { return .zero }
        let rawVx = (last.point.x - first.point.x) / dt
        let rawVy = (last.point.y - first.point.y) / dt
        let maxSpeed: CGFloat = 1100
        return CGVector(
            dx: max(-maxSpeed, min(maxSpeed, rawVx * 0.72)),
            dy: max(-maxSpeed, min(maxSpeed, rawVy * 0.72))
        )
    }
}
