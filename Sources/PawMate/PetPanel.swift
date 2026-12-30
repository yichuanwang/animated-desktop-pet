import AppKit
import AVFoundation
import QuartzCore

final class PetPanel: NSPanel {
    static let canvasAspect: CGFloat = 1.5
    /// Generous invisible transparent overflow around the logical cat box so scaled/wide clips
    /// (`1.38x` turn/groom_butt, `1.28x` drag, `1.16x` full-height clips + squash bounce) NEVER clip!
    static let panelWidthRatio: CGFloat = 1.98
    static let panelHeightRatio: CGFloat = 1.32
    static let bottomMarginRatio: CGFloat = 0.14

    static func panelSize(forCatHeight catHeight: CGFloat) -> NSSize {
        NSSize(
            width: round(catHeight * panelWidthRatio),
            height: round(catHeight * panelHeightRatio)
        )
    }

    init(height: CGFloat) {
        let size = PetPanel.panelSize(forCatHeight: height)
        super.init(
            contentRect: NSRect(x: 300, y: 300, width: size.width, height: size.height),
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
        // Start click-through; PetEngine unlocks mouse events at 120Hz ONLY when the cursor
        // is directly over opaque pet pixels so WindowServer never swallows clicks around the cat.
        ignoresMouseEvents = true
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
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
        var readyTimeoutWorkItem: DispatchWorkItem?
        var itemStatusObserver: NSKeyValueObservation?
        var looperStatusObserver: NSKeyValueObservation?
        var isFadingOut: Bool = false

        func teardown() {
            readyTimeoutWorkItem?.cancel()
            readyTimeoutWorkItem = nil
            readyObserver?.invalidate()
            readyObserver = nil
            itemStatusObserver?.invalidate()
            itemStatusObserver = nil
            looperStatusObserver?.invalidate()
            looperStatusObserver = nil
            // Disable AVPlayerLooper BEFORE mutating/clearing the player queue so it never
            // re-enqueues or leaks a failed item during teardown.
            looper?.disableLooping()
            looper = nil
            player?.pause()
            player?.removeAllItems()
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
    private let nameBadgeLayer = CALayer()
    private let nameBadgeTextLayer = CATextLayer()
    private var nameBadgeText: String?
    private var nameBadgeFadeWorkItem: DispatchWorkItem?
    private var nameBadgeGeneration: Int = 0

    private var activeDeckIndex: Int = 0
    private var activeDeck: VideoDeck { decks[activeDeckIndex] }
    private var standbyDeck: VideoDeck { decks[1 - activeDeckIndex] }

    private var assetCache: [URL: AVURLAsset] = [:]
    private var assetCacheOrder: [URL] = []
    private static let maxCachedAssets = 16
    private var isShutDown: Bool = false
    private var targetVideoURL: URL?
    private var targetVideoLoops: Bool = true
    private var showingSprite: Bool = true
    private var transitionGeneration: Int = 0

    private(set) var currentPose: PetPose = .idle
    private(set) var currentPackID: String = PetPackStore.shared.defaultPack.id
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

    private var catHeight: CGFloat {
        max(80.0, bounds.height / PetPanel.panelHeightRatio)
    }

    private var sizeScale: CGFloat {
        max(0.5, catHeight / 175.0)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        setupLayers()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        resetVideoCache()
    }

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

        nameBadgeLayer.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.74).cgColor
        nameBadgeLayer.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.24).cgColor
        nameBadgeLayer.borderWidth = 0.75
        nameBadgeLayer.shadowColor = NSColor.black.cgColor
        nameBadgeLayer.shadowOpacity = 0.28
        nameBadgeLayer.shadowRadius = 4.0
        nameBadgeLayer.shadowOffset = CGSize(width: 0, height: -1)
        nameBadgeLayer.zPosition = 20
        nameBadgeLayer.isHidden = true

        nameBadgeTextLayer.alignmentMode = .center
        nameBadgeTextLayer.foregroundColor = NSColor.white.cgColor
        nameBadgeTextLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        nameBadgeTextLayer.truncationMode = .end
        nameBadgeLayer.addSublayer(nameBadgeTextLayer)
        effectLayer.addSublayer(nameBadgeLayer)

        layoutSublayers()
    }

