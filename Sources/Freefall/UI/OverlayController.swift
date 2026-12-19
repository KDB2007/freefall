import AppKit
import Combine
import QuartzCore
import SwiftUI
import FreefallCore

/// The transparent, click-through drawing layer above every app: annotations, the agent's
/// cursor badge, click ripples and the "working" edge glow.
///
/// One borderless window per display. Each window hosts a container layer whose coordinate
/// space *is* Quartz global (its bounds origin is the screen's Quartz origin inside a flipped layer),
/// so every drawing is built directly in the contract's coordinates and simply appears on
/// whichever displays it touches. Windows are ordered out whenever nothing is shown, and no
/// animation runs while idle.
@MainActor
final class OverlayController: OverlayPresenting {
    private var overlays: [OverlayScreenLayers] = []
    private var windowsShown = false

    private var annotationOrder: [UUID] = []
    private var annotations: [UUID: ResolvedAnnotation] = [:]
    /// Instantiated layer trees, one per overlay window that shows the annotation.
    private var annotationLayers: [UUID: [CALayer]] = [:]
    /// Current layout of each annotation (Quartz), for hit testing the real pointer.
    private var plans: [UUID: OverlayAnnotationPlan] = [:]

    /// The remove button that appears on the drawing under the user's pointer.
    /// Created the first time it is needed.
    private var dismissChip: OverlayDismissChip?
    private var pointerMonitors: [Any] = []
    /// The annotation the pointer is resting on (the chip shows for it after a short dwell).
    private var hoverCandidate: UUID?
    private var chipShowTask: Task<Void, Never>?
    private var chipHideTask: Task<Void, Never>?
    /// The chip stays away until then (the agent's pointer is moving).
    private var chipSuppressedUntil: TimeInterval = 0
    private var agentPointerSubscription: AnyCancellable?

    private static let chipShowDwell: TimeInterval = 0.12
    private static let chipHideDelay: TimeInterval = 0.25

    private var cursorShown = false
    private var cursorHideTask: Task<Void, Never>?
    private var working = false
    /// Fade-outs and ripples still on screen; windows stay up until they finish.
    private var transientCount = 0

    private var screenChangeSubscription: AnyCancellable?

    private static let cursorAutoHideDelay: TimeInterval = 3
    private static let fadeOutDuration: CFTimeInterval = 0.15

