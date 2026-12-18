import AppKit
import ApplicationServices
import ServiceManagement
import SwiftUI

// MARK: - PasteJet App Model

@MainActor
final class PasteJetModel: ObservableObject {
    @Published var paused = false {
        didSet {
            tapSnap.enabled = !paused && tapSnapEnabled
            clipboardStrip.enabled = !paused && clipboardStripEnabled
            lastEvent = paused ? "PasteJet paused" : "PasteJet active"
        }
    }

    @Published var tapSnapEnabled: Bool {
        didSet {
            UserDefaults.standard.set(tapSnapEnabled, forKey: "pj_tapSnapEnabled")
            tapSnap.enabled = !paused && tapSnapEnabled
        }
    }

    @Published var clipboardStripEnabled: Bool {
        didSet {
            UserDefaults.standard.set(clipboardStripEnabled, forKey: "pj_clipboardStripEnabled")
            clipboardStrip.enabled = !paused && clipboardStripEnabled
        }
    }

    @Published var launchAtLogin = false
    @Published var accessibilityGranted = false
    @Published var screenRecordingGranted = false
    @Published var lastEvent = "Ready — 3-finger double-tap to snap"

    private let tapSnap = TapSnapController()
    private let clipboardStrip = ClipboardStripController()
    private var permissionTimer: Timer?

    private static var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/com.hewadstudio.PasteJet.plist")
    }

    init() {
        tapSnapEnabled = UserDefaults.standard.object(forKey: "pj_tapSnapEnabled") as? Bool ?? true
        clipboardStripEnabled = UserDefaults.standard.object(forKey: "pj_clipboardStripEnabled") as? Bool ?? true
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
            || FileManager.default.fileExists(atPath: Self.launchAgentURL.path)

        TrackpadSwipeBridge.shared.start()

        tapSnap.enabled = tapSnapEnabled
        tapSnap.report = { [weak self] msg in
            self?.lastEvent = msg
        }

        clipboardStrip.enabled = clipboardStripEnabled
        clipboardStrip.report = { [weak self] msg in
            self?.lastEvent = msg
        }

        refreshPermissions()
        let timer = Timer(timeInterval: 2.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPermissions()
            }
        }
        permissionTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func refreshPermissions() {
        let ax = AXIsProcessTrusted()
        if accessibilityGranted != ax { accessibilityGranted = ax }
        let sr = CGPreflightScreenCaptureAccess()
        if screenRecordingGranted != sr { screenRecordingGranted = sr }
    }

    func triggerSnap() {
        guard !paused else { return }
        tapSnap.startCapture()
    }

    func toggleClipboardStrip() {
        guard !paused else { return }
        clipboardStrip.toggle()
    }

    func requestAccessibility() {
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    private func openSystemSettings(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        if enabled {
            do {
                try SMAppService.mainApp.register()
                launchAtLogin = true
                lastEvent = "Launch at Login enabled"
                return
            } catch {
                // Fallback to LaunchAgent plist
                let execPath = Bundle.main.executablePath ?? "/Applications/PasteJet.app/Contents/MacOS/PasteJet"
                let plist: [String: Any] = [
                    "Label": "com.hewadstudio.PasteJet",
                    "ProgramArguments": [execPath],
                    "RunAtLoad": true,
                    "KeepAlive": false
                ]
                let dir = Self.launchAgentURL.deletingLastPathComponent()
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                    try? data.write(to: Self.launchAgentURL)
                    launchAtLogin = true
                    lastEvent = "Launch at Login enabled"
                    return
                }
            }
            launchAtLogin = false
        } else {
            try? SMAppService.mainApp.unregister()
            try? FileManager.default.removeItem(at: Self.launchAgentURL)
            launchAtLogin = false
            lastEvent = "Launch at Login disabled"
        }
    }
}

// MARK: - Settings UI

