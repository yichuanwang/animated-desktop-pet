import AppKit
import CoreGraphics

enum SurfaceKind: Equatable {
    case appWindow
    case dock
    case screenFloor
}

struct Surface: Equatable {
    let id: String
    let windowID: CGWindowID?
    let ownerPID: pid_t?
    let ownerName: String
    /// AppKit screen Y coordinate of the top edge the pet stands on
    let topY: CGFloat
    let minX: CGFloat
    let maxX: CGFloat
    let kind: SurfaceKind

    var width: CGFloat { maxX - minX }
    var midX: CGFloat { (minX + maxX) * 0.5 }
}

final class SurfaceTracker {
    /// Subtle breathing margin above the physical bottom screen edge so paws & soft ground shadow never hug the bezel.
    static let screenFloorBottomPadding: CGFloat = 16.0

    private(set) var surfaces: [Surface] = []
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private let scanQueue = DispatchQueue(label: "com.personal.ZhumiPet.surfaceScan", qos: .utility)
    private var isAsyncScanInFlight = false

    /// Height of the primary display (origin == .zero in AppKit). Used for exact CG <-> AppKit Y-flip across ALL displays.
    var primaryScreenHeight: CGFloat {
        if let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) {
            return primary.frame.height
        }
        return NSScreen.screens.first?.frame.height ?? 900
    }

    func cgRectToAppKit(_ cgRect: CGRect) -> NSRect {
        let h = primaryScreenHeight
        return NSRect(
            x: cgRect.origin.x,
            y: h - cgRect.origin.y - cgRect.height,
            width: cgRect.width,
            height: cgRect.height
        )
    }

    func refresh(includeAppWindows: Bool) {
        let screenSnap = captureScreenSnapshots()
        self.surfaces = Self.computeSurfaces(
            screenSnapshots: screenSnap,
            primaryHeight: primaryScreenHeight,
            ownPID: ownPID,
            includeAppWindows: includeAppWindows
        )
    }

    /// Non-blocking background window scan so `CGWindowListCopyWindowInfo` (up to 21ms IPC!)
    /// NEVER stalls the 120Hz display link main thread while walking or running.
    func refreshAsync(includeAppWindows: Bool, completion: @escaping () -> Void) {
        guard !isAsyncScanInFlight else { return }
        isAsyncScanInFlight = true
        let screenSnap = captureScreenSnapshots()
        let primaryH = primaryScreenHeight
        let pid = ownPID
        scanQueue.async { [weak self] in
            let computed = Self.computeSurfaces(
                screenSnapshots: screenSnap,
                primaryHeight: primaryH,
                ownPID: pid,
                includeAppWindows: includeAppWindows
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.surfaces = computed
                self.isAsyncScanInFlight = false
                completion()
            }
        }
    }

    private struct ScreenSnapshot {
        let frame: NSRect
        let visibleFrame: NSRect
    }

    private func captureScreenSnapshots() -> [ScreenSnapshot] {
        NSScreen.screens.map { ScreenSnapshot(frame: $0.frame, visibleFrame: $0.visibleFrame) }
    }

    private static func cgRectToAppKit(_ cgRect: CGRect, primaryHeight h: CGFloat) -> NSRect {
        NSRect(
            x: cgRect.origin.x,
            y: h - cgRect.origin.y - cgRect.height,
            width: cgRect.width,
            height: cgRect.height
        )
    }

    private static func computeSurfaces(
        screenSnapshots screens: [ScreenSnapshot],
        primaryHeight: CGFloat,
        ownPID: pid_t,
        includeAppWindows: Bool
    ) -> [Surface] {
        var result: [Surface] = []

        // Single CGWindowList IPC call shared for BOTH Dock detection and app window ledges!
        let allOnScreen = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []

        // 1. Add screen floors & bottom Dock ledges for every connected display
        for (idx, screen) in screens.enumerated() {
            let f = screen.frame
            let vf = screen.visibleFrame

            result.append(Surface(
                id: "floor-\(idx)",
                windowID: nil,
                ownerPID: nil,
                ownerName: "Desktop",
                topY: f.minY + Self.screenFloorBottomPadding,
                minX: vf.minX,
                maxX: vf.maxX,
                kind: .screenFloor
            ))

            // Detect bottom Dock via visibleFrame inset
            if vf.minY > f.minY + 18 {
                let dockRect = detectDockRect(in: allOnScreen, screenFrame: f, primaryHeight: primaryHeight) ?? NSRect(
                    x: f.minX + f.width * 0.15,
                    y: f.minY,
                    width: f.width * 0.70,
                    height: vf.minY - f.minY
                )
                result.append(Surface(
                    id: "dock-\(idx)",
                    windowID: nil,
                    ownerPID: nil,
                    ownerName: "Dock",
                    topY: dockRect.maxY,
                    minX: dockRect.minX + 8,
                    maxX: dockRect.maxX - 8,
                    kind: .dock
                ))
            }
        }

        guard includeAppWindows else {
            return result
        }

        // 2. Scan visible on-screen application windows in Z-order (front-to-back)
        var occluders: [NSRect] = []
        let minLedgeWidth: CGFloat = 68

        for info in allOnScreen {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard alpha > 0.2 else { continue }

            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict),
                  cgRect.width >= 140, cgRect.height >= 90 else { continue }

            let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? "App"
            // Skip system desktop / wallpaper / invisible helpers
            if ownerName == "Window Server" || ownerName == "Wallpaper" || ownerName == "Dock" || ownerName == "Control Center" {
                continue
            }

            let appRect = cgRectToAppKit(cgRect, primaryHeight: primaryHeight)

            // Ensure top edge is actually inside a visible screen area (below menu bar, leaving room for cat)
            guard let hostScreen = screens.first(where: { $0.frame.intersects(appRect) }) else {
                occluders.append(appRect)
                continue
            }
            let topY = appRect.maxY
            // Skip maximized/fullscreen windows whose top edge touches menu bar (no headroom for pet)
            let maxStandableY = hostScreen.visibleFrame.maxY - 22
            if topY <= maxStandableY && topY >= hostScreen.frame.minY + 40 {
                let winID = (info[kCGWindowNumber as String] as? CGWindowID) ?? 0
                let baseInterval = (max(hostScreen.frame.minX + 6, appRect.minX + 14),
                                    min(hostScreen.frame.maxX - 6, appRect.maxX - 14))

                if baseInterval.1 - baseInterval.0 >= minLedgeWidth {
                    // Subtract horizontal intervals occluded by windows strictly in front
                    var exposed: [(CGFloat, CGFloat)] = [baseInterval]
                    for occ in occluders {
                        // An occluder blocks this top edge if it overlaps vertically around topY..topY+36
                        if occ.minY <= topY + 28 && occ.maxY >= topY - 4 {
                            exposed = subtractInterval(exposed, remove: (occ.minX - 4, occ.maxX + 4))
                            if exposed.isEmpty { break }
                        }
                    }

                    for (segIdx, seg) in exposed.enumerated() where (seg.1 - seg.0) >= minLedgeWidth {
                        result.append(Surface(
                            id: "win-\(winID)-\(segIdx)",
                            windowID: winID,
                            ownerPID: pid,
                            ownerName: ownerName,
                            topY: topY,
                            minX: seg.0,
                            maxX: seg.1,
                            kind: .appWindow
                        ))
                    }
                }
            }

            // Record this window as an occluder for windows further behind
            occluders.append(appRect)
        }

        return result
    }

    /// Ultra-fast single-window live tracking via CGWindowList (.optionIncludingWindow).
    /// Works WITHOUT requiring Accessibility permission!
    func liveWindowFrame(windowID: CGWindowID) -> NSRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let info = list.first else {
            return nil
        }
        if let onScreen = info[kCGWindowIsOnscreen as String] as? Bool, !onScreen {
            return nil
        }
        guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
              let cgRect = CGRect(dictionaryRepresentation: boundsDict),
              cgRect.width >= 100, cgRect.height >= 60 else {
            return nil
        }
        return cgRectToAppKit(cgRect)
    }

    /// Finds the best top-most visible window surface (for "Perch on Frontmost Window" action).
    func frontmostAppWindowSurface() -> Surface? {
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if let frontPID, let match = surfaces.first(where: { $0.kind == .appWindow && $0.ownerPID == frontPID }) {
            return match
        }
        return surfaces.first(where: { $0.kind == .appWindow })
    }

    /// Finds the highest surface directly beneath (x, fromY) for landing when falling.
    func landingSurface(atX x: CGFloat, previousY: CGFloat, currentY: CGFloat, halfFootWidth: CGFloat) -> Surface? {
        let margin = halfFootWidth * 0.45
        var best: Surface?
        for s in surfaces {
            guard x >= s.minX - margin && x <= s.maxX + margin else { continue }
            // Crossed topY downward during this physics step
            if previousY >= s.topY - 6 && currentY <= s.topY + 4 {
                if best == nil || s.topY > best!.topY {
                    best = s
                }
            }
        }
        return best
    }

    /// Finds the highest surface strictly below currentY (e.g., when jumping off a ledge).
    func highestSurfaceBelow(x: CGFloat, y: CGFloat) -> Surface? {
        var best: Surface?
        for s in surfaces {
            guard x >= s.minX && x <= s.maxX, s.topY <= y + 2 else { continue }
            if best == nil || s.topY > best!.topY {
                best = s
            }
        }
        return best
    }

    /// Combined bounding frame across all screens for horizontal boundary clamping.
    func allScreensBounds() -> NSRect {
        NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
    }

    func screen(containing point: NSPoint) -> NSScreen {
        NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main ?? NSScreen.screens[0]
    }

    private static func detectDockRect(in rawList: [[String: Any]], screenFrame: NSRect, primaryHeight: CGFloat) -> NSRect? {
        for info in rawList {
            guard (info[kCGWindowOwnerName as String] as? String) == "Dock",
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict),
                  cgRect.width > 120, cgRect.height > 24, cgRect.height < 180 else {
                continue
            }
            let r = cgRectToAppKit(cgRect, primaryHeight: primaryHeight)
            if screenFrame.intersects(r) && abs(r.minY - screenFrame.minY) < 40 {
                return r
            }
        }
        return nil
    }

    private static func subtractInterval(_ intervals: [(CGFloat, CGFloat)], remove: (CGFloat, CGFloat)) -> [(CGFloat, CGFloat)] {
        var out: [(CGFloat, CGFloat)] = []
        for (a, b) in intervals {
            if remove.1 <= a || remove.0 >= b {
                out.append((a, b))
            } else {
                if remove.0 > a { out.append((a, remove.0)) }
                if remove.1 < b { out.append((remove.1, b)) }
            }
        }
        return out
    }
}
