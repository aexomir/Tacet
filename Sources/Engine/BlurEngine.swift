import AppKit

/// The CGWindowList fields Tacet reads, parsed once per refresh.
struct WindowInfo {
    let id: CGWindowID
    let pid: pid_t
    let isNormal: Bool   // layer 0: an app's own window, not a menu, panel or the Dock
    let isVisible: Bool  // alpha > 0: web apps (PWAs) keep an invisible window in front of the real one
    let bounds: CGRect?  // global, top-left origin

    init?(_ w: [String: Any]) {
        guard let id = w[kCGWindowNumber as String] as? CGWindowID,
              let pid = w[kCGWindowOwnerPID as String] as? pid_t else { return nil }
        self.id = id
        self.pid = pid
        isNormal = (w[kCGWindowLayer as String] as? Int) == 0
        isVisible = ((w[kCGWindowAlpha as String] as? Double) ?? 1) > 0
        bounds = (w[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
    }
}

/// Covers every screen with a click-through blur that sits directly below the focused window.
/// macOS draws the blur (NSVisualEffectView, behind-window blending), so no Screen Recording permission.
@MainActor
final class BlurEngine {
    var depth: Double = 0.8 {
        didSet { overlays.forEach { $0.window.alphaValue = depth } }
    }

    /// Bundle IDs whose windows are cut out of the blur.
    var clearApps: Set<String> = [] {
        didSet { holes = nil; updateClearPIDs(); refresh() }
    }

    private struct Overlay {
        let window: NSWindow
        let view: NSVisualEffectView
        let screenFrame: NSRect
    }

    private var overlays: [Overlay] = []
    private var timer: Timer?
    private var anchor: CGWindowID?  // the focused window the blur is placed under
    private var holes: [CGRect]?  // nil = masks need rebuilding
    private var frontPID: pid_t = 0  // cached: asking NSWorkspace each tick is a LaunchServices round trip
    private var clearPIDs: Set<pid_t> = []  // cached: listing running apps each refresh is a LaunchServices round trip
    private var observers: [NSObjectProtocol] = []
    private var clickMonitor: Any?

    private var isOn: Bool { !overlays.isEmpty }

    func start() {
        guard !isOn else { return }
        overlays = NSScreen.screens.map(makeOverlay)
        anchor = nil
        holes = nil
        frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        updateClearPIDs()
        watchForChanges()
        refresh()
    }

    /// Stops polling while nobody can see the screen (display asleep, screen locked, user switched).
    func setPaused(_ paused: Bool) {
        timer?.fireDate = paused ? .distantFuture : Date()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        observers = []
        clickMonitor.map(NSEvent.removeMonitor)
        clickMonitor = nil
        for window in overlays.map(\.window) {
            Self.fade(window, to: 0) { window.orderOut(nil) }
        }
        overlays = []
        anchor = nil
        holes = nil
    }

    /// Refreshes when something likely moved focus or a window, instead of polling fast all the time.
    private func watchForChanges() {
        let center = NSWorkspace.shared.notificationCenter
        observers = [
            center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                MainActor.assumeIsolated {
                    self?.frontPID = pid ?? 0
                    self?.refresh()
                }
            },
        ] + [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateClearPIDs()
                    self?.refresh()
                }
            }
        }

