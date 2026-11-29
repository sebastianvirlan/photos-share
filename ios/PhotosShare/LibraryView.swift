import SwiftUI

@MainActor @Observable
final class LibraryModel {
    enum State { case loading, opening, ready, unavailable, failed(String) }

    let id: String
    var state: State = .loading
    var detail: LibraryDetail?
    /// Oldest first, as the grid shows them (newest at the bottom, like Photos).
    var photos: [Asset] = []
    var hidden: [Asset] = []
    var byUUID: [String: Asset] = [:]
    /// `photos` by month and by year, oldest first.
    var months: [MonthGroup] = []
    var years: [YearGroup] = []

    /// The Mac has re-indexed the library since it was loaded (photos were added in Photos).
    var updateAvailable = false

    init(id: String) { self.id = id }

    /// Like the website: ask the Mac every minute whether the library changed, and offer to
    /// show the new photos rather than reloading under the viewer. Ends when cancelled.
    func watch(_ app: AppModel) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(DebugLaunch.pollSeconds ?? 60))
            guard !updateAvailable, let api = app.api, let loaded = detail?.rev else { continue }
            if let me = try? await api.libraries().first(where: { $0.id == id }), me.rev > loaded {
                updateAvailable = true
            }
        }
    }

    func load(_ app: AppModel) async {
        guard let api = app.api else { return }
        while !Task.isCancelled {
            do {
                switch try await api.library(id) {
                case .ready(let d):
                    apply(d)
                    updateAvailable = false
                    if let f = DebugLaunch.filter.flatMap(Filter.init(rawValue:)) { filter = f }
                    state = .ready
                    return
                case .opening:
                    state = .opening      // the Mac is reading the library: ask again shortly
                case .unavailable:
                    state = .unavailable
                    return
                case .failed(let m):
                    state = .failed(m)
                    return
                }
            } catch APIError.needsPassword {
                app.signedOut()
                return
            } catch {
                if detail == nil { state = .failed(ConnectView.describe(error)) }
                return
            }
            try? await Task.sleep(for: .seconds(1.5))
        }
    }

    private func apply(_ d: LibraryDetail) {
        detail = d
        let all = d.assets.reversed()   // the server sends newest first
        photos = all.filter { !$0.isHidden }
        hidden = all.filter(\.isHidden)
        byUUID = Dictionary(d.assets.map { ($0.u, $0) }, uniquingKeysWith: { a, _ in a })
        regroup()
    }

    enum Filter: String, CaseIterable {
        case all = "All Items", favorites = "Favourites", photos = "Photos", videos = "Videos", live = "Live Photos"
        var symbol: String {
            switch self {
            case .all: "photo.on.rectangle"
            case .favorites: "heart"
            case .photos: "photo"
            case .videos: "video"
            case .live: "livephoto"
            }
        }
        func keeps(_ a: Asset) -> Bool {
            switch self {
            case .all: true
            case .favorites: a.isFavorite
            case .photos: !a.isVideo
            case .videos: a.isVideo
            case .live: a.isLive && !a.isVideo
            }
        }
    }

    /// What the Photos tab shows (Years, Months and All Photos alike).
    var filter: Filter = .all { didSet { if filter != oldValue { regroup() } } }
    /// `photos` after the filter.
    var shown: [Asset] = []

    private func regroup() {
        shown = filter == .all ? photos : photos.filter(filter.keeps)
        months = MonthGroup.group(shown)
        years = Dictionary(grouping: months, by: \.year).map { YearGroup(year: $0.key, months: $0.value) }
            .sorted { $0.year < $1.year }
    }

    func assets(of album: Album) -> [Asset] { album.uuids.compactMap { byUUID[$0] } }

    /// Photos taken on today's date in earlier years, oldest first.
    var onThisDay: [Asset] {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: .now)
        let today = String(format: "%02d-%02d", c.month ?? 0, c.day ?? 0)   // "11-29", local
        let year = c.year ?? 0
        return photos.filter { a in
            a.d.count >= 10 && a.d.dropFirst(5).prefix(5) == today && Int(a.d.prefix(4)).map { $0 < year } == true
        }
    }

    /// Photos with a location.
    var located: [Asset] { photos.filter { $0.g?.count == 2 } }

    func assets(of person: Person) -> [Asset] {
        guard let i = detail?.people.firstIndex(of: person) else { return [] }
        return photos.filter { $0.p?.contains(i) ?? false }
    }
}

