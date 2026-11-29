import Photos
import SwiftUI

/// Sends photos from this iPhone's library to the Mac (its sharing server's inbox), which adds
/// them to its library as they arrive. Everything PhotoKit has goes: the original, a Live Photo's
/// video, and edits as Photos' own recipe plus the edited versions, so they stay editable.
@MainActor @Observable
final class SendModel {
    enum Phase: Equatable { case asking, denied, ready }
    enum ItemState: Equatable { case sending, waiting, imported, failed(String) }

    var phase: Phase = .asking
    private(set) var assets: PHFetchResult<PHAsset> = PHFetchResult()
    /// Photos the Mac already has (name + exact size + date), by local identifier.
    private(set) var onMac: Set<String> = []
    private(set) var checking = false
    private(set) var checkProblem: String?
    private(set) var states: [String: ItemState] = [:]
    var selection: Set<String> = []
    var removeAfter = false
    private(set) var activity: String?
    private(set) var report: String?

    let images = PHCachingImageManager()

    func start(_ api: API) async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else { phase = .denied; return }
        let o = PHFetchOptions()
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]   // newest at the bottom
        assets = PHAsset.fetchAssets(with: o)
        phase = .ready
        await checkMac(api)
        if DebugLaunch.send == "all" {
            selection = Set((0..<assets.count).map { assets.object(at: $0).localIdentifier }.filter { !onMac.contains($0) })
            send(api)
        }
    }

    var count: Int { assets.count }
    func asset(_ i: Int) -> PHAsset { assets.object(at: i) }

    // MARK: What the Mac has

    /// Asks the Mac, 400 at a time, which photos it already has: name, exact size and date.
    private func checkMac(_ api: API) async {
        checking = true
        defer { checking = false }
        let all = (0..<assets.count).map { assets.object(at: $0) }
        for start in stride(from: 0, to: all.count, by: 400) {
            let chunk = all[start..<min(start + 400, all.count)]
            let entries: [[String: Any]] = chunk.compactMap { a in
                guard let r = Self.primary(a), let size = Self.size(r) else { return nil }
                var e: [String: Any] = ["id": a.localIdentifier, "name": r.originalFilename, "size": size]
                if let d = a.creationDate { e["date"] = d.timeIntervalSince1970 }
                return e
            }
            guard let reply = try? await api.post("/api/inbox/check", json: ["items": entries]) else { continue }
            if let have = reply["have"] as? [String] { onMac.formUnion(have) }
            if let e = reply["error"] as? String { checkProblem = e }
        }
    }

    // MARK: Sending

    func send(_ api: API) {
        let chosen = (0..<assets.count).map { assets.object(at: $0) }.filter { selection.contains($0.localIdentifier) }
        guard !chosen.isEmpty, activity == nil else { return }
        let remove = removeAfter
        Task {
            report = nil
            var sent: [PHAsset] = [], failed = 0
            for (n, asset) in chosen.enumerated() {
                activity = "Sending \(n + 1) of \(chosen.count)…"
                states[asset.localIdentifier] = .sending
                do {
                    try await upload(asset, api)
                    states[asset.localIdentifier] = .waiting
                    selection.remove(asset.localIdentifier)
                    sent.append(asset)
                } catch {
                    states[asset.localIdentifier] = .failed(error.localizedDescription)
                    failed += 1
                }
            }
            activity = sent.isEmpty ? nil : "Waiting for the Mac to add them…"
            let imported = await waitForMac(sent, api)
            var text = "\(imported.count) of \(chosen.count) added on the Mac."
            if failed > 0 { text += " \(failed) couldn’t be sent." }
            // Why the first one that didn't make it failed (the tile shows a red mark).
            let reasons = chosen.compactMap { a -> String? in
                if case .failed(let why) = states[a.localIdentifier] { return why } else { return nil }
            }
            if let why = reasons.first { text += " Not added: \(why)" }
            if remove, !imported.isEmpty {
                // iOS asks before deleting, and keeps them in Recently Deleted for 30 days.
                activity = "Removing from this iPhone…"
                do {
                    try await PHPhotoLibrary.shared().performChanges {
                        PHAssetChangeRequest.deleteAssets(imported as NSArray)
                    }
                    text += " Removed \(imported.count) from this iPhone (in Recently Deleted for 30 days)."
                } catch {
                    text += " Not removed from this iPhone."
                }
            }
            activity = nil
            report = text
        }
    }

    /// Polls the Mac until each sent photo is added or failed (or a few minutes pass).
    private func waitForMac(_ sent: [PHAsset], _ api: API) async -> [PHAsset] {
        var pending = Dictionary(uniqueKeysWithValues: sent.map { (Self.inboxID($0), $0) })
        var imported: [PHAsset] = []
        let deadline = Date().addingTimeInterval(600)
        while !pending.isEmpty, Date() < deadline {
            try? await Task.sleep(for: .seconds(2))
            guard let reply = try? await api.post("/api/inbox/status", json: ["ids": Array(pending.keys)]) else { continue }
            for (id, asset) in pending {
                guard let s = reply[id] as? [String: Any], let state = s["state"] as? String else { continue }
                if state == "imported" {
                    states[asset.localIdentifier] = .imported
                    onMac.insert(asset.localIdentifier)
                    imported.append(asset)
                    pending[id] = nil
                } else if state == "failed" {
                    states[asset.localIdentifier] = .failed(s["reason"] as? String ?? "The Mac couldn’t add it.")
                    pending[id] = nil
                }
            }
            activity = "Waiting for the Mac to add them… \(sent.count - pending.count) of \(sent.count)"
        }
        for asset in pending.values { states[asset.localIdentifier] = .failed("The Mac hasn’t added it yet. Is Photos Share still open there?") }
        return imported
    }

    private func upload(_ asset: PHAsset, _ api: API) async throws {
        let id = Self.inboxID(asset)
        let dir = FileManager.default.temporaryDirectory.appending(path: "send-\(id)")
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // The parts, main one first (it names the photo); file names made unique.
        let resources = PHAssetResource.assetResources(for: asset)
            .filter { Self.typeName($0.type) != nil }
            .sorted { ($0.type == .photo || $0.type == .video ? 0 : 1) < ($1.type == .photo || $1.type == .video ? 0 : 1) }
        var parts: [[String: String]] = [], used: Set<String> = []
        for (i, r) in resources.enumerated() {
            var name = r.originalFilename
            if used.contains(name.lowercased()) { name = "\(i)-\(name)" }
            used.insert(name.lowercased())
            let file = dir.appending(path: name)
            let o = PHAssetResourceRequestOptions()
            o.isNetworkAccessAllowed = true      // originals kept only in iCloud are fetched first
            try await PHAssetResourceManager.default().writeData(for: r, toFile: file, options: o)
            try await api.upload(file, to: "/api/inbox/\(id)/\(Self.pathSafe(name))")
            parts.append(["type": Self.typeName(r.type)!, "file": name])
        }
        guard !parts.isEmpty else { throw API.Failure("This photo has no file to send.") }

        var manifest: [String: Any] = ["name": Self.primary(asset)?.originalFilename ?? parts[0]["file"]!,
                                       "favorite": asset.isFavorite, "hidden": asset.isHidden,
                                       "albums": Self.albums(of: asset), "parts": parts]
        if let d = asset.creationDate { manifest["date"] = d.timeIntervalSince1970 }
        if let l = asset.location { manifest["lat"] = l.coordinate.latitude; manifest["lon"] = l.coordinate.longitude }
        let reply = try await api.post("/api/inbox/\(id)/done", json: manifest)
        if let e = reply["error"] as? String { throw API.Failure(e) }
    }

    // MARK: Helpers

    static func primary(_ a: PHAsset) -> PHAssetResource? {
        let r = PHAssetResource.assetResources(for: a)
        return r.first { $0.type == .photo || $0.type == .video } ?? r.first
    }

    /// The file size PhotoKit knows (not public API, but stable for years); nil if absent.
    static func size(_ r: PHAssetResource) -> Int64? {
        (r.value(forKey: "fileSize") as? NSNumber)?.int64Value
    }

    static func albums(of a: PHAsset) -> [String] {
        var out: [String] = []
        PHAssetCollection.fetchAssetCollectionsContaining(a, with: .album, options: nil).enumerateObjects { c, _, _ in
            if c.assetCollectionSubtype == .albumRegular, let t = c.localizedTitle { out.append(t) }
        }
        return out
    }

    /// The inbox's id for a photo: its local identifier with only safe characters.
    static func inboxID(_ a: PHAsset) -> String {
        String(a.localIdentifier.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" }.prefix(80))
    }

    static func pathSafe(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#"))) ?? s
    }

    static func typeName(_ t: PHAssetResourceType) -> String? {
        switch t {
        case .photo: "photo"
        case .video: "video"
        case .pairedVideo: "pairedVideo"
        case .alternatePhoto: "alternatePhoto"
        case .adjustmentData: "adjustmentData"
        case .fullSizePhoto: "fullSizePhoto"
        case .fullSizeVideo: "fullSizeVideo"
        case .fullSizePairedVideo: "fullSizePairedVideo"
        default: nil
        }
    }
}

