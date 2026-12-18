import AppKit
import Carbon.HIToolbox
import CoreGraphics
import QuartzCore
import ScreenCaptureKit
import SwiftUI
import Vision

// MARK: - TapSnap Capture Mode

private enum TapSnapMode {
    case image
    case ocr   // Hold ⌥ (Option)
    case pin   // Hold ⇧ (Shift)

    static func from(flags: NSEvent.ModifierFlags) -> TapSnapMode {
        if flags.contains(.option) { return .ocr }
        if flags.contains(.shift) { return .pin }
        return .image
    }
}

// MARK: - On-Device Vision OCR Helper

private enum TapSnapOCR {
    static func extractText(from cgImage: CGImage) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
            let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return ""
        }
    }
}

// MARK: - Quick-Pin Liquid Glass Floating Screenshot

private struct PinToolbarGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular.tint(.black.opacity(0.45)).interactive(), in: .capsule)
        } else {
            content
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().fill(Color.black.opacity(0.42)))
                .overlay(Capsule().stroke(Color.white.opacity(0.28), lineWidth: 0.8))
        }
    }
}

private struct PinnedSnapView: View {
    let image: NSImage
    let onCopyImage: () -> Void
    let onCopyOCR: () -> Bool
    let onClose: () -> Void

    @State private var isHovering = false
    @State private var feedbackLabel: String?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.white.opacity(0.32), lineWidth: 1.0)
                )
                .shadow(color: .black.opacity(0.38), radius: 16, y: 8)

            if isHovering || feedbackLabel != nil {
                HStack(spacing: 4) {
                    if let feedbackLabel {
                        Text(feedbackLabel)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                    } else {
                        pinBtn("doc.on.doc", help: "Copy Image") {
                            onCopyImage()
                            flash("Copied")
                        }
                        pinBtn("text.viewfinder", help: "Grab Text (OCR)") {
                            let ok = onCopyOCR()
                            flash(ok ? "Text Copied" : "No Text")
                        }
                        pinBtn("xmark", help: "Close Pin", tint: .red) {
                            onClose()
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .modifier(PinToolbarGlass())
                .padding(8)
                .transition(.opacity)
            }
        }
        .padding(10)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) {
                isHovering = hovering
            }
        }
    }

    private func pinBtn(_ symbol: String, help: String, tint: Color = .white, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 22, height: 22)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func flash(_ msg: String) {
        withAnimation(.easeOut(duration: 0.12)) {
            feedbackLabel = msg
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) {
            withAnimation(.easeIn(duration: 0.15)) {
                feedbackLabel = nil
            }
        }
    }
}

private final class PinnedSnapPanel: NSPanel {
    private let baseSize: NSSize
    private var zoomScale: CGFloat = 1.0
    var onCloseKey: (() -> Void)?

    init(contentRect: NSRect, baseSize: NSSize) {
        self.baseSize = baseSize
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .floating
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    override var canBecomeKey: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == UInt16(kVK_Escape) {
            onCloseKey?()
            return
        }
        super.keyDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        let dy = event.scrollingDeltaY
        guard abs(dy) > 0.2 else { return }
        let step: CGFloat = event.hasPreciseScrollingDeltas ? (dy * 0.004) : (dy * 0.04)
        let nextScale = max(0.4, min(2.5, zoomScale + step))
        guard abs(nextScale - zoomScale) > 0.002 else { return }
        zoomScale = nextScale

        let pad: CGFloat = 20
        let newW = round(baseSize.width * zoomScale) + pad
        let newH = round(baseSize.height * zoomScale) + pad
        let old = frame
        let newOrigin = NSPoint(
            x: round(old.midX - newW / 2),
            y: round(old.midY - newH / 2)
        )
        setFrame(NSRect(origin: newOrigin, size: NSSize(width: newW, height: newH)), display: true)
    }
}

// MARK: - TapSnap 120Hz GPU Area Capture Overlay

