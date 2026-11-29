import SwiftUI

/// Every picture found in more than one library, one row each: its copies side by side, the one
/// kept marked. Click a copy to keep that one; untick a row to leave the picture alone.
struct PictureList: View {
    @Bindable var model: AcrossModel
    let report: AcrossReport

    var body: some View {
        let shown = model.shown
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                Text("In more than one library (\(shown.count.formatted()))")
                    .font(.headline).fixedSize()
                Picker("Show", selection: $model.showLibrary) {
                    Text("All libraries").tag(String?.none)
                    Divider()
                    ForEach(report.libraries) { lib in Text(lib.name).tag(String?.some(lib.path)) }
                }
                .fixedSize()
                Toggle("Exact copies only", isOn: $model.exactOnly)
                    .toggleStyle(.checkbox)
                    .fixedSize()
                    .help("The same original file in each library, with no copy edited. Off: also pictures edited in one library, and ones matched by name, size and date.")
                Spacer()
                Menu("Keep All In") {
                    ForEach(report.libraries.filter { lib in shown.contains { g in
                        report.groups[g].copies.contains { $0.path == lib.path } } }) { lib in
                        Button(lib.name) { model.keepAll(in: lib) }
                    }
                }
                .fixedSize()
                .disabled(shown.isEmpty)
                .help("Keep every picture listed in this library, where it has a copy.")
            }
            .padding(.horizontal, 24).padding(.vertical, 10)
            Divider()
            if shown.isEmpty {
                ContentUnavailableView(report.groups.isEmpty ? "No picture is in more than one library"
                                       : "Nothing to show",
                                       systemImage: "checkmark.circle",
                                       description: Text(report.groups.isEmpty ? "Every picture is in one library only."
                                                         : "Change what’s shown above to see the rest."))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(shown, id: \.self) { g in
                            PictureRow(model: model, index: g, group: report.groups[g])
                            Divider()
                        }
                    }
                    .padding(.horizontal, 24)
                }
            }
        }
    }
}

private struct PictureRow: View {
    let model: AcrossModel
    let index: Int
    let group: AcrossGroup

    var body: some View {
        let included = model.isIncluded(index)
        let keep = model.keep(index)
        let first = group.copies[0]
        HStack(alignment: .top, spacing: 14) {
            Toggle("", isOn: Binding(get: { included }, set: { model.setIncluded(index, $0) }))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .padding(.top, 40)
                .help(included ? "Untick to leave this picture alone" : "Tick to keep only the chosen copy")
            VStack(alignment: .leading, spacing: 3) {
                Text(first.name ?? first.uuid).font(.callout.weight(.medium)).lineLimit(1)
                Text(String(first.date.prefix(16)).replacingOccurrences(of: "T", with: " "))
                    .font(.caption).foregroundStyle(.secondary)
                Text(group.kind).font(.caption).foregroundStyle(group.exact ? Color.secondary : Color.orange)
            }
            .frame(width: 190, alignment: .leading)
            .padding(.top, 4)
            HStack(alignment: .top, spacing: 10) {
                ForEach(group.copies) { c in
                    AcrossCopyTile(copy: c, keep: c.id == keep, removing: included && c.id != keep)
                        .onTapGesture { model.choose(c, in: index) }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 10)
        .opacity(included ? 1 : 0.6)
    }
}

private struct AcrossCopyTile: View {
    let copy: AcrossCopy
    let keep: Bool
    let removing: Bool
    private let size: CGFloat = 96

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Thumbnail(path: copy.thumb, maxPixels: 220)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .opacity(removing ? 0.5 : 1)
                .overlay(alignment: .topLeading) {
                    if keep {
                        tag("Keep", "checkmark.circle.fill", .green)
                    } else if removing {
                        tag("Remove", "trash.fill", .red)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    HStack(spacing: 4) {
                        if copy.edited { Image(systemName: "pencil").help("Edited in Photos") }
                        if copy.hidden { Image(systemName: "eye.slash.fill").help("Hidden") }
                    }
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.6), radius: 2).padding(6)
                }
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(keep ? Color.green : .clear, lineWidth: 3))
            Text(copy.library).font(.caption.weight(.semibold)).lineLimit(1)
        }
        .frame(width: size, alignment: .leading)
        .contentShape(Rectangle())
        .help("Click to keep the copy in “\(copy.library)”")
    }

    private func tag(_ text: String, _ symbol: String, _ color: Color) -> some View {
        Label(text, systemImage: symbol)
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(color, in: Capsule())
            .foregroundStyle(.white)
            .padding(5)
    }
}
