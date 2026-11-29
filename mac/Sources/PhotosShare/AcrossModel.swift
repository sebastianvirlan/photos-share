import AppKit
import Foundation
import Observation

/// One library in `photos-across --json`.
struct AcrossLibrary: Codable, Identifiable, Hashable {
    struct Share: Codable, Hashable { let name: String; let count: Int }
    struct Sample: Codable, Hashable, Identifiable {
        let uuid: String
        let name: String?
        let date: String
        let edited: Bool
        let thumb: String?
        var id: String { uuid }
    }
    let name: String
    let path: String
    let total: Int
    let pictures: Int
    let within_copies: Int
    let unique: Int
    let shared: Int
    let edited_here: Int
    let shared_with: [Share]
    let contained_in: [String]
    let sample: [Sample]
    var id: String { path }
}

struct AcrossReport: Codable {
    let libraries: [AcrossLibrary]
    let distinct: Int
    let in_several: Int
    let total: Int
}

/// Duplicates across libraries: which photos several libraries share, which exist in only one,
/// and which libraries are wholly inside another. Reads only; changes nothing.
@MainActor @Observable
final class AcrossModel {
    static let shared = AcrossModel()
    enum State: Equatable { case idle, comparing, ready, failed(String) }

    /// The libraries (or folders of libraries) to compare; kept between launches.
    private(set) var paths: [String] = UserDefaults.standard.stringArray(forKey: "acrossPaths") ?? [] {
        didSet { UserDefaults.standard.set(paths, forKey: "acrossPaths") }
    }
    private(set) var state: State = .idle
    private(set) var report: AcrossReport?
    var selected: AcrossLibrary.ID?

    struct Progress: Equatable { var phase = ""; var done = 0; var total = 0; var library = ""; var index = 0; var count = 0 }
    private(set) var progress = Progress()
    private var process: Process?
    private var cancelling = false

    var isComparing: Bool { state == .comparing }

    /// Libraries named directly, plus those inside chosen folders.
    var libraryCount: Int {
        paths.reduce(0) { n, p in
            if p.hasSuffix(".photoslibrary") { return n + 1 }
            let names = (try? FileManager.default.contentsOfDirectory(atPath: p)) ?? []
            return n + names.filter { $0.hasSuffix(".photoslibrary") }.count
        }
    }

    func add(_ urls: [URL]) {
        for u in urls where !paths.contains(u.path) { paths.append(u.path) }
    }

    func remove(_ path: String) { paths.removeAll { $0 == path } }

    func cancel() {
        guard isComparing else { return }
        cancelling = true
        process?.terminate()
    }

    func compare() {
        guard !isComparing, libraryCount >= 2 else { return }
        state = .comparing
        progress = .init()
        cancelling = false
        var result: Data?
        do {
            process = try Tools.stream("photos-across", paths + ["--json", "--progress"],
                onLine: { [weak self] line in
                    guard let self, let data = line.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
                    if obj["event"] as? String == "progress" {
                        progress = Progress(phase: obj["phase"] as? String ?? "", done: obj["done"] as? Int ?? 0,
                                            total: obj["total"] as? Int ?? 0, library: obj["library"] as? String ?? "",
                                            index: obj["index"] as? Int ?? 0, count: obj["count"] as? Int ?? 0)
                    } else {
                        result = data
                    }
                },
                onExit: { [weak self] code, stderr in
                    guard let self else { return }
                    process = nil
                    if cancelling { state = report == nil ? .idle : .ready; return }
                    if let result, let obj = try? JSONSerialization.jsonObject(with: result) as? [String: Any],
                       let e = obj["error"] as? String {
                        state = .failed(e); return
                    }
                    guard code == 0, let result, let r = try? JSONDecoder().decode(AcrossReport.self, from: result) else {
                        state = .failed(stderr.split(separator: "\n").last.map(String.init)
                                        ?? "photos-across failed (code \(code)).")
                        return
                    }
                    report = r
                    if selected == nil || !r.libraries.contains(where: { $0.id == self.selected }) {
                        selected = r.libraries.first?.id
                    }
                    state = .ready
                })
        } catch {
            state = .failed("Couldn’t run photos-across: \(error.localizedDescription)")
        }
    }

    // MARK: - Acting on what was found (each opens the tool that does it, filled in)

    /// Import, from this library into another, showing only what that one doesn't have yet.
    /// Hidden photos are included: they count here too.
    func openImport(from lib: AcrossLibrary, into dest: AcrossLibrary) {
        let importer = ImportModel.shared
        AppNavigation.shared.tool = .importer
        guard !importer.busy else { return }
        importer.source = URL(fileURLWithPath: lib.path)
        importer.dest = URL(fileURLWithPath: dest.path)
        importer.onlyNew = true
        importer.includeHidden = true
        Task { await importer.load() }
    }

    /// Clean Up, this library against one that holds it: it compares again (checking every
    /// file) before offering to remove anything.
    func openCleanUp(_ lib: AcrossLibrary, against dest: AcrossLibrary) {
        let cleanup = CleanupModel.shared
        AppNavigation.shared.tool = .cleanup
        switch cleanup.state {
        case .acting, .comparing: return
        default: break
        }
        cleanup.prepare(source: URL(fileURLWithPath: lib.path), dest: URL(fileURLWithPath: dest.path))
        Task { await cleanup.compare() }
    }

    /// Find Duplicates on this library, for the copies inside it.
    func openDuplicates(_ lib: AcrossLibrary) {
        let duplicates = DuplicatesModel.shared
        AppNavigation.shared.tool = .duplicates
        guard duplicates.state != .scanning, duplicates.state != .working else { return }
        duplicates.library = URL(fileURLWithPath: lib.path)
        duplicates.includeHidden = true
        duplicates.scan()
    }

    /// For `--snapshot` renders only.
    func showForSnapshot(_ r: AcrossReport) {
        report = r
        selected = r.libraries.first?.id
        state = .ready
    }
}