private final class TapSnapOverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class TapSnapOverlayCanvas: NSView {
    var startPoint: NSPoint?
    var currentPoint: NSPoint?
    var activeMode: TapSnapMode = .image
    private var queueCount: Int = 0
    var onComplete: ((NSRect, TapSnapMode) -> Void)?
    var onCancel: (() -> Void)?

    private let dimLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()
    private let hintPill = NSTextField(labelWithString: "")
    private let sizeBadge = NSTextField(labelWithString: "")

    private static let targetCursor: NSCursor = {
        let size = NSSize(width: 16, height: 16)
        let img = NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let c = NSPoint(x: rect.midX, y: rect.midY)

            ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.55).cgColor)
            ctx.setLineWidth(2.0)
            ctx.strokeEllipse(in: NSRect(x: c.x - 4.5, y: c.y - 4.5, width: 9, height: 9))

            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
            ctx.setLineWidth(1.1)
            ctx.strokeEllipse(in: NSRect(x: c.x - 4.5, y: c.y - 4.5, width: 9, height: 9))

            ctx.setLineCap(.round)
            let ticks: [(NSPoint, NSPoint)] = [
                (NSPoint(x: c.x, y: c.y + 2.4), NSPoint(x: c.x, y: c.y + 7.0)),
                (NSPoint(x: c.x, y: c.y - 2.4), NSPoint(x: c.x, y: c.y - 7.0)),
                (NSPoint(x: c.x - 2.4, y: c.y), NSPoint(x: c.x - 7.0, y: c.y)),
                (NSPoint(x: c.x + 2.4, y: c.y), NSPoint(x: c.x + 7.0, y: c.y))
            ]
            for (p1, p2) in ticks {
                ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.6).cgColor)
                ctx.setLineWidth(1.8)
                ctx.move(to: p1); ctx.addLine(to: p2); ctx.strokePath()
                ctx.setStrokeColor(NSColor.white.cgColor)
                ctx.setLineWidth(0.95)
                ctx.move(to: p1); ctx.addLine(to: p2); ctx.strokePath()
            }

            ctx.setFillColor(NSColor.systemRed.cgColor)
            ctx.fillEllipse(in: NSRect(x: c.x - 1.3, y: c.y - 1.3, width: 2.6, height: 2.6))
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(0.6)
            ctx.strokeEllipse(in: NSRect(x: c.x - 1.3, y: c.y - 1.3, width: 2.6, height: 2.6))
            return true
        }
        return NSCursor(image: img, hotSpot: NSPoint(x: 8, y: 8))
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        dimLayer.frame = bounds
        dimLayer.fillRule = .evenOdd
        dimLayer.fillColor = NSColor.black.withAlphaComponent(0.36).cgColor
        dimLayer.path = CGPath(rect: bounds, transform: nil)
        layer?.addSublayer(dimLayer)

        borderLayer.frame = bounds
        borderLayer.fillColor = NSColor.clear.cgColor
        borderLayer.lineWidth = 1.5
        borderLayer.strokeColor = NSColor.white.withAlphaComponent(0.92).cgColor
        layer?.addSublayer(borderLayer)

        configurePill(hintPill, fontSize: 13, weight: .medium, bgAlpha: 0.72)
        configurePill(sizeBadge, fontSize: 12, weight: .semibold, bgAlpha: 0.80, monospaced: true)
        sizeBadge.isHidden = true

        hintPill.stringValue = "  Drag to capture • Esc to cancel  "
        hintPill.sizeToFit()
        let w = hintPill.frame.width + 12
        let h: CGFloat = 28
        hintPill.frame = NSRect(x: bounds.midX - w / 2, y: bounds.maxY - 82, width: w, height: h)
        hintPill.layer?.cornerRadius = h / 2

        addSubview(hintPill)
        addSubview(sizeBadge)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func configurePill(_ tf: NSTextField, fontSize: CGFloat, weight: NSFont.Weight, bgAlpha: CGFloat, monospaced: Bool = false) {
        tf.font = monospaced
            ? NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: weight)
            : NSFont.systemFont(ofSize: fontSize, weight: weight)
        tf.textColor = .white
        tf.alignment = .center
        tf.drawsBackground = false
        tf.wantsLayer = true
        tf.layer?.backgroundColor = NSColor.black.withAlphaComponent(bgAlpha).cgColor
        tf.layer?.cornerRadius = 13
        tf.layer?.cornerCurve = .continuous
        tf.layer?.borderWidth = 0.8
        tf.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
    }

    func setQueueCount(_ count: Int) {
        queueCount = count
        refreshHintPill()
    }

    private func refreshHintPill() {
        switch activeMode {
        case .ocr:
            hintPill.stringValue = "  OCR Text Mode (⌥) — drag & release to grab text  "
            hintPill.layer?.borderColor = NSColor.systemCyan.withAlphaComponent(0.75).cgColor
        case .pin:
            hintPill.stringValue = "  Pin Mode (⇧) — drag & release to pin on screen  "
            hintPill.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.75).cgColor
        case .image:
            if queueCount > 0 {
                hintPill.stringValue = "  Drag to snap (#\(queueCount + 1) in queue) • ⌥ OCR • ⇧ Pin • Esc  "
            } else {
                hintPill.stringValue = "  Drag to snap • ⌥ Text OCR • ⇧ Pin • Esc  "
            }
            hintPill.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        }
        hintPill.sizeToFit()
        let w = hintPill.frame.width + 12
        let h: CGFloat = 28
        hintPill.frame = NSRect(x: bounds.midX - w / 2, y: bounds.maxY - 82, width: w, height: h)
        hintPill.layer?.cornerRadius = h / 2
    }

    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.cursorUpdate, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: Self.targetCursor)
    }

    override func cursorUpdate(with event: NSEvent) {
        Self.targetCursor.set()
    }

    override func mouseMoved(with event: NSEvent) {
        Self.targetCursor.set()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
        Self.targetCursor.set()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == UInt16(kVK_Escape) {
            onCancel?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel?()
    }

    override func flagsChanged(with event: NSEvent) {
        let next = TapSnapMode.from(flags: event.modifierFlags)
        if next != activeMode {
            activeMode = next
            refreshHintPill()
            updateSelectionLayers()
        }
    }

    override func mouseDown(with event: NSEvent) {
        activeMode = TapSnapMode.from(flags: event.modifierFlags)
        let p = convert(event.locationInWindow, from: nil)
        startPoint = p
        currentPoint = p
        hintPill.isHidden = true
        updateSelectionLayers()
    }

    override func mouseDragged(with event: NSEvent) {
        activeMode = TapSnapMode.from(flags: event.modifierFlags)
        currentPoint = convert(event.locationInWindow, from: nil)
        updateSelectionLayers()
    }

    override func mouseUp(with event: NSEvent) {
        activeMode = TapSnapMode.from(flags: event.modifierFlags)
        guard let s = startPoint, let c = currentPoint else {
            onCancel?()
            return
        }
        let rect = NSRect(
            x: min(s.x, c.x),
            y: min(s.y, c.y),
            width: abs(c.x - s.x),
            height: abs(c.y - s.y)
        )
        let mode = activeMode
        startPoint = nil
        currentPoint = nil
        if rect.width >= 6 && rect.height >= 6 {
            onComplete?(rect, mode)
        } else {
            onCancel?()
        }
    }

    private func updateSelectionLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let path = CGMutablePath()
        path.addRect(bounds)

        if let s = startPoint, let c = currentPoint {
            let sel = NSRect(
                x: min(s.x, c.x),
                y: min(s.y, c.y),
                width: abs(c.x - s.x),
                height: abs(c.y - s.y)
            )
            if sel.width >= 2 && sel.height >= 2 {
                path.addRect(sel)
                borderLayer.path = CGPath(rect: sel.insetBy(dx: 0.75, dy: 0.75), transform: nil)
                switch activeMode {
                case .ocr:
                    borderLayer.strokeColor = NSColor.systemCyan.withAlphaComponent(0.96).cgColor
                case .pin:
                    borderLayer.strokeColor = NSColor.systemOrange.withAlphaComponent(0.96).cgColor
                case .image:
                    borderLayer.strokeColor = NSColor.white.withAlphaComponent(0.92).cgColor
                }

                let wInt = Int(round(sel.width))
                let hInt = Int(round(sel.height))
                let modeTag: String
                switch activeMode {
                case .ocr: modeTag = " • OCR ⌥"
                case .pin: modeTag = " • PIN ⇧"
                case .image: modeTag = ""
                }
                sizeBadge.stringValue = "  \(wInt) × \(hInt)\(modeTag)  "
                sizeBadge.sizeToFit()
                let badgeW = sizeBadge.frame.width + 8
                let badgeH: CGFloat = 24
                let badgeX = min(bounds.maxX - badgeW - 8, max(bounds.minX + 8, sel.maxX - badgeW))
                let badgeY = (sel.minY - badgeH - 8 >= bounds.minY + 8)
                    ? (sel.minY - badgeH - 8)
                    : min(bounds.maxY - badgeH - 8, sel.maxY + 8)
                sizeBadge.frame = NSRect(x: badgeX, y: badgeY, width: badgeW, height: badgeH)
                sizeBadge.layer?.cornerRadius = badgeH / 2
                sizeBadge.isHidden = false
            } else {
                borderLayer.path = nil
                sizeBadge.isHidden = true
            }
        } else {
            borderLayer.path = nil
            sizeBadge.isHidden = true
        }

        dimLayer.path = path
        CATransaction.commit()
    }
}

