import AppKit
import Foundation
import Observation

/// One library in `photos-across --json`.
struct AcrossLibrary: Codable, Identifiable, Hashable {
    struct Share: Codable, Hashable { let name: String; let count: Int }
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
    let is_system: Bool
    var id: String { path }
}

/// One copy of a picture, in one of the libraries.
struct AcrossCopy: Codable, Hashable, Identifiable {
    let library: String
    let path: String
    let uuid: String
    let name: String?
    let date: String
    let edited: Bool
    let hidden: Bool
    let size: Int?
    /// Already in a "safe to delete" or "Duplicates to delete" album.
    let marked: Bool
    let thumb: String?
    var id: String { path + "/" + uuid }
}

/// A picture in more than one library: its copies, and the one suggested to keep.
struct AcrossGroup: Codable, Hashable {
    let copies: [AcrossCopy]
    let keep: [String]          // [library path, uuid]
    /// "fingerprint" (the same original file) or "filename, size and date".
    let how: String
    var suggested: AcrossCopy.ID { keep.joined(separator: "/") }
    /// The same original file, and no copy edited: every copy looks the same.
    var exact: Bool { how == "fingerprint" && !copies.contains(where: \.edited) }
    var kind: String {
        if how != "fingerprint" { return "Same name, size and date" }
        let edited = Set(copies.filter(\.edited).map(\.library)).sorted()
        return edited.isEmpty ? "Exact copies" : "Same original, edited in " + edited.joined(separator: ", ")
    }
}

struct AcrossReport: Codable {
    let libraries: [AcrossLibrary]
    let groups: [AcrossGroup]
    let distinct: Int
    let in_several: Int
    let total: Int
}

/// Duplicates across libraries: which photos several libraries share, which exist in only one,
/// and which libraries are wholly inside another; and keeping each shared picture in the
/// library you choose (photos-across checks every removal again first).
@MainActor @Observable
final class AcrossModel {
    static let shared = AcrossModel()
    enum State: Equatable { case idle, comparing, removing, ready, failed(String) }

    /// The libraries (or folders of libraries) to compare; kept between launches.
    private(set) var paths: [String] = UserDefaults.standard.stringArray(forKey: "acrossPaths") ?? [] {
        didSet { UserDefaults.standard.set(paths, forKey: "acrossPaths") }
    }
    private(set) var state: State = .idle
    private(set) var report: AcrossReport?
    var selected: AcrossLibrary.ID?
    /// The copy you chose to keep, by group (index in the report); the suggestion otherwise.
    var keeps: [Int: AcrossCopy.ID] = [:]
    /// Groups ticked for resolving.
    var chosen: Set<Int> = []
    /// The last result.
    var message: (ok: Bool, text: String)?

    func keep(_ g: Int) -> AcrossCopy.ID? {
        keeps[g] ?? report.map { $0.groups[g].suggested }
    }

    /// Choose the copy to keep (which also ticks the group).
    func choose(_ copy: AcrossCopy, in g: Int) {
        guard !copy.marked else { return }
        keeps[g] = copy.id
        chosen.insert(g)
    }

    /// Keep every picture in `library` that has a copy there (ticking those groups).
    func keepAll(in library: AcrossLibrary, among groups: [Int]) {
        guard let r = report else { return }
        for g in groups {
            let copies = r.groups[g].copies.filter { $0.path == library.path && !$0.marked }
            guard let c = copies.first(where: \.edited) ?? copies.first else { continue }
            keeps[g] = c.id
            chosen.insert(g)
        }
    }

    /// Copies that would be removed: every copy of a ticked group except the one kept.
    var removals: Int {
        guard let r = report else { return 0 }
        return chosen.reduce(0) { n, g in n + r.groups[g].copies.filter { $0.id != keep(g) }.count }
    }

    struct Progress: Equatable { var phase = ""; var done = 0; var total = 0; var library = ""; var index = 0; var count = 0 }
    private(set) var progress = Progress()
    private var process: Process?
    private var cancelling = false

