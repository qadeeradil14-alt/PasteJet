import AppKit
import Carbon.HIToolbox
import CoreGraphics
import QuartzCore
import SwiftUI

// MARK: - Clipboard Entry Model

struct ClipboardStripEntry: Identifiable, Equatable {
    let id = UUID()
    let text: String?
    let imageDataPNG: Data?
    let previewImage: NSImage?
    let timestamp: Date

    var isImage: Bool { imageDataPNG != nil }

    var displayTitle: String {
        if let text {
            let single = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return String(single.prefix(64))
        }
        if let img = previewImage {
            return "Image \(Int(img.size.width))×\(Int(img.size.height))"
        }
        return "Copied Item"
    }

    static func == (lhs: ClipboardStripEntry, rhs: ClipboardStripEntry) -> Bool {
        lhs.id == rhs.id
    }
}

@MainActor
final class ClipboardStripVM: ObservableObject {
    @Published var entries: [ClipboardStripEntry] = []
}

// MARK: - Liquid Glass Clipboard Strip UI

private struct ClipboardStripGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular.tint(.black.opacity(0.42)), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        } else {
            content
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.black.opacity(0.38)))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.white.opacity(0.25), lineWidth: 1))
        }
    }
}

private struct ClipboardStripView: View {
    @ObservedObject var vm: ClipboardStripVM
    var onSelect: (ClipboardStripEntry) -> Void
    var onClear: () -> Void
    var onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "clipboard.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                Text("Clipboard")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                Text("• Click or press 1–5 to paste")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.55))
                Spacer()
                if !vm.entries.isEmpty {
                    Button("Clear") { onClear() }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.7))
                        .buttonStyle(.plain)
                }
                Button { onDismiss() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)

            if vm.entries.isEmpty {
                Text("Copy text or an image to see it here")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 22)
            } else {
                VStack(spacing: 5) {
                    ForEach(Array(vm.entries.enumerated()), id: \.element.id) { idx, item in
                        Button {
                            onSelect(item)
                        } label: {
                            HStack(spacing: 10) {
                                Text("\(idx + 1)")
                                    .font(.system(size: 11, weight: .bold).monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.85))
                                    .frame(width: 20, height: 20)
                                    .background(.white.opacity(0.16), in: Circle())

                                if let img = item.previewImage {
                                    Image(nsImage: img)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                        .frame(width: 34, height: 26)
                                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                                }

                                Text(item.displayTitle)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer()
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
        }
        .frame(width: 360)
        .modifier(ClipboardStripGlass())
        .shadow(color: .black.opacity(0.35), radius: 18, x: 0, y: 8)
        .preferredColorScheme(.dark)
    }
}

// MARK: - Upper-Trackpad 2-Finger Double-Tap Detector

private final class UpperDoubleTapEngine: @unchecked Sendable {
    private let lock = NSLock()
    var enabled = true

    private var tapInProgress = false
    private var tapPeakCount = 0
    private var tapStartTime: TimeInterval = 0
    private var hasTwoFingers = false
    private var anchorX: Double = 0
    private var anchorY: Double = 0
    private var maxMove: Double = 0

    private var lastTapUpTime: TimeInterval = 0
    private var lastTapX: Double = 0
    private var lastTapY: Double = 0
    private var lastActionTime: TimeInterval = 0

    var onUpperDoubleTap: (() -> Void)?

    func setEnabled(_ val: Bool) {
        lock.lock()
        enabled = val
        if !val {
            tapInProgress = false
            lastTapUpTime = 0
        }
        lock.unlock()
    }

    func shouldSuppressSmartZoom() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard enabled else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        if tapInProgress && anchorY >= 0.56 { return true }
        if lastTapY >= 0.56 && (now - lastTapUpTime) <= 0.85 { return true }
        if (now - lastActionTime) <= 0.85 { return true }
        return false
    }

    func processFrame(avgX: Double, avgY: Double, count: Int) {
        var shouldFire = false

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
                hasTwoFingers = (count == 2)
                anchorX = avgX
                anchorY = avgY
                maxMove = 0
            } else {
                if count > tapPeakCount { tapPeakCount = count }
                if count == 2 {
                    if !hasTwoFingers {
                        hasTwoFingers = true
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
        guard hasTwoFingers, tapPeakCount == 2, duration <= 0.34, maxMove <= 0.08, anchorY >= 0.56 else {
            lock.unlock()
            return
        }

        let sinceLast = now - lastTapUpTime
        let distLast = hypot(anchorX - lastTapX, anchorY - lastTapY)
        if sinceLast <= 0.50 && distLast <= 0.22 && (now - lastActionTime) > 0.40 {
            lastTapUpTime = 0
            lastActionTime = now
            shouldFire = true
        } else {
            lastTapUpTime = now
            lastTapX = anchorX
            lastTapY = anchorY
        }
        lock.unlock()

        if shouldFire {
            DispatchQueue.main.async { [weak self] in
                self?.onUpperDoubleTap?()
            }
        }
    }
}

// MARK: - Panel & Controller

private final class ClipboardStripPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    var onEscape: (() -> Void)?
    var onDigit: ((Int) -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc
            onEscape?()
            return
        }
        if let chars = event.charactersIgnoringModifiers, let digit = Int(chars), (1...5).contains(digit) {
            onDigit?(digit - 1)
            return
        }
        super.keyDown(with: event)
    }
}