// MARK: - Synchronous Multitouch 2-Finger Double-Tap Engine (Instant, Zero Delay)

private final class TapSnapEngine: @unchecked Sendable {
    private let lock = NSLock()

    var enabled = true
    private var hasQueuedSnaps = false
    private var queueActivityAt: TimeInterval = 0

    private var tapInProgress = false
    private var tapPeakCount = 0
    private var tapStartTime: TimeInterval = 0
    private var hasThreeFingers = false
    private var anchorX: Double = 0
    private var anchorY: Double = 0
    private var maxMove: Double = 0

    private var lastTapUpTime: TimeInterval = 0
    private var lastTapX: Double = 0
    private var lastTapY: Double = 0
    private var lastActionTime: TimeInterval = 0
    private var justPastedUntil: TimeInterval = 0
    private var pendingPasteWork: DispatchWorkItem?

    var onThreeFingerPaste: (() -> Void)?
    var onThreeFingerCapture: (() -> Void)?

    func setEnabled(_ val: Bool) {
        lock.lock()
        enabled = val
        if !val {
            tapInProgress = false
            lastTapUpTime = 0
            pendingPasteWork?.cancel()
            pendingPasteWork = nil
        }
        lock.unlock()
    }

    func setHasQueuedSnaps(_ hasItems: Bool) {
        lock.lock()
        hasQueuedSnaps = hasItems
        queueActivityAt = hasItems ? ProcessInfo.processInfo.systemUptime : 0
        if !hasItems {
            pendingPasteWork?.cancel()
            pendingPasteWork = nil
        }
        lock.unlock()
    }

