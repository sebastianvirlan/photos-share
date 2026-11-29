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
                    Label("Duplicates across libraries", systemImage: "square.stack.3d.up")
                } description: {
                    Text("Finds the pictures that are in more than one library, so you can keep each in one. Photos are matched as Clean Up matches them, by Photos’ fingerprint of each original. Nothing changes until you remove copies.")
                }
            }
        }
    }

    private func results(_ r: AcrossReport) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                if case .failed(let message) = model.state {
                    Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.caption)
                }
                if let m = model.message {
                    Label(m.text, systemImage: m.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(m.ok ? Color.green : Color.orange).font(.callout)
                        .textSelection(.enabled)
                }
                LibrarySummary(report: r)
            }
            .padding(.horizontal, 24).padding(.vertical, 12)
            Divider()
            PictureList(model: model, report: r)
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

/// Each library's numbers, collapsed to one line until opened.
private struct LibrarySummary: View {
    let report: AcrossReport
    @AppStorage("acrossSummaryOpen") private var open = false

    var body: some View {
        let r = report
        DisclosureGroup(isExpanded: $open) {
            Table(r.libraries) {
                TableColumn("Library") { lib in
                    Label(lib.name, systemImage: lib.contained_in.isEmpty ? "photo.stack" : "checkmark.circle.fill")
                        .foregroundStyle(lib.contained_in.isEmpty ? Color.primary : Color.green)
                        .help(lib.contained_in.isEmpty ? lib.path
                              : "Every photo, with its edits, is also in " + lib.contained_in.joined(separator: ", "))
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
                .width(105)
                TableColumn("Copies Inside") { Text($0.within_copies.formatted()).monospacedDigit().foregroundStyle(.secondary) }
                    .width(90)
                TableColumn("To Delete") { lib in
                    Text((lib.pending ?? 0).formatted()).monospacedDigit()
                        .foregroundStyle((lib.pending ?? 0) > 0 ? Color.orange : Color.secondary)
                        .help("Copies in a “safe to delete” album, waiting for you to delete them in Photos. They’re already counted as gone.")
                }
                .width(75)
            }
            .frame(height: CGFloat(min(r.libraries.count, 10)) * 26 + 40)
            .padding(.top, 6)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(r.total.formatted()) photos in \(r.libraries.count) libraries are \(r.distinct.formatted()) different pictures")
                    .font(.headline)
                Text("\(r.in_several.formatted()) pictures are in more than one library"
                     + ((r.pending ?? 0) > 0 ? " · \((r.pending ?? 0).formatted()) copies waiting to be deleted in Photos" : ""))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}
