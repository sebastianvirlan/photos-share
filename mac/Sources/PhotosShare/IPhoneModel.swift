import AppKit
import ImageCaptureCore
import Photos

/// One photo or video on the iPhone, as Photos would show it: a Live Photo's picture and video
/// together, and an edited copy (IMG_E…) with its original.
struct PhoneItem: Identifiable {
    let id: String
    let primary: ICCameraFile
    let pairedVideo: ICCameraFile?
    /// Edited copies the iPhone made (IMG_E…). Their edits aren't imported, so an item with one
    /// is never deleted from the iPhone.
    let edits: [ICCameraFile]

    var name: String { primary.name ?? "" }
    var size: Int64 { primary.fileSize }
    var date: Date? { primary.exifCreationDate ?? primary.fileCreationDate }
    var isVideo: Bool { PhoneItem.videoTypes.contains(ext(primary)) }
    var isLive: Bool { pairedVideo != nil }
    var isEdited: Bool { !edits.isEmpty }
    var files: [ICCameraFile] { [primary] + (pairedVideo.map { [$0] } ?? []) + edits }

    static let imageTypes: Set<String> = ["heic", "heif", "jpg", "jpeg", "png", "dng", "tif", "tiff", "gif"]
    static let videoTypes: Set<String> = ["mov", "mp4", "m4v"]
}

private func ext(_ f: ICCameraFile) -> String { ((f.name ?? "") as NSString).pathExtension.lowercased() }

/// The iPhone tab: photos on an iPhone connected by USB, which of them the System Photo Library
/// already has, importing the rest, and deleting from the iPhone what's safely in the library.
@MainActor @Observable
final class IPhoneModel: NSObject {
    static let shared = IPhoneModel()

    enum State: Equatable {
        case noDevice
        case restricted(String)      // locked, or "Trust This Computer?" not answered yet
        case loading(String, Int)    // device name, catalogue % read
        case ready
        case failed(String)
    }

    private(set) var state: State = .noDevice
    private(set) var deviceName = ""
    private(set) var items: [PhoneItem] = []
    private(set) var thumbnails: [String: NSImage] = [:]
    /// Items the library has, by name + exact size + date within a day (photos-iphone).
    private(set) var inLibrary: Set<String> = []
    private(set) var libraryChecked = false
    private(set) var libraryProblem: String?

    /// The library to check against and import into; nil = the System Photo Library.
    private(set) var library: URL? = UserDefaults.standard.string(forKey: "iphoneLibrary").map {
        URL(fileURLWithPath: $0)
    }
    /// Whether that library is the System Photo Library (photos-iphone says, so choosing the
    /// System library's file counts too). Only then can photos be added directly (PhotoKit).
    private(set) var isSystem = true
    private(set) var libraryPath: String?

