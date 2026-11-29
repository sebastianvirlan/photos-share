import SwiftUI

/// The pictures in more than one library, each with its copies: click the copy to keep, tick
/// the picture, and Remove takes the other copies away.
struct PicturesInSeveral: View {
    let model: AcrossModel
    let lib: AcrossLibrary
    @State private var showAll = false
    @AppStorage("acrossExactOnly") private var exactOnly = true

    /// The pictures shown: only these can be ticked, so Remove never acts on hidden ones.
    private func shown(_ r: AcrossReport) -> [Int] {
        r.groups.indices.filter { g in
            (showAll || r.groups[g].copies.contains { $0.path == lib.path }) && (!exactOnly || r.groups[g].exact)
        }
    }

    private func untickHidden() {
        guard let r = model.report else { return }
        model.chosen.formIntersection(shown(r))
    }

    var body: some View {
        if let r = model.report, !r.groups.isEmpty {
            let shown = shown(r)
            content(r, shown)
                .onChange(of: exactOnly) { untickHidden() }
                .onChange(of: showAll) { untickHidden() }
                .onChange(of: lib.id) { untickHidden() }
        }
    }

    private func content(_ r: AcrossReport, _ shown: [Int]) -> some View {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Text("In more than one library (\(shown.count.formatted()))")
                        .font(.subheadline.weight(.semibold))
                        .fixedSize()
                    Picker("Show", selection: $showAll) {
                        Text("With “\(lib.name)”").tag(false)
                        Text("All").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Toggle("Exact copies only", isOn: $exactOnly)
                        .toggleStyle(.checkbox)
                        .help("The same original file in each library, with no copy edited. Off: also pictures edited in one library, and ones matched by name, size and date.")
                        .fixedSize()
                    Spacer()
                }
                HStack(spacing: 12) {
                    let present = r.libraries.filter { l in shown.contains { g in r.groups[g].copies.contains { $0.path == l.path } } }
                    Menu("Keep All In") {
                        ForEach(present) { l in
                            Button(l.name) { model.keepAll(in: l, among: shown) }
                        }
                    }
                    .fixedSize()
                    .help("Keep every picture shown here in this library (where it has a copy), and tick them.")
                    Button("Select All") { model.chosen.formUnion(shown) }
                    Button("Select None") { model.chosen.subtract(shown) }
                }
                if shown.isEmpty {
                    Text(exactOnly ? "No exact copies to show. Turn off “Exact copies only” to see the rest."
                         : "“\(lib.name)” shares no pictures with the other libraries.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Click the copy to keep, tick the pictures to tidy, then Remove at the bottom.")
                        .font(.caption).foregroundStyle(.secondary)
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(shown, id: \.self) { g in
                            AcrossGroupCard(model: model, index: g, group: r.groups[g])
                        }
                    }
                }
            }
    }
}

private struct AcrossGroupCard: View {
    let model: AcrossModel
    let index: Int
    let group: AcrossGroup

    var body: some View {
        let chosen = model.chosen.contains(index)
        let keep = model.keep(index)
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { chosen },
                                 set: { if $0 { model.chosen.insert(index) } else { model.chosen.remove(index) } })) {
                Text(Set(group.copies.map(\.library)).sorted().joined(separator: " · ")).font(.headline)
            }
            .toggleStyle(.checkbox)
            Text(group.kind).font(.caption).foregroundStyle(group.exact ? Color.secondary : Color.orange)
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(group.copies) { c in
                        AcrossCopyTile(copy: c, keep: c.id == keep, removing: chosen && c.id != keep)
                            .onTapGesture { model.choose(c, in: index) }
                    }
                }
                .padding(.bottom, 4)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(chosen ? 0.7 : 0.35)))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(chosen ? Color.accentColor.opacity(0.6) : .clear, lineWidth: 1.5))
    }
}

private struct AcrossCopyTile: View {
    let copy: AcrossCopy
    let keep: Bool
    let removing: Bool
    private let size: CGFloat = 120

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Thumbnail(path: copy.thumb, maxPixels: 260)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .opacity(removing ? 0.55 : 1)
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
            Text(copy.name ?? copy.uuid).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            Text(String(copy.date.prefix(16)).replacingOccurrences(of: "T", with: " "))
                .font(.caption2).foregroundStyle(.secondary)
            if copy.marked {
                Text("Already marked to delete").font(.caption2).foregroundStyle(.orange)
            }
        }
        .frame(width: size, alignment: .leading)
        .contentShape(Rectangle())
        .help(copy.marked ? "This copy is in a “safe to delete” album already, so it can’t be the one kept."
              : "Click to keep this copy (in “\(copy.library)”)")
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
