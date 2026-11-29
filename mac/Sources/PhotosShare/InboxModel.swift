import CoreLocation
import Foundation
import Photos

/// Adds photos sent from the iPhone app (they arrive in the sharing server's inbox folder) to
/// the library the iPhone tab is set to, as they arrive, and leaves a result the iPhone app
/// reads back. See src/photos_share/inbox.py for the folder layout.
@MainActor @Observable
final class InboxModel {
    static let shared = InboxModel()

    static let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Photos Share/Inbox", isDirectory: true)

    /// Photos added since the app started, and the latest problem, for the iPhone tab.
    private(set) var added = 0
    private(set) var working = false
    private(set) var lastProblem: String?

    private var started = false
    private var albums: [String: PHAssetCollection] = [:]

    struct Manifest: Decodable {
        struct Part: Decodable { let type: String; let file: String }
        let id: String
        let name: String?
        let date: Double?
        let lat: Double?
        let lon: Double?
        let favorite: Bool?
        let hidden: Bool?
        let albums: [String]?
        let parts: [Part]
    }

    func start() {
        guard !started else { return }
        started = true
        writeConfig(library: IPhoneModel.shared.library)
        Task {
            while true {
                await sweep()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    /// Tells the sharing server which library photos go into (what the iPhone tab is set to).
    func writeConfig(library: URL?) {
        try? FileManager.default.createDirectory(at: Self.root, withIntermediateDirectories: true)
        let value: Any = library?.path ?? NSNull()
        let json = try? JSONSerialization.data(withJSONObject: ["library": value])
        try? json?.write(to: Self.root.appendingPathComponent("config.json"), options: .atomic)
    }

    private func sweep() async {
        guard !working else { return }
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for folder in folders where folder.hasDirectoryPath {
            let manifestURL = folder.appendingPathComponent("manifest.json")
            let resultURL = folder.appendingPathComponent("result.json")
            if fm.fileExists(atPath: resultURL.path) {
                removeIfOld(folder)
                continue
            }
            guard let data = try? Data(contentsOf: manifestURL),
                  let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { continue }
            working = true
            let result = await add(manifest, in: folder)
            working = false
            if result["state"] as? String == "imported" { added += 1 } else { lastProblem = result["reason"] as? String }
            if let json = try? JSONSerialization.data(withJSONObject: result) {
                try? json.write(to: resultURL, options: .atomic)
            }
            // The library has its own copy now: keep only the small manifest and result.
            for file in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            where file.pathExtension != "json" {
                try? fm.removeItem(at: file)
            }
        }
    }

    /// Results are kept a week, so a phone that was away can still read them, then removed.
    private func removeIfOld(_ folder: URL) {
        let when = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if let when, when < Date().addingTimeInterval(-7 * 86400) { try? FileManager.default.removeItem(at: folder) }
    }

    private func add(_ m: Manifest, in folder: URL) async -> [String: Any] {
        let iphone = IPhoneModel.shared
        if iphone.isSystem {
            do {
                try await createWithPhotoKit(m, in: folder)
                return ["state": "imported", "library": iphone.libraryName, "edits_kept": true]
            } catch {
                return ["state": "failed", "reason": "Photos refused it: \(error.localizedDescription)"]
            }
        }
        // Another library: through Photos' import, which takes the original and Live video
        // (edits can't come along that way).
        let files = m.parts.filter { $0.type == "photo" || $0.type == "video" || $0.type == "pairedVideo" }
            .map { folder.appendingPathComponent($0.file).path }
        let entries = [["id": m.id, "files": files]]
        do {
            let list = folder.appendingPathComponent("import.json")
            try JSONSerialization.data(withJSONObject: entries).write(to: list)
            var args = ["--import-files", list.path, "--json"]
            if let lib = iphone.library { args = ["--library", lib.path] + args }
            let (_, out, err) = try await Tools.run("photos-iphone", args)
            let reply = (try? JSONSerialization.jsonObject(with: out)) as? [String: Any]
            if let error = reply?["error"] as? String { return ["state": "failed", "reason": error] }
            if (reply?["imported"] as? [String])?.contains(m.id) == true {
                return ["state": "imported", "library": iphone.libraryName,
                        "edits_kept": !m.parts.contains { $0.type == "adjustmentData" }]
            }
            let reason = ((reply?["failed"] as? [[String: Any]])?.first?["reason"] as? String)
                ?? err.split(separator: "\n").last.map(String.init) ?? "Photos didn’t import it."
            return ["state": "failed", "reason": reason]
        } catch {
            return ["state": "failed", "reason": error.localizedDescription]
        }
    }

    /// All parts at once, as the Import tool does: the edit recipe with the edited versions, so
    /// edits arrive still editable; then favourite, hidden, place, date and albums.
    private func createWithPhotoKit(_ m: Manifest, in folder: URL) async throws {
        guard await PHPhotoLibrary.requestAuthorization(for: .readWrite) == .authorized else {
            throw IPhoneModel.Failure("Photos Share isn’t allowed to add to the photo library (System Settings → Privacy & Security → Photos).")
        }
        let wanted = Set(m.albums ?? [])
        let collections = try await albumsNamed(wanted)
        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCreationRequest.forAsset()
            for (i, part) in m.parts.enumerated() {
                guard let type = Self.resourceType(part.type) else { continue }
                let o = PHAssetResourceCreationOptions()
                o.originalFilename = i == 0 ? (m.name ?? part.file) : part.file
                req.addResource(with: type, fileURL: folder.appendingPathComponent(part.file), options: o)
            }
            if let d = m.date { req.creationDate = Date(timeIntervalSince1970: d) }
            if let lat = m.lat, let lon = m.lon { req.location = CLLocation(latitude: lat, longitude: lon) }
            req.isFavorite = m.favorite ?? false
            req.isHidden = m.hidden ?? false
            if let ph = req.placeholderForCreatedAsset {
                for album in collections {
                    PHAssetCollectionChangeRequest(for: album)?.addAssets([ph] as NSArray)
                }
            }
        }
    }

    /// The albums with these names, made if missing (top level, like the Import tool).
    private func albumsNamed(_ names: Set<String>) async throws -> [PHAssetCollection] {
        let missing = names.filter { albums[$0] == nil }
        if !missing.isEmpty {
            let existing = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
            existing.enumerateObjects { c, _, _ in
                if let t = c.localizedTitle, missing.contains(t), self.albums[t] == nil { self.albums[t] = c }
            }
            var made: [String: String] = [:]
            let toMake = missing.filter { albums[$0] == nil }
            if !toMake.isEmpty {
                try await PHPhotoLibrary.shared().performChanges {
                    for title in toMake {
                        made[title] = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                            .placeholderForCreatedAssetCollection.localIdentifier
                    }
                }
                let fetched = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: Array(made.values), options: nil)
                fetched.enumerateObjects { c, _, _ in if let t = c.localizedTitle { self.albums[t] = c } }
            }
        }
        return names.compactMap { albums[$0] }
    }

    static func resourceType(_ name: String) -> PHAssetResourceType? {
        switch name {
        case "photo": .photo
        case "video": .video
        case "pairedVideo": .pairedVideo
        case "alternatePhoto": .alternatePhoto
        case "adjustmentData": .adjustmentData
        case "fullSizePhoto": .fullSizePhoto
        case "fullSizeVideo": .fullSizeVideo
        case "fullSizePairedVideo": .fullSizePairedVideo
        default: nil
        }
    }
}