    init() {
        rebuildWindows()
        screenChangeSubscription = NotificationCenter.default
            .publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.rebuildWindows() }
            }
        agentPointerSubscription = NotificationCenter.default
            .publisher(for: UIAgentPointer.willMoveNotification)
            .sink { [weak self] note in
                let duration = UIAgentPointer.move(from: note)?.duration ?? 0
                MainActor.assumeIsolated { self?.agentPointerWillMove(duration: duration) }
            }
    }

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    // MARK: - Annotations

    @discardableResult
    func showAnnotation(_ annotation: ResolvedAnnotation) -> UUID {
        let id = UUID()
        guard let plan = OverlayDrawing.plan(for: annotation) else { return id }
        annotationOrder.append(id)
        annotations[id] = annotation
        plans[id] = plan
        updateWindowVisibility()
        attachLayers(for: id, plan: plan, animated: true)
        updatePointerMonitors()
        return id
    }

    func removeAnnotation(_ id: UUID) {
        guard annotations.removeValue(forKey: id) != nil else { return }
        annotationOrder.removeAll { $0 == id }
        plans.removeValue(forKey: id)
        hideChip()
        updatePointerMonitors()
        fadeOutAndRemove(annotationLayers.removeValue(forKey: id) ?? [])
    }

    func clearAnnotations() {
        let layers = annotationOrder.flatMap { annotationLayers[$0] ?? [] }
        annotationOrder.removeAll()
        annotations.removeAll()
        annotationLayers.removeAll()
        plans.removeAll()
        hideChip()
        updatePointerMonitors()
        fadeOutAndRemove(layers)
    }

    // MARK: - Remove button on hover

    /// Watches the real pointer only while there is something to remove.
    private func updatePointerMonitors() {
        if plans.isEmpty {
            pointerMonitors.forEach(NSEvent.removeMonitor)
            pointerMonitors.removeAll()
            return
        }
        guard pointerMonitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            let synthetic = OverlayDismissChip.isSynthetic(event)
            MainActor.assumeIsolated { if !synthetic { self?.pointerMoved() } }
        }) {
            pointerMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            if !OverlayDismissChip.isSynthetic(event) { self?.pointerMoved() }
            return event
        }) {
            pointerMonitors.append(local)
        }
    }

    private func pointerMoved() {
        guard ProcessInfo.processInfo.systemUptime >= chipSuppressedUntil else { return }
        let mouse = NSEvent.mouseLocation
        if let chip = dismissChip, chip.isShown, chip.frame.contains(mouse) {
            cancelChipHide()
            return
        }
        let point = ScreenGeometry.quartzPoint(fromCocoa: mouse)
        // Topmost (most recent) first.
        let hit = annotationOrder.reversed().first { id in plans[id].map { OverlayDrawing.hitTest($0, point) } ?? false }
        guard let hit else {
            hoverCandidate = nil
            chipShowTask?.cancel()
            chipShowTask = nil
            scheduleChipHide()
            return
        }
        cancelChipHide()
        if let chip = dismissChip, chip.isShown, chip.annotationID == hit { return }
        guard hoverCandidate != hit else { return }
        hoverCandidate = hit
        chipShowTask?.cancel()
        chipShowTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(Self.chipShowDwell)) } catch { return }
            guard let self, self.hoverCandidate == hit, let plan = self.plans[hit],
                  ProcessInfo.processInfo.systemUptime >= self.chipSuppressedUntil else { return }
            self.chipShowTask = nil
            let visible = OverlayDrawing.visibleFrame(near: CGPoint(x: plan.bounds.minX, y: plan.bounds.minY))
            let center = ScreenGeometry.cocoaPoint(fromQuartz: OverlayDrawing.dismissAnchor(for: plan, visibleFrame: visible))
            let chip = self.dismissChip ?? OverlayDismissChip { [weak self] id in self?.removeAnnotation(id) }
            self.dismissChip = chip
            chip.show(for: hit, centeredAt: center, animated: !self.reduceMotion)
        }
    }

    private func scheduleChipHide() {
        guard dismissChip?.isShown == true, chipHideTask == nil else { return }
        chipHideTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(Self.chipHideDelay)) } catch { return }
            guard let self else { return }
            self.chipHideTask = nil
            // Still on the button (it gets no global events of its own): keep it.
            if self.dismissChip?.frame.contains(NSEvent.mouseLocation) == true { return }
            self.hideChip()
        }
    }

    private func cancelChipHide() {
        chipHideTask?.cancel()
        chipHideTask = nil
    }

    private func hideChip() {
        chipShowTask?.cancel()
        chipShowTask = nil
        cancelChipHide()
        hoverCandidate = nil
        dismissChip?.hide(animated: !reduceMotion)
    }

    /// The agent's pointer is about to move (and maybe click): the remove button stays out of its way.
    private func agentPointerWillMove(duration: TimeInterval) {
        chipSuppressedUntil = ProcessInfo.processInfo.systemUptime + max(0, duration) + 0.6
        hideChip()
    }

    private func attachLayers(for id: UUID, plan: OverlayAnnotationPlan, animated: Bool) {
        var layers: [CALayer] = []
        withoutImplicitAnimations {
            for overlay in overlays where overlay.quartzFrame.intersects(plan.bounds) {
                let layer = OverlayDrawing.makeLayer(for: plan, scale: overlay.scale, animated: animated)
                overlay.addDrawing(layer)
                layers.append(layer)
            }
        }
        annotationLayers[id] = layers
    }

    // MARK: - Agent cursor

    func moveAgentCursor(to point: CGPoint, duration: TimeInterval) {
        // Before the real pointer moves (and clicks): lets the command panel step out of the way.
        UIAgentPointer.postWillMove(to: point, duration: duration)
        let glide = reduceMotion ? 0 : max(0, duration)
        let wasShown = cursorShown
        cursorShown = true
        updateWindowVisibility()

        var trailSegments: [CALayer] = []
        withoutImplicitAnimations {
            for overlay in overlays {
                let badge = overlay.cursor
                guard wasShown else {
                    // Appearing (possibly mid fade-out): jump to the point and fade in.
                    badge.removeAllAnimations()
                    badge.position = point
                    badge.opacity = 1
                    badge.isHidden = false
                    OverlayDrawing.fadeIn(badge, duration: 0.12, delay: 0, now: CACurrentMediaTime())
                    continue
                }
                let from = badge.presentation()?.position ?? badge.position
                badge.position = point
                guard glide > 0 else {
                    badge.removeAnimation(forKey: "move")
                    continue
                }
                let move = CABasicAnimation(keyPath: "position")
                move.fromValue = NSValue(point: from)
                move.toValue = NSValue(point: point)
                move.duration = glide
                move.timingFunction = CAMediaTimingFunction(name: .easeOut)
                badge.add(move, forKey: "move")
                if hypot(point.x - from.x, point.y - from.y) > 24 {
                    let segment = Self.makeTrailSegment(from: from, to: point, scale: overlay.scale)
                    overlay.addDrawing(segment)
                    trailSegments.append(segment)
                }
            }
        }
        if !trailSegments.isEmpty {
            transientCount += 1
            afterDelay(0.9) { [weak self] in
                withoutImplicitAnimations { trailSegments.forEach { $0.removeFromSuperlayer() } }
                guard let self else { return }
                self.transientCount -= 1
                self.updateWindowVisibility()
            }
        }
        scheduleCursorAutoHide(after: glide + Self.cursorAutoHideDelay)
    }

    func showClickRipple(at point: CGPoint) {
        let targets = overlays.filter { $0.quartzFrame.insetBy(dx: -30, dy: -30).contains(point) }
        guard !targets.isEmpty else { return }
        transientCount += 1
        updateWindowVisibility()

        let duration: CFTimeInterval = 0.35
        let fromScale: CGFloat = reduceMotion ? 1 : 0.3
        let rings = withoutImplicitAnimations {
            targets.map { overlay -> CALayer in
                let ring = Self.makeRipple(at: point, scale: overlay.scale, fromScale: fromScale, duration: duration)
                overlay.addDrawing(ring)
                return ring
            }
        }

        afterDelay(duration) { [weak self] in
            withoutImplicitAnimations { rings.forEach { $0.removeFromSuperlayer() } }
            guard let self else { return }
            self.transientCount -= 1
            self.updateWindowVisibility()
        }
    }

    /// A larger, slower ring than the click ripple: it announces where the agent is
    /// aiming just before the click lands, so the target reads before the action.
    func showTargetHalo(at point: CGPoint) {
        let targets = overlays.filter { $0.quartzFrame.insetBy(dx: -30, dy: -30).contains(point) }
        guard !targets.isEmpty else { return }
        transientCount += 1
        updateWindowVisibility()

        let duration: CFTimeInterval = 0.45
        let fromScale: CGFloat = reduceMotion ? 1 : 0.55
        let rings = withoutImplicitAnimations {
            targets.map { overlay -> CALayer in
                let ring = Self.makeRipple(at: point, scale: overlay.scale, fromScale: fromScale,
                                           duration: duration, radius: 30, lineWidth: 3)
                overlay.addDrawing(ring)
                return ring
            }
        }

        afterDelay(duration) { [weak self] in
            withoutImplicitAnimations { rings.forEach { $0.removeFromSuperlayer() } }
            guard let self else { return }
            self.transientCount -= 1
            self.updateWindowVisibility()
        }
    }

    /// A fading line tracing the badge's path: the pointer's recent travel stays visible
    /// briefly after it passes, so a multi-step move reads as one gesture.
    private static func makeTrailSegment(from start: CGPoint, to end: CGPoint, scale: CGFloat) -> CAShapeLayer {
        let path = CGMutablePath()
        path.move(to: start)
        path.addLine(to: end)
        let line = CAShapeLayer()
        line.path = path
        line.strokeColor = Brand.accent.cgColor
        line.fillColor = nil
        line.lineWidth = 2.5
        line.lineCap = .round
        line.contentsScale = scale
        line.opacity = 0.55
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.55
        fade.toValue = 0
        fade.duration = 0.9
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        line.add(fade, forKey: "trailFade")
        return line
    }

    /// An accent ring that expands from `fromScale` to full size while fading out.
    private static func makeRipple(at point: CGPoint, scale: CGFloat, fromScale: CGFloat, duration: CFTimeInterval,
                                   radius: CGFloat = 22, lineWidth: CGFloat = 2) -> CALayer {
        let ring = CAShapeLayer()
        ring.bounds = CGRect(x: 0, y: 0, width: radius * 2, height: radius * 2)
        ring.position = point
        ring.path = CGPath(ellipseIn: ring.bounds.insetBy(dx: 1.5, dy: 1.5), transform: nil)
        ring.fillColor = Brand.accentSoft.cgColor
        ring.strokeColor = Brand.accent.cgColor
        ring.contentsScale = scale
        ring.lineWidth = lineWidth
        ring.opacity = 0

        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = fromScale
        grow.toValue = 1
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.9
        fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [grow, fade]
        group.duration = duration
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.add(group, forKey: "ripple")
        return ring
    }

    func hideAgentCursor() {
        cursorHideTask?.cancel()
        cursorHideTask = nil
        cursorShown = false
        withoutImplicitAnimations {
            for overlay in overlays {
                overlay.cursor.removeAllAnimations()
                overlay.cursor.isHidden = true
            }
        }
        updateWindowVisibility()
    }

    private func scheduleCursorAutoHide(after delay: TimeInterval) {
        cursorHideTask?.cancel()
        cursorHideTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.fadeOutCursor()
        }
    }

    private func fadeOutCursor() {
        guard cursorShown else { return }
        cursorShown = false
        transientCount += 1
        withoutImplicitAnimations {
            for overlay in overlays {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = overlay.cursor.presentation()?.opacity ?? 1
                fade.toValue = 0
                fade.duration = 0.2
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                overlay.cursor.opacity = 0
                overlay.cursor.add(fade, forKey: "fadeOut")
            }
        }
        afterDelay(0.2) { [weak self] in
            guard let self else { return }
            self.transientCount -= 1
            // The cursor may have been shown again while fading.
            if !self.cursorShown {
                withoutImplicitAnimations { self.overlays.forEach { $0.cursor.isHidden = true } }
            }
            self.updateWindowVisibility()
        }
    }

    // MARK: - Working glow

    func setWorking(_ isWorking: Bool) {
        guard isWorking != working else { return }
        working = isWorking
        if isWorking { updateWindowVisibility() }

        let breathe = !reduceMotion
        withoutImplicitAnimations {
            for overlay in overlays { overlay.setGlow(visible: isWorking, breathing: breathe) }
        }

        guard !isWorking else { return }
        transientCount += 1
        afterDelay(OverlayScreenLayers.glowFadeDuration) { [weak self] in
            guard let self else { return }
            self.transientCount -= 1
            if !self.working {
                self.overlays.forEach { $0.stopGlowAnimations() }
            }
            self.updateWindowVisibility()
        }
    }

    // MARK: - Windows

    /// Recreates one overlay window per display, re-laying out every current annotation.
    private func rebuildWindows() {
        for overlay in overlays {
            overlay.window.orderOut(nil)
            overlay.window.close()
        }
        overlays = NSScreen.screens.map(OverlayScreenLayers.init(screen:))
        windowsShown = false
        annotationLayers.removeAll()
        plans.removeAll()
        hideChip()

        // Re-plan against the new screen layout (placement depends on visible frames).
        for id in annotationOrder {
            guard let annotation = annotations[id], let plan = OverlayDrawing.plan(for: annotation) else { continue }
            plans[id] = plan
            attachLayers(for: id, plan: plan, animated: false)
        }
        updatePointerMonitors()
        if working {
            let breathe = !reduceMotion
            withoutImplicitAnimations {
                overlays.forEach { $0.setGlow(visible: true, breathing: breathe) }
            }
        }
        // The cursor re-appears on the next move; a stale position on a changed layout is misleading.
        cursorShown = false
        cursorHideTask?.cancel()
        cursorHideTask = nil
        updateWindowVisibility()
    }

    private var hasContent: Bool {
        !annotationOrder.isEmpty || cursorShown || working || transientCount > 0
    }

    private func updateWindowVisibility() {
        let needed = hasContent
        guard needed != windowsShown else { return }
        windowsShown = needed
        for overlay in overlays {
            if needed { overlay.window.orderFrontRegardless() } else { overlay.window.orderOut(nil) }
        }
    }

    private func fadeOutAndRemove(_ layers: [CALayer]) {
        guard !layers.isEmpty else {
            updateWindowVisibility()
            return
        }
        transientCount += 1
        withoutImplicitAnimations {
            for layer in layers {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = layer.presentation()?.opacity ?? layer.opacity
                fade.toValue = 0
                fade.duration = Self.fadeOutDuration
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                layer.opacity = 0
                layer.add(fade, forKey: "fadeOut")
            }
        }
        afterDelay(Self.fadeOutDuration) { [weak self] in
            withoutImplicitAnimations { layers.forEach { $0.removeFromSuperlayer() } }
            guard let self else { return }
            self.transientCount -= 1
            self.updateWindowVisibility()
        }
    }

    /// Runs `body` on the main actor after `seconds` (used to finish fades/ripples).
    private func afterDelay(_ seconds: CFTimeInterval, _ body: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            body()
        }
    }
}