@MainActor
final class ClipboardStripController {
    var enabled = true {
        didSet {
            tapEngine.setEnabled(enabled)
            if !enabled { dismiss() }
        }
    }
    var report: ((String) -> Void)?

    private let vm = ClipboardStripVM()
    private let tapEngine = UpperDoubleTapEngine()
    private var panel: ClipboardStripPanel?
    private var isVisible = false
    private var previousApp: NSRunningApplication?
    private var lastChangeCount = NSPasteboard.general.changeCount
    private var pollTimer: Timer?
    private var resignMonitor: NSObjectProtocol?
    private var smartZoomTap: CFMachPort?
    private var smartZoomRunLoopSource: CFRunLoopSource?
    nonisolated(unsafe) private static var activeEngine: UpperDoubleTapEngine?
    nonisolated(unsafe) private static var activePort: CFMachPort?

    init() {
        Self.activeEngine = tapEngine
        tapEngine.onUpperDoubleTap = { [weak self] in
            Task { @MainActor [weak self] in
                guard !TapSnapController.isPasteReadyActive() else { return }
                guard GestureLock.shared.tryAcquire(owner: "clipboardStrip", cooldown: 0.25) else { return }
                self?.toggle()
            }
        }
        installSmartZoomFilter()
        let engine = tapEngine
        _ = TrackpadSwipeBridge.shared.addListener { avgX, avgY, count in
            engine.processFrame(avgX: avgX, avgY: avgY, count: count)
        }

        // Seed initial clipboard item if present
        captureCurrentPasteboard()
        let timer = Timer(timeInterval: 0.45, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollPasteboard() }
        }
        pollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func installSmartZoomFilter() {
        let mask = CGEventMask(1) << NSEvent.EventType.smartMagnify.rawValue
        let callback: CGEventTapCallBack = { _, type, event, _ in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let port = ClipboardStripController.activePort {
                    CGEvent.tapEnable(tap: port, enable: true)
                }
                return Unmanaged.passUnretained(event)
            }
            if type.rawValue == NSEvent.EventType.smartMagnify.rawValue,
               let engine = ClipboardStripController.activeEngine,
               engine.shouldSuppressSmartZoom() {
                return nil
            }
            return Unmanaged.passUnretained(event)
        }
        if let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: nil
        ) {
            smartZoomTap = tap
            Self.activePort = tap
            let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            smartZoomRunLoopSource = src
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    private func pollPasteboard() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChangeCount else { return }
        lastChangeCount = pb.changeCount
        captureCurrentPasteboard()
    }

    private func captureCurrentPasteboard() {
        let pb = NSPasteboard.general
        // Skip concealed/transient items from password managers (1Password, Keychain, Bitwarden, etc.)
        if let types = pb.types {
            let skipMarkers = [
                "org.nspasteboard.ConcealedType",
                "org.nspasteboard.TransientType",
                "org.nspasteboard.AutoGeneratedType",
                "com.agilebits.onepassword"
            ]
            if types.contains(where: { t in skipMarkers.contains(t.rawValue) }) {
                return
            }
        }
        if let str = pb.string(forType: .string) {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            vm.entries.removeAll { $0.text == str }
            vm.entries.insert(ClipboardStripEntry(text: str, imageDataPNG: nil, previewImage: nil, timestamp: Date()), at: 0)
            if vm.entries.count > 5 { vm.entries = Array(vm.entries.prefix(5)) }
        } else if let png = pb.data(forType: .png) ?? pb.data(forType: .tiff).flatMap({
            NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:])
        }), let img = NSImage(data: png) {
            vm.entries.removeAll { $0.imageDataPNG == png }
            vm.entries.insert(ClipboardStripEntry(text: nil, imageDataPNG: png, previewImage: img, timestamp: Date()), at: 0)
            if vm.entries.count > 5 { vm.entries = Array(vm.entries.prefix(5)) }
        }
    }

    func toggle() {
        if isVisible { dismiss() } else { show() }
    }

    func show() {
        guard enabled else { return }
        pollPasteboard()
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = front
        }

        ensurePanel()
        guard let panel else { return }

        let loc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(loc) }) ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }

        let vf = screen.visibleFrame
        let w: CGFloat = 360
        let h: CGFloat = max(92, CGFloat(vm.entries.count) * 44 + 54)
        let x = min(vf.maxX - w - 12, max(vf.minX + 12, loc.x - w / 2))
        let y = min(vf.maxY - h - 12, max(vf.minY + 12, loc.y - h - 14))

        panel.setFrame(NSRect(x: x, y: y + 12, width: w, height: h), display: true)
        panel.alphaValue = 0
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        isVisible = true

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            panel.animator().setFrame(NSRect(x: x, y: y, width: w, height: h), display: false)
            panel.animator().alphaValue = 1
        }
    }

    func dismiss(restoreFocus: Bool = true) {
        guard isVisible, let panel else { return }
        isVisible = false
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.10
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isVisible else { return }
                panel.orderOut(nil)
                if restoreFocus, let prev = self.previousApp, !prev.isTerminated, !prev.isHidden {
                    prev.activate()
                }
            }
        })
    }

    private func selectAndPaste(_ entry: ClipboardStripEntry) {
        let pb = NSPasteboard.general
        pb.clearContents()
        if let text = entry.text {
            pb.setString(text, forType: .string)
        } else if let png = entry.imageDataPNG {
            pb.setData(png, forType: .png)
            if let img = entry.previewImage, let tiff = img.tiffRepresentation {
                pb.setData(tiff, forType: .tiff)
            }
        }
        lastChangeCount = pb.changeCount

        // Hide immediately and restore focus to the target app BEFORE posting ⌘V
        isVisible = false
        panel?.orderOut(nil)
        if let prev = previousApp, !prev.isTerminated, !prev.isHidden {
            prev.activate()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { [weak self] in
            let src = CGEventSource(stateID: .hidSystemState)
            let vCode = CGKeyCode(kVK_ANSI_V)
            if let down = CGEvent(keyboardEventSource: src, virtualKey: vCode, keyDown: true),
               let up = CGEvent(keyboardEventSource: src, virtualKey: vCode, keyDown: false) {
                down.flags = .maskCommand
                up.flags = .maskCommand
                down.post(tap: .cgSessionEventTap)
                up.post(tap: .cgSessionEventTap)
            }
            self?.report?("Pasted: \(entry.displayTitle)")
        }
    }

    private func ensurePanel() {
        guard panel == nil else { return }
        let p = ClipboardStripPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 260),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.onEscape = { [weak self] in self?.dismiss() }
        p.onDigit = { [weak self] idx in
            guard let self, self.vm.entries.indices.contains(idx) else { return }
            self.selectAndPaste(self.vm.entries[idx])
        }

        let hosting = NSHostingView(rootView: ClipboardStripView(
            vm: vm,
            onSelect: { [weak self] item in self?.selectAndPaste(item) },
            onClear: { [weak self] in self?.vm.entries.removeAll() },
            onDismiss: { [weak self] in self?.dismiss() }
        ))
        p.contentView = hosting
        panel = p

        resignMonitor = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: p,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.dismiss(restoreFocus: false)
            }
        }
    }
}