struct SendView: View {
    @Environment(AppModel.self) private var app
    @State private var model = SendModel()
    @State private var confirmRemove = false

    var body: some View {
        content
            .navigationTitle("Send to Mac")
            .navigationBarTitleDisplayMode(.inline)
            .task { if let api = app.api, model.phase == .asking { await model.start(api) } }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .asking:
            ProgressView()
        case .denied:
            ContentUnavailableView {
                Label("No access to your photos", systemImage: "photo.badge.exclamationmark")
            } description: {
                Text("Allow Photos Share to access your photos in Settings, to send them to the Mac.")
            } actions: {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
            }
        case .ready:
            grid
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 2)], spacing: 2) {
                ForEach(0..<model.count, id: \.self) { i in
                    let asset = model.asset(i)
                    SendTile(model: model, asset: asset)
                        .onTapGesture { toggle(asset) }
                }
            }
        }
        .defaultScrollAnchor(.bottom)
        .safeAreaInset(edge: .top) { header }
        .safeAreaInset(edge: .bottom) { footer }
        .alert("Remove from this iPhone after sending?", isPresented: $confirmRemove) {
            Button("Send and Remove", role: .destructive) { if let api = app.api { model.send(api) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Each photo is removed only once the Mac confirms it’s in “\(app.info?.inbox_library ?? "the library")”. iOS asks first, and keeps them in Recently Deleted for 30 days.")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Into “\(app.info?.inbox_library ?? "the Mac’s library")” on the Mac" + (model.checking ? " · checking what it has…" : " · \(model.onMac.count) already there"))
                .font(.footnote).foregroundStyle(.secondary)
            if let p = model.checkProblem {
                Text(p).font(.footnote).foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal).padding(.vertical, 6)
    }

    private var footer: some View {
        VStack(spacing: 8) {
            if let a = model.activity {
                HStack { ProgressView(); Text(a).font(.footnote) }
            } else if let r = model.report {
                Text(r).font(.footnote).multilineTextAlignment(.center)
            }
            Toggle("Remove from iPhone once on the Mac", isOn: $model.removeAfter).font(.footnote)
            HStack {
                Button("Select All Not on Mac") {
                    model.selection = Set((0..<model.count).map { model.asset($0).localIdentifier }.filter { !model.onMac.contains($0) })
                }
                .disabled(model.activity != nil || model.checking)
                Spacer()
                Button("Send \(model.selection.count)") {
                    if model.removeAfter { confirmRemove = true } else if let api = app.api { model.send(api) }
                }
                .buttonStyle(.glassProminent)
                .disabled(model.selection.isEmpty || model.activity != nil)
            }
        }
        .padding()
        .background(.bar)
    }

    private func toggle(_ a: PHAsset) {
        let id = a.localIdentifier
        guard model.activity == nil, !model.onMac.contains(id) else { return }
        if model.selection.contains(id) { model.selection.remove(id) } else { model.selection.insert(id) }
    }
}

