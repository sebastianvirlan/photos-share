import MapKit
import SwiftUI

/// A photo's details, as Info in Photos: when and where, the file, and the camera.
struct InfoSheet: View {
    @Environment(AppModel.self) private var app
    let libraryID: String
    let asset: Asset
    @State private var info: PhotoInfo?
    @State private var failed = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let d = asset.date {
                        LabeledContent(d.formatted(date: .complete, time: .omitted),
                                       value: d.formatted(date: .omitted, time: .shortened))
                    }
                    if let place = asset.place { Label(place, systemImage: "mappin.and.ellipse") }
                }
                Section("File") {
                    if let name = info?.name { Text(name).textSelection(.enabled) }
                    Text(size)
                    if info?.edited == true { Label("Edited", systemImage: "slider.horizontal.3") }
                    if asset.isLive && !asset.isVideo { Label("Live Photo", systemImage: "livephoto") }
                }
                if let info, info.camera != nil || info.lens != nil || !settings(info).isEmpty {
                    Section("Camera") {
                        if let camera = info.camera { Text(camera) }
                        if let lens = info.lens { Text(lens).foregroundStyle(.secondary) }
                        let line = settings(info)
                        if !line.isEmpty { Text(line).monospacedDigit() }
                    }
                }
                if failed {
                    Text("The Mac’s Photos Share doesn’t send more details yet. Update it to see the file and camera.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let g = asset.g, g.count == 2 {
                    let spot = CLLocationCoordinate2D(latitude: g[0], longitude: g[1])
                    Section {
                        Map(initialPosition: .region(MKCoordinateRegion(center: spot, latitudinalMeters: 2000,
                                                                         longitudinalMeters: 2000))) {
                            Marker(asset.place ?? "", coordinate: spot)
                        }
                        .frame(height: 200)
                        .listRowInsets(EdgeInsets())
                    }
                }
            }
            .navigationTitle("Info")
            .navigationBarTitleDisplayMode(.inline)
        }
        .task(id: asset.id) {
            guard let api = app.api else { return }
            do { info = try await api.photoInfo(libraryID, asset.u) } catch { failed = true }
        }
    }

    /// "12 MP · 4032 × 3024 · 2.4 MB"
    private var size: String {
        let w = info?.width ?? asset.w, h = info?.height ?? asset.h
        var parts: [String] = []
        if !asset.isVideo, w * h >= 1_000_000 {
            parts.append("\(Int((Double(w * h) / 1_000_000).rounded())) MP")
        }
        if w * h > 0 { parts.append("\(w) × \(h)") }
        if let bytes = info?.bytes { parts.append(bytes.formatted(.byteCount(style: .file))) }
        if asset.isVideo, let seconds = info?.duration {
            parts.append(Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond)))
        }
        return parts.joined(separator: " · ")
    }

    /// "ISO 64 · 24 mm · ƒ1.8 · 1/120 s", or for videos "30 fps · HEVC"
    private func settings(_ i: PhotoInfo) -> String {
        var parts: [String] = []
        if let iso = i.iso { parts.append("ISO \(iso)") }
        if let f = i.focal { parts.append("\(f.formatted(.number.precision(.fractionLength(0...1)))) mm") }
        if let a = i.aperture { parts.append("ƒ\(a.formatted(.number.precision(.fractionLength(0...1))))") }
        if let s = i.shutter, s > 0 {
            parts.append(s >= 1 ? "\(s.formatted(.number.precision(.fractionLength(0...1)))) s" : "1/\(Int((1 / s).rounded())) s")
        }
        if asset.isVideo {
            if let fps = i.fps { parts.append("\(Int(fps.rounded())) fps") }
            if let codec = i.codec { parts.append(codec) }
        }
        return parts.joined(separator: " · ")
    }
}