// MARK: - Photo grid

struct PhotoGrid: View {
    @Environment(AppModel.self) private var app
    let libraryID: String
    let assets: [Asset]
    let downloads: Bool
    /// An item to bring into view (the first of the month picked in Months).
    var jump: String? = nil
    /// Select's state, when the screen around the grid shows its buttons (the Photos tab,
    /// whose bar belongs to the library screen). Otherwise the grid shows them itself.
    var selection: GridSelection? = nil
    @State private var own = GridSelection()
    @State private var open: Opened?
    /// The item shown in the viewer, kept in step as you swipe there.
    @State private var viewing: String?
    @Namespace private var zoom

    /// The photo that was tapped: the grid doesn't move for it (it would make the opening jump).
    @State private var tapped: String?

    private var sel: GridSelection { selection ?? own }

    var body: some View {
        let sel = sel
        PhotoCollection(libraryID: libraryID, assets: assets, app: app, zoom: zoom, jump: jump,
                        // Swiping in the viewer moves the grid along underneath, so closing
                        // zooms back into a tile that's on screen.
                        follow: open != nil && viewing != tapped ? viewing : nil,
                        summary: summary, selecting: sel.selecting, selected: sel.selected,
                        onToggle: { sel.toggle($0) }) { i in
            tapped = assets[i].id
            viewing = assets[i].id
            open = Opened(index: i)
        }
        .ignoresSafeArea()
        .task {
            let i = assets.count - 1 - (DebugLaunch.openItem ?? -1)
            if DebugLaunch.openItem != nil, open == nil, assets.indices.contains(i) {
                try? await Task.sleep(for: .seconds(1))
                tapped = assets[i].id
                viewing = assets[i].id
                open = Opened(index: i)
            }
        }
        .task {
            if let n = DebugLaunch.select, selection == nil || !sel.selecting {
                sel.selecting = true
                sel.selected = Set(assets.suffix(n).map(\.id))
            }
        }
        .overlay {
            if assets.isEmpty {
                ContentUnavailableView("Nothing here", systemImage: "photo")
            }
        }
        .overlay {
            if let note = sel.working ?? sel.message {
                HStack(spacing: 10) {
                    if sel.working != nil { ProgressView() }
                    Text(note).font(.subheadline.weight(.medium))
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .glassEffect()
                .transition(.opacity)
            }
        }
        .toolbar {
            if selection == nil && !assets.isEmpty {
                SelectionToolbar(selection: sel) { share in
                    if let api = app.api { sel.act(share: share, api: api, libraryID: libraryID, assets: assets, downloads: downloads) }
                }
            }
        }
        .toolbar(sel.selecting && selection == nil ? .hidden : .automatic, for: .tabBar)
        .sheet(isPresented: Binding(get: { sel.sharing != nil }, set: { if !$0 { sel.sharing = nil } })) {
            if let files = sel.sharing { ShareSheet(items: files).presentationDetents([.medium, .large]) }
        }
        .onDisappear { if selection == nil { own.end() } }
        // Opens like Photos: the photo zooms out of its tile, and a swipe down sends it back.
        .fullScreenCover(item: $open) { _ in
            ViewerView(libraryID: libraryID, assets: assets, current: $viewing, downloads: downloads)
                .navigationTransition(.zoom(sourceID: viewing ?? "", in: zoom))
        }
    }

    private var summary: String {
        let videos = assets.filter(\.isVideo).count
        let photos = assets.count - videos
        return [photos == 1 ? "1 Photo" : photos > 0 ? "\(photos.formatted()) Photos" : nil,
                videos == 1 ? "1 Video" : videos > 0 ? "\(videos.formatted()) Videos" : nil]
            .compactMap { $0 }.joined(separator: ", ")
    }

    private struct Opened: Identifiable { let index: Int; var id: Int { index } }
}

struct Tile: View {
    @Environment(AppModel.self) private var app
    let libraryID: String
    let asset: Asset
    /// While picking photos: whether this one is picked (nil when not picking).
    var picked: Bool? = nil

