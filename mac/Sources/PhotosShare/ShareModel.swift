import AppKit
import Foundation
import Observation
import ServiceManagement

enum AccessMode: String, CaseIterable, Identifiable {
    case local, tailscale, funnel
    var id: String { rawValue }
    var title: String {
        switch self {
        case .local: "Only this Mac"
        case .tailscale: "Tailscale (private)"
        case .funnel: "Public link with password"
        }
    }
    var detail: String {
        switch self {
        case .local: "For trying it out. Nobody else can open it."
        case .tailscale: "Only devices on your Tailscale network. Viewers need the Tailscale app."
        case .funnel: "Anyone with the link reaches a password page. No app needed. Uses Tailscale Funnel."
        }
    }
}

/// Starts/stops `photos-share --machine` and mirrors its state. One per app.
@MainActor @Observable
final class ShareModel {
    static let shared = ShareModel()

    enum State: Equatable { case stopped, starting, running(url: String), failed(String) }

    private let defaults = UserDefaults.standard
    /// What's shared: libraries, or folders whose libraries are all shared.
    var paths: [String] { didSet { defaults.set(paths, forKey: "paths") } }
    var mode: AccessMode { didSet { defaults.set(mode.rawValue, forKey: "mode") } }
    var screenshots: Bool { didSet { defaults.set(screenshots, forKey: "screenshots") } }
    var hidden: Bool { didSet { defaults.set(hidden, forKey: "hidden") } }
    var downloads: Bool { didSet { defaults.set(downloads, forKey: "downloads") } }
    /// Away from home, large videos (and HEVC for browsers that can't play it) are sent as a
    /// smaller copy made when first played. On by default.
    var convertVideo: Bool { didSet { defaults.set(convertVideo, forKey: "smallVideoCopies") } }
    var requirePassword: Bool { didSet { defaults.set(requirePassword, forKey: "requirePassword") } }
    var keepAwake: Bool { didSet { defaults.set(keepAwake, forKey: "keepAwake") } }
    var port: Int { didSet { defaults.set(port, forKey: "port") } }
    /// Start sharing as soon as the app opens (with "Open at login": whenever the Mac starts).
    var startOnLaunch: Bool { didSet { defaults.set(startOnLaunch, forKey: "startOnLaunch") } }
    /// Sharing's status and controls in the menu bar.
    var showInMenuBar: Bool { didSet { defaults.set(showInMenuBar, forKey: "showInMenuBar") } }

    private(set) var state: State = .stopped
    private(set) var log: [String] = []
    var hasPassword: Bool { Keychain.password()?.isEmpty == false }
    var isActive: Bool { state == .starting || isRunning }
    var isRunning: Bool { if case .running = state { true } else { false } }
    var url: String? { if case .running(let u) = state { u } else { nil } }
    var needsPassword: Bool { requirePassword || mode == .funnel }

    private var process: Process?
    private var buffer = ""

    private init() {
        // Earlier versions shared one library or folder ("path").
        paths = defaults.stringArray(forKey: "paths") ?? defaults.string(forKey: "path").map { [$0] } ?? []
        mode = AccessMode(rawValue: defaults.string(forKey: "mode") ?? "") ?? .tailscale
        screenshots = defaults.bool(forKey: "screenshots")
        hidden = defaults.bool(forKey: "hidden")
        downloads = defaults.bool(forKey: "downloads")
        convertVideo = defaults.object(forKey: "smallVideoCopies") as? Bool ?? true
        requirePassword = defaults.bool(forKey: "requirePassword")
        keepAwake = defaults.object(forKey: "keepAwake") as? Bool ?? true
        port = defaults.object(forKey: "port") as? Int ?? 8080
        startOnLaunch = defaults.bool(forKey: "startOnLaunch")
        showInMenuBar = defaults.object(forKey: "showInMenuBar") as? Bool ?? true
        openAtLoginStatus = SMAppService.mainApp.status
    }

    // MARK: - Opening at login

    private(set) var openAtLoginStatus: SMAppService.Status
    var openAtLogin: Bool { openAtLoginStatus == .enabled || openAtLoginStatus == .requiresApproval }
    private(set) var loginItemProblem: String?