    var libraryName: String {
        let path = library?.path ?? libraryPath
        return path.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } ?? "System Photo Library"
    }

    private var libraryArgs: [String] { library.map { ["--library", $0.path] } ?? [] }

    func setLibrary(_ url: URL?) {
        guard !busy else { return }
        library = url
        UserDefaults.standard.set(url?.path, forKey: "iphoneLibrary")
        InboxModel.shared.writeConfig(library: url)     // photos sent from the iPhone app go there too
        inLibrary = []
        selection = []
        libraryChecked = false
        isSystem = url == nil
        libraryPath = nil
        report = nil
        if state == .ready { Task { await checkLibrary() } }
    }
    var selection: Set<String> = []
    var deleteAfterImport = false

    /// What's happening now, for the bottom bar; nil when idle.
    private(set) var activity: String?
    /// The last import's or delete's outcome.
    private(set) var report: String?
    var busy: Bool { activity != nil }

    private let browser = ICDeviceBrowser()
    private var camera: ICCameraDevice?
    private var started = false
    private var requested: Set<String> = []

    /// Starts looking for an iPhone (when the tab is first shown, not at app launch).
    func start() {
        guard !started else { return }
        started = true
        browser.delegate = self
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(
            rawValue: ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue)!
        browser.start()
    }

    var canDelete: Bool {
        guard let camera else { return false }
        return camera.capabilities.contains(ICDeviceCapability.cameraDeviceCanDeleteOneFile.rawValue) && !camera.isLocked
    }

    func thumbnail(for item: PhoneItem) {
        guard thumbnails[item.id] == nil, !requested.contains(item.id) else { return }
        requested.insert(item.id)
        let options = [ICCameraItemThumbnailOption(rawValue: kCGImageSourceThumbnailMaxPixelSize as String): 320]
        item.primary.requestThumbnailData(options: options) { [weak self] data, _ in
            guard let data, let image = NSImage(data: data) else { return }
            Task { @MainActor in self?.thumbnails[item.id] = image }
        }
    }

    // MARK: - Preview

    /// Copies kept for previewing (removed when the iPhone is unplugged).
    private var previewCopies: [String: URL] = [:]
    private let previewDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("iPhone previews \(ProcessInfo.processInfo.processIdentifier)")

    /// The item's file copied off the iPhone (once), to show it full size or play it.
    func previewFile(_ item: PhoneItem) async -> URL? {
        if let url = previewCopies[item.id], FileManager.default.fileExists(atPath: url.path) { return url }
        let dir = previewDir.appendingPathComponent(item.id.replacingOccurrences(of: "/", with: "_"))
        guard let url = try? await download(item.primary, into: dir) else { return nil }
        previewCopies[item.id] = url
        return url
    }

    // MARK: - Import

    func importSelected() {
        let chosen = items.filter { selection.contains($0.id) && !inLibrary.contains($0.id) }
        guard !chosen.isEmpty, !busy else { return }
        let deleting = deleteAfterImport && canDelete
        if !isSystem {
            importThroughPhotos(chosen, deleting: deleting)
            return
        }
        Task {
            report = nil
            guard await PHPhotoLibrary.requestAuthorization(for: .readWrite) == .authorized else {
                report = "Photos Share isn’t allowed to add to your photo library. Allow it in System Settings → Privacy & Security → Photos."
                return
            }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iPhone import \(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }
            var imported: [PhoneItem] = [], failed: [String] = []
            for (n, item) in chosen.enumerated() {
                activity = "Importing \(n + 1) of \(chosen.count)…"
                do {
                    let photo = try await download(item.primary, into: dir)
                    let video = try await item.pairedVideo.asyncMap { try await self.download($0, into: dir) }
                    let id = try await create(item, photo: photo, video: video)
                    // Confirmed in the library: Photos returned the photo it made from these files.
                    if PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).count == 1 {
                        imported.append(item)
                        inLibrary.insert(item.id)
                        selection.remove(item.id)
                    } else {
                        failed.append(item.name)
                    }
                } catch {
                    failed.append("\(item.name): \(error.localizedDescription)")
                }
            }
            var lines = ["Imported \(imported.count) of \(chosen.count)."]
            if deleting {
                let removable = imported.filter { !$0.isEdited }
                let deleted = await delete(removable)
                lines.append("Deleted \(deleted) from the iPhone.")
                let kept = imported.count - removable.count
                if kept > 0 { lines.append("\(kept) edited on the iPhone stay there (their edits weren’t imported).") }
            }
            if !failed.isEmpty { lines.append("Not imported: " + failed.prefix(5).joined(separator: "; ") + (failed.count > 5 ? "…" : "")) }
            activity = nil
            report = lines.joined(separator: " ")
        }
    }

    /// Into a library that isn't the System Photo Library: PhotoKit can't add to it, so the
    /// files go to photos-iphone, which has Photos switch to that library and import them.
    private func importThroughPhotos(_ chosen: [PhoneItem], deleting: Bool) {
        Task {
            report = nil
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iPhone import \(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }
            struct Entry: Encodable { let id: String; let files: [String] }
            var entries: [Entry] = [], copied: [String: URL] = [:], failed: [String] = []
            for (n, item) in chosen.enumerated() {
                activity = "Copying \(n + 1) of \(chosen.count) off the iPhone…"
                do {
                    // Each photo in its own folder: two iPhone folders can both have IMG_0001.
                    let folder = dir.appendingPathComponent(item.id.replacingOccurrences(of: "/", with: "_"))
                    let photo = try await download(item.primary, into: folder)
                    let video = try await item.pairedVideo.asyncMap { try await self.download($0, into: folder) }
                    entries.append(Entry(id: item.id, files: [photo.path] + (video.map { [$0.path] } ?? [])))
                    copied[item.id] = photo
                } catch {
                    failed.append("\(item.name): \(error.localizedDescription)")
                }
            }
            activity = "Photos is importing \(entries.count) into “\(libraryName)”…"
            var imported: [String] = []
            do {
                let manifest = dir.appendingPathComponent("import.json")
                try JSONEncoder().encode(entries).write(to: manifest)
                let (_, out, err) = try await Tools.run("photos-iphone", libraryArgs + ["--import-files", manifest.path, "--json"])
                struct Reply: Decodable {
                    struct Failed: Decodable { let id: String; let reason: String }
                    let imported: [String]?; let failed: [Failed]?; let error: String?
                }
                guard let reply = try? JSONDecoder().decode(Reply.self, from: out) else {
                    throw Failure(err.split(separator: "\n").last.map(String.init) ?? "the import failed.")
                }
                if let e = reply.error { throw Failure(e) }
                imported = reply.imported ?? []
                let names = Dictionary(uniqueKeysWithValues: chosen.map { ($0.id, $0.name) })
                failed += (reply.failed ?? []).map { "\(names[$0.id] ?? $0.id): \($0.reason)" }
            } catch {
                activity = nil
                report = "Not imported: \(error.localizedDescription)"
                return
            }
            inLibrary.formUnion(imported)
            selection.subtract(imported)
            var lines = ["Imported \(imported.count) of \(chosen.count) into “\(libraryName)”."]
            if deleting {
                // Deleted only once the library is checked to have each one exactly.
                let removable = chosen.filter { imported.contains($0.id) && !$0.isEdited }
                activity = "Checking them against “\(libraryName)”…"
                let confirmed = (try? await verify(removable.compactMap { copied[$0.id] })) ?? []
                let sure = removable.filter { copied[$0.id].map { confirmed.contains($0.path) } ?? false }
                let deleted = await delete(sure)
                lines.append("Deleted \(deleted) from the iPhone.")
                if removable.count > sure.count { lines.append("\(removable.count - sure.count) kept: not confirmed in the library.") }
            }
            if !failed.isEmpty { lines.append("Not imported: " + failed.prefix(5).joined(separator: "; ") + (failed.count > 5 ? "…" : "")) }
            activity = nil
            report = lines.joined(separator: " ")
        }
    }

    private func download(_ file: ICCameraFile, into dir: URL) async throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try await withCheckedThrowingContinuation { cont in
            file.requestDownload(options: [.downloadsDirectoryURL: dir, .overwrite: true]) { name, error in
                if let name { cont.resume(returning: dir.appendingPathComponent(name)) }
                else { cont.resume(throwing: error ?? Failure("The iPhone didn’t send \(file.name ?? "the file").")) }
            }
        }
    }

    private func create(_ item: PhoneItem, photo: URL, video: URL?) async throws -> String {
        var id: String?
        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCreationRequest.forAsset()
            let o = PHAssetResourceCreationOptions()
            o.originalFilename = item.name
            req.addResource(with: item.isVideo ? .video : .photo, fileURL: photo, options: o)
            if let video, let paired = item.pairedVideo {
                let v = PHAssetResourceCreationOptions()
                v.originalFilename = paired.name
                req.addResource(with: .pairedVideo, fileURL: video, options: v)
            }
            if let date = item.date { req.creationDate = date }
            id = req.placeholderForCreatedAsset?.localIdentifier
        }
        guard let id else { throw Failure("Photos didn’t return the new photo.") }
        return id
    }

    // MARK: - Deleting what the library already has

    /// Items marked as in the library that can be deleted (not edited on the iPhone).
    var removableInLibrary: [PhoneItem] { items.filter { inLibrary.contains($0.id) && !$0.isEdited } }

    /// Copies each item off the iPhone, has photos-iphone confirm it's in the library (Photos'
    /// own fingerprint; name and exact size for videos), and deletes only the confirmed ones.
    func removeAlreadyImported() {
        let candidates = removableInLibrary
        guard !candidates.isEmpty, !busy, canDelete else { return }
        Task {
            report = nil
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iPhone check \(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }
            var pathOf: [String: URL] = [:]
            for (n, item) in candidates.enumerated() {
                activity = "Copying \(n + 1) of \(candidates.count) to check them…"
                if let url = try? await download(item.primary, into: dir.appendingPathComponent(item.id.replacingOccurrences(of: "/", with: "_"))) {
                    pathOf[item.id] = url
                }
            }
            activity = "Checking them against the library…"
            let confirmed: Set<String>
            do {
                confirmed = try await verify(Array(pathOf.values))
            } catch {
                activity = nil
                report = "Nothing deleted: \(error.localizedDescription)"
                return
            }
            let sure = candidates.filter { pathOf[$0.id].map { confirmed.contains($0.path) } ?? false }
            let deleted = await delete(sure)
            activity = nil
            var text = "Deleted \(deleted) from the iPhone."
            let unsure = candidates.count - sure.count
            if unsure > 0 { text += " \(unsure) kept: the library doesn’t have an exact copy." }
            report = text
        }
    }

    private func verify(_ files: [URL]) async throws -> Set<String> {
        let list = FileManager.default.temporaryDirectory.appendingPathComponent("iphone-verify-\(UUID().uuidString).txt")
        try files.map(\.path).joined(separator: "\n").write(to: list, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: list) }
        let (_, out, err) = try await Tools.run("photos-iphone", libraryArgs + ["--verify", list.path, "--json"])
        struct Reply: Decodable {
            struct File: Decodable { let path: String; let in_library: Bool }
            let files: [File]?
            let error: String?
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: out) else {
            throw Failure(err.split(separator: "\n").last.map(String.init) ?? "the library check failed.")
        }
        if let e = reply.error { throw Failure(e) }
        return Set((reply.files ?? []).filter(\.in_library).map(\.path))
    }

    /// Deletes the items' files from the iPhone; returns how many items went.
    private func delete(_ chosen: [PhoneItem]) async -> Int {
        guard let camera, !chosen.isEmpty else { return 0 }
        activity = "Deleting \(chosen.count) from the iPhone…"
        let files = chosen.flatMap(\.files)
        let failed: Set<String> = await withCheckedContinuation { cont in
            _ = camera.requestDeleteFiles(files, deleteFailed: { _ in }) { result, _ in
                let bad = (result[.failed] ?? []).compactMap(\.name)
                cont.resume(returning: Set(bad))
            }
        }
        let gone = chosen.filter { item in !item.files.contains { failed.contains($0.name ?? "") } }
        let goneIDs = Set(gone.map(\.id))
        items.removeAll { goneIDs.contains($0.id) }
        selection.subtract(goneIDs)
        return gone.count
    }

    // MARK: - Reading the iPhone

    fileprivate func catalogue() {
        guard let camera else { return }
        let files = (camera.mediaFiles ?? []).compactMap { $0 as? ICCameraFile }
        // Group a photo with its Live video and its edited copy: same folder, same number
        // (IMG_1234.HEIC, IMG_1234.MOV, IMG_E1234.HEIC).
        var groups: [String: [ICCameraFile]] = [:], order: [String] = []
        for f in files {
            let base = ((f.name ?? "") as NSString).deletingPathExtension
            let original = base.replacingOccurrences(of: #"^([A-Za-z]+_)E(\d)"#, with: "$1$2", options: .regularExpression)
            let key = "\(f.parentFolder?.name ?? "")/\(original)"
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(f)
        }
        items = order.compactMap { key in
            let group = groups[key]!
            let isEdit: (ICCameraFile) -> Bool = { ($0.name ?? "").range(of: #"^[A-Za-z]+_E\d"#, options: .regularExpression) != nil }
            let originals = group.filter { !isEdit($0) }
            let image = originals.first { PhoneItem.imageTypes.contains(ext($0)) }
            let video = originals.first { PhoneItem.videoTypes.contains(ext($0)) }
            guard let primary = image ?? video ?? group.first else { return nil }
            return PhoneItem(id: key, primary: primary, pairedVideo: image != nil ? video : nil,
                             edits: group.filter(isEdit))
        }
        .sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }   // newest at the bottom
        state = .ready
        Task { await checkLibrary() }
    }

    func checkLibrary() async {
        libraryProblem = nil
        let (_, out, err) = (try? await Tools.run("photos-iphone", libraryArgs + ["--json"])) ?? (1, Data(), "")
        struct Reply: Decodable { let items: [[JSONValue]]?; let error: String?; let library: String?; let is_system: Bool? }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: out) else {
            libraryProblem = err.split(separator: "\n").last.map(String.init) ?? "Couldn’t read the photo library."
            return
        }
        if let e = reply.error { libraryProblem = e; return }
        isSystem = reply.is_system ?? (library == nil)
        libraryPath = reply.library
        var byName: [String: [(Int64, Double?)]] = [:]
        for row in reply.items ?? [] where row.count == 3 {
            guard case .string(let name) = row[0], case .number(let size) = row[1] else { continue }
            let date: Double? = { if case .number(let d) = row[2] { return d }; return nil }()
            byName[name, default: []].append((Int64(size), date))
        }
        inLibrary = Set(items.filter { item in
            (byName[item.name.lowercased()] ?? []).contains { size, date in
                guard size == item.size else { return false }
                guard let date, let mine = item.date?.timeIntervalSince1970 else { return true }
                return abs(date - mine) <= 26 * 3600     // the iPhone's date has no time zone
            }
        }.map(\.id))
        libraryChecked = true
    }

    fileprivate func attach(_ device: ICCameraDevice) {
        guard camera == nil else { return }
        camera = device
        deviceName = device.name ?? "iPhone"
        device.delegate = self
        state = .loading(deviceName, 0)
        device.requestOpenSession()
    }

    fileprivate func detach(_ device: ICDevice) {
        guard device === camera else { return }
        camera = nil
        items = []
        selection = []
        thumbnails = [:]
        requested = []
        inLibrary = []
        libraryChecked = false
        previewCopies = [:]
        try? FileManager.default.removeItem(at: previewDir)
        state = .noDevice
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ m: String) { errorDescription = m }
    }
}