    var body: some View {
        if let api = app.api {
            SquareImage(url: api.thumbURL(libraryID, asset.u), maxPixels: 360)
                .overlay(alignment: .bottomLeading) {
                    if asset.isFavorite {
                        Image(systemName: "heart.fill").font(.caption2).foregroundStyle(.white)
                            .shadow(radius: 2).padding(5)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if asset.isVideo && picked != true {
                        Image(systemName: "play.fill").font(.caption2).foregroundStyle(.white)
                            .shadow(radius: 2).padding(5)
                    }
                }
                .overlay {
                    if picked == true { Color.white.opacity(0.2) }
                }
                .overlay(alignment: .bottomTrailing) {
                    if picked == true {
                        Image(systemName: "checkmark.circle.fill")
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.accentColor)
                            .font(.title3)
                            .padding(4)
                    }
                }
                .contentShape(Rectangle())
        }
    }
}

// MARK: - Albums and people

/// Albums as Photos arranges them: folders (which can hold folders) and albums, in the sidebar's
/// order. Opening a folder shows the same grid for what's inside it.
struct AlbumsGrid: View {
    @Environment(AppModel.self) private var app
    let model: LibraryModel
    /// The folder shown; empty = the top level.
    var path: [String] = []
    @State private var debugHidden = DebugLaunch.hidden
    @State private var debugPlaces = false

    /// What this level holds, folders and albums together, in the order Photos' sidebar shows
    /// them. Without an order (older servers): folders by name first, then albums as sent.
    private enum Entry: Identifiable {
        case folder(name: String, albums: [Album])
        case album(Album)
        var id: String {
            switch self {
            case .folder(let name, _): "folder\u{1F}" + name
            case .album(let album): album.id
            }
        }
    }

    private var entries: [Entry] {
        let all = model.detail?.albums ?? []
        let level = path.count
        var folderOrder: [String] = []
        var byName: [String: [Album]] = [:]
        var places: [String: Int] = [:]
        var albums: [(Album, Int?)] = []
        for album in all where Array(album.path.prefix(level)) == path {
            let place = album.order.flatMap { $0.count > level ? $0[level] : nil }
            if album.path.count == level {
                albums.append((album, place))
            } else {
                let name = album.path[level]
                if byName[name] == nil { folderOrder.append(name) }
                byName[name, default: []].append(album)
                if places[name] == nil, let place { places[name] = place }
            }
        }
        let byTitle = folderOrder.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        var out: [(Entry, Int?, Int)] = byTitle.enumerated().map { (.folder(name: $1, albums: byName[$1]!), places[$1], $0) }
        out += albums.enumerated().map { (.album($1.0), $1.1, byTitle.count + $0) }
        // Placed ones in Photos' order, then the rest as before.
        out.sort { a, b in
            switch (a.1, b.1) {
            case let (x?, y?): x == y ? a.2 < b.2 : x < y
            case (_?, nil): true
            case (nil, _?): false
            case (nil, nil): a.2 < b.2
            }
        }
        return out.map(\.0)
    }

