import AppKit
import SwiftUI

/// Duplicates across libraries: which photos several libraries share, which exist only in one,
/// and which libraries are entirely inside another.
struct AcrossView: View {
    @Bindable var model: AcrossModel
    @State private var confirming = false

    var body: some View {
        VStack(spacing: 0) {
            sources
            Divider()
            content
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
        .confirmationDialog("Remove \(model.removals) copies?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Remove \(model.removals) Copies", role: .destructive) { model.resolve() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Each ticked picture stays in the library you chose. Every library is read again first, and a copy is only removed if the kept one is still there, isn’t marked for removal itself, checks out on disk, and has the edit if the removed copy had one.\n\nFrom the System Photo Library, copies go to Recently Deleted (macOS asks first). From other libraries, they’re put in an album “Also in other libraries – safe to delete” for you to delete in Photos.")
        }
    }

    // MARK: - What's compared

    private var sources: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.paths.isEmpty {
                Text("Add the libraries to compare, or a folder that holds them (such as your drive’s Photolibraries).")
                    .foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(model.paths, id: \.self) { path in
                            let url = URL(fileURLWithPath: path)
                            HStack(spacing: 6) {
                                Image(systemName: url.pathExtension == "photoslibrary" ? "photo.stack" : "folder")
                                    .foregroundStyle(.secondary)
                                Text(url.deletingPathExtension().lastPathComponent).lineLimit(1)
                                Button { model.remove(path) } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(.secondary)
                                    .disabled(model.isBusy)
                                    .help("Remove from the comparison")
                            }
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(.quaternary.opacity(0.6), in: Capsule())
                            .help(path)
                        }
                    }
                }
                Text("\(model.libraryCount) libraries").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24).padding(.vertical, 14)
    }

    // MARK: - Results

    @ViewBuilder private var content: some View {
        switch model.state {
        case .comparing, .removing:
            let p = model.progress
            let removing = model.state == .removing
            VStack(spacing: 10) {
                ProgressView(value: p.total > 0 ? Double(p.done) : nil, total: Double(max(p.total, 1)))
                    .frame(width: 360)
                Text(p.phase == "checking" ? "Checking each copy, then removing…"
                     : p.library.isEmpty ? "Starting…"
                     : "\(p.phase == "opening" ? "Opening" : "Reading") “\(p.library)” (\(p.index + 1) of \(p.count))")
                    .font(.headline)
                Text(removing ? "Every library is read again first, so nothing is removed on an old comparison. Photos may open each library to make the album."
                     : "Each library is read once from disk: a minute or two for a big one on an external drive.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message) where model.report == nil:
            ContentUnavailableView("Couldn’t compare", systemImage: "exclamationmark.triangle",
                                   description: Text(message))
        default:
            if let r = model.report {
                results(r)
            } else {
                ContentUnavailableView {
                    Label("Compare libraries", systemImage: "square.stack.3d.up")
                } description: {
                    Text("See which photos several libraries share, which exist in only one, and which libraries are wholly inside another. Photos are matched as Clean Up matches them, by Photos’ fingerprint of each original. Nothing is changed.")
                }
            }
        }
    }

    private func results(_ r: AcrossReport) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(r.total.formatted()) photos in \(r.libraries.count) libraries are \(r.distinct.formatted()) different pictures")
                    .font(.headline)
                Text("\(r.in_several.formatted()) pictures are in more than one library. Merged into one library, they’d take \(r.distinct.formatted()) photos.")
                    .font(.callout).foregroundStyle(.secondary)
                if case .failed(let message) = model.state {
                    Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.caption)
                }
                if let m = model.message {
                    Label(m.text, systemImage: m.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(m.ok ? Color.green : Color.orange).font(.callout)
                        .textSelection(.enabled)
                }
            }
            .padding(.horizontal, 24).padding(.vertical, 12)

            Table(r.libraries, selection: $model.selected) {
                TableColumn("Library") { lib in
                    Label(lib.name, systemImage: lib.contained_in.isEmpty ? "photo.stack" : "checkmark.circle.fill")
                        .foregroundStyle(lib.contained_in.isEmpty ? Color.primary : Color.green)
                }
                .width(min: 160, ideal: 220)
                TableColumn("Photos") { Text($0.total.formatted()).monospacedDigit() }
                    .width(70)
                TableColumn("Only Here") { lib in
                    Text(lib.unique.formatted()).monospacedDigit()
                        .foregroundStyle(lib.unique > 0 ? Color.orange : Color.secondary)
                }
                .width(80)
                TableColumn("Also Elsewhere") { Text($0.shared.formatted()).monospacedDigit() }
                    .width(100)
                TableColumn("Edits Only Here") { lib in
                    Text(lib.edited_here.formatted()).monospacedDigit()
                        .foregroundStyle(lib.edited_here > 0 ? Color.orange : Color.secondary)
                }
                .width(110)
                TableColumn("Copies Inside") { lib in
                    Text(lib.within_copies.formatted()).monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .width(90)
            }
            // As tall as its rows (up to about eight), so the details below get the room.
            .frame(height: CGFloat(min(r.libraries.count, 8)) * 26 + 40)

            Divider()
            if let lib = r.libraries.first(where: { $0.id == model.selected }) {
                LibraryDetail(model: model, lib: lib, others: r.libraries.filter { $0.id != lib.id })
            } else {
                Text("Select a library to see what it shares, and what only it has.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                Button("Add Libraries…") { addLibraries() }
                    .disabled(model.isBusy)
                Spacer()
                if model.isComparing {
                    Button("Stop") { model.cancel() }
                } else if model.state != .removing {
                    if model.report?.groups.isEmpty == false {
                        Button("Remove \(model.removals) Copies…", role: .destructive) { confirming = true }
                            .disabled(model.removals == 0)
                            .help("Keep the chosen copy of each ticked picture, and remove the others.")
                    }
                    Button(model.report == nil ? "Compare" : "Compare Again") { model.compare() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.libraryCount < 2)
                }
            }
            .padding(.horizontal, 24).padding(.vertical, 12)
        }
        .background(.bar)
    }

    private func addLibraries() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true          // a .photoslibrary is a package, shown as a file
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.message = "Choose libraries, or a folder that holds them."
        panel.prompt = "Add"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        model.add(panel.urls)
    }
}

