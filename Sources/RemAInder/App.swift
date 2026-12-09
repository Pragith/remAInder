import AppKit
import Combine
import SwiftUI

@main
struct RemAInderEntry {
    @MainActor
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == ClaudeBridge.commandArgument {
            exit(ClaudeBridge.capture())
        }
        if arguments.first == ClaudeBridge.wrapArgument, arguments.count == 2 {
            exit(ClaudeBridge.capture(original: arguments[1]))
        }
        let application = NSApplication.shared
        let delegate = AppController()
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { application.run() }
    }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private let model = Monitor(mock: CommandLine.arguments.contains("--mock"))
    private var item: NSStatusItem?
    private let popover = NSPopover()
    private var settings: NSWindow?
    private var menuObservation: AnyCancellable?
    private var outsideClickMonitors: [Any] = []
    private var lastMenu: [MenuReading] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.target = self
        status.button?.action = #selector(togglePopover)
        item = status
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: QuotaPopover(model: model,
            openSettings: { [weak self] in self?.showSettings() }))
        model.start()
        renderMenu()
        menuObservation = model.objectWillChange.sink { [weak self] in
            Task { @MainActor in self?.renderMenu() }
        }
        if CommandLine.arguments.contains("--show-popover") { togglePopover() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        removeOutsideClickMonitors()
        model.stop()
    }

    func applicationDidBecomeActive(_ notification: Notification) { model.syncSystemPermissions() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { togglePopover() }
        return true
    }

    @objc private func togglePopover() {
        guard let button = item?.button else { return }
        if popover.isShown { popover.close(); return }
        model.popoverOpened()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if popover.isShown { monitorOutsideClicks() }
    }

    func popoverDidClose(_ notification: Notification) {
        removeOutsideClickMonitors()
    }

    private func monitorOutsideClicks() {
        guard outsideClickMonitors.isEmpty else { return }
        let mouseDown: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mouseDown, handler: { [weak self] _ in
            self?.popover.close()
        }) {
            outsideClickMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mouseDown, handler: { [weak self] event in
            if let self, let window = event.window,
               window !== popover.contentViewController?.view.window,
               window !== item?.button?.window {
                popover.close()
            }
            return event
        }) {
            outsideClickMonitors.append(local)
        }
    }

    private func removeOutsideClickMonitors() {
        outsideClickMonitors.forEach(NSEvent.removeMonitor)
        outsideClickMonitors.removeAll()
    }

    private func showSettings() {
        popover.close()
        model.syncSystemPermissions()
        if settings == nil {
            settings = makeWindow("remAInder Settings", content: PreferencesView(model: model), size: NSSize(width: 720, height: 510))
        }
        activate(settings)
    }

    private func makeWindow<Content: View>(_ title: String, content: Content, size: NSSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: content)
        window.setContentSize(size)
        window.center()
        return window
    }

    private func activate(_ window: NSWindow?) {
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    private struct MenuReading: Equatable {
        var provider: Provider
        var text: String
        var accessibility: String
        var short: Bool
    }

    private func renderMenu() {
        let results = model.enabled.map { provider -> MenuReading in
            let snapshot = model.live[provider]
            let window = snapshot?.window(selection: model.preferences[provider].selection)
            let mode = model.preferences.mode
            let stale = window?.isStale(at: model.now, interval: model.preferences.interval) ?? false
            let percent = window.flatMap { formattedPercent($0, mode: mode, at: model.now) }
            let value = percent ?? "N/A"
            let description = [provider.name, window?.title ?? "Quota window unavailable", value,
                               mode.title, stale ? "Stale" : (percent == nil ? "Unavailable" : "Current")]
            return MenuReading(provider: provider, text: value + (stale && percent != nil ? "*" : ""),
                               accessibility: description.joined(separator: ", "), short: model.preferences.compact)
        }
        if results != lastMenu || item?.button?.attributedTitle.length == 0 {
            lastMenu = results
            render(results)
        }
    }

    private func render(_ results: [MenuReading]) {
        guard let button = item?.button else { return }
        let title = NSMutableAttributedString()
        let small = results.first?.short == true
        let font = NSFont.monospacedDigitSystemFont(ofSize: small ? 11 : 12, weight: .medium)
        let style: [NSAttributedString.Key: Any] = [.font: font]
        let spacing = small ? "  " : "    "
        if results.isEmpty {
            appendSymbol("gauge.with.dots.needle.50percent", asset: nil, to: title, small: false)
        }
        for (index, reading) in results.enumerated() {
            if index > 0 { title.append(NSAttributedString(string: spacing, attributes: style)) }
            appendSymbol(reading.provider.glyph, asset: "Provider-\(reading.provider.rawValue)", to: title, small: small)
            title.append(NSAttributedString(string: (small ? "" : " ") + reading.text, attributes: style))
        }
        button.attributedTitle = title
        let label = results.map(\.accessibility).joined(separator: "; ")
        button.setAccessibilityLabel(label.isEmpty ? "remAInder, all providers disabled" : "remAInder, " + label)
        button.toolTip = label.isEmpty ? "remAInder" : label
    }

    private func appendSymbol(_ symbol: String, asset: String?, to title: NSMutableAttributedString, small: Bool) {
        let size: CGFloat = small ? 11 : 13
        let image = asset.flatMap { NSImage(named: $0) } ?? NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        guard let image else { return }
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = CGRect(x: 0, y: -2, width: size, height: size)
        title.append(NSAttributedString(attachment: attachment))
    }
}

