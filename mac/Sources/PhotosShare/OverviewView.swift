import AppKit
import SwiftUI

/// Every library being merged, with how much of it is already safely in the destination and
/// what's left to do: import the rest, or clean up.
struct OverviewView: View {
    @Bindable var model: OverviewModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if model.entries.isEmpty {
                ContentUnavailableView {
                    Label("No libraries yet", systemImage: "photo.stack")
                } description: {
                    Text("Add the libraries you’re moving into “\(destName)”, or a folder that holds them. Each one is checked the way Clean Up checks: a photo counts once its files are verified in the destination.")
                } actions: {
                    Button("Add Libraries…") { addLibraries() }.disabled(model.dest == nil)
                }
            } else {
                List {
                    ForEach(model.entries) { entry in
                        OverviewRow(model: model, entry: entry)
                    }
                }
                .listStyle(.inset)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
    }

    private var destName: String { model.dest?.deletingPathExtension().lastPathComponent ?? "the destination" }

    private var header: some View {
        HStack(spacing: 24) {
            LibraryPicker(title: "Everything goes into", url: $model.dest, compact: true)
                .disabled(model.isChecking)
            if model.dest != nil {
                let t = model.totals
                VStack(alignment: .leading, spacing: 4) {
                    if t.checked > 0 {
                        Text("\(t.inDest.formatted()) of \(t.photos.formatted()) photos are in “\(destName)”")
                            .font(.headline)
                        ProgressView(value: Double(t.inDest), total: Double(max(t.photos, 1)))
                            .frame(maxWidth: 360)
                        Text("\(t.done) of \(model.entries.count) libraries done" +
                             (t.checked < model.entries.count ? " · \(model.entries.count - t.checked) not checked yet" : ""))
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Check the libraries to see how far each one has come.")
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("Choose the library everything is being merged into, usually your System Photo Library.")
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    private var bottomBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                Button("Add Libraries…") { addLibraries() }
                    .disabled(model.dest == nil)
                Spacer()
                if model.isChecking {
                    Button("Stop Checking") { model.stop() }
                }
                Button("Check All") { model.checkAll() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.dest == nil || !model.destConnected || model.entries.isEmpty)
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

private struct OverviewRow: View {
    let model: OverviewModel
    let entry: OverviewModel.Entry

    private var connected: Bool { model.isConnected(entry) }
    private var isChecking: Bool { model.checking == entry.path }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: status.symbol)
                .font(.title2)
                .foregroundStyle(status.tint)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(entry.name).font(.headline)
                    if let c = entry.counts, connected {
                        Text("\(c.matched.formatted()) of \(c.total.formatted())")
                            .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                if isChecking {
                    let p = model.progress
                    ProgressView(value: p.total > 0 ? Double(p.done) : nil, total: Double(max(p.total, 1)))
                        .frame(maxWidth: 360)
                    Text(checkingText(p)).font(.caption).foregroundStyle(.secondary)
                } else {
                    if let c = entry.counts, c.total > 0, connected {
                        ProgressView(value: Double(c.matched), total: Double(c.total))
                            .frame(maxWidth: 360)
                            .tint(status.tint)
                    }
                    Text(status.text).font(.caption).foregroundStyle(status.tint == .secondary ? .secondary : status.tint)
                    if let checked = entry.checked, connected {
                        Text("Checked \(checked.formatted(.relative(presentation: .named)))")
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                }
            }
            Spacer(minLength: 12)
            actions
        }
        .padding(.vertical, 6)
        .contextMenu {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([entry.url]) }
                .disabled(!connected)
            Divider()
            Button("Remove from Overview") { model.remove(entry) }
                .disabled(isChecking)
        }
        .help(entry.path)
    }

    @ViewBuilder private var actions: some View {
        HStack(spacing: 8) {
            if model.isQueued(entry) {
                Text("Waiting…").font(.caption).foregroundStyle(.secondary)
            } else if !isChecking {
                Button(entry.counts == nil ? "Check" : "Check Again") { model.check(entry) }
                    .disabled(!connected || !model.destConnected)
            }
            if let c = entry.counts, connected, !isChecking {
                if c.missing > 0 {
                    Button("Import \(c.missing.formatted())…") { model.openImport(entry) }
                        .help("Open Import with “\(entry.name)” and only the photos not in “\(c.destName)” yet.")
                }
                if c.matched > 0 || c.editLost + c.review > 0 {
                    Button("Clean Up…") { model.openCleanUp(entry) }
                        .help("Open Clean Up for “\(entry.name)”: it compares again, then lets you remove what’s safely in “\(c.destName)”.")
                }
            }
        }
    }

    private func checkingText(_ p: CleanupModel.Progress) -> String {
        switch p.phase {
        case "opening": "Opening “\(p.library)”…"
        case "reading": "Reading “\(p.library)”: \(p.done.formatted()) of \(p.total.formatted())"
        case "matching": "Matching the two libraries…"
        case "checking": "Checking files: \(p.done.formatted()) of \(p.total.formatted())"
        case "thumbnails": "Finishing…"
        default: "Starting…"
        }
    }

    private var status: (text: String, symbol: String, tint: Color) {
        if !connected {
            return ("Not found. Is its drive connected?", "externaldrive.badge.questionmark", .secondary)
        }
        if let problem = entry.problem { return (problem, "exclamationmark.triangle.fill", .red) }
        guard let c = entry.counts else { return ("Not checked yet", "circle.dashed", .secondary) }
        if c.total == 0 { return ("Empty: nothing left to move", "checkmark.circle.fill", .green) }
        if c.missing > 0 {
            var text = "\(c.missing.formatted()) not in “\(c.destName)” yet"
            if c.editLost + c.review > 0 { text += " · \((c.editLost + c.review).formatted()) need a look" }
            return (text, "arrow.down.circle.fill", .orange)
        }
        if c.editLost + c.review > 0 {
            var parts: [String] = []
            if c.editLost > 0 { parts.append("\(c.editLost.formatted()) arrived without their edit") }
            if c.review > 0 { parts.append("\(c.review.formatted()) need a look") }
            return (parts.joined(separator: " · "), "exclamationmark.circle.fill", .yellow)
        }
        return ("Everything is in “\(c.destName)”: ready to clean up", "checkmark.circle.fill", .green)
    }
}