/// One library: what it means for the merge, who it shares with, and a look at what only it has.
private struct LibraryDetail: View {
    let model: AcrossModel
    let lib: AcrossLibrary
    let others: [AcrossLibrary]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                verdict
                actions
                if !lib.shared_with.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Shares photos with").font(.subheadline.weight(.semibold))
                        ForEach(lib.shared_with, id: \.name) { s in
                            HStack(spacing: 10) {
                                Text(s.name).frame(width: 200, alignment: .leading).lineLimit(1)
                                ProgressView(value: Double(s.count), total: Double(max(lib.pictures, 1)))
                                    .frame(width: 220)
                                Text("\(s.count.formatted()) of \(lib.pictures.formatted())")
                                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                    }
                }
                PicturesInSeveral(model: model, lib: lib)
            }
            .padding(.horizontal, 24).padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var verdict: some View {
        if !lib.contained_in.isEmpty {
            Label("Every photo in “\(lib.name)”, with its edits, is also in \(names(lib.contained_in)). Nothing needs importing from it.",
                  systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        } else if lib.unique == 0 && lib.edited_here == 0 {
            Label("Every photo in “\(lib.name)” is also in another library, spread across several.",
                  systemImage: "checkmark.circle")
                .foregroundStyle(.green)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                if lib.unique > 0 {
                    Label("\(lib.unique.formatted()) photos exist only in “\(lib.name)”: no other library has them.",
                          systemImage: "exclamationmark.circle.fill")
                        .foregroundStyle(.orange)
                }
                if lib.edited_here > 0 {
                    Label("\(lib.edited_here.formatted()) photos are elsewhere too, but their edits are only here.",
                          systemImage: "slider.horizontal.3")
                        .foregroundStyle(.orange)
                }
            }
        }
        if lib.within_copies > 0 {
            Text("\(lib.within_copies.formatted()) photos are copies of others in the same library.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// What can be done about it, each in the tool that does it.
    @ViewBuilder private var actions: some View {
        let holders = others.filter { lib.contained_in.contains($0.name) }
        HStack(spacing: 10) {
            if !holders.isEmpty {
                destinationButton("Clean Up Against", holders) { model.openCleanUp(lib, against: $0) }
                    .help("Compare “\(lib.name)” again, checking every file, then remove it or its photos.")
            }
            if lib.unique > 0 || lib.edited_here > 0 {
                destinationButton("Import Into", others) { model.openImport(from: lib, into: $0) }
                    .help("Open Import with only the photos the chosen library doesn’t have yet.")
            }
            if lib.within_copies > 0 {
                Button("Find Duplicates in “\(lib.name)”…") { model.openDuplicates(lib) }
                    .help("Scan “\(lib.name)” for the copies inside it, to merge them.")
            }
        }
    }

    /// One button when there's one choice, else a menu of the libraries.
    @ViewBuilder
    private func destinationButton(_ title: String, _ choices: [AcrossLibrary],
                                   _ act: @escaping (AcrossLibrary) -> Void) -> some View {
        if choices.count == 1, let only = choices.first {
            Button("\(title) “\(only.name)”…") { act(only) }
        } else {
            Menu(title) {
                ForEach(choices) { c in Button(c.name) { act(c) } }
            }
            .fixedSize()
        }
    }

    private func names(_ list: [String]) -> String {
        let quoted = list.map { "“\($0)”" }
        return quoted.count <= 1 ? (quoted.first ?? "") : quoted.dropLast().joined(separator: ", ") + " and " + quoted.last!
    }
}
