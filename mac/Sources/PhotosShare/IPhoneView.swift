import AppKit
import SwiftUI

/// Import from an iPhone plugged in by USB, then optionally delete what's safely in the library.
struct IPhoneView: View {
    @Bindable var model: IPhoneModel
    @State private var show: Show = .notInLibrary
    @State private var confirmRemove = false
    @State private var confirmImportDelete = false
    @State private var previewing: Previewing?
    @State private var confirmSwitch = false

    struct Previewing: Identifiable { let id: String }

    enum Show: String, CaseIterable, Identifiable {
        case notInLibrary = "Not in Library", inLibrary = "In Library", all = "All"
        var id: String { rawValue }
    }

    var body: some View {
        Group {
            switch model.state {
            case .noDevice:
                ContentUnavailableView {
                    Label("Plug in your iPhone", systemImage: "iphone")
                } description: {
                    Text("Connect it with a cable and unlock it. For originals (HEIC, not converted JPEGs), set the iPhone’s Settings → Apps → Photos → Transfer to Mac or PC to “Keep Originals”.\n\nOr send photos without a cable from the Photos Share app on the iPhone, while this Mac is sharing on the private (Tailscale) link: they go into “\(model.libraryName)” as they arrive.")
                }
            case .restricted(let name):
                ContentUnavailableView("Unlock \(name)", systemImage: "lock.iphone",
                                       description: Text("Unlock the iPhone, and tap Trust if it asks whether to trust this computer."))
            case .loading(let name, let percent):
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Reading the photos on \(name)…" + (percent > 0 ? " \(percent)%" : ""))
                        .foregroundStyle(.secondary)
                }
            case .failed(let message):
                ContentUnavailableView("Couldn’t read the iPhone", systemImage: "exclamationmark.triangle",
                                       description: Text(message))
            case .ready:
                ready
            }
        }
        .frame(minWidth: 820)
        .onAppear { model.start() }
    }

    private var shown: [PhoneItem] {
        switch show {
        case .all: model.items
        case .inLibrary: model.items.filter { model.inLibrary.contains($0.id) }
        case .notInLibrary: model.items.filter { !model.inLibrary.contains($0.id) }
        }
    }

    private var ready: some View {
        VStack(spacing: 0) {
            HStack {
                Label(model.deviceName, systemImage: "iphone").font(.headline)
                Text(summary).foregroundStyle(.secondary)
                Spacer()
                libraryMenu
                Picker("Show", selection: $show) {
                    ForEach(Show.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            if !model.isSystem {
                Label("“\(model.libraryName)” isn’t the System Photo Library, so photos can’t be added to it directly: Photos will quit and reopen with “\(model.libraryName)” to import them, and stays on it afterwards. Live Photos still arrive as Live Photos. To switch Photos back, hold Option while opening it.",
                      systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 16).padding(.bottom, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if InboxModel.shared.added > 0 || InboxModel.shared.lastProblem != nil {
                Label("From the iPhone app: \(InboxModel.shared.added) added"
                      + (InboxModel.shared.lastProblem.map { ". Last problem: \($0)" } ?? ""),
                      systemImage: "arrow.down.circle")
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 16).padding(.bottom, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let problem = model.libraryProblem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).padding(.horizontal, 16).padding(.bottom, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 8)], spacing: 8) {
                        ForEach(shown) { item in
                            PhoneTile(item: item, image: model.thumbnails[item.id],
                                      inLibrary: model.inLibrary.contains(item.id),
                                      selected: model.selection.contains(item.id))
                                .id(item.id)
                                .onAppear { model.thumbnail(for: item) }
                                .onTapGesture { toggle(item) }
                                // Both clicks of a double-click toggle (cancelling out), so single
                                // clicks stay instant; the double-click then opens the preview.
                                .simultaneousGesture(TapGesture(count: 2).onEnded {
                                    previewing = Previewing(id: item.id)
                                })
                        }
                    }
                    .padding(12)
                }
                .onAppear { if let last = shown.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                .onChange(of: show) { if let last = shown.last { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
        .sheet(item: $previewing) { p in
            PhonePreview(model: model, items: shown, id: p.id) { toggle($0) }
        }
        .alert("Delete \(model.removableInLibrary.count) from the iPhone?", isPresented: $confirmRemove) {
            Button("Check and Delete", role: .destructive) { model.removeAlreadyImported() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Each one is copied off the iPhone first and compared with the photo library (Photos’ own fingerprint; name and size for videos). Only exact matches are deleted. Photos edited on the iPhone are left there.")
        }
        .alert("Import \(selectedToImport) and then delete them from the iPhone?", isPresented: $confirmImportDelete) {
            Button("Import and Delete", role: .destructive) { model.importSelected() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text((model.isSystem ? "" : "Photos will quit and reopen with “\(model.libraryName)” to import them. ")
                 + "Each one is deleted from the iPhone only once “\(model.libraryName)” is confirmed to have it. Photos edited on the iPhone are left there.")
        }
        .alert("Import \(selectedToImport) into “\(model.libraryName)”?", isPresented: $confirmSwitch) {
            Button("Import") { model.importSelected() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Photos will quit and reopen with “\(model.libraryName)” to import them, and stays on it afterwards.")
        }
    }

    private var libraryMenu: some View {
        Menu {
            Button("System Photo Library") { model.setLibrary(nil) }
            Button("Choose a Library…") { chooseLibrary() }
        } label: {
            Label(model.libraryName, systemImage: model.isSystem ? "photo.on.rectangle" : "photo.stack")
        }
        .fixedSize()
        .disabled(model.busy)
        .help("The library to check against and import into")
    }

    private func chooseLibrary() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true          // a .photoslibrary is a package, shown as a file
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.init(filenameExtension: "photoslibrary")!]
        panel.message = "Choose the library to import the iPhone’s photos into."
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.setLibrary(url)
    }

    private var summary: String {
        let total = model.items.count, have = model.inLibrary.count
        guard model.libraryChecked else { return "\(total) items · checking the library…" }
        return "\(total) items · \(have) already in “\(model.libraryName)”"
    }

    private var selectedToImport: Int {
        model.items.filter { model.selection.contains($0.id) && !model.inLibrary.contains($0.id) }.count
    }

    private func toggle(_ item: PhoneItem) {
        guard !model.busy, !model.inLibrary.contains(item.id) else { return }
        if model.selection.contains(item.id) { model.selection.remove(item.id) } else { model.selection.insert(item.id) }
    }

    private var bottomBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                if let activity = model.activity {
                    ProgressView().controlSize(.small)
                    Text(activity)
                } else if let report = model.report {
                    Text(report).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                } else {
                    Text(selectedToImport == 0 ? "Click photos to choose them." : "\(selectedToImport) selected")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Select All Not in Library") {
                    model.selection = Set(model.items.filter { !model.inLibrary.contains($0.id) }.map(\.id))
                }
                .disabled(model.busy || !model.libraryChecked)
                if model.canDelete {
                    Button("Delete Imported from iPhone…") { confirmRemove = true }
                        .disabled(model.busy || model.removableInLibrary.isEmpty)
                    Toggle("Delete from iPhone after importing", isOn: $model.deleteAfterImport)
                }
                Button(model.isSystem ? "Import \(selectedToImport)" : "Import \(selectedToImport) into “\(model.libraryName)”") {
                    if model.deleteAfterImport && model.canDelete { confirmImportDelete = true }
                    else if !model.isSystem { confirmSwitch = true }
                    else { model.importSelected() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.busy || selectedToImport == 0 || !model.libraryChecked)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .background(.bar)
    }
}

private struct PhoneTile: View {
    let item: PhoneItem
    let image: NSImage?
    let inLibrary: Bool
    let selected: Bool

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    Rectangle().fill(.quaternary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .topTrailing) {
                if inLibrary {
                    Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .green).font(.title3).padding(6)
                        .help("Already in the library")
                } else if selected {
                    Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.accentColor).font(.title3).padding(6)
                }
            }
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 4) {
                    if item.isVideo { Image(systemName: "video.fill") }
                    if item.isLive { Image(systemName: "livephoto") }
                    if item.isEdited { Image(systemName: "slider.horizontal.3").help("Edited on the iPhone: the edits aren’t imported, and it isn’t deleted from the iPhone") }
                }
                .font(.caption).foregroundStyle(.white).shadow(radius: 2).padding(6)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 3)
            }
            .opacity(inLibrary ? 0.55 : 1)
            .contentShape(Rectangle())
            .help(item.name)
    }
}

