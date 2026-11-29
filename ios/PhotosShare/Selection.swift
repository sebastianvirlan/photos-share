import SwiftUI

/// Select in a photo grid: which photos are picked, and sharing or saving them together.
@MainActor @Observable
final class GridSelection {
    var selecting = false { didSet { if !selecting { selected = [] } } }
    var selected: Set<String> = []
    /// What's happening ("Saving 3 of 12…"), and the last result, shown over the grid.
    private(set) var working: String?
    private(set) var message: String?
    var sharing: [URL]?

    func toggle(_ id: String) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    func end() { if working == nil { selecting = false } }

    /// Downloads the picked items, then shares them all at once or saves each to Photos.
    func act(share: Bool, api: API, libraryID: String, assets: [Asset], downloads: Bool) {
        guard working == nil else { return }
        let picked = assets.filter { selected.contains($0.id) }     // in the grid's order
        Task {
            var files: [URL] = []
            var failed = 0
            var stop: String?
            for (i, a) in picked.enumerated() {
                working = "\(share ? "Preparing" : "Saving") \(i + 1) of \(picked.count)…"
                do {
                    if share {
                        // Shared as plain photos and videos (a Live Photo's motion would be a second file).
                        files += try await Saver.files(api, libraryID, a, downloads: downloads)
                            .filter { $0.kind != .pairedVideo }.map(\.url)
                    } else {
                        try await Saver.saveToPhotos(api, libraryID, a, downloads: downloads)
                    }
                } catch {
                    failed += 1
                    if case Saver.Failure.notAllowed = error { stop = error.localizedDescription; break }
                }
            }
            working = nil
            if let stop { return flash(stop) }
            if share {
                if !files.isEmpty { sharing = files }
                if failed > 0 { flash("\(failed) couldn’t be downloaded") }
            } else {
                let saved = picked.count - failed
                flash(failed == 0 ? (saved == 1 ? "Saved to Photos" : "\(saved) items saved to Photos")
                      : "\(saved) saved, \(failed) couldn’t be")
                if failed == 0 { selecting = false }
            }
        }
    }

    private func flash(_ text: String) {
        withAnimation { message = text }
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            withAnimation { if message == text { message = nil } }
        }
    }
}

/// Select / Cancel at the top, and while selecting, Share · "3 Items Selected" · Save at the
/// bottom, as in Photos.
struct SelectionToolbar: ToolbarContent {
    let selection: GridSelection
    let act: (_ share: Bool) -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button(selection.selecting ? "Cancel" : "Select") { selection.selecting.toggle() }
                .disabled(selection.working != nil)
        }
        if selection.selecting {
            let count = selection.selected.count
            let busy = count == 0 || selection.working != nil
            ToolbarItem(placement: .bottomBar) {
                Button { act(true) } label: { Image(systemName: "square.and.arrow.up") }
                    .accessibilityLabel("Share")
                    .disabled(busy)
            }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Text(count == 0 ? "Select Items" : count == 1 ? "1 Item Selected" : "\(count.formatted()) Items Selected")
                    .font(.subheadline.weight(.semibold))
                    .fixedSize()
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Button { act(false) } label: { Image(systemName: "square.and.arrow.down") }
                    .accessibilityLabel("Save to Photos")
                    .disabled(busy)
            }
        }
    }
}