struct PasteJetSettingsView: View {
    @ObservedObject var model: PasteJetModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 54, height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .shadow(color: .black.opacity(0.25), radius: 8, y: 3)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("PasteJet")
                            .font(.system(size: 20, weight: .bold))
                        Text("v1.0.0")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                    }
                    Text("Trackpad FIFO Snap • On-Device Vision OCR • Quick-Pin • Clipboard Strip")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(model.paused ? "Resume" : "Pause") {
                    model.paused.toggle()
                }
                .controlSize(.small)
            }

            Divider()

            // Feature toggles
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Toggle("Snap Queue, OCR & Pin (3-finger double-tap to snap, 3-finger tap to paste)", isOn: $model.tapSnapEnabled)
                    Spacer()
                    Button("Snap Now") { model.triggerSnap() }
                        .controlSize(.small)
                }

                HStack {
                    Toggle("Clipboard Strip (2-finger double-tap upper trackpad for last 5 copies)", isOn: $model.clipboardStripEnabled)
                    Spacer()
                    Button("Show Strip") { model.toggleClipboardStrip() }
                        .controlSize(.small)
                }

                Toggle("Launch PasteJet at Login", isOn: Binding(
                    get: { model.launchAtLogin },
                    set: { model.setLaunchAtLogin($0) }
                ))
            }
            .font(.callout)

            // Gesture Cheat Sheet
            VStack(alignment: .leading, spacing: 6) {
                Text("Trackpad Gestures (Magic Trackpad + Built-In)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                gestureRow("3-Finger Double-Tap", "Snap region into back-to-back FIFO queue (#1, #2, #3…)")
                gestureRow("1 Three-Finger Tap", "Paste next queued capture in exact order (⌘V)")
                gestureRow("Hold ⌥ while dragging", "On-Device Vision OCR — grabs editable text")
                gestureRow("Hold ⇧ while dragging", "Quick-Pin — always-on-top Liquid Glass floating card")
                gestureRow("2-Finger Upper ×2", "Open 5-item Clipboard Strip (auto-skips passwords)")
            }
            .padding(12)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            // Permissions
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(
                        model.accessibilityGranted ? "Accessibility enabled (required for ⌘V paste)" : "Accessibility required for 3-finger ⌘V paste",
                        systemImage: model.accessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(model.accessibilityGranted ? .green : .orange)
                    Spacer()
                    if !model.accessibilityGranted {
                        Button("Grant Access…") { model.requestAccessibility() }
                            .controlSize(.small)
                    }
                }

                HStack {
                    Label(
                        model.screenRecordingGranted ? "Screen Recording enabled (for Snap, OCR & Pin)" : "Screen Recording required for Snap, OCR & Pin",
                        systemImage: model.screenRecordingGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(model.screenRecordingGranted ? .green : .orange)
                    Spacer()
                    if !model.screenRecordingGranted {
                        Button("Grant Access…") { model.requestScreenRecording() }
                            .controlSize(.small)
                    }
                }
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                Text(model.lastEvent)
                    .lineLimit(1)
                Spacer()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 580, height: 470)
    }

    private func gestureRow(_ gesture: String, _ desc: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(gesture)
                .font(.caption.weight(.semibold))
                .frame(width: 150, alignment: .leading)
            Text(desc)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
    }
}

// MARK: - App Entry Point

@main
struct PasteJetApp: App {
    @StateObject private var model = PasteJetModel()
    @Environment(\.openSettings) private var openSettings

    var body: some Scene {
        MenuBarExtra("PasteJet", systemImage: "paperplane.fill") {
            Button {
                model.triggerSnap()
            } label: {
                Label("Snap Region (3-Finger ×2)", systemImage: "viewfinder")
            }

            Button {
                model.toggleClipboardStrip()
            } label: {
                Label("Clipboard Strip (2-Finger Upper ×2)", systemImage: "doc.on.clipboard")
            }

            Divider()

            Button(model.paused ? "Resume PasteJet" : "Pause PasteJet") {
                model.paused.toggle()
            }

            Text(model.lastEvent)
                .font(.caption)

            SettingsLink {
                Text("Settings…")
            }

            Divider()

            Button("Quit PasteJet") {
                NSApplication.shared.terminate(nil)
            }
        }
        .onChange(of: model.paused, initial: true) { _, _ in
            if !UserDefaults.standard.bool(forKey: "pj_hasLaunchedBefore") {
                UserDefaults.standard.set(true, forKey: "pj_hasLaunchedBefore")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    NSApp.activate(ignoringOtherApps: true)
                    openSettings()
                }
            }
        }

        Settings {
            PasteJetSettingsView(model: model)
        }
    }
}
