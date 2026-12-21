import AppKit
import SwiftUI

@main
struct PhotosShareApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var share = ShareModel.shared
    @State private var cleanup = CleanupModel.shared
    @State private var importer = ImportModel.shared
    @State private var duplicates = DuplicatesModel.shared
    @State private var iphone = IPhoneModel.shared
    @State private var overview = OverviewModel.shared
    @State private var across = AcrossModel.shared

    init() {
        MainActor.assumeIsolated { Snapshot.runIfRequested() }
    }

    @State private var nav = AppNavigation.shared

    var body: some Scene {
        Window("Photos Share", id: "main") {
            MainView(nav: nav, share: share, importer: importer, iphone: iphone, overview: overview,
                     cleanup: cleanup, duplicates: duplicates, across: across)
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Link("Buy Me a Coffee on Ko-fi…", destination: URL(string: "https://ko-fi.com/sebastianvirlan")!)
            }
            CommandMenu("Tools") {
                ForEach(Array(Tool.allCases.enumerated()), id: \.element) { i, tool in
                    Button(tool.title) { nav.tool = tool }
                        .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
                }
            }
        }

        MenuBarExtra(isInserted: $share.showInMenuBar) {
            SharingMenu(share: share)
        } label: {
            Image(systemName: share.isRunning ? "photo.stack.fill" : "photo.stack")
        }
    }
}

/// The app's one window, reopened from outside SwiftUI (the Dock icon): SwiftUI's own action
/// for it is kept from when the window first appeared.
@MainActor
enum MainWindow {
    static var open: OpenWindowAction?

    static func show() {
        if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) {
            window.makeKeyAndOrderFront(nil)
        } else {
            open?(id: "main")
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Work that stops if the app quits.
    static var workRunning: Bool {
        let busy: Bool
        switch CleanupModel.shared.state {
        case .comparing, .acting: busy = true
        default: busy = false
        }
        let dup = DuplicatesModel.shared.state
        return ShareModel.shared.isActive || ImportModel.shared.busy || busy
            || dup == .scanning || dup == .working || AcrossModel.shared.isBusy
            || OverviewModel.shared.isChecking || IPhoneModel.shared.activity != nil
            || InboxModel.shared.working
    }
}

/// Sharing in the menu bar: whether it's on, its link, and starting or stopping it.
struct SharingMenu: View {
    let share: ShareModel

    var body: some View {
        switch share.state {
        case .running(let url):
            Text("Sharing")
            Text(url)
            Button("Copy Link") { share.copyLink() }
            Button("Open in Browser") { share.openLink() }
        case .starting: Text("Starting…")
        case .failed(let message): Text(message)
        case .stopped: Text("Not sharing")
        }
        Divider()
        if share.isActive {
            Button("Stop Sharing") { share.stop() }
        } else {
            Button("Start Sharing") { share.start() }
                .disabled(share.paths.isEmpty || (share.needsPassword && !share.hasPassword))
        }
        Divider()
        Button("Open Photos Share…") { MainWindow.show() }
        Button("Quit Photos Share") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let dir = ProcessInfo.processInfo.environment["PS_WINDOW_SNAPSHOT"] {
            Task { @MainActor in await WindowSnapshot.run(into: dir) }
        } else {
            // Photos sent from the iPhone app go into the library as they arrive.
            Task { @MainActor in
                InboxModel.shared.start()
                ShareModel.shared.startWhenReady()
            }
        }
    }

    /// Closing the window quits, unless something is running (sharing, which is also what lets
    /// the iPhone app send photos, or an import, check or clean-up): then the app stays, and
    /// the Dock icon or opening the app again brings the window back.
    @MainActor
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !MainWindow.workRunning
    }

    /// Clicking the Dock icon, or opening the app again, with no window showing.
    @MainActor
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { MainWindow.show() }
        return true
    }

    /// Quitting stops whatever is running: say what, and let you change your mind.
    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        var running: [String] = []
        if ImportModel.shared.isImporting { running.append("an import (photos already created stay; the rest can be finished later)") }
        if !ImportModel.shared.queued.isEmpty { running.append("the \(ImportModel.shared.queued.count) queued photos (they won’t be imported)") }
        if case .acting = CleanupModel.shared.state { running.append("a clean-up") }
        if DuplicatesModel.shared.state == .working { running.append("merging duplicates") }
        if ShareModel.shared.isActive { running.append("sharing (the link stops working)") }
        guard !running.isEmpty else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Quit Photos Share?"
        alert.informativeText = "This stops " + running.joined(separator: ", and ") + "."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        ShareModel.shared.stopAndWait()  // never leave a public link or keep-awake behind
    }
}