    /// Adds or removes Photos Share in System Settings → General → Login Items.
    func setOpenAtLogin(_ on: Bool) {
        loginItemProblem = nil
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            loginItemProblem = "macOS didn’t allow it: \(error.localizedDescription)"
        }
        openAtLoginStatus = SMAppService.mainApp.status
    }

    func refreshLoginItem() { openAtLoginStatus = SMAppService.mainApp.status }

    /// At launch: the library may be on a drive that mounts a little after login, so wait for
    /// it (up to three minutes) before starting.
    func startWhenReady() {
        guard startOnLaunch, !isActive, !paths.isEmpty else { return }
        let paths = paths
        let fm = FileManager.default
        waiting = Task {
            let deadline = Date().addingTimeInterval(180)
            // Wait for every one (drives mount a little after login), then share what's there.
            while !paths.allSatisfy({ fm.fileExists(atPath: $0) }) && Date() < deadline {
                state = .starting
                try? await Task.sleep(for: .seconds(5))
                if Task.isCancelled { return }
            }
            waiting = nil
            if state == .starting && process == nil { state = .stopped }
            guard paths.contains(where: { fm.fileExists(atPath: $0) }) else {
                state = .failed("None of the libraries to share was found, so sharing didn’t start. Is their drive connected?")
                return
            }
            start()
        }
    }

    func savePassword(_ value: String) { Keychain.setPassword(value) }

    func start() {
        guard !isActive, !paths.isEmpty else { return }
        var args = paths + ["--machine", "--port", String(port),
                    "--video", convertVideo ? "convert" : "original"]
        if screenshots { args.append("--screenshots") }
        if hidden { args.append("--hidden") }
        if downloads { args.append("--downloads") }
        if !keepAwake { args.append("--no-keep-awake") }
        switch mode {
        case .local: break
        case .tailscale: args.append("--tailscale")
        case .funnel: args.append("--funnel")
        }
        var env: [String: String] = [:]
        if needsPassword {
            guard let pw = Keychain.password(), !pw.isEmpty else {
                state = .failed("Set a password first.")
                return
            }
            if mode != .funnel { args.append("--password") }
            env["PHOTOS_SHARE_PASSWORD"] = pw
        }

        let p = Tools.process("photos-share", args, env: env)
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let text = String(decoding: h.availableData, as: UTF8.self)
            Task { @MainActor in self?.consume(text) }
        }
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let text = String(decoding: h.availableData, as: UTF8.self)
            Task { @MainActor in self?.appendLog(text) }
        }
        p.terminationHandler = { [weak self] proc in
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            let code = proc.terminationStatus
            Task { @MainActor in self?.ended(code) }
        }
        log = []
        state = .starting
        do {
            try p.run()
            process = p
        } catch {
            state = .failed("Couldn’t run photos-share: \(error.localizedDescription)")
        }
    }

    private var waiting: Task<Void, Never>?

    func stop() {
        if let waiting {     // still waiting for the drive: just don't start
            waiting.cancel()
            self.waiting = nil
            state = .stopped
            return
        }
        process?.interrupt()  // SIGINT: the tool closes Funnel / keep-awake, then exits
    }

    /// For app quit: stop and wait briefly so a public link never outlives the app.
    nonisolated func stopAndWait() {
        MainActor.assumeIsolated {
            guard let p = process, p.isRunning else { return }
            p.interrupt()
            let deadline = Date().addingTimeInterval(5)
            while p.isRunning && Date() < deadline { usleep(50_000) }
            if p.isRunning { p.terminate() }
        }
    }

    private func consume(_ text: String) {
        buffer += text
        while let nl = buffer.firstIndex(of: "\n") {
            let line = String(buffer[..<nl])
            buffer = String(buffer[buffer.index(after: nl)...])
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let event = obj["event"] as? String else { continue }
            switch event {
            case "ready": state = .running(url: obj["url"] as? String ?? "")
            case "error": state = .failed(obj["message"] as? String ?? "Unknown error")
            case "stopped": if case .failed = state {} else { state = .stopped }
            default: break
            }
        }
    }

    private func appendLog(_ text: String) {
        log.append(contentsOf: text.split(separator: "\n").map(String.init))
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }

    private func ended(_ code: Int32) {
        process = nil
        switch state {
        case .failed: break
        case .running, .starting:
            state = code == 0 ? .stopped
                : .failed(log.last ?? "photos-share stopped unexpectedly (code \(code)).")
        case .stopped: break
        }
    }

    func copyLink() {
        guard let url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
    }

    func openLink() {
        if let url, let u = URL(string: url) { NSWorkspace.shared.open(u) }
    }
}