private struct SendTile: View {
    let model: SendModel
    let asset: PHAsset
    @State private var image: UIImage?
    @Environment(\.displayScale) private var scale

    var body: some View {
        let id = asset.localIdentifier
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() } else { Rectangle().fill(Color(.secondarySystemFill)) }
            }
            .clipped()
            .overlay(alignment: .topTrailing) { badge(id) }
            .overlay(alignment: .bottomLeading) {
                if asset.mediaType == .video {
                    Image(systemName: "video.fill").font(.caption2).foregroundStyle(.white).shadow(radius: 2).padding(5)
                }
            }
            .overlay { if model.selection.contains(id) { Rectangle().strokeBorder(Color.accentColor, lineWidth: 3) } }
            .opacity(model.onMac.contains(id) && model.states[id] != .imported ? 0.5 : 1)
            .contentShape(Rectangle())
            .task(id: id) {
                let side = 200 * scale
                let o = PHImageRequestOptions()
                o.isNetworkAccessAllowed = true
                o.deliveryMode = .opportunistic
                model.images.requestImage(for: asset, targetSize: CGSize(width: side, height: side),
                                          contentMode: .aspectFill, options: o) { img, _ in
                    if let img { image = img }
                }
            }
    }

    @ViewBuilder private func badge(_ id: String) -> some View {
        Group {
            switch model.states[id] {
            case .sending, .waiting: ProgressView().tint(.white)
            case .imported: Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, .green)
            case .failed: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.white, .red)
            case nil:
                if model.onMac.contains(id) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, .green)
                } else if model.selection.contains(id) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, Color.accentColor)
                }
            }
        }
        .symbolRenderingMode(.palette).font(.title3).shadow(radius: 2).padding(5)
    }
}