    func isPasteReadyActive() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard enabled else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        return (hasQueuedSnaps && (now - queueActivityAt) <= 120.0) || now < justPastedUntil
    }

    func processFrame(avgX: Double, avgY: Double, count: Int) {
        var fireCapture = false
        var schedulePaste = false

        lock.lock()
        guard enabled else {
            lock.unlock()
            return
        }

        let now = ProcessInfo.processInfo.systemUptime

        if count > 0 {
            if !tapInProgress {
                tapInProgress = true
                tapPeakCount = count
                tapStartTime = now
                hasThreeFingers = (count == 3)
                anchorX = avgX
                anchorY = avgY
                maxMove = 0
            } else {
                if count > tapPeakCount {
                    tapPeakCount = count
                }
                if count == 3 {
                    if !hasThreeFingers {
                        hasThreeFingers = true
                        anchorX = avgX
                        anchorY = avgY
                        maxMove = 0
                    } else {
                        let d = hypot(avgX - anchorX, avgY - anchorY)
                        if d > maxMove { maxMove = d }
                    }
                }
            }
            lock.unlock()
            return
        }

        guard tapInProgress else {
            lock.unlock()
            return
        }
        tapInProgress = false

        let duration = now - tapStartTime
        guard hasThreeFingers, tapPeakCount == 3, duration <= 0.30, maxMove <= 0.065 else {
            lastTapUpTime = 0
            lock.unlock()
            return
        }

        let queueActive = hasQueuedSnaps && (now - queueActivityAt) <= 120.0
        let sinceLast = now - lastTapUpTime
        let distLast = hypot(anchorX - lastTapX, anchorY - lastTapY)

        if queueActive {
            // If a 2nd 3-finger tap lands within 0.42s, cancel pending paste and snap another!
            if lastTapUpTime > 0 && sinceLast <= 0.42 && distLast <= 0.24 && (now - lastActionTime) > 0.35 {
                pendingPasteWork?.cancel()
                pendingPasteWork = nil
                lastTapUpTime = 0
                lastActionTime = now
                fireCapture = true
            } else if (now - lastActionTime) > 0.28 {
                // 1st tap while queue has items: wait 0.24s to see if user double-taps to snap
                pendingPasteWork?.cancel()
                lastTapUpTime = now
                lastTapX = anchorX
                lastTapY = anchorY
                schedulePaste = true
            }
        } else {
            if sinceLast <= 0.48 && distLast <= 0.24 && (now - lastActionTime) > 0.35 {
                lastTapUpTime = 0
                lastActionTime = now
                fireCapture = true
            } else {
                lastTapUpTime = now
                lastTapX = anchorX
                lastTapY = anchorY
            }
        }
        lock.unlock()

        if fireCapture {
            DispatchQueue.main.async { [weak self] in self?.onThreeFingerCapture?() }
        } else if schedulePaste {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                var shouldFire = false
                self.lock.lock()
                let t = ProcessInfo.processInfo.systemUptime
                if self.enabled && self.hasQueuedSnaps && (t - self.queueActivityAt) <= 120.0 {
                    self.lastTapUpTime = 0
                    self.lastActionTime = t
                    self.justPastedUntil = t + 0.50
                    self.pendingPasteWork = nil
                    shouldFire = true
                }
                self.lock.unlock()
                if shouldFire {
                    self.onThreeFingerPaste?()
                }
            }
            lock.lock()
            pendingPasteWork = work
            lock.unlock()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.24, execute: work)
        }
    }
}

