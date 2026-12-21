import AppKit
import Foundation

/// Developer aid for the README's screenshots: `PS_WINDOW_SNAPSHOT=<folder>
/// PS_WINDOW_THUMBS=<folder of JPEGs>` captures the real window for Sharing, Import, Clean Up
/// and Find Duplicates, with sample results that use those JPEGs as their photos and generic
/// library names. Nothing is imported, compared or deleted. Like WindowSnapshot it needs
/// Screen Recording permission for the caller. Run the bare `swift build` binary, not the app:
/// its settings go to the "PhotosShare" defaults domain, apart from the app's, and
/// `defaults delete PhotosShare` clears them afterwards.
@MainActor
enum ReadmeSnapshot {
    static func run(into dir: String, thumbs: String) async {
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: thumbs)) ?? [])
            .filter { $0.lowercased().hasSuffix(".jpg") }.sorted()
            .map { (thumbs as NSString).appendingPathComponent($0) }
        guard !files.isEmpty else { print("no JPEGs in \(thumbs)"); exit(1) }
        func photo(_ n: Int) -> String { files[n % files.count] }
        let drive = "/Volumes/MyDrive/Photolibraries"
        let source = URL(fileURLWithPath: "\(drive)/Old MacBook.photoslibrary")
        let dest = URL(fileURLWithPath: "\(drive)/Family.photoslibrary")

        ShareModel.shared.paths = [drive]

        let items = (0..<48).map { n in
            ImportItem(uuid: "I\(n)", name: "IMG_\(2000 + n).HEIC",
                       date: "20\(19 + n % 6)-0\(n % 9 + 1)-1\(n % 9)T10:00:00+01:00",
                       thumb: photo(n), movie: n % 11 == 5, live: n % 4 == 0, favorite: n % 6 == 0,
                       edited: n % 7 == 3, hidden: false, albums: n % 5 == 0 ? ["Holidays"] : [],
                       in_dest: n % 3 == 0)
        }
        var plan = ImportPlan(source: source.path, dest: dest.path, source_name: "Old MacBook",
                              dest_name: "Family", albums: ["Holidays", "Garden"], items: items)
        plan.dest_is_system = true
        ImportModel.shared.showForSnapshot(plan, source: source, dest: dest)

        func row(_ n: Int, reason: String? = nil, inDest: Bool = true) -> CleanupRow {
            CleanupRow(uuid: "U\(n)", name: "IMG_\(3000 + n).HEIC", date: "2023-0\(n % 9 + 1)-1\(n % 9)T10:00:00+01:00",
                       edited: n % 9 == 4, thumb: photo(n + 7), dest: inDest ? "D\(n)" : nil,
                       how: inDest ? "fingerprint" : nil, dest_thumb: inDest ? photo(n + 7) : nil, reason: reason)
        }
        CleanupModel.shared.showForSnapshot(CleanupReport(
            source: source.path, dest: dest.path, source_name: "Old MacBook", dest_name: "Family", total: 60,
            all_verified: false, source_is_system: false, dest_is_system: true,
            matched: (1...44).map { row($0) }, edit_lost: (45...47).map { row($0) },
            missing: (48...58).map { row($0, inDest: false) },
            needs_review: (59...60).map { row($0, reason: "The original file is missing from the destination library.") },
            outcome: nil), source: source, dest: dest)

        func copy(_ u: String, _ n: Int, name: String, w: Int = 4032, h: Int = 3024, size: Int = 2_400_000,
                  fav: Bool = false, albums: [String] = [], dist: Int = 0) -> DupCopy {
            DupCopy(uuid: u, name: name, date: "2024-07-20T14:03:00", added: "2024-07-21T09:00:00", thumb: photo(n),
                    original: nil, width: w, height: h, size: size, movie: false, live: false, edited: false,
                    favorite: fav, hidden: false, albums: albums, keywords: [], title: nil, description: nil,
                    has_location: true, distance: dist)
        }
        DuplicatesModel.shared.showForSnapshot([
            DupGroup(kind: "exact", keep: "a1", copies: [copy("a1", 20, name: "IMG_3621.HEIC", fav: true, albums: ["Holidays"]),
                                                          copy("a2", 20, name: "IMG_3621.HEIC")]),
            DupGroup(kind: "exact", keep: "b1", copies: [copy("b1", 31, name: "IMG_4410.HEIC"), copy("b2", 31, name: "IMG_4410.HEIC"),
                                                          copy("b3", 31, name: "IMG_4410 (1).HEIC")]),
            DupGroup(kind: "near", keep: "n1", copies: [copy("n1", 44, name: "IMG_5120.HEIC"),
                                                         copy("n2", 44, name: "IMG-20240720-WA0003.jpg", w: 1600, h: 1200,
                                                              size: 310_000, dist: 3)]),
            DupGroup(kind: "near", keep: "m1", copies: [copy("m1", 52, name: "IMG_6034.HEIC", albums: ["Garden"]),
                                                         copy("m2", 52, name: "IMG_6034 2.jpg", w: 2048, h: 1536,
                                                              size: 640_000, dist: 2)]),
        ], library: dest, system: true)

        for tool in [Tool.share, .importer, .cleanup, .duplicates] {
            AppNavigation.shared.tool = tool
            try? await Task.sleep(for: .seconds(2.5))    // thumbnails load
            guard let window = NSApp.windows.first(where: { $0.isVisible }) else { continue }
            window.setContentSize(NSSize(width: 1180, height: 740))
            try? await Task.sleep(for: .milliseconds(800))
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", "\(dir)/mac-\(tool.rawValue).png"]
            try? p.run()
            p.waitUntilExit()
        }
        exit(0)   // not terminate(): sample state would ask "Quit Photos Share?"
    }
}