func formattedPercent(_ window: QuotaWindow, mode: PercentageMode, at date: Date) -> String? {
    guard !window.hasReset(at: date), let percent = window.percentage(mode) else { return nil }
    return percent.formatted(.number.precision(.fractionLength(0))) + "%"
}

struct ProviderIcon: View {
    let provider: Provider
    var body: some View {
        if let artwork = NSImage(named: "Provider-\(provider.rawValue)") {
            Image(nsImage: artwork).resizable().scaledToFit().frame(width: 15, height: 15).accessibilityHidden(true)
        } else {
            Image(systemName: provider.glyph).accessibilityHidden(true)
        }
    }
}

struct IconButton: View {
    let symbol: String
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(title)
        .help(title)
    }
}

struct QuotaPopover: View {
    @ObservedObject var model: Monitor
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("remAInder").font(.headline)
                Spacer()
                IconButton(symbol: "arrow.clockwise", title: "Refresh all providers", action: model.refreshAll)
                    .disabled(model.enabled.isEmpty || model.refreshing == Set(model.enabled))
                IconButton(symbol: "gearshape", title: "Settings", action: openSettings)
                IconButton(symbol: "xmark", title: "Quit remAInder") { NSApp.terminate(nil) }
            }
            if model.mock {
                Text("Mock data").font(.caption).foregroundStyle(.secondary)
            }
            if model.enabled.isEmpty {
                Text("Enable a provider in Settings to view its quota.").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(model.enabled) { provider in
                            ProviderCard(provider: provider, model: model)
                        }
                    }
                }
                .frame(maxHeight: 425)
            }
            if let error = model.storageError { Text(error).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(13)
        .frame(width: 394)
    }
}

struct ProviderCard: View {
    let provider: Provider
    @ObservedObject var model: Monitor

    var body: some View {
        let snapshot = model.live[provider]
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                ProviderIcon(provider: provider)
                Text(provider.name).font(.subheadline.weight(.semibold))
                Spacer()
                if model.refreshing.contains(provider) {
                    ProgressView().controlSize(.small).accessibilityLabel("Refreshing \(provider.name)")
                }
                IconButton(symbol: "arrow.clockwise", title: "Refresh \(provider.name)") { model.refresh(provider) }
                    .disabled(model.refreshing.contains(provider))
            }
            if let snapshot, !snapshot.windows.isEmpty {
                ForEach(snapshot.windows) { window in
                    QuotaRow(window: window, mode: model.preferences.mode, now: model.now, interval: model.preferences.interval)
                }
            }
            if let selection = model.preferences[provider].selection, snapshot?.window(selection: selection) == nil {
                Text("The menu bar’s selected quota window is unavailable.").font(.caption).foregroundStyle(.secondary)
            }
            if let snapshot {
                Text("Last observed \(snapshot.observed.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if let status = model.status[provider], status != "Connected", status != "Claude status line connected",
               !model.mock {
                Text(status).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 9))
    }
}

struct QuotaRow: View {
    let window: QuotaWindow
    let mode: PercentageMode
    let now: Date
    let interval: Int

    var body: some View {
        let percent = formattedPercent(window, mode: mode, at: now)
        let stale = window.isStale(at: now, interval: interval)
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(window.title).lineLimit(2)
                Spacer(minLength: 6)
                Text(percent ?? "N/A").monospacedDigit().fontWeight(.medium)
                    .accessibilityLabel(percent.map { "\($0) \(mode.title.lowercased())" } ?? "Unavailable")
            }
            .font(.caption)
            if percent != nil, let value = window.percentage(mode) {
                ProgressView(value: value, total: 100).controlSize(.small)
                    .tint(stale ? Color.secondary : Color.accentColor)
                    .accessibilityLabel("\(window.title), \(mode.title.lowercased())")
            } else if !window.hasReset(at: now), let count = window.remainingCount {
                let maximum = window.limitCount.map { " of " + $0.formatted() } ?? ""
                Text("\(count.formatted())\(maximum) \(window.countUnit ?? "units") remaining").font(.caption)
            }
            HStack(spacing: 5) {
                if window.hasReset(at: now) { Text("Window reset · awaiting reading") }
                else if let reset = window.reset {
                    Text("Resets in \(resetCountdown(until: reset, from: now))").monospacedDigit()
                }
                if stale && !window.hasReset(at: now) { Text("Stale reading") }
            }
            .font(.caption2).foregroundStyle(.secondary)
        }
    }
}

struct AboutView: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 64, height: 64).accessibilityHidden(true)
            Text("remAInder").font(.title2.weight(.semibold))
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
            Text("Version \(version) (\(build))").font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 4) {
                Text("Developed by")
                Link("Vriksh Apps", destination: developerURL)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