/// Debug: `PS_WINDOW_SNAPSHOT=dir PhotosShare` saves the real window for each tool, then quits
/// (ImageRenderer can't draw the sidebar or AppKit controls; the window itself can).
@MainActor
enum WindowSnapshot {
    static func run(into dir: String) async {
        try? await Task.sleep(for: .seconds(2))
        if let thumbs = ProcessInfo.processInfo.environment["PS_WINDOW_THUMBS"] {
            return await ReadmeSnapshot.run(into: dir, thumbs: thumbs)
        }
        // Clean Up with sample results, so its action bar shows (nothing is saved).
        CleanupModel.shared.showForSnapshot(Snapshot.sample,
                                            source: URL(fileURLWithPath: "/Volumes/HDD/iPhone 13 Backup.photoslibrary"),
                                            dest: URL(fileURLWithPath: "/Volumes/HDD/Trips.photoslibrary"))
        // Import with sample photos and an import running, to show the importing tiles.
        var plan = Snapshot.importSample
        plan.dest_is_system = true
        ImportModel.shared.showForSnapshot(plan, source: URL(fileURLWithPath: "/Volumes/HDD/iPhone 13 Backup.photoslibrary"),
                                           dest: URL(fileURLWithPath: "/Volumes/HDD/Trips.photoslibrary"))
        ImportModel.shared.showProgressForSnapshot(done: 3, total: 8)
        ImportModel.shared.showQueueForSnapshot(5)
        // Overview with sample libraries (empty stand-ins in a temporary folder, so they count
        // as connected; nothing is saved).
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ps-overview-sample")
        func lib(_ name: String) -> String {
            let url = tmp.appendingPathComponent("\(name).photoslibrary")
            try? FileManager.default.createDirectory(at: url.appendingPathComponent("database"), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.appendingPathComponent("database/Photos.sqlite").path, contents: Data())
            return url.path
        }
        let dest = "Main Library"
        let day: TimeInterval = 86400
        OverviewModel.shared.showForSnapshot(dest: URL(fileURLWithPath: lib(dest)), entries: [
            .init(path: lib("iPhone 13 Backup"), checked: Date().addingTimeInterval(-2 * day),
                  counts: .init(total: 11_873, matched: 11_873, editLost: 0, review: 0, missing: 0, destName: dest)),
            .init(path: lib("Trips"), checked: Date().addingTimeInterval(-3600),
                  counts: .init(total: 4_210, matched: 3_002, editLost: 12, review: 3, missing: 1_193, destName: dest)),
            .init(path: lib("Wedding"), checked: Date().addingTimeInterval(-600),
                  counts: .init(total: 2_480, matched: 2_461, editLost: 19, review: 0, missing: 0, destName: dest)),
            .init(path: lib("Old Mac"), checked: nil, counts: nil),
            .init(path: "/Volumes/Archive/Scans.photoslibrary", checked: nil, counts: nil),
        ])
        // Across Libraries with a sample comparison.
        func share(_ n: String, _ c: Int) -> AcrossLibrary.Share { .init(name: n, count: c) }
        func across(_ name: String, total: Int, unique: Int, edited: Int, copies: Int, with: [AcrossLibrary.Share],
                    inside: [String]) -> AcrossLibrary {
            .init(name: name, path: "/Volumes/Drive/Photolibraries/\(name).photoslibrary", total: total,
                  pictures: total - copies, within_copies: copies, unique: unique, shared: total - copies - unique,
                  edited_here: edited, shared_with: with, contained_in: inside, is_system: name == "Main Library",
                  pending: name == "Wedding" ? 12 : 0)
        }
        AcrossModel.shared.showForSnapshot(AcrossReport(libraries: [
            across("Main Library", total: 48_210, unique: 30_114, edited: 0, copies: 212,
                   with: [share("iPhone 13 Backup", 11_640), share("Trips", 3_002), share("Wedding", 2_461)], inside: []),
            across("iPhone 13 Backup", total: 11_873, unique: 0, edited: 0, copies: 233,
                   with: [share("Main Library", 11_640), share("Trips", 2_100)], inside: ["Main Library"]),
            across("Trips", total: 4_210, unique: 1_193, edited: 12, copies: 0,
                   with: [share("Main Library", 3_002), share("iPhone 13 Backup", 2_100)], inside: []),
            across("Wedding", total: 2_480, unique: 0, edited: 19, copies: 0,
                   with: [share("Main Library", 2_461)], inside: []),
        ], groups: {
            func copy(_ lib: String, _ n: Int, edited: Bool = false, marked: Bool = false) -> AcrossCopy {
                .init(library: lib, path: "/Volumes/Drive/Photolibraries/\(lib).photoslibrary", uuid: "\(lib)-\(n)",
                      name: "img_\(4000 + n).heic", date: "2024-06-0\(n % 9 + 1)T10:2\(n % 6):00", edited: edited,
                      hidden: false, size: 2_400_000, marked: marked, thumb: nil)
            }
            func group(_ copies: [AcrossCopy]) -> AcrossGroup {
                let keep = copies.first(where: { $0.edited && !$0.marked }) ?? copies.first { !$0.marked }!
                return .init(copies: copies, keep: [keep.path, keep.uuid], how: "fingerprint")
            }
            return [group([copy("Main Library", 1), copy("iPhone 13 Backup", 1), copy("Trips", 1)]),
                    group([copy("Main Library", 2), copy("Wedding", 2, edited: true)]),
                    group([copy("1st June 2024", 3), copy("iPhone 13 Backup", 3)])]
        }(), distinct: 50_012, in_several: 14_800, total: 66_773, pending: 12))

        // Only the tools asked for; the iPhone tab never (it shows a real phone's photos).
        let only = ProcessInfo.processInfo.environment["PS_WINDOW_TOOLS"]?.split(separator: ",").map(String.init)
        for tool in Tool.allCases where tool != .iphone && (only?.contains(tool.rawValue) ?? true) {
            AppNavigation.shared.tool = tool
            try? await Task.sleep(for: .seconds(1))
            guard let window = NSApp.windows.first(where: { $0.isVisible }) else { continue }
            if let h = ProcessInfo.processInfo.environment["PS_WINDOW_HEIGHT"].flatMap(Double.init) {
                window.setContentSize(NSSize(width: window.contentLayoutRect.width, height: h))
                try? await Task.sleep(for: .milliseconds(500))
            }
            // The real window as on screen (needs Screen Recording permission for the caller).
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", "\(dir)/window-\(tool.rawValue).png"]
            try? p.run()
            p.waitUntilExit()
        }
        exit(0)   // not terminate(): the sample import would ask "Quit Photos Share?"
    }
}