    override func layout() {
        super.layout()
        layoutSublayers()
    }

    private func spriteMetrics() -> (width: CGFloat, height: CGFloat, bottomMargin: CGFloat) {
        let h = catHeight
        let spriteH = h * 0.88
        let spriteW = spriteH * PetPanel.canvasAspect
        let bottomMargin = h * PetPanel.bottomMarginRatio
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
        layoutNameBadge(metrics: m)

        CATransaction.commit()
    }

    func setNameBadge(_ text: String?) {
        nameBadgeFadeWorkItem?.cancel()
        nameBadgeFadeWorkItem = nil
        nameBadgeGeneration += 1
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        nameBadgeText = (trimmed?.isEmpty == false) ? trimmed : nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        nameBadgeLayer.removeAllAnimations()
        nameBadgeLayer.opacity = 1.0
        layoutNameBadge(metrics: spriteMetrics())
        CATransaction.commit()
    }

    /// Keeps the visitor name pill visible briefly on arrival, then smoothly fades it away so the pet stays clean.
    func fadeOutNameBadge(after delay: TimeInterval) {
        guard nameBadgeText != nil else { return }
        nameBadgeFadeWorkItem?.cancel()
        let gen = nameBadgeGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.nameBadgeGeneration == gen, self.nameBadgeText != nil else { return }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1.0
            fade.toValue = 0.0
            fade.duration = 0.45
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            fade.fillMode = .forwards
            fade.isRemovedOnCompletion = false

            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                guard let self, self.nameBadgeGeneration == gen else { return }
                self.nameBadgeText = nil
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.nameBadgeLayer.removeAllAnimations()
                self.nameBadgeLayer.opacity = 1.0
                self.nameBadgeLayer.isHidden = true
                CATransaction.commit()
            }
            self.nameBadgeLayer.add(fade, forKey: "badgeFadeOut")
            CATransaction.commit()
        }
        nameBadgeFadeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.2, delay), execute: work)
    }

    private func layoutNameBadge(metrics m: (width: CGFloat, height: CGFloat, bottomMargin: CGFloat)) {
        guard let text = nameBadgeText, !text.isEmpty else {
            nameBadgeLayer.isHidden = true
            return
        }
        let s = max(0.85, min(1.22, sizeScale))
        let fontSize: CGFloat = round(11.0 * s)
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let padX: CGFloat = round(9.0 * s)
        let padY: CGFloat = round(3.5 * s)
        let pillW = min(bounds.width - 12, ceil(textSize.width) + padX * 2)
        let pillH = ceil(textSize.height) + padY * 2
        let centerY = min(
            bounds.height - pillH * 0.5 - 2.0,
            m.bottomMargin + catHeight * 0.94 + max(0, currentOffsetY)
        )

        nameBadgeLayer.isHidden = false
        nameBadgeLayer.bounds = CGRect(x: 0, y: 0, width: pillW, height: pillH)
        nameBadgeLayer.cornerRadius = pillH * 0.5
        nameBadgeLayer.position = CGPoint(x: bounds.midX, y: centerY)

        nameBadgeTextLayer.string = text
        nameBadgeTextLayer.font = font
        nameBadgeTextLayer.fontSize = fontSize
        nameBadgeTextLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        nameBadgeTextLayer.frame = CGRect(
            x: padX * 0.5,
            y: round((pillH - textSize.height) * 0.5) - 0.5,
            width: pillW - padX,
            height: ceil(textSize.height) + 1.0
        )
    }

    private func computeMediaTransform(metrics m: (width: CGFloat, height: CGFloat, bottomMargin: CGFloat)) -> (anchor: CGPoint, pos: CGPoint, transform: CATransform3D) {
        let midX = bounds.width * 0.5
        let anchor: CGPoint
        let pos: CGPoint
        if currentAnchorTop {
            anchor = CGPoint(x: 0.5, y: 0.90)
            pos = CGPoint(x: midX, y: m.bottomMargin + catHeight * 0.98 + currentOffsetY)
        } else {
            // Anchor directly on the studio floor baseline (y = 0.04 of sprite height) so any
            // counter-scaling (`0.82x`, `1.00x`, `1.38x`) keeps paws locked 0.0px to the floor!
            let floorRatio: CGFloat = 0.04
            anchor = CGPoint(x: 0.5, y: floorRatio)
            pos = CGPoint(x: midX, y: m.bottomMargin + m.height * floorRatio + currentOffsetY)
        }

        let assetFacesLeft = (PetPackStore.shared.pack(id: currentPackID).manifest.rendering.defaultFacing == "left")
        let flip: CGFloat = (facingRight != assetFacesLeft) ? 1.0 : -1.0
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

    func shutdown() {
        isShutDown = true
        nameBadgeFadeWorkItem?.cancel()
        nameBadgeFadeWorkItem = nil
        resetVideoCache()
    }

    func resetVideoCache() {
        transitionGeneration += 1
        targetVideoURL = nil
        activeVideoClipName = nil
        showingSprite = true
        for deck in decks {
            deck.teardown()
        }
        assetCache.removeAll()
        assetCacheOrder.removeAll()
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

    func setActiveVideoRate(_ rate: Float) {
        guard !showingSprite, let p = activeDeck.player else { return }
        guard p.timeControlStatus == .playing || p.rate > 0.01 else { return }
        let clamped = max(0.62, min(1.35, rate))
        if abs(p.rate - clamped) > 0.02 {
            p.rate = clamped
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
        isActiveLoopNearStrideSeam(strideCount: 1, tolerance: tolerance)
    }

    /// Returns true when the active looping clip is within `tolerance` seconds of any canonical
    /// periodic stride seam (`strideCount` equal cycles per loop, e.g. 5 gallop bounds in 2.0s).
    func isActiveLoopNearStrideSeam(strideCount: Int, tolerance: TimeInterval = 0.09) -> Bool {
        guard !showingSprite,
              activeDeck.loops,
              let item = activeDeck.player?.currentItem else {
            return true
        }
        let dur = CMTimeGetSeconds(item.duration)
        let cur = CMTimeGetSeconds(item.currentTime())
        guard dur.isFinite, dur > 0.4, cur.isFinite, cur >= 0 else { return true }
        let count = max(1, strideCount)
        let strideDur = dur / Double(count)
        let modStride = cur.truncatingRemainder(dividingBy: strideDur)
        return modStride <= tolerance || (strideDur - modStride) <= tolerance
    }

    private func cachedAsset(for url: URL) -> AVURLAsset {
        if let existing = assetCache[url] {
            if let idx = assetCacheOrder.firstIndex(of: url) {
                assetCacheOrder.remove(at: idx)
            }
            assetCacheOrder.append(url)
            return existing
        }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        assetCache[url] = asset
        assetCacheOrder.append(url)
        trimAssetCacheIfNeeded(protecting: url)
        return asset
    }

    private func trimAssetCacheIfNeeded(protecting protectedURL: URL) {
        guard assetCache.count > Self.maxCachedAssets else { return }
        let protected: Set<URL> = Set([protectedURL, activeDeck.url, standbyDeck.url].compactMap { $0 })
        var idx = 0
        while assetCache.count > Self.maxCachedAssets && idx < assetCacheOrder.count {
            let candidate = assetCacheOrder[idx]
            if protected.contains(candidate) {
                idx += 1
                continue
            }
            assetCacheOrder.remove(at: idx)
            assetCache.removeValue(forKey: candidate)
        }
    }

    private func handleDeckPlaybackFailure(deck: VideoDeck, failedURL: URL, clipName: String, error: Error?) {
        NSLog("[PawMate] VideoDeck playback failed for '\(clipName)' (\(failedURL.lastPathComponent)): \(error?.localizedDescription ?? "unknown")")
        assetCache.removeValue(forKey: failedURL)
        assetCacheOrder.removeAll { $0 == failedURL }
        let wasTarget = (targetVideoURL == failedURL)
        deck.teardown()
        if wasTarget && !isShutDown {
            targetVideoURL = nil
            activeVideoClipName = nil
            let img = SpriteStore.shared.cgImage(for: currentPose, packID: currentPackID)
            transitionToSprite(cgImage: img, poseChanged: true, softPoseSwap: false, fadeDuration: 0.08)
        }
    }

    private func transitionToVideo(url: URL, clipName: String, loop: Bool, fadeDuration: CFTimeInterval) {
        guard !isShutDown else { return }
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
        let player: AVQueuePlayer
        if loop {
            // Canonical AVPlayerLooper setup: start with an empty AVQueuePlayer so looper owns
            // item enqueueing cleanly without removing/re-inserting item 1.
            player = AVQueuePlayer()
            player.isMuted = true
            player.automaticallyWaitsToMinimizeStalling = false
            player.actionAtItemEnd = .none
            let looper = AVPlayerLooper(player: player, templateItem: item)
            incoming.looper = looper
            incoming.looperStatusObserver = looper.observe(\.status, options: [.new]) { [weak self, weak incoming] observedLooper, _ in
                guard observedLooper.status == .failed else { return }
                let err = observedLooper.error
                DispatchQueue.main.async {
                    guard let self, let incoming, incoming.looper === observedLooper else { return }
                    self.handleDeckPlaybackFailure(deck: incoming, failedURL: url, clipName: clipName, error: err)
                }
            }
        } else {
            player = AVQueuePlayer(playerItem: item)
            player.isMuted = true
            player.automaticallyWaitsToMinimizeStalling = false
            player.actionAtItemEnd = .pause
            incoming.looper = nil
            incoming.itemStatusObserver = item.observe(\.status, options: [.new]) { [weak self, weak incoming] observedItem, _ in
                guard observedItem.status == .failed else { return }
                let err = observedItem.error
                DispatchQueue.main.async {
                    guard let self, let incoming, incoming.player?.currentItem === observedItem else { return }
                    self.handleDeckPlaybackFailure(deck: incoming, failedURL: url, clipName: clipName, error: err)
                }
            }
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
        let commitOnce = { [weak self, weak incoming] in
            guard let self, !self.isShutDown, let incoming, !committed, self.transitionGeneration == gen else { return }
            committed = true
            incoming.readyTimeoutWorkItem?.cancel()
            incoming.readyTimeoutWorkItem = nil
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
            // Safety ceiling (1.2s) cancelled immediately on commit or teardown so dead decks never outlive teardown
            let timeoutWork = DispatchWorkItem {
                commitOnce()
            }
            incoming.readyTimeoutWorkItem = timeoutWork
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.20, execute: timeoutWork)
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
            // Freeze outgoing seam frame cleanly during the crossfade so it never drifts past the handoff pose!
            outgoing.player?.pause()
            let fadeOut = CAKeyframeAnimation(keyPath: "opacity")
            fadeOut.values = [1.0, 1.0, 0.0]
            fadeOut.keyTimes = [0.0, 0.45, 1.0]
            fadeOut.duration = outDur
            fadeOut.fillMode = .forwards
            fadeOut.isRemovedOnCompletion = false

            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self, weak outgoing] in
                guard let self, !self.isShutDown, self.transitionGeneration == gen else { return }
                outgoing?.teardown()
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
        guard !isShutDown else { return }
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
            outgoing.player?.pause()
            let fadeOut = CAKeyframeAnimation(keyPath: "opacity")
            fadeOut.values = [1.0, 1.0, 0.0]
            fadeOut.keyTimes = [0.0, 0.45, 1.0]
            fadeOut.duration = dur * 1.25
            fadeOut.fillMode = .forwards
            fadeOut.isRemovedOnCompletion = false

            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self, weak outgoing] in
                guard let self, !self.isShutDown, self.transitionGeneration == gen else { return }
                outgoing?.teardown()
            }
            outgoing.layer.add(fadeOut, forKey: "deckFadeOut")
            CATransaction.commit()
        }
    }

    func render(
        pose: PetPose,
        packID: String,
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
        guard !isShutDown else { return }
        let resolvedVideoURL: URL? = videoClipName.flatMap { ClipStore.shared.url(named: $0, packID: packID) }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let poseChanged = (pose != currentPose || packID != currentPackID)
        currentPose = pose
        currentPackID = packID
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
        // Clamp video normalization counter-scale (e.g. 1.38x zoom-out compensation) so the ground shadow
        // doesn't artificially bloom and shrink while the pet's actual on-screen body size stays constant.
        let shadowScaleX = (resolvedVideoURL != nil) ? max(0.86, min(1.08, scaleX)) : scaleX
        let shW = m.width * pose.shadowWidthRatio * shadowScaleX * airborneShrink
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
        layoutNameBadge(metrics: m)

        CATransaction.commit()

        // Drive A/B dual-deck crossfade OUTSIDE setDisableActions so animations glide seamlessly!
        if let url = resolvedVideoURL, let clipName = videoClipName {
            transitionToVideo(url: url, clipName: clipName, loop: videoLoop, fadeDuration: crossfadeDuration)
        } else {
            let img = SpriteStore.shared.cgImage(for: pose, packID: packID)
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
        let m = spriteMetrics()
        let puff = CALayer()
        let size = CGFloat.random(in: 8...14) * s
        let startX = bounds.midX + (movingRight ? -m.width * 0.28 : m.width * 0.28)
        let startY = m.bottomMargin + catHeight * 0.04 + CGFloat.random(in: 0...6) * s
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
                    startY: self.spriteMetrics().bottomMargin + self.catHeight * 0.64,
                    rise: CGFloat.random(in: 34...54) * s,
                    driftX: CGFloat.random(in: -20...20) * s,
                    duration: 1.05
                )
            }
        }
    }

    func spawnVoiceBubble(texts: [String] = ["喵~", "喵♡", "咪~"]) {
        let s = sizeScale
        let text = texts.randomElement() ?? "♡"
        spawnFloatingBadge(
            text: text,
            fontSize: CGFloat.random(in: 14...17) * s,
            color: NSColor(calibratedRed: 0.96, green: 0.44, blue: 0.54, alpha: 1.0),
            startX: bounds.midX + (facingRight ? 34 : -34) * s,
            startY: spriteMetrics().bottomMargin + catHeight * 0.64,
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
            startY: spriteMetrics().bottomMargin + catHeight * 0.50,
            rise: 46 * s,
            driftX: (facingRight ? 18 : -18) * s,
            duration: 1.85
        )
    }

    /// Floating capsule banner above the pet for LAN visit greetings & host treats.
    func spawnVisitBanner(_ text: String, duration: CFTimeInterval = 2.0) {
        let s = max(0.85, min(1.22, sizeScale))
        let fontSize = round(12.0 * s)
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let textSize = (text as NSString).size(withAttributes: [.font: font])
        let padX = round(10.0 * s)
        let padY = round(4.0 * s)
        let pillW = ceil(textSize.width) + padX * 2
        let pillH = ceil(textSize.height) + padY * 2

        let pill = CALayer()
        pill.backgroundColor = NSColor(calibratedWhite: 0.10, alpha: 0.80).cgColor
        pill.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.28).cgColor
        pill.borderWidth = 0.75
        pill.cornerRadius = pillH * 0.5
        pill.bounds = CGRect(x: 0, y: 0, width: pillW, height: pillH)
        pill.shadowColor = NSColor.black.cgColor
        pill.shadowOpacity = 0.26
        pill.shadowRadius = 4.0
        pill.shadowOffset = CGSize(width: 0, height: -1)
        pill.zPosition = 25

        let label = CATextLayer()
        label.string = text
        label.font = font
        label.fontSize = fontSize
        label.foregroundColor = NSColor.white.cgColor
        label.alignmentMode = .center
        label.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        label.frame = CGRect(
            x: padX * 0.5,
            y: round((pillH - textSize.height) * 0.5) - 0.5,
            width: pillW - padX,
            height: ceil(textSize.height) + 1.0
        )
        pill.addSublayer(label)

        let startX = bounds.midX
        let extraTop: CGFloat = (nameBadgeText != nil) ? 26.0 * s : 0.0
        let startY = spriteMetrics().bottomMargin + catHeight * 0.80 + extraTop
        pill.position = CGPoint(x: startX, y: startY)
        effectLayer.addSublayer(pill)

        let move = CABasicAnimation(keyPath: "position")
        move.fromValue = NSValue(point: NSPoint(x: startX, y: startY))
        move.toValue = NSValue(point: NSPoint(x: startX, y: startY + 28.0 * s))

        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = [0.75, 1.04, 1.0]
        scale.keyTimes = [0.0, 0.22, 1.0]

        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0.0, 1.0, 1.0, 0.0]
        fade.keyTimes = [0.0, 0.14, 0.76, 1.0]

        let group = CAAnimationGroup()
        group.animations = [move, scale, fade]
        group.duration = duration
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false

        CATransaction.begin()
        CATransaction.setCompletionBlock { pill.removeFromSuperlayer() }
        pill.add(group, forKey: "visitBanner")
        CATransaction.commit()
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

    /// Single source of truth for exact silhouette hit-testing from global screen coordinates (`NSEvent.mouseLocation`).
    /// Accounts for live video frame phase, flip, scale, offsetY, anchorPoint, AND rotation!
    func isScreenPointOnPet(_ screenPoint: NSPoint, paddingPoints: CGFloat = 0) -> Bool {
        guard let win = window else { return false }
        let winPt = win.convertPoint(fromScreen: screenPoint)
        let local = convert(winPt, from: nil)
        return isLocalPointOnPet(local, paddingPoints: paddingPoints)
    }

    func isLocalPointOnPet(_ local: NSPoint, paddingPoints: CGFloat = 0) -> Bool {
        let pad = max(0, paddingPoints)
        guard bounds.insetBy(dx: -pad, dy: -pad).contains(local) else { return false }

        let visibleLayer: CALayer = showingSprite ? spriteLayer : activeDeck.layer
        let b = visibleLayer.bounds
        guard b.width > 1, b.height > 1 else { return false }

        let affine = visibleLayer.affineTransform()
        let det = affine.a * affine.d - affine.b * affine.c
        guard abs(det) > 1e-6 else { return false }

        let inv = affine.inverted()
        let dx = local.x - visibleLayer.position.x
        let dy = local.y - visibleLayer.position.y
        let unscaled = CGPoint(x: dx, y: dy).applying(inv)
        let layerX = unscaled.x + visibleLayer.anchorPoint.x * b.width
        let layerY = unscaled.y + visibleLayer.anchorPoint.y * b.height
        let nx = layerX / b.width
        let ny = layerY / b.height

        let scaleXMag = max(0.25, hypot(affine.a, affine.b))
        let scaleYMag = max(0.25, hypot(affine.c, affine.d))
        let padNormX = pad / (b.width * scaleXMag)
        let padNormY = pad / (b.height * scaleYMag)
        guard nx >= -padNormX, nx <= 1.0 + padNormX,
              ny >= -padNormY, ny <= 1.0 + padNormY else { return false }

        // Note: `affine.inverted()` already un-flips horizontal mirroring (`facingRight`), so pass `flippedX: false`!
        if !showingSprite, let clipName = activeDeck.clipName ?? activeVideoClipName {
            let liveProgress: Double? = {
                guard let live = activeVideoPlaybackTime(forClip: clipName), live.duration > 0.05 else {
                    return nil
                }
                return live.time / live.duration
            }()
            return ClipStore.shared.hitTest(
                clipName: clipName,
                packID: currentPackID,
                progress: liveProgress,
                normalizedX: nx,
                normalizedYFromBottom: ny,
                flippedX: false,
                padNormX: padNormX,
                padNormY: padNormY
            )
        }

        return SpriteStore.shared.hitTest(
            pose: currentPose,
            packID: currentPackID,
            normalizedX: nx,
            normalizedYFromBottom: ny,
            flippedX: false,
            padNormX: padNormX,
            padNormY: padNormY
        )
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return isLocalPointOnPet(local) ? self : nil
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
            // Keep a short 140ms sliding window of recent samples for accurate release velocity
            let cutoff = now - 0.14
            while dragSamples.count > 2, let oldest = dragSamples.first, oldest.time < cutoff {
                dragSamples.removeFirst()
            }
            if dragSamples.count > 12 {
                dragSamples.removeFirst(dragSamples.count - 12)
            }
            interactionDelegate?.petDidDrag(toScreenPoint: screenPt)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false

        if dragMoved {
            let velocity = computeReleaseVelocity(at: ProcessInfo.processInfo.systemUptime)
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

    private func computeReleaseVelocity(at now: TimeInterval) -> CGVector {
        guard let last = dragSamples.last else { return .zero }
        // If user paused holding the pet still for >85ms before releasing, drop straight down (no stale slingshot!)
        let idleBeforeRelease = now - last.time
        guard idleBeforeRelease <= 0.085 else { return .zero }

        // Exponentially recency-weighted velocity across segments within the last 85ms
        let windowStart = now - 0.085
        var sumVx: CGFloat = 0
        var sumVy: CGFloat = 0
        var sumW: CGFloat = 0
        for i in 1..<dragSamples.count {
            let p0 = dragSamples[i - 1]
            let p1 = dragSamples[i]
            guard p1.time >= windowStart else { continue }
            let segDt = p1.time - p0.time
            guard segDt > 0.002 else { continue }
            let age = max(0, now - p1.time)
            let w = CGFloat(exp(-age / 0.032)) * CGFloat(segDt)
            sumVx += ((p1.point.x - p0.point.x) / CGFloat(segDt)) * w
            sumVy += ((p1.point.y - p0.point.y) / CGFloat(segDt)) * w
            sumW += w
        }
        guard sumW > 0 else { return .zero }

        // Smooth hand-off gain; decay smoothly toward zero if user slightly hesitated (40–85ms) before releasing
        let pauseDecay: CGFloat = idleBeforeRelease > 0.035
            ? max(0.0, CGFloat(1.0 - (idleBeforeRelease - 0.035) / 0.050))
            : 1.0
        var vx = (sumVx / sumW) * 0.85 * pauseDecay
        var vy = (sumVy / sumW) * 0.85 * pauseDecay

        // Clamp by vector MAGNITUDE (never per-axis!) so the launch angle matches your hand throw 1:1!
        let maxSpeed: CGFloat = 1350
        let speed = hypot(vx, vy)
        if speed > maxSpeed {
            let s = maxSpeed / speed
            vx *= s
            vy *= s
        }
        return CGVector(dx: vx, dy: vy)
    }
}