/// Runs layer mutations with Core Animation's implicit actions disabled.
@MainActor
@discardableResult
private func withoutImplicitAnimations<T>(_ body: () -> T) -> T {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    return body()
}

// MARK: - Per-screen window

/// A click-through, screenshot-excluded window covering one display, plus its layers.
@MainActor
private final class OverlayScreenLayers {
    static let glowFadeDuration: CFTimeInterval = 0.25

    let window: NSWindow
    /// The screen's frame in Quartz global points.
    let quartzFrame: CGRect
    let scale: CGFloat
    /// Sublayer coordinates in this container are Quartz global.
    private let annotationContainer = CALayer()
    /// The agent cursor badge; its position is the pointer tip in Quartz global points.
    let cursor = CALayer()
    /// Fades the glow in and out.
    private let glow = CALayer()
    /// Carries the slow breathing animation inside `glow`.
    private let glowBreath = CALayer()

    init(screen: NSScreen) {
        quartzFrame = ScreenGeometry.quartzFrame(of: screen)
        scale = screen.backingScaleFactor
        let size = screen.frame.size

        let window = OverlayWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.overlayWindow)))
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.sharingType = .none
        window.animationBehavior = .none
        window.setFrame(screen.frame, display: false)
        self.window = window

        // Layer-hosting view. The hosted root stays unflipped (whatever AppKit does with it); our own
        // flipped child gives top-left / y-down local coordinates like Quartz.
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: size)
        let host = NSView(frame: CGRect(origin: .zero, size: size))
        host.layer = root
        host.wantsLayer = true
        window.contentView = host

        withoutImplicitAnimations {
            let flipped = CALayer()
            flipped.isGeometryFlipped = true
            flipped.frame = root.bounds
            root.addSublayer(flipped)

            glow.frame = flipped.bounds
            glow.opacity = 0
            glow.isHidden = true
            glowBreath.frame = flipped.bounds
            glow.addSublayer(glowBreath)
            for edge in Self.edgeGradients(size: size) { glowBreath.addSublayer(edge) }
            flipped.addSublayer(glow)

            // Bounds origin = the screen's Quartz origin, so sublayers use global coordinates directly.
            annotationContainer.bounds = CGRect(origin: quartzFrame.origin, size: size)
            annotationContainer.position = CGPoint(x: size.width / 2, y: size.height / 2)
            flipped.addSublayer(annotationContainer)

            cursor.bounds = .zero
            cursor.isHidden = true
            Self.buildCursorBadge(in: cursor, scale: scale)
            annotationContainer.addSublayer(cursor)
        }
    }

    /// Adds a drawing (in Quartz global coordinates) beneath the cursor badge.
    func addDrawing(_ layer: CALayer) {
        annotationContainer.insertSublayer(layer, below: cursor)
    }

    func setGlow(visible: Bool, breathing: Bool) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = glow.presentation()?.opacity ?? glow.opacity
        fade.toValue = visible ? 1 : 0
        fade.duration = Self.glowFadeDuration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        glow.opacity = visible ? 1 : 0
        glow.add(fade, forKey: "fade")
        guard visible else { return }
        glow.isHidden = false
        if breathing, glowBreath.animation(forKey: "breathe") == nil {
            let breathe = CABasicAnimation(keyPath: "opacity")
            breathe.fromValue = 1
            breathe.toValue = 0.45
            breathe.duration = 1.8
            breathe.autoreverses = true
            breathe.repeatCount = .infinity
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            glowBreath.add(breathe, forKey: "breathe")
        }
    }

    /// Removes the infinite breathing animation once the glow has faded out (keeps idle CPU at zero).
    func stopGlowAnimations() {
        withoutImplicitAnimations {
            glowBreath.removeAllAnimations()
            glow.removeAllAnimations()
            glow.isHidden = true
        }
    }

    /// Four thin edge gradients. Each straddles its edge with a symmetric clear → accent → clear
    /// ramp, so the visible half fades inward regardless of the gradient's unit-space orientation.
    private static func edgeGradients(size: CGSize) -> [CALayer] {
        let thickness: CGFloat = 14
        let colors = [NSColor.clear.cgColor, Brand.accent.withAlphaComponent(0.5).cgColor, NSColor.clear.cgColor]
        func gradient(_ frame: CGRect, vertical: Bool) -> CAGradientLayer {
            let layer = CAGradientLayer()
            layer.frame = frame
            layer.colors = colors
            layer.locations = [0, 0.5, 1]
            layer.startPoint = vertical ? CGPoint(x: 0.5, y: 0) : CGPoint(x: 0, y: 0.5)
            layer.endPoint = vertical ? CGPoint(x: 0.5, y: 1) : CGPoint(x: 1, y: 0.5)
            return layer
        }
        return [
            gradient(CGRect(x: 0, y: -thickness, width: size.width, height: thickness * 2), vertical: true),
            gradient(CGRect(x: 0, y: size.height - thickness, width: size.width, height: thickness * 2), vertical: true),
            gradient(CGRect(x: -thickness, y: 0, width: thickness * 2, height: size.height), vertical: false),
            gradient(CGRect(x: size.width - thickness, y: 0, width: thickness * 2, height: size.height), vertical: false),
        ]
    }

    /// An accent pointer whose tip is the layer's origin, with a "Freefall" pill below-right.
    private static func buildCursorBadge(in badge: CALayer, scale: CGFloat) {
        let pointer = CAShapeLayer()
        let path = CGMutablePath()
        path.addLines(between: [
            CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 17), CGPoint(x: 4.6, y: 13),
            CGPoint(x: 7.6, y: 19.6), CGPoint(x: 10.2, y: 18.5), CGPoint(x: 7.2, y: 12), CGPoint(x: 13, y: 12),
        ])
        path.closeSubpath()
        pointer.path = path
        pointer.fillColor = Brand.accent.cgColor
        pointer.strokeColor = NSColor.white.cgColor
        pointer.lineWidth = 1.25
        pointer.lineJoin = .round
        pointer.contentsScale = scale
        pointer.shadowPath = path
        pointer.shadowColor = NSColor.black.cgColor
        pointer.shadowOpacity = 0.3
        pointer.shadowRadius = 1.5
        pointer.shadowOffset = CGSize(width: 0, height: 1)
        badge.addSublayer(pointer)

        let text = "Freefall" // the agent, whichever model drives it
        let size = OverlayDrawing.pillSize(for: text)
        let pill = CALayer()
        pill.frame = CGRect(x: 13, y: 18, width: size.width, height: size.height)
        pill.backgroundColor = Brand.accent.cgColor
        pill.cornerRadius = size.height / 2
        pill.borderColor = NSColor.white.withAlphaComponent(0.85).cgColor
        pill.borderWidth = 1
        let font = OverlayDrawing.labelFont
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let label = OverlayDrawing.textLayer(text, font: font, color: OverlayDrawing.legibleTextColor(on: Brand.accent),
                                             wrapped: false, scale: scale)
        label.alignmentMode = .center
        label.frame = CGRect(x: 0, y: (size.height - lineHeight) / 2, width: size.width, height: lineHeight)
        pill.addSublayer(label)
        badge.addSublayer(pill)
    }
}