private struct QueuedSnap {
    let seq: Int
    let text: String?
    let pngData: Data?
    let tiffData: Data?
    let width: Int
    let height: Int
}

// MARK: - Controller (3-Finger Double-Tap -> Snap Queue, 3-Finger Single-Tap -> Paste Next)

@MainActor
final class TapSnapController {
    var enabled = true {
        didSet {
            tapEngine.setEnabled(enabled)
            if !enabled {
                cancelOverlay()
                snapQueue.removeAll()
                tapEngine.setHasQueuedSnaps(false)
            }
        }
    }
    var report: ((String) -> Void)?

    private var overlayWindow: TapSnapOverlayWindow?
    private var captureScreen: NSScreen?
    private var previousApp: NSRunningApplication?
    private var pinnedPanels: [PinnedSnapPanel] = []
    private var snapQueue: [QueuedSnap] = []
    private var nextCaptureSeq: Int = 0
    private var lastQueueActivityAt: TimeInterval = 0
    private let tapEngine = TapSnapEngine()
    nonisolated(unsafe) private static var activeTapEngine: TapSnapEngine?

    init() {
        Self.activeTapEngine = tapEngine
        tapEngine.onThreeFingerPaste = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleThreeFingerPaste()
            }
        }
        tapEngine.onThreeFingerCapture = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleThreeFingerCapture()
            }
        }
        let engine = tapEngine
        _ = TrackpadSwipeBridge.shared.addListener { avgX, avgY, count in
            engine.processFrame(avgX: avgX, avgY: avgY, count: count)
        }
    }

    nonisolated static func isPasteReadyActive() -> Bool {
        activeTapEngine?.isPasteReadyActive() ?? false
    }

    private func isTypingRecently() -> Bool {
        let sinceKey = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
        let sinceMod = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .flagsChanged)
        return sinceKey < 0.85 || sinceMod < 0.55
    }

    private func handleThreeFingerPaste() {
        guard overlayWindow == nil else { return }
        guard GestureLock.shared.tryAcquire(owner: "tapSnapPaste", cooldown: 0.28) else { return }
        pasteClipboard()
    }

    private func handleThreeFingerCapture() {
        guard overlayWindow == nil else { return }
        guard GestureLock.shared.tryAcquire(owner: "tapSnapCapture", cooldown: 0.30) else { return }
        startCapture()
    }

    func startCapture() {
        guard enabled, overlayWindow == nil else { return }
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = front
        }

        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else { return }
        captureScreen = screen

        let win = TapSnapOverlayWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.level = .screenSaver
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.ignoresMouseEvents = false

        let canvas = TapSnapOverlayCanvas(frame: NSRect(origin: .zero, size: screen.frame.size))
        pruneExpiredQueueIfNeeded()
        canvas.setQueueCount(snapQueue.count)
        canvas.onCancel = { [weak self] in
            self?.cancelOverlay()
        }
        canvas.onComplete = { [weak self] localRect, mode in
            self?.finishCapture(localRect: localRect, on: screen, mode: mode)
        }

        win.contentView = canvas
        overlayWindow = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(canvas)
        win.invalidateCursorRects(for: canvas)
        report?("TapSnap active")
    }

    private func restorePreviousApp() {
        if let prev = previousApp, !prev.isTerminated, !prev.isHidden {
            prev.activate()
        }
    }

    func cancelOverlay() {
        NSCursor.arrow.set()
        overlayWindow?.orderOut(nil)
        overlayWindow = nil
        captureScreen = nil
        restorePreviousApp()
    }

    private func finishCapture(localRect: NSRect, on screen: NSScreen, mode: TapSnapMode) {
        NSCursor.arrow.set()
        overlayWindow?.orderOut(nil)
        overlayWindow = nil
        captureScreen = nil
        restorePreviousApp()

        guard let primaryHeight = NSScreen.screens.first?.frame.height else { return }
        let globalAppKit = NSRect(
            x: screen.frame.minX + localRect.minX,
            y: screen.frame.minY + localRect.minY,
            width: localRect.width,
            height: localRect.height
        )
        let cgRect = CGRect(
            x: round(globalAppKit.minX),
            y: round(primaryHeight - globalAppKit.maxY),
            width: max(1, round(globalAppKit.width)),
            height: max(1, round(globalAppKit.height))
        )
        let scale = screen.backingScaleFactor
        let visibleFrame = screen.visibleFrame
        nextCaptureSeq += 1
        let captureSeq = nextCaptureSeq

        Task.detached(priority: .userInitiated) {
            try? await Task.sleep(nanoseconds: 25_000_000)
            var capturedCG: CGImage?
            if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
               let display = content.displays.first(where: { $0.frame.intersects(cgRect) }) ?? content.displays.first {
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let cfg = SCStreamConfiguration()
                cfg.sourceRect = CGRect(
                    x: cgRect.minX - display.frame.minX,
                    y: cgRect.minY - display.frame.minY,
                    width: cgRect.width,
                    height: cgRect.height
                )
                cfg.width = max(1, Int(round(cgRect.width * scale)))
                cfg.height = max(1, Int(round(cgRect.height * scale)))
                cfg.showsCursor = false
                capturedCG = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            }

            if let cg = capturedCG {
                switch mode {
                case .ocr:
                    let text = TapSnapOCR.extractText(from: cg)
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        if text.isEmpty {
                            self.report?("OCR: no text detected in selection")
                        } else {
                            self.enqueueCapturedText(seq: captureSeq, text: text)
                        }
                    }
                case .pin:
                    let rep = NSBitmapImageRep(cgImage: cg)
                    let pngData = rep.representation(using: .png, properties: [:])
                    let tiffData = rep.tiffRepresentation
                    await MainActor.run { [weak self] in
                        self?.showPinnedSnap(
                            cgImage: cg,
                            pngData: pngData,
                            tiffData: tiffData,
                            originRect: globalAppKit,
                            visibleFrame: visibleFrame
                        )
                    }
                case .image:
                    let rep = NSBitmapImageRep(cgImage: cg)
                    let pngData = rep.representation(using: .png, properties: [:])
                    let tiffData = rep.tiffRepresentation
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.enqueueCapturedSnap(
                            seq: captureSeq,
                            pngData: pngData,
                            tiffData: tiffData,
                            width: Int(cgRect.width),
                            height: Int(cgRect.height)
                        )
                    }
                }
            } else {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                proc.arguments = ["-x", "-R\(Int(cgRect.minX)),\(Int(cgRect.minY)),\(Int(cgRect.width)),\(Int(cgRect.height))", "-c"]
                if (try? proc.run()) != nil {
                    proc.waitUntilExit()
                    let ok = (proc.terminationStatus == 0)
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        if ok {
                            let pb = NSPasteboard.general
                            let png = pb.data(forType: .png)
                            let tiff = pb.data(forType: .tiff)
                            if mode == .ocr, let data = png ?? tiff, let nsImg = NSImage(data: data),
                               let cg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                                let text = TapSnapOCR.extractText(from: cg)
                                if text.isEmpty {
                                    self.report?("OCR: no text detected in selection")
                                } else {
                                    self.enqueueCapturedText(seq: captureSeq, text: text)
                                }
                            } else if mode == .pin, let data = png ?? tiff, let nsImg = NSImage(data: data),
                                      let cg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                                self.showPinnedSnap(cgImage: cg, pngData: png, tiffData: tiff, originRect: globalAppKit, visibleFrame: visibleFrame)
                            } else {
                                self.enqueueCapturedSnap(
                                    seq: captureSeq,
                                    pngData: png,
                                    tiffData: tiff,
                                    width: Int(cgRect.width),
                                    height: Int(cgRect.height)
                                )
                            }
                        } else {
                            self.report?("Capture failed (check Screen Recording permission)")
                        }
                    }
                }
            }
        }
    }

    private func showPinnedSnap(cgImage: CGImage, pngData: Data?, tiffData: Data?, originRect: NSRect, visibleFrame vf: NSRect) {
        let nsImage = NSImage(cgImage: cgImage, size: originRect.size)
        let pad: CGFloat = 20
        let baseW = max(80, originRect.width)
        let baseH = max(50, originRect.height)
        let panelW = baseW + pad
        let panelH = baseH + pad

        let clampedX = min(max(vf.minX + 8, originRect.minX - pad / 2), vf.maxX - panelW - 8)
        let clampedY = min(max(vf.minY + 8, originRect.minY - pad / 2), vf.maxY - panelH - 8)
        let frame = NSRect(x: round(clampedX), y: round(clampedY), width: round(panelW), height: round(panelH))

        let panel = PinnedSnapPanel(contentRect: frame, baseSize: NSSize(width: baseW, height: baseH))
        let closePanel: () -> Void = { [weak self, weak panel] in
            guard let panel else { return }
            panel.orderOut(nil)
            self?.pinnedPanels.removeAll { $0 === panel }
        }
        panel.onCloseKey = closePanel

        let view = PinnedSnapView(
            image: nsImage,
            onCopyImage: {
                NSPasteboard.general.clearContents()
                if let pngData { NSPasteboard.general.setData(pngData, forType: .png) }
                if let tiffData { NSPasteboard.general.setData(tiffData, forType: .tiff) }
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            },
            onCopyOCR: {
                let text = TapSnapOCR.extractText(from: cgImage)
                guard !text.isEmpty else { return false }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                return true
            },
            onClose: closePanel
        )
        panel.contentView = NSHostingView(rootView: view)
        pinnedPanels.append(panel)
        panel.orderFrontRegardless()
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        report?("Pinned \(Int(baseW))×\(Int(baseH)) on screen (drag to move, scroll to zoom)")
    }

    private func pruneExpiredQueueIfNeeded() {
        let now = ProcessInfo.processInfo.systemUptime
        if !snapQueue.isEmpty && (now - lastQueueActivityAt) > 120.0 {
            snapQueue.removeAll()
            tapEngine.setHasQueuedSnaps(false)
        }
    }

    private func writeSnapToPasteboard(_ snap: QueuedSnap) {
        NSPasteboard.general.clearContents()
        if let text = snap.text {
            NSPasteboard.general.setString(text, forType: .string)
            return
        }
        if let png = snap.pngData {
            NSPasteboard.general.setData(png, forType: .png)
        }
        if let tiff = snap.tiffData {
            NSPasteboard.general.setData(tiff, forType: .tiff)
        }
    }

    private func enqueueCapturedText(seq: Int, text: String) {
        pruneExpiredQueueIfNeeded()
        let item = QueuedSnap(seq: seq, text: text, pngData: nil, tiffData: nil, width: 0, height: 0)
        snapQueue.append(item)
        snapQueue.sort { $0.seq < $1.seq }
        if snapQueue.count > 12 {
            snapQueue.removeFirst(snapQueue.count - 12)
        }
        if let head = snapQueue.first, head.seq == seq {
            writeSnapToPasteboard(head)
        }
        lastQueueActivityAt = ProcessInfo.processInfo.systemUptime
        tapEngine.setHasQueuedSnaps(true)
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        let preview = text.replacingOccurrences(of: "\n", with: " ").prefix(42)
        report?("OCR copied (\(text.count) chars): “\(preview)”")
    }

    private func enqueueCapturedSnap(seq: Int, pngData: Data?, tiffData: Data?, width: Int, height: Int) {
        pruneExpiredQueueIfNeeded()
        let item = QueuedSnap(seq: seq, text: nil, pngData: pngData, tiffData: tiffData, width: width, height: height)
        snapQueue.append(item)
        snapQueue.sort { $0.seq < $1.seq }
        if snapQueue.count > 12 {
            snapQueue.removeFirst(snapQueue.count - 12)
        }
        // Keep #1 (front of queue) on NSPasteboard so both 3-finger tap and manual ⌘V paste in FIFO order
        if let head = snapQueue.first, head.seq == seq {
            writeSnapToPasteboard(head)
        }
        lastQueueActivityAt = ProcessInfo.processInfo.systemUptime
        tapEngine.setHasQueuedSnaps(true)
        if snapQueue.count == 1 {
            report?("Captured \(width)×\(height) — 3-finger tap to paste")
        } else {
            report?("Queued #\(snapQueue.count) (\(width)×\(height)) — 3-finger tap to paste in order")
        }
    }

    private func pasteClipboard() {
        pruneExpiredQueueIfNeeded()
        guard !snapQueue.isEmpty else {
            tapEngine.setHasQueuedSnaps(false)
            return
        }

        let next = snapQueue.removeFirst()
        lastQueueActivityAt = ProcessInfo.processInfo.systemUptime
        tapEngine.setHasQueuedSnaps(!snapQueue.isEmpty)

        writeSnapToPasteboard(next)

        if NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            restorePreviousApp()
        }

        let remaining = snapQueue.count
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.015) { [weak self] in
            let src = CGEventSource(stateID: .hidSystemState)
            let vCode = CGKeyCode(kVK_ANSI_V)
            if let down = CGEvent(keyboardEventSource: src, virtualKey: vCode, keyDown: true),
               let up = CGEvent(keyboardEventSource: src, virtualKey: vCode, keyDown: false) {
                down.flags = .maskCommand
                up.flags = .maskCommand
                down.post(tap: .cgSessionEventTap)
                up.post(tap: .cgSessionEventTap)
            }
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            if remaining > 0 {
                self?.report?("Pasted capture (\(remaining) left in queue)")
            } else {
                self?.report?("Pasted capture (⌘V)")
            }
        }
    }
}