/// Large view of one iPhone photo (double-click). ← → to move, Space to select, Esc to close.
private struct PhonePreview: View {
    let model: IPhoneModel
    let items: [PhoneItem]
    @State var id: String
    let toggle: (PhoneItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var file: URL?
    @State private var loading = false

    private var index: Int? { items.firstIndex { $0.id == id } }
    private var item: PhoneItem? { index.map { items[$0] } }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                if let item {
                    if item.isVideo, let file {
                        VideoView(url: file)
                    } else {
                        // The thumbnail straight away, the full photo over it once copied.
                        if let thumb = model.thumbnails[item.id] {
                            Image(nsImage: thumb).resizable().aspectRatio(contentMode: .fit)
                        }
                        if let file, !item.isVideo {
                            Thumbnail(path: file.path, maxPixels: 2400, fill: false, background: false)
                        }
                    }
                    if loading && file == nil {
                        ProgressView().controlSize(.large).padding()
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            bar
        }
        .frame(minWidth: 820, idealWidth: 1100, minHeight: 620, idealHeight: 820)
        .task(id: id) {
            file = nil
            guard let item else { return }
            loading = true
            file = await model.previewFile(item)
            loading = false
        }
    }

    private var bar: some View {
        HStack(spacing: 12) {
            Button { move(-1) } label: { Image(systemName: "chevron.left") }
                .keyboardShortcut(.leftArrow, modifiers: [])
                .disabled((index ?? 0) == 0)
            Button { move(1) } label: { Image(systemName: "chevron.right") }
                .keyboardShortcut(.rightArrow, modifiers: [])
                .disabled((index ?? 0) >= items.count - 1)
            if let item {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).font(.headline).textSelection(.enabled)
                    Text(details(item)).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let i = index { Text("\(i + 1) of \(items.count)").foregroundStyle(.secondary) }
            if let item, !model.inLibrary.contains(item.id) {
                let selected = model.selection.contains(item.id)
                Button { toggle(item) } label: {
                    Label(selected ? "Selected" : "Select", systemImage: selected ? "checkmark.circle.fill" : "circle")
                        .frame(minWidth: 90)
                }
                .keyboardShortcut(.space, modifiers: [])
                .buttonStyle(.borderedProminent)
                .tint(selected ? .accentColor : .gray)
                .help("Space")
                .disabled(model.busy)
            }
            Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
    }

    private func details(_ item: PhoneItem) -> String {
        var parts: [String] = []
        if let d = item.date { parts.append(d.formatted(date: .abbreviated, time: .shortened)) }
        parts.append(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
        if item.isVideo { parts.append("Video") }
        if item.isLive { parts.append("Live Photo") }
        if item.isEdited { parts.append("Edited on the iPhone") }
        if model.inLibrary.contains(item.id) { parts.append("Already in “\(model.libraryName)”") }
        return parts.joined(separator: " · ")
    }

    private func move(_ step: Int) {
        guard let i = index, items.indices.contains(i + step) else { return }
        id = items[i + step].id
    }
}