/// The few JSON shapes photos-iphone sends in its rows.
enum JSONValue: Decodable {
    case string(String), number(Double), null
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let d = try? c.decode(Double.self) { self = .number(d) }
        else { self = .string(try c.decode(String.self)) }
    }
}

private extension Optional {
    func asyncMap<T>(_ f: (Wrapped) async throws -> T) async rethrows -> T? {
        switch self { case .some(let w): try await f(w); case .none: nil }
    }
}

// MARK: - ImageCaptureCore callbacks (they arrive on the main thread)

extension IPhoneModel: ICDeviceBrowserDelegate {
    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        MainActor.assumeIsolated {
            if let camera = device as? ICCameraDevice { attach(camera) }
        }
    }

    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        MainActor.assumeIsolated { detach(device) }
    }
}

extension IPhoneModel: ICCameraDeviceDelegate {
    nonisolated func device(_ device: ICDevice, didOpenSessionWithError error: (any Error)?) {
        MainActor.assumeIsolated {
            guard let camera = device as? ICCameraDevice else { return }
            if let error { state = .failed("Couldn’t open the iPhone: \(error.localizedDescription)"); return }
            if camera.isAccessRestrictedAppleDevice {
                state = .restricted(deviceName)
            }
        }
    }

    nonisolated func device(_ device: ICDevice, didCloseSessionWithError error: (any Error)?) {}

    nonisolated func didRemove(_ device: ICDevice) {
        MainActor.assumeIsolated { detach(device) }
    }

    nonisolated func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        MainActor.assumeIsolated { catalogue() }
    }

    nonisolated func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {
        MainActor.assumeIsolated { state = .loading(deviceName, 0) }
    }

    nonisolated func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {
        MainActor.assumeIsolated { state = .restricted(deviceName) }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        MainActor.assumeIsolated {
            if state == .ready { catalogue() }
            else if case .loading = state { state = .loading(deviceName, camera.contentCatalogPercentCompleted) }
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        MainActor.assumeIsolated { if state == .ready { catalogue() } }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?,
                                  for item: ICCameraItem, error: (any Error)?) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?,
                                  for item: ICCameraItem, error: (any Error)?) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    nonisolated func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
}
