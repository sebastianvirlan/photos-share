import SwiftUI

/// Search, as the Search tab in Photos: type a place, a person, an album or a date ("Rome",
/// "Ana", "2019", "May 2019") and pick from what matches.
/// The field itself is the tab bar's (see LibraryScreen); this shows what matches.
struct SearchTab: View {
    let model: LibraryModel
    let text: String

    var body: some View { SearchResults(model: model, text: text) }
}

private struct SearchResults: View {
    @Environment(AppModel.self) private var app
    let model: LibraryModel
    let text: String

    /// One thing that matched, with its photos.
    struct Hit: Identifiable {
        let id: String
        let title: String
        let symbol: String
        let assets: [Asset]
    }

    private var query: String { text.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        let q = query
        List {
            if q.isEmpty {
                let today = model.onThisDay
                if !today.isEmpty {
                    Section("On This Day") {
                        row(Hit(id: "today", title: "On This Day", symbol: "calendar", assets: today))
                    }
                }
            } else {
                let groups = [("People", people(q)), ("Places", places(q)), ("Albums", albums(q)), ("Dates", dates(q))]
                ForEach(groups, id: \.0) { title, hits in
                    if !hits.isEmpty {
                        Section(title) { ForEach(hits.prefix(20)) { row($0) } }
                    }
                }
            }
        }
        .overlay {
            if !q.isEmpty && people(q).isEmpty && places(q).isEmpty && albums(q).isEmpty && dates(q).isEmpty {
                ContentUnavailableView.search(text: q)
            }
        }
    }

    private func row(_ hit: Hit) -> some View {
        NavigationLink {
            PhotoGrid(libraryID: model.id, assets: hit.assets, downloads: model.detail?.downloads ?? false)
                .navigationTitle(hit.title)
                .navigationBarTitleDisplayMode(.inline)
        } label: {
            HStack(spacing: 12) {
                if let cover = hit.assets.last, let api = app.api {
                    SquareImage(url: api.thumbURL(model.id, cover.u), maxPixels: 160)
                        .frame(width: 52, height: 52)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Label(hit.title, systemImage: hit.symbol)
                    Text(itemCount(hit.assets.count)).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func matches(_ s: String, _ q: String) -> Bool {
        s.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    private func people(_ q: String) -> [Hit] {
        (model.detail?.people ?? []).filter { $0.count > 0 && matches($0.name, q) }.map {
            Hit(id: "person:" + $0.name, title: $0.name, symbol: "person.crop.circle", assets: model.assets(of: $0))
        }.filter { !$0.assets.isEmpty }
    }

    /// Each place name that matches ("Bucharest, Romania"), most photos first.
    private func places(_ q: String) -> [Hit] {
        var byPlace: [String: [Asset]] = [:]
        for a in model.photos { if let p = a.place, matches(p, q) { byPlace[p, default: []].append(a) } }
        return byPlace.sorted { $0.value.count > $1.value.count }.map {
            Hit(id: "place:" + $0.key, title: $0.key, symbol: "mappin.and.ellipse", assets: $0.value)
        }
    }

    private func albums(_ q: String) -> [Hit] {
        (model.detail?.albums ?? []).filter { matches($0.title, q) }.map {
            Hit(id: "album:" + $0.id, title: $0.title, symbol: "rectangle.stack", assets: model.assets(of: $0))
        }.filter { !$0.assets.isEmpty }
    }

    /// Years ("2019"), months ("May", "May 2019", "mai 2019" in the phone's language).
    private func dates(_ q: String) -> [Hit] {
        var hits: [Hit] = []
        for year in model.years.reversed() where String(year.year).hasPrefix(q) {
            hits.append(Hit(id: "year:\(year.year)", title: String(year.year), symbol: "calendar",
                            assets: year.months.flatMap(\.assets)))
        }
        guard q.count >= 3, Int(q) == nil else { return hits }
        for month in model.months.reversed() where matches(month.title, q) {
            hits.append(Hit(id: "month:" + month.id, title: month.title, symbol: "calendar", assets: month.assets))
        }
        return hits
    }
}