        // A click can raise another window of the same app; a release ends a window drag or resize.
        // Mouse monitors need no Accessibility permission (key monitors would).
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] _ in
            // macOS raises the clicked window a moment after the click.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                MainActor.assumeIsolated { self?.refresh() }
            }
        }

        // shortcut: still polls slowly to catch keyboard window switches (Cmd-`) and windows that open
        // or close on their own; tracking those without polling needs Accessibility.
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        timer?.tolerance = 0.5  // lets macOS batch our wakeups with other timers
    }

    private func updateClearPIDs() {
        clearPIDs = Set(NSWorkspace.shared.runningApplications
            .filter { $0.bundleIdentifier.map(clearApps.contains) ?? false }
            .map(\.processIdentifier))
    }

    private func refresh() {
        // While Tacet's own panel is in front, leave the blur where it is.
        guard isOn, frontPID != getpid() else { return }
        let windows = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []).compactMap(WindowInfo.init)
        let front = Self.topWindow(in: windows, pid: frontPID)
        // Re-place the blur if something slid between it and the focused window: on an app switch we can
        // run before macOS has raised the new window, and ordering against it then lands too low.
        let blurWindows = Set(overlays.map { CGWindowID($0.window.windowNumber) })
        let inPlace = front.map { Self.isDirectlyBelow($0, layer: blurWindows, in: windows) } ?? true
        if front != anchor || !inPlace {
            anchor = front
            if let front { showBlur(under: front) } else { hideBlur() }
        }

        let newHoles = clearWindowRects(in: windows)
        if newHoles != holes {
            holes = newHoles
            applyMasks()
        }
    }

    /// Places the blur just below `window` and fades it in.
    private func showBlur(under window: CGWindowID) {
        for overlay in overlays {
            overlay.window.order(.below, relativeTo: Int(window))
            Self.fade(overlay.window, to: depth)
        }
    }

    /// Fades the blur out when the front app has no window, then takes it off screen.
    private func hideBlur() {
        for overlay in overlays {
            Self.fade(overlay.window, to: 0) { [weak self] in
                if self?.anchor == nil { overlay.window.orderOut(nil) }  // unless a window came back meanwhile
            }
        }
    }

    /// Whether the window right after `front` in the front-to-back list is one of `layer`'s windows.
    nonisolated static func isDirectlyBelow(_ front: CGWindowID, layer: Set<CGWindowID>, in windows: [WindowInfo]) -> Bool {
        guard let i = windows.firstIndex(where: { $0.id == front }), i + 1 < windows.count else { return false }
        return layer.contains(windows[i + 1].id)
    }

    /// Eases a layer in or out, the way system overlays appear rather than snapping.
    private static func fade(_ window: NSWindow, to alpha: Double, then done: (@MainActor () -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = alpha > window.alphaValue ? 0.5 : 0.35
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().alphaValue = alpha
        } completionHandler: {
            MainActor.assumeIsolated { done?() }
        }
    }

    /// Global top-left-origin bounds of every normal window owned by an Always clear app.
    private func clearWindowRects(in windows: [WindowInfo]) -> [CGRect] {
        windows.compactMap { w in w.isNormal && clearPIDs.contains(w.pid) ? w.bounds : nil }
    }

    /// Cuts Always clear windows out of the blur with an image mask.
    private func applyMasks() {
        for overlay in overlays {
            let cutouts = holeRects(on: overlay.screenFrame)
            let size = overlay.screenFrame.size
            overlay.view.maskImage = cutouts.isEmpty ? nil : NSImage(size: size, flipped: false) { rect in
                NSColor.black.setFill()
                rect.fill()
                cutouts.forEach { $0.fill(using: .clear) }
                return true
            }
        }
    }

    // shortcut: a hole shows everything under the overlay in that rect, including parts of other
    // windows stacked above the clear window; fine while clear apps are usually side by side.
    /// Always clear windows on this screen, in the screen's own bottom-left coordinates.
    private func holeRects(on screenFrame: NSRect) -> [NSRect] {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screenFrame.height
        let screen = NSRect(origin: .zero, size: screenFrame.size)
        return (holes ?? [])
            .map { Self.localRect($0, screenFrame: screenFrame, primaryHeight: primaryHeight) }
            .filter { $0.intersects(screen) }
    }

    /// Converts CGWindowList bounds (global, top-left origin) into a screen's own bottom-left coordinates.
    nonisolated static func localRect(_ cg: CGRect, screenFrame: NSRect, primaryHeight: CGFloat) -> NSRect {
        NSRect(x: cg.minX - screenFrame.minX,
               y: primaryHeight - cg.maxY - screenFrame.minY,
               width: cg.width, height: cg.height)
    }

    /// The front-most visible normal window owned by `pid`. `windows` is front to back.
    nonisolated static func topWindow(in windows: [WindowInfo], pid: pid_t) -> CGWindowID? {
        windows.first { $0.pid == pid && $0.isNormal && $0.isVisible }?.id
    }

    private func makeOverlay(for screen: NSScreen) -> Overlay {
        let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        window.alphaValue = 0  // fades in when first placed

        let blur = NSVisualEffectView()
        blur.material = .fullScreenUI
        blur.blendingMode = .behindWindow
        blur.state = .active
        window.contentView = blur
        window.setFrame(screen.frame, display: false)
        return Overlay(window: window, view: blur, screenFrame: screen.frame)
    }
}