    var body: some View {
        let entries = entries
        let showsHidden = path.isEmpty && !model.hidden.isEmpty
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 20) {
                ForEach(entries) { entry in
                    switch entry {
                    case .folder(let name, let albums):
                        NavigationLink {
                            AlbumsGrid(model: model, path: path + [name])
                                .navigationTitle(name)
                                .navigationBarTitleDisplayMode(.inline)
                        } label: {
                            AlbumCell(title: name,
                                      detail: albums.count == 1 ? "1 album" : "\(albums.count) albums",
                                      cover: albums.lazy.compactMap(\.cover).first.map { app.api?.thumbURL(model.id, $0) } ?? nil,
                                      symbol: "folder", isFolder: true)
                        }
                        .buttonStyle(.plain)
                    case .album(let album):
                        NavigationLink {
                            PhotoGrid(libraryID: model.id, assets: model.assets(of: album),
                                      downloads: model.detail?.downloads ?? false)
                                .navigationTitle(album.title)
                                .navigationBarTitleDisplayMode(.inline)
                        } label: {
                            AlbumCell(title: album.title, detail: album.uuids.count.formatted(),
                                      cover: album.cover.map { app.api?.thumbURL(model.id, $0) } ?? nil)
                        }
                        .buttonStyle(.plain)
                    }
                }
                if path.isEmpty {
                    let located = model.located
                    if !located.isEmpty {
                        NavigationLink {
                            PlacesView(model: model)
                        } label: {
                            AlbumCell(title: "Places", detail: located.count.formatted(),
                                      cover: located.last.map { app.api?.thumbURL(model.id, $0.u) } ?? nil,
                                      symbol: "map")
                        }
                        .buttonStyle(.plain)
                    }
                    let today = model.onThisDay
                    if !today.isEmpty {
                        NavigationLink {
                            PhotoGrid(libraryID: model.id, assets: today, downloads: model.detail?.downloads ?? false)
                                .navigationTitle("On This Day")
                                .navigationBarTitleDisplayMode(.inline)
                        } label: {
                            AlbumCell(title: "On This Day", detail: today.count.formatted(),
                                      cover: app.api?.thumbURL(model.id, MonthGroup.cover(today).u), symbol: "calendar")
                        }
                        .buttonStyle(.plain)
                    }
                }
                if showsHidden {
                    NavigationLink {
                        HiddenAlbum(model: model)
                    } label: {
                        AlbumCell(title: "Hidden", detail: model.hidden.count.formatted(), cover: nil,
                                  symbol: "eye.slash")
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding()
        }
        .navigationDestination(isPresented: $debugHidden) { HiddenAlbum(model: model) }
        .navigationDestination(isPresented: $debugPlaces) { PlacesView(model: model) }
        .task {
            if path.isEmpty, DebugLaunch.places { debugPlaces = true }
            // Debug only: open a folder by name (PS_FOLDER), to check folder screens.
            if path.isEmpty, let name = DebugLaunch.folder,
               entries.contains(where: { if case .folder(name, _) = $0 { true } else { false } }) {
                debugFolder = name
            }
        }
        .navigationDestination(item: $debugFolder) { name in
            AlbumsGrid(model: model, path: [name]).navigationTitle(name).navigationBarTitleDisplayMode(.inline)
        }
        .overlay {
            if entries.isEmpty && !showsHidden && (!path.isEmpty || model.located.isEmpty) {
                ContentUnavailableView(path.isEmpty ? "No albums" : "Empty folder", systemImage: "rectangle.stack")
            }
        }
    }

    @State private var debugFolder: String?
}

private struct AlbumCell: View {
    let title: String
    let detail: String
    let cover: URL?
    var symbol = "photo.on.rectangle"
    var isFolder = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Group {
                if let cover {
                    SquareImage(url: cover, maxPixels: 500)
                } else {
                    Color(.secondarySystemFill).aspectRatio(1, contentMode: .fit)
                        .overlay { Image(systemName: symbol).font(.largeTitle).foregroundStyle(.secondary) }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .bottomLeading) {
                // A folder's card shows one of its photos with a folder badge, so it reads as a folder.
                if isFolder && cover != nil {
                    Image(systemName: "folder.fill").font(.title3).foregroundStyle(.white)
                        .shadow(radius: 3).padding(8)
                }
            }
            Text(title).font(.subheadline).lineLimit(1)
            Text(detail).font(.footnote).foregroundStyle(.secondary)
        }
    }
}

struct PeopleGrid: View {
    @Environment(AppModel.self) private var app
    let model: LibraryModel

    var body: some View {
        let people = model.detail?.people.filter { $0.count > 0 } ?? []
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 16)], spacing: 20) {
                ForEach(people) { person in
                    NavigationLink {
                        PhotoGrid(libraryID: model.id, assets: model.assets(of: person),
                                  downloads: model.detail?.downloads ?? false)
                            .navigationTitle(person.name)
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        VStack(spacing: 6) {
                            if let api = app.api {
                                FaceAvatar(api: api, libraryID: model.id, person: person,
                                           asset: person.face.flatMap { model.byUUID[$0.u] })
                            }
                            Text(person.name).font(.subheadline).lineLimit(1)
                            Text(person.count.formatted()).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding()
        }
        .overlay {
            if people.isEmpty {
                ContentUnavailableView("No people", systemImage: "person.2",
                                       description: Text("Name people in Photos on the Mac to see them here."))
            }
        }
    }
}
