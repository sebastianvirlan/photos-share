import SwiftUI

/// Import from an iPhone plugged in by USB, then optionally delete what's safely in the library.
struct IPhoneView: View {
    @Bindable var model: IPhoneModel
    @State private var show: Show = .notInLibrary
    @State private var confirmRemove = false
    @State private var confirmImportDelete = false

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
                    Text("Connect it with a cable and unlock it. For originals (HEIC, not converted JPEGs), set the iPhone’s Settings → Apps → Photos → Transfer to Mac or PC to “Keep Originals”.")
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
                Picker("Show", selection: $show) {
                    ForEach(Show.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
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
                        }
                    }
                    .padding(12)
                }
                .onAppear { if let last = shown.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                .onChange(of: show) { if let last = shown.last { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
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
            Text("Each one is deleted from the iPhone only once Photos has it. Photos edited on the iPhone are left there.")
        }
    }

    private var summary: String {
        let total = model.items.count, have = model.inLibrary.count
        guard model.libraryChecked else { return "\(total) items · checking the library…" }
        return "\(total) items · \(have) already in the library"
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
                Button("Import \(selectedToImport)") {
                    if model.deleteAfterImport && model.canDelete { confirmImportDelete = true } else { model.importSelected() }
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
                        .help("Already in the photo library")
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