    var isComparing: Bool { state == .comparing }
    var isBusy: Bool { state == .comparing || state == .removing }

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
        guard isBusy else { return }
        cancelling = true
        process?.terminate()
    }

    func compare() {
        guard !isBusy, libraryCount >= 2 else { return }
        state = .comparing
        Task {
            do {
                let data = try await run(paths + ["--json", "--progress"])
                let r = try JSONDecoder().decode(AcrossReport.self, from: data)
                report = r
                if selected == nil || !r.libraries.contains(where: { $0.id == self.selected }) {
                    selected = r.libraries.first?.id
                }
                keeps = [:]
                chosen = []
                state = .ready
            } catch is Cancelled {
                state = report == nil ? .idle : .ready
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    /// Removes every copy of the ticked pictures except the one kept. photos-across reads every
    /// library again and keeps any copy that no longer checks out; System Photo Library copies
    /// are deleted here (macOS asks; Recently Deleted for 30 days), other libraries' go in an
    /// album there to delete in Photos.
    func resolve() {
        guard !isBusy, let r = report, !chosen.isEmpty else { return }
        let decisions: [[String: Any]] = chosen.sorted().compactMap { g in
            guard let keepID = keep(g), let kept = r.groups[g].copies.first(where: { $0.id == keepID }) else { return nil }
            return ["keep": [kept.path, kept.uuid],
                    "remove": r.groups[g].copies.filter { $0.id != keepID }.map { [$0.path, $0.uuid] }]
        }
        state = .removing
        message = nil
        Task {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("photos-across-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: file) }
            do {
                try JSONSerialization.data(withJSONObject: decisions).write(to: file)
                let data = try await run(paths + ["--resolve", file.path, "--json", "--yes", "--progress"])
                let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
                var parts: [String] = []
                for (name, n) in (obj["marked"] as? [String: Int] ?? [:]).sorted(by: { $0.key < $1.key }) {
                    parts.append("\(n) put in the album “Also in other libraries – safe to delete” in “\(name)” (delete them there in Photos)")
                }
                if let delete = obj["delete"] as? [[String: Any]], !delete.isEmpty {
                    let items = delete.compactMap { d -> (uuid: String, date: String)? in
                        guard let u = d["uuid"] as? String, let t = d["date"] as? String else { return nil }
                        return (u, t)
                    }
                    try await PhotoKitDelete.delete(items)
                    parts.append("\(items.count) deleted from “\(obj["delete_library"] as? String ?? "")” (in Recently Deleted for 30 days)")
                }
                let skipped = (obj["skipped"] as? [[String: Any]])?.count ?? 0
                if skipped > 0 { parts.append("\(skipped) kept: they didn’t check out when the libraries were read again") }
                let problems = obj["problems"] as? [String] ?? []
                message = (problems.isEmpty, (parts.isEmpty ? "Nothing was removed." : parts.joined(separator: "; ") + ".")
                           + (problems.isEmpty ? "" : " " + problems.joined(separator: " ")))
            } catch {
                message = (false, error.localizedDescription)
            }
            state = report == nil ? .idle : .ready
            compare()       // show where things stand now
        }
    }

    private struct Cancelled: Error {}
    private struct Failure: LocalizedError { let errorDescription: String? }

    /// Runs photos-across, following its progress lines; returns its last other line.
    private func run(_ args: [String]) async throws -> Data {
        progress = .init()
        cancelling = false
        return try await withCheckedThrowingContinuation { cont in
            var result: Data?
            do {
                process = try Tools.stream("photos-across", args,
                    onLine: { [weak self] line in
                        guard let data = line.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
                        if obj["event"] as? String == "progress" {
                            self?.progress = Progress(phase: obj["phase"] as? String ?? "", done: obj["done"] as? Int ?? 0,
                                                      total: obj["total"] as? Int ?? 0, library: obj["library"] as? String ?? "",
                                                      index: obj["index"] as? Int ?? 0, count: obj["count"] as? Int ?? 0)
                        } else {
                            result = data
                        }
                    },
                    onExit: { [weak self] code, stderr in
                        self?.process = nil
                        if self?.cancelling == true { return cont.resume(throwing: Cancelled()) }
                        if let result, let obj = try? JSONSerialization.jsonObject(with: result) as? [String: Any],
                           let e = obj["error"] as? String {
                            return cont.resume(throwing: Failure(errorDescription: e))
                        }
                        guard code == 0, let result else {
                            return cont.resume(throwing: Failure(errorDescription:
                                stderr.split(separator: "\n").last.map(String.init) ?? "photos-across failed (code \(code))."))
                        }
                        cont.resume(returning: result)
                    })
            } catch {
                cont.resume(throwing: error)
            }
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
