import AppKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

struct PreferencesView: View {
    @ObservedObject var model: Monitor

    var body: some View {
        TabView {
            GeneralSettings(model: model).tabItem { Label("General", systemImage: "gearshape") }
            ProvidersSettings(model: model).tabItem { Label("Providers", systemImage: "square.stack.3d.up") }
            Form {
                Picker("Percentage display", selection: Binding(get: { model.preferences.mode }, set: { mode in
                    model.update { $0.mode = mode }
                })) {
                    ForEach(PercentageMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Toggle("Compact menu bar layout", isOn: preference(\.compact))
            }
            .formStyle(.grouped)
            .tabItem { Label("Display", systemImage: "menubar.rectangle") }
            Form {
                if let message = model.notificationPermissionMessage {
                    Section {
                        Text(message).foregroundStyle(.secondary)
                        Button("Open Notifications Settings", action: model.openNotificationSettings)
                    }
                }
                ForEach(model.preferences.order) { provider in
                    Section(provider.name) {
                        Toggle("Notify when remaining quota crosses the threshold", isOn: Binding(
                            get: { model.preferences[provider].notify },
                            set: { value in model.update { $0[provider].notify = value } }))
                        Stepper(value: Binding(get: { model.preferences[provider].threshold },
                                               set: { value in model.update { $0[provider].threshold = value } }),
                                in: 1...99) {
                            Text("Threshold · \(model.preferences[provider].threshold)% remaining").monospacedDigit()
                        }
                        .disabled(!model.preferences[provider].notify)
                    }
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Notifications", systemImage: "bell") }
            AboutView().tabItem { Label("About", systemImage: "info.circle") }
        }
        .padding(12)
        .frame(minWidth: 600, minHeight: 480)
    }

    private func preference(_ key: WritableKeyPath<Preferences, Bool>) -> Binding<Bool> {
        Binding(get: { model.preferences[keyPath: key] }, set: { value in model.update { $0[keyPath: key] = value } })
    }
}

struct GeneralSettings: View {
    @ObservedObject var model: Monitor
    @StateObject private var editor = IntervalEditor()

    private final class IntervalEditor: ObservableObject {
        @Published var unit: IntervalUnit = .minutes
        @Published var value = "3"
    }

    private var candidate: Int? { Int(editor.value).flatMap(editor.unit.duration(for:)) }
    private var changePending: Bool { candidate != model.preferences.interval || editor.unit != model.preferences.unit }

    var body: some View {
        Form {
            Section("Refresh") {
                Toggle("Automatic refresh", isOn: Binding(get: { model.preferences.automatic },
                    set: { value in model.update { $0.automatic = value } }))
                VStack(alignment: .leading, spacing: 8) {
                    Text("Polling interval").fontWeight(.medium)
                    HStack {
                        Slider(value: Binding(get: {
                            let displayed = Int(editor.value) ?? editor.unit.value(for: model.preferences.interval)
                            return Double(min(editor.unit.range.upperBound, max(editor.unit.range.lowerBound, displayed)))
                        }, set: { editor.value = String(Int($0)) }), in: Double(editor.unit.range.lowerBound)...Double(editor.unit.range.upperBound),
                               step: 1, label: { Text("Polling interval") })
                            .labelsHidden()
                        TextField("Polling interval value", text: $editor.value)
                            .labelsHidden().frame(width: 57).monospacedDigit()
                            .onSubmit(apply)
                        Picker("Unit", selection: Binding(get: { editor.unit }, set: { newUnit in
                            let effective = candidate ?? model.preferences.interval
                            editor.unit = newUnit
                            editor.value = String(newUnit.value(for: effective))
                            if candidate == model.preferences.interval { apply() }
                        })) {
                            ForEach(IntervalUnit.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                        }
                        .labelsHidden()
                        .frame(width: 100)
                    }
                    HStack {
                        if let candidate {
                            Text(changePending ? "Effective after Apply · \(Self.duration(candidate))" :
                                 "Effective interval · \(Self.duration(candidate))")
                        } else {
                            Text("Enter a whole number from \(editor.unit.range.lowerBound) to \(editor.unit.range.upperBound).")
                        }
                        Spacer()
                        Button("Apply", action: apply).disabled(candidate == nil || !changePending)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Toggle("Refresh when the menu opens", isOn: Binding(get: { model.preferences.refreshOnOpen },
                    set: { value in model.update { $0.refreshOnOpen = value } }))
                    .disabled(!model.preferences.automatic)
            }
            Section("Startup") {
                Toggle("Launch at login", isOn: Binding(
                    get: { model.loginStatus == .enabled || model.loginStatus == .requiresApproval },
                    set: model.setLogin))
                    .disabled(model.mock)
                if model.loginStatus == .requiresApproval {
                    Button("Open Login Items Settings") { SMAppService.openSystemSettingsLoginItems() }
                }
                Text(loginStatusText).font(.caption).foregroundStyle(.secondary)
                if let error = model.loginError { Text(error).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            editor.unit = model.preferences.unit
            editor.value = String(editor.unit.value(for: model.preferences.interval))
        }
    }

    private var loginStatusText: String {
        switch model.loginStatus {
        case .enabled: "Registered and enabled"
        case .requiresApproval: "Waiting for approval in System Settings"
        case .notRegistered: "Unregistered"
        case .notFound: "macOS could not find the app for login registration."
        @unknown default: "Login item status unavailable"
        }
    }

    private func apply() {
        guard let candidate else { return }
        model.update { $0.interval = candidate; $0.unit = editor.unit }
    }

    private static func duration(_ seconds: Int) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
    }
}

struct ProvidersSettings: View {
    @ObservedObject var model: Monitor

    var body: some View {
        Form {
            Section("Provider Order") {
                ForEach(model.preferences.order) { provider in
                    HStack {
                        ProviderIcon(provider: provider)
                        Text(provider.name)
                        Spacer()
                        ProviderMoveButtons(provider: provider, model: model)
                    }
                }
            }
            ForEach(model.preferences.order) { provider in
                ProviderSettingsSection(provider: provider, model: model)
            }
        }
        .formStyle(.grouped)
    }
}

struct ProviderSettingsSection: View {
    let provider: Provider
    @ObservedObject var model: Monitor

    var body: some View {
        Section {
            Toggle("Enable \(provider.name)", isOn: Binding(
                get: { model.preferences[provider].enabled },
                set: { enabled in model.update { $0[provider].enabled = enabled } }))
            VStack(alignment: .leading, spacing: 6) {
                Text(model.paths[provider]?.path ?? (model.mock ? "Mock executable" : "Executable unavailable"))
                    .font(.caption.monospaced()).textSelection(.enabled)
                if let snapshot = model.live[provider] {
                    let version = snapshot.version.map { " · \($0)" } ?? ""
                    Text("\(snapshot.source)\(version) · \(snapshot.observed.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(model.status[provider] ?? "No connection check yet.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Choose Executable…", action: choose).disabled(model.mock)
                    Button("Detect Automatically") { model.update { $0[provider].path = nil } }
                        .disabled(model.preferences[provider].path == nil || model.mock)
                    Button("Check Connection") { model.checkConnection(provider) }
                        .disabled(!model.preferences[provider].enabled || model.refreshing.contains(provider))
                }
            }
            Picker("Menu bar quota", selection: Binding(get: { model.preferences[provider].selection ?? "" },
                set: { key in model.update { $0[provider].selection = key.isEmpty ? nil : key } })) {
                let snapshot = model.live[provider]
                let defaultTitle = snapshot?.window(selection: nil)?.title
                Text(defaultTitle.map { "Automatic · \($0)" } ?? "Automatic").tag("")
                ForEach(snapshot?.windows ?? []) { window in Text(window.title).tag(window.id) }
                if let key = model.preferences[provider].selection, snapshot?.window(selection: key) == nil {
                    Text("Saved selection · unavailable").tag(key)
                }
            }
            if provider == .claude && !model.mock { ClaudeSetupView() }
        } header: {
            HStack {
                ProviderIcon(provider: provider)
                Text(provider.name)
            }
        }
    }

    private func choose() {
        let chooser = NSOpenPanel()
        chooser.title = "Choose \(provider.name) executable"
        chooser.canChooseDirectories = false
        chooser.canChooseFiles = true
        chooser.showsHiddenFiles = true
        guard chooser.runModal() == .OK, let path = chooser.url?.path else { return }
        model.update { $0[provider].path = path }
    }
}

private struct ProviderMoveButtons: View {
    let provider: Provider
    @ObservedObject var model: Monitor

    var body: some View {
        HStack(spacing: 10) {
            Button { model.move(provider, by: -1) } label: { Image(systemName: "arrow.up") }
                .accessibilityLabel("Move \(provider.name) up")
                .disabled(!model.canMove(provider, by: -1))
            Button { model.move(provider, by: 1) } label: { Image(systemName: "arrow.down") }
                .accessibilityLabel("Move \(provider.name) down")
                .disabled(!model.canMove(provider, by: 1))
        }
        .buttonStyle(.borderless)
    }
}

struct ClaudeSetupView: View {
    @StateObject private var editor = SetupEditor()

    private final class SetupEditor: ObservableObject {
        @Published var installed = false
        @Published var proposed: String?
        @Published var message: String?
        @Published var showManual = false
        @Published var confirmRemoval = false
    }
    private var setup: ClaudeSetup { .current }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                if editor.installed {
                    Button("Remove Status Line…") { editor.confirmRemoval = true }
                } else {
                    Button("Set Up Status Line…") {
                        do { editor.proposed = try setup.preview(); editor.message = nil }
                        catch { editor.message = error.localizedDescription; editor.showManual = true }
                    }
                }
                Button(editor.showManual ? "Hide Manual Setup" : "Manual Setup") { editor.showManual.toggle() }
            }
            if let message = editor.message { Text(message).font(.caption).foregroundStyle(.secondary) }
            if editor.showManual {
                Text("Configure the following command as the statusLine in your active Claude settings. If you already have a status line, pass the same original JSON to both commands and keep the output and exit status of your existing command.")
                    .font(.caption)
                Text(setup.manualCommand).font(.caption.monospaced()).textSelection(.enabled)
                Text("Settings file · \(setup.settingsURL.path)").font(.caption).textSelection(.enabled)
            }
        }
        .onAppear { editor.installed = setup.installed }
        .sheet(isPresented: Binding(get: { editor.proposed != nil }, set: { if !$0 { editor.proposed = nil } })) {
            if let proposed = editor.proposed {
                VStack(alignment: .leading, spacing: 13) {
                    Text("Install Claude Status Line").font(.headline)
                    Text("RemAInder will update \(setup.settingsURL.path). Review the command before installing.")
                    ScrollView { Text(proposed).font(.caption.monospaced()).textSelection(.enabled) }.frame(maxHeight: 130)
                    HStack {
                        Spacer()
                        Button("Cancel", role: .cancel) { editor.proposed = nil }
                        Button("Install") {
                            perform { try setup.install(expectedCommand: proposed) }
                            editor.proposed = nil
                        }
                        .keyboardShortcut(.defaultAction)
                    }
                }
                .padding(22).frame(width: 500)
            }
        }
        .confirmationDialog("Remove RemAInder from Claude’s status line?", isPresented: $editor.confirmRemoval) {
            Button("Remove") { perform { try setup.uninstall() } }
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action(); editor.message = nil }
        catch { editor.message = error.localizedDescription; editor.showManual = true }
        editor.installed = setup.installed
    }
}
