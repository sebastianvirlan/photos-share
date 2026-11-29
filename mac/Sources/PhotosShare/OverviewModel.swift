import AppKit
import Foundation
import Observation

/// Where each library being merged is up to: how many of its photos are already in the
/// destination (verified the way Clean Up verifies them), how many lost their edit, how many
/// aren't imported yet. Kept between launches; each check is a Clean Up comparison.
@MainActor @Observable
final class OverviewModel {
    static let shared = OverviewModel()

    /// What the last check of one library found.
    struct Counts: Codable, Equatable {
        var total: Int
        var matched: Int
        var editLost: Int
        var review: Int
        var missing: Int
        var destName: String
    }

    struct Entry: Codable, Identifiable, Equatable {
        var path: String
        var checked: Date?
        var counts: Counts?
        var problem: String?
        var id: String { path }
        var url: URL { URL(fileURLWithPath: path) }
        var name: String { url.deletingPathExtension().lastPathComponent }
    }

    private struct Saved: Codable {
        var dest: String?
        var entries: [Entry]
    }

    var dest: URL? {
        didSet {
            guard dest != oldValue else { return }
            // Counts were against the old destination: they no longer say anything.
            for i in entries.indices { entries[i].checked = nil; entries[i].counts = nil; entries[i].problem = nil }
            save()
        }
    }
    private(set) var entries: [Entry] = []
    /// The library being checked now, and how far photos-dedupe is.
    private(set) var checking: String?
    private(set) var progress = CleanupModel.Progress()
    private var queue: [String] = []
    private var process: Process?
    private var stopped = false
    private var snapshot = false

    static let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Photos Share/overview.json")

    private init() {
        if let data = try? Data(contentsOf: Self.file),
           let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            entries = saved.entries
            dest = saved.dest.map { URL(fileURLWithPath: $0) }
        }
    }

    private func save() {
        guard !snapshot else { return }
        let saved = Saved(dest: dest?.path, entries: entries)
        try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(saved) { try? data.write(to: Self.file, options: .atomic) }
    }

    // MARK: - The list

    /// Adds libraries, or every library inside a chosen folder (e.g. the drive's Photolibraries).
    func add(_ urls: [URL]) {
        var found: [URL] = []
        for url in urls {
            if url.pathExtension == "photoslibrary" {
                found.append(url)
            } else if let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) {
                found += names.filter { $0.hasSuffix(".photoslibrary") }.sorted()
                    .map { url.appendingPathComponent($0) }
            }
        }
        let known = Set(entries.map(\.path))
        for url in found where !known.contains(url.path) && url.standardizedFileURL != dest?.standardizedFileURL {
            entries.append(Entry(path: url.path))
        }
        save()
    }

    func remove(_ entry: Entry) {
        guard checking != entry.path else { return }
        entries.removeAll { $0.path == entry.path }
        queue.removeAll { $0 == entry.path }
        save()
    }

    func isConnected(_ entry: Entry) -> Bool {
        FileManager.default.fileExists(atPath: entry.url.appendingPathComponent("database/Photos.sqlite").path)
    }

    var destConnected: Bool {
        dest.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("database/Photos.sqlite").path) } ?? false
    }

    /// Totals over the libraries checked so far.
    var totals: (photos: Int, inDest: Int, done: Int, checked: Int) {
        let counted = entries.compactMap(\.counts)
        return (counted.reduce(0) { $0 + $1.total }, counted.reduce(0) { $0 + $1.matched },
                counted.filter { $0.missing + $0.editLost + $0.review == 0 }.count, counted.count)
    }

    // MARK: - Checking

    var isChecking: Bool { checking != nil }

    func check(_ entry: Entry) {
        guard !queue.contains(entry.path), checking != entry.path else { return }
        queue.append(entry.path)
        runQueue()
    }

    /// Every connected library, one after another (each reads both libraries from disk).
    func checkAll() {
        for e in entries where isConnected(e) && !queue.contains(e.path) && checking != e.path {
            queue.append(e.path)
        }
        runQueue()
    }

    func isQueued(_ entry: Entry) -> Bool { queue.contains(entry.path) }

    /// Stops the check that's running and the ones waiting (nothing changes in any library).
    func stop() {
        queue.removeAll()
        stopped = true
        process?.terminate()
    }

    private func runQueue() {
        guard checking == nil, let dest, !queue.isEmpty else { return }
        let path = queue.removeFirst()
        guard let i = entries.firstIndex(where: { $0.path == path }) else { return runQueue() }
        guard isConnected(entries[i]) else {
            entries[i].problem = "Not found. Is its drive connected?"
            save()
            return runQueue()
        }
        checking = path
        stopped = false
        progress = .init()
        Task {
            do {
                // The task holds the model (the app-wide one) until the check ends anyway.
                let r = try await DedupeRun.report([path, dest.path, "--json"],
                                                   progress: { self.progress = $0 },
                                                   started: { self.process = $0 })
                record(r)
            } catch {
                if !stopped, let i = entries.firstIndex(where: { $0.path == path }) {
                    entries[i].problem = error.localizedDescription
                    save()
                }
            }
            process = nil
            checking = nil
            runQueue()
        }
    }

    /// Takes in a comparison (from here or from Clean Up) for a library on the list.
    func record(_ r: CleanupReport) {
        guard let dest, URL(fileURLWithPath: r.dest).standardizedFileURL == dest.standardizedFileURL,
              let i = entries.firstIndex(where: { URL(fileURLWithPath: $0.path).standardizedFileURL
                                                  == URL(fileURLWithPath: r.source).standardizedFileURL })
        else { return }
        entries[i].counts = Counts(total: r.total, matched: r.matched.count, editLost: r.edit_lost.count,
                                   review: r.needs_review.count, missing: r.missing.count, destName: r.dest_name)
        entries[i].checked = Date()
        entries[i].problem = nil
        save()
    }

    // MARK: - Going to the tools

    /// Import, with this library and the destination filled in (only what isn't there yet).
    func openImport(_ entry: Entry) {
        let importer = ImportModel.shared
        guard !importer.busy else { AppNavigation.shared.tool = .importer; return }
        importer.source = entry.url
        importer.dest = dest
        importer.onlyNew = true
        AppNavigation.shared.tool = .importer
        Task { await importer.load() }
    }

    /// Clean Up, with both libraries filled in. It compares again: acting on what's on screen
    /// there must never rest on an older check.
    func openCleanUp(_ entry: Entry) {
        let cleanup = CleanupModel.shared
        switch cleanup.state {
        case .acting, .comparing: AppNavigation.shared.tool = .cleanup; return
        default: break
        }
        cleanup.prepare(source: entry.url, dest: dest)
        AppNavigation.shared.tool = .cleanup
        Task { await cleanup.compare() }
    }

    /// For `--snapshot` renders only.
    func showForSnapshot(dest: URL, entries: [Entry]) {
        snapshot = true
        self.dest = dest
        self.entries = entries
    }
}
