import AppKit
import ServiceManagement
import SwiftUI

struct ShareView: View {
    @Bindable var model: ShareModel
    @State private var password = ""
    @State private var passwordSaved = false

    var body: some View {
        Form {
            Section {
                ForEach(model.paths, id: \.self) { path in
                    let url = URL(fileURLWithPath: path)
                    let isLibrary = path.hasSuffix(".photoslibrary")
                    let found = FileManager.default.fileExists(atPath: path)
                    LabeledContent {
                        Button("Remove", systemImage: "minus.circle") { model.paths.removeAll { $0 == path } }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .disabled(model.isActive)
                            .help("Stop sharing this one")
                    } label: {
                        Label(url.deletingPathExtension().lastPathComponent,
                              systemImage: isLibrary ? "photo.stack" : "folder")
                        Text(found ? (isLibrary ? path : "Every library in this folder · \(path)")
                                   : "Not found (drive not connected?) · \(path)")
                            .font(.caption).foregroundStyle(found ? Color.secondary : Color.orange)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                if model.paths.isEmpty {
                    Text("Add the Photos libraries to share, or folders that hold them.")
                        .foregroundStyle(.secondary)
                }
                Button("Add Libraries…") { choose() }.disabled(model.isActive)
            } header: {
                Text("Libraries")
            } footer: {
                if model.paths.count > 1 || model.paths.contains(where: { !$0.hasSuffix(".photoslibrary") }) {
                    Text("Viewers see each library separately, in the iPhone app and on the website.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Who can see it") {
                Picker("Access", selection: $model.mode) {
                    ForEach(AccessMode.allCases) { m in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(m.title)
                            Text(m.detail).font(.caption).foregroundStyle(.secondary)
                        }.tag(m)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .disabled(model.isActive)
            }

            Section("Options") {
                Toggle("Require a password", isOn: $model.requirePassword)
                    .disabled(model.isActive || model.mode == .funnel)
                Toggle(isOn: $model.hidden) {
                    Text("Include hidden photos")
                    Text("Shown only under “Hidden”, as in Photos.")
                }
                Toggle("Show screenshots", isOn: $model.screenshots)
                Toggle("Allow downloads (with edits, or the original)", isOn: $model.downloads)
                Toggle(isOn: $model.convertVideo) {
                    Text("Smaller copies of large videos away from home")
                    Text("Made when first played, and kept within 20 GB. On this Mac’s network, videos play as they are.")
                }
                Toggle("Keep this Mac awake while sharing", isOn: $model.keepAwake)
            }
            .disabled(model.isActive)

            Section("When this Mac starts") {
                Toggle(isOn: Binding(get: { model.openAtLogin }, set: { model.setOpenAtLogin($0) })) {
                    Text("Open Photos Share at login")
                    Text("Photos sent from the iPhone app are added whenever the app is open.")
                }
                Toggle(isOn: $model.startOnLaunch) {
                    Text("Start sharing when Photos Share opens")
                    Text("Waits for the library’s drive to connect, for up to three minutes.")
                }
                .disabled(model.paths.isEmpty)
                Toggle("Show sharing in the menu bar", isOn: $model.showInMenuBar)
                if model.openAtLoginStatus == .requiresApproval {
                    LabeledContent {
                        Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                    } label: {
                        Text("Allow Photos Share in System Settings → General → Login Items.")
                            .foregroundStyle(.orange)
                    }
                }
                if let problem = model.loginItemProblem {
                    Text(problem).font(.caption).foregroundStyle(.red)
                }
            }
            .onAppear { model.refreshLoginItem() }

            if model.needsPassword {
                Section("Password for viewers") {
                    HStack {
                        SecureField(model.hasPassword ? "Saved. Type to change it" : "At least 8 characters",
                                    text: $password)
                        Button("Save") {
                            model.savePassword(password)
                            password = ""
                            passwordSaved = true
                        }
                        .disabled(password.count < 8)
                    }
                    Text(passwordSaved ? "Saved in your Keychain. Changing it signs viewers out."
                         : "Viewers enter it once per device.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

        }
        .formStyle(.grouped)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        // Always in view, however long the form gets.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                HStack(spacing: 12) {
                    status
                    Spacer()
                    if model.isRunning {
                        Button("Copy Link") { model.copyLink() }
                        Button("Open") { model.openLink() }
                    }
                    if model.isActive {
                        Button("Stop Sharing", role: .destructive) { model.stop() }
                            .controlSize(.large)
                    } else {
                        Button("Start Sharing") { model.start() }
                            .keyboardShortcut(.defaultAction)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .disabled(model.paths.isEmpty || (model.needsPassword && !model.hasPassword))
                    }
                }
                .padding(.horizontal, 24).padding(.vertical, 14)
            }
            .background(.bar)
        }
    }

    @ViewBuilder private var status: some View {
        switch model.state {
        case .stopped:
            Label("Not sharing", systemImage: "circle").foregroundStyle(.secondary)
        case .starting:
            HStack { ProgressView().controlSize(.small); Text("Starting…") }
        case .running(let url):
            VStack(alignment: .leading, spacing: 4) {
                Label("Sharing", systemImage: "dot.radiowaves.left.and.right").foregroundStyle(.green)
                Text(url).font(.body.monospaced()).textSelection(.enabled)
                if model.mode == .funnel {
                    Text("Public link: anyone who has it reaches the password page.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                .textSelection(.enabled)
        }
    }

    /// Adds libraries, or folders whose libraries are all shared (several at once with ⌘-click).
    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true      // a .photoslibrary is a package, shown as a file
        panel.allowsMultipleSelection = true
        panel.message = "Choose Photos libraries, or folders that contain several."
        panel.prompt = "Add"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        var rejected: [String] = []
        for url in panel.urls {
            let isLibrary = url.pathExtension == "photoslibrary"
            let hasLibraries = (try? FileManager.default.contentsOfDirectory(atPath: url.path))?
                .contains { $0.hasSuffix(".photoslibrary") } ?? false
            if isLibrary || hasLibraries {
                if !model.paths.contains(url.path) { model.paths.append(url.path) }
            } else {
                rejected.append(url.lastPathComponent)
            }
        }
        if !rejected.isEmpty {
            let alert = NSAlert()
            alert.messageText = rejected.count == 1 ? "Not a Photos library" : "Not Photos libraries"
            alert.informativeText = rejected.map { "“\($0)”" }.joined(separator: ", ")
                + " isn’t a .photoslibrary and doesn’t contain any."
            alert.runModal()
        }
    }
}
