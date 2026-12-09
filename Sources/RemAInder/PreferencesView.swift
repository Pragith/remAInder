import AppKit
import ServiceManagement
import SwiftUI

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
                        IconButton(symbol: "gearshape", title: "Open Notifications settings", action: model.openNotificationSettings)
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
                            Text(changePending ? "Pending interval · \(Self.duration(candidate))" :
                                 "Effective interval · \(Self.duration(candidate))")
                        } else {
                            Text("Enter a whole number from \(editor.unit.range.lowerBound) to \(editor.unit.range.upperBound).")
                        }
                        Spacer()
                        IconButton(symbol: "checkmark", title: "Apply polling interval", action: apply)
                            .disabled(candidate == nil || !changePending)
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
                    IconButton(symbol: "gearshape", title: "Open Login Items settings") { SMAppService.openSystemSettingsLoginItems() }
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
    @StateObject private var interaction = ProviderTableInteraction()

    private final class ProviderTableInteraction: ObservableObject {
        @Published var details: Provider?
    }

    var body: some View {
        Table(model.preferences.order) {
            TableColumn("On") { provider in
                Toggle("Enable \(provider.name)", isOn: Binding(
                    get: { model.preferences[provider].enabled },
                    set: { enabled in model.update { $0[provider].enabled = enabled } }))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.mini)
                    .help("Enable \(provider.name)")
            }
            .width(35)
            TableColumn("Provider") { provider in
                Label {
                    Text(provider.name)
                } icon: {
                    ProviderIcon(provider: provider)
                }
            }
            .width(min: 115, ideal: 124)
            TableColumn("Status") { provider in
                ProviderStatusCell(provider: provider, model: model)
            }
            .width(min: 92, ideal: 105)
            TableColumn("Menu Bar Quota") { provider in
                quotaPicker(provider)
            }
            .width(min: 125, ideal: 170)
            TableColumn("Order") { provider in
                HStack(spacing: 0) {
                    IconButton(symbol: "chevron.up", title: "Move \(provider.name) up") { model.move(provider, by: -1) }
                        .disabled(!model.canMove(provider, by: -1))
                    IconButton(symbol: "chevron.down", title: "Move \(provider.name) down") { model.move(provider, by: 1) }
                        .disabled(!model.canMove(provider, by: 1))
                }
            }
            .width(54)
            TableColumn("Actions") { provider in
                HStack(spacing: 0) {
                    IconButton(symbol: "arrow.clockwise", title: "Check \(provider.name) connection") {
                        model.checkConnection(provider)
                    }
                    .disabled(!model.preferences[provider].enabled || model.refreshing.contains(provider))
                    IconButton(symbol: "gearshape", title: "\(provider.name) settings") {
                        interaction.details = provider
                    }
                }
            }
            .width(57)
        }
        .sheet(item: $interaction.details) { provider in
            ProviderDetails(provider: provider, model: model)
        }
    }

    private func quotaPicker(_ provider: Provider) -> some View {
        let snapshot = model.live[provider]
        let selection = model.preferences[provider].selection
        let current = snapshot?.window(selection: selection)
        return Picker("Menu bar quota for \(provider.name)", selection: Binding(
            get: { model.preferences[provider].selection ?? "" },
            set: { key in model.update { $0[provider].selection = key.isEmpty ? nil : key } })) {
                Text("Automatic").tag("")
                ForEach(snapshot?.windows ?? []) { window in Text(window.title).tag(window.id) }
                if let selection, current == nil { Text("Unavailable").tag(selection) }
            }
            .labelsHidden()
            .controlSize(.small)
            .help(current.map { selection == nil ? "Automatic · \($0.title)" : $0.title } ?? "Menu bar quota for \(provider.name)")
    }
}

private struct ProviderStatusCell: View {
    let provider: Provider
    @ObservedObject var model: Monitor

    private var summary: (title: String, symbol: String) {
        if !model.preferences[provider].enabled { return ("Off", "minus.circle") }
        if model.mock { return ("Mock", "testtube.2") }
        if model.paths[provider] == nil { return ("Missing CLI", "exclamationmark.circle") }
        switch model.status[provider] {
        case "Connected", "Claude status line connected", "Claude status line":
            return ("Connected", "checkmark.circle")
        case "Last saved reading available":
            return ("Cached", "clock")
        case nil, "Ready to connect":
            return ("Ready", "circle.dotted")
        default:
            if provider == .claude && model.live[provider] == nil { return ("Awaiting data", "clock") }
            return ("See details", "info.circle")
        }
    }

    var body: some View {
        if model.refreshing.contains(provider) {
            ProgressView().controlSize(.small)
                .accessibilityLabel("Checking \(provider.name)")
        } else {
            Label(summary.title, systemImage: summary.symbol)
                .font(.callout)
                .foregroundStyle(.secondary)
                .help(model.status[provider] ?? summary.title)
        }
    }
}

private struct ProviderDetails: View {
    @Environment(\.dismiss) private var dismiss
    let provider: Provider
    @ObservedObject var model: Monitor

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                ProviderIcon(provider: provider)
                Text(provider.name).font(.headline)
                Spacer()
                IconButton(symbol: "xmark", title: "Close provider settings") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            Form {
                Section("Executable") {
                    HStack {
                        Text(model.paths[provider]?.path ?? (model.mock ? "Mock executable" : "Executable unavailable"))
                            .font(.caption.monospaced()).textSelection(.enabled)
                        Spacer()
                        IconButton(symbol: "folder", title: "Choose executable", action: choose)
                            .disabled(model.mock)
                        IconButton(symbol: "wand.and.stars", title: "Detect executable automatically") {
                            model.update { $0[provider].path = nil }
                        }
                        .disabled(model.preferences[provider].path == nil || model.mock)
                    }
                }
                Section("Connection") {
                    Text(model.status[provider] ?? "No connection check yet.")
                    if let snapshot = model.live[provider] {
                        LabeledContent("Source", value: snapshot.version.map { "\(snapshot.source) · \($0)" } ?? snapshot.source)
                        LabeledContent("Last observed", value: snapshot.observed.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                if provider == .claude && !model.mock {
                    Section("Status Line") { ClaudeSetupView() }
                }
            }
            .formStyle(.grouped)
        }
        .padding(18)
        .frame(width: 550, height: 395)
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
                    Text("Installed")
                    Spacer()
                    IconButton(symbol: "minus.circle", title: "Remove Claude status line") { editor.confirmRemoval = true }
                } else {
                    Text("Setup required")
                    Spacer()
                    IconButton(symbol: "plus.circle", title: "Set up Claude status line") {
                        do { editor.proposed = try setup.preview(); editor.message = nil }
                        catch { editor.message = error.localizedDescription; editor.showManual = true }
                    }
                }
                IconButton(symbol: "questionmark.circle", title: editor.showManual ? "Hide manual setup" : "Show manual setup") {
                    editor.showManual.toggle()
                }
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