/// Never constrained to the visible area (it must cover the menu bar and Dock), never key.
private final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

// MARK: - Remove button

/// A small X over the drawing the user's pointer rests on; clicking it removes that drawing. The overlay
/// windows themselves stay click-through: only this 22 pt panel takes clicks, and never the agent's.
@MainActor
private final class OverlayDismissChip {
    private static let size: CGFloat = 22
    private let panel: OverlayDismissPanel
    private let onRemove: (UUID) -> Void
    private(set) var annotationID: UUID?
    private(set) var isShown = false
    private var generation = 0

    init(onRemove: @escaping (UUID) -> Void) {
        self.onRemove = onRemove
        panel = OverlayDismissPanel(contentRect: NSRect(x: 0, y: 0, width: Self.size, height: Self.size),
                                    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.overlayWindow)) + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.sharingType = .none
        panel.animationBehavior = .none
        panel.acceptsMouseMovedEvents = true
        let host = OverlayDismissHostingView(rootView: OverlayDismissButton { [weak self] in self?.remove() })
        host.frame = NSRect(x: 0, y: 0, width: Self.size, height: Self.size)
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
    }

    var frame: NSRect { panel.frame }

    /// Events Freefall posted itself (the agent's pointer).
    nonisolated static func isSynthetic(_ event: NSEvent) -> Bool {
        event.cgEvent?.getIntegerValueField(.eventSourceUserData) == SyntheticInput.eventTag
    }

    func show(for id: UUID, centeredAt center: NSPoint, animated: Bool) {
        annotationID = id
        generation += 1
        let origin = NSPoint(x: (center.x - Self.size / 2).rounded(), y: (center.y - Self.size / 2).rounded())
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: Self.size, height: Self.size)), display: true)
        if !isShown { panel.alphaValue = animated ? 0 : 1 }
        isShown = true
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? 0.12 : 0
            panel.animator().alphaValue = 1
        }
    }

    func hide(animated: Bool) {
        guard isShown else { return }
        isShown = false
        annotationID = nil
        generation += 1
        let current = generation
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? 0.12 : 0
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == current else { return }
                self.panel.orderOut(nil)
            }
        }
    }

    private func remove() {
        guard let id = annotationID else { return }
        hide(animated: true)
        onRemove(id)
    }
}

private final class OverlayDismissPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// The agent's clicks never remove the user's drawings.
    override func sendEvent(_ event: NSEvent) {
        if UISyntheticInputFilter.isSynthetic(event) { return }
        super.sendEvent(event)
    }
}

/// Clicks land on the first try (Freefall is rarely the active app).
private final class OverlayDismissHostingView: NSHostingView<OverlayDismissButton> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct OverlayDismissButton: View {
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var fill: Color { colorScheme == .dark ? Color(white: 0.14).opacity(0.95) : Color.white }
    private var rim: Color { colorScheme == .dark ? Color.white.opacity(0.2) : Color.black.opacity(0.15) }

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(Color(nsColor: .labelColor))
                .frame(width: 18, height: 18)
                .background(Circle().fill(fill))
                .overlay(Circle().strokeBorder(rim, lineWidth: 0.5))
                .shadow(color: .black.opacity(0.25), radius: 1.5, y: 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .frame(width: 22, height: 22)
        .help("Remove drawing")
        .accessibilityLabel("Remove drawing")
    }
}
