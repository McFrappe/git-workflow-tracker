import AppKit
import Combine
import QuartzCore
import ServiceManagement
import SwiftUI

@main
enum Main {
    @MainActor static let controller = StatusController()

    @MainActor static func main() {
        if CommandLine.arguments.contains("--self-check") {
            selfCheck()
            return
        }
        let app = NSApplication.shared
        app.delegate = controller
        app.setActivationPolicy(.accessory) // menubar only, no Dock icon
        app.run()
    }
}

// MARK: Menubar item (AppKit)

/// Owns the status item and the panel. AppKit rather than SwiftUI's MenuBarExtra so the
/// running icon can spin on a Core Animation layer: SwiftUI re-rendered the whole item
/// on every frame, which made it shake.
@MainActor
final class StatusController: NSObject, NSApplicationDelegate {
    private(set) static weak var shared: StatusController?

    let store = Store()
    private var item: NSStatusItem?
    private let iconView = StatusIconView(frame: .zero)
    private let popover = NSPopover()
    private var watching: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        StatusController.shared = self
        NSApp.mainMenu = makeMainMenu()

        let item = NSStatusBar.system.statusItem(withLength: 30)
        self.item = item
        if let button = item.button {
            button.target = self
            button.action = #selector(togglePanel)
            iconView.frame = button.bounds
            iconView.autoresizingMask = [.width, .height]
            button.addSubview(iconView)
        }

        popover.behavior = .transient // closes on a click outside
        // The panel is as tall as its content: the hosting controller reports the SwiftUI
        // size and the popover follows it, animating the change.
        let hosting = NSHostingController(rootView: ContentView().environmentObject(store))
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting

        watching = store.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    private func refresh() {
        let state = store.menuBar
        item?.length = iconView.show(symbol: state.symbol, text: state.text,
                                     spinning: state.symbol == Store.runningSymbol && store.animations)
        popover.animates = store.animations
        item?.button?.setAccessibilityLabel("Workflow Tracker: \(state.label)")
    }

    @objc private func togglePanel() {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        guard let button = item?.button else { return }
        store.markSeen()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
        popover.contentViewController?.view.window?.makeKey()
    }

    func closePanel() {
        popover.performClose(nil)
    }

    /// Sign out is destructive and can't be undone (GitHub shows a token once), so it
    /// gets an alert. A popover shouldn't host a warning; the alert replaces it.
    func confirmSignOut(_ login: String) {
        popover.performClose(nil)
        let alert = NSAlert()
        alert.messageText = "Sign out of \(login)?"
        alert.informativeText = "Its token and watched repos are removed from this Mac. GitHub shows a token only once, so signing in again needs a token you kept or a new one."
        alert.addButton(withTitle: "Cancel") // default: the destructive choice is never primary
        alert.addButton(withTitle: "Sign Out").hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn { store.signOut(login) }
    }

    /// Without a main menu, Cmd-V and friends don't reach the token field.
    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu()
        appItem.submenu?.addItem(withTitle: "Quit Workflow Tracker", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        return main
    }
}

/// The icon and count inside the status item. The icon is a tinted layer masked by an
/// SF Symbol, so it can rotate on the GPU without redrawing or re-laying out anything.
@MainActor
final class StatusIconView: NSView {
    private static let iconSide: CGFloat = 18
    private static let pad: CGFloat = 6
    private static let gap: CGFloat = 3
    private static let spinKey = "spin"
    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)

    private let icon = CALayer()
    private let mask = CALayer()
    private let label = CATextLayer()
    private var text = ""
    private var textSize = CGSize.zero
    private var symbol = ""
    private var spinning = false
    private var renderedSymbol = ""
    private var renderedScale: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        mask.contentsGravity = .center
        icon.mask = mask
        layer?.addSublayer(icon)
        label.font = Self.font
        label.fontSize = Self.font.pointSize
        layer?.addSublayer(label)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // Clicks belong to the status item's button underneath.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Updates the content and returns the width the status item needs.
    func show(symbol: String, text: String?, spinning: Bool) -> CGFloat {
        if symbol != self.symbol {
            self.symbol = symbol
            refreshIcon()
        }
        if self.text != text ?? "" {
            self.text = text ?? ""
            textSize = NSAttributedString(string: self.text, attributes: [.font: Self.font]).size()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            label.string = self.text
            CATransaction.commit()
            needsLayout = true
        }
        self.spinning = spinning
        refreshSpin()
        let textWidth = self.text.isEmpty ? 0 : Self.gap + textSize.width.rounded(.up)
        return (Self.pad + Self.iconSide + textWidth + Self.pad).rounded(.up)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        icon.frame = NSRect(x: Self.pad, y: ((bounds.height - Self.iconSide) / 2).rounded(),
                            width: Self.iconSide, height: Self.iconSide)
        mask.frame = icon.bounds
        label.frame = NSRect(x: Self.pad + Self.iconSide + Self.gap,
                             y: ((bounds.height - textSize.height) / 2).rounded(),
                             width: textSize.width.rounded(.up), height: textSize.height.rounded(.up))
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshIcon()
        refreshSpin() // animations are dropped when a layer leaves its window
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshIcon()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColor()
    }

    private func refreshIcon() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        guard symbol != renderedSymbol || scale != renderedScale else { return }
        renderedSymbol = symbol
        renderedScale = scale
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.contents = image?.layerContents(forContentsScale: scale)
        mask.contentsScale = scale
        label.contentsScale = scale
        CATransaction.commit()
        refreshColor()
    }

    /// Follows the menu bar's light or dark appearance, like a template image.
    private func refreshColor() {
        var color: CGColor?
        effectiveAppearance.performAsCurrentDrawingAppearance {
            color = NSColor.labelColor.cgColor
        }
        guard icon.backgroundColor != color else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        icon.backgroundColor = color
        label.foregroundColor = color
        CATransaction.commit()
    }

    private func refreshSpin() {
        guard spinning, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            icon.removeAnimation(forKey: Self.spinKey)
            return
        }
        guard icon.animation(forKey: Self.spinKey) == nil else { return }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = -2 * Double.pi // clockwise
        spin.duration = 2
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        icon.add(spin, forKey: Self.spinKey)
    }
}

// MARK: Shared bits

extension Store {
    /// The app's one transition, or nil when animations are off (the setting, or Reduce Motion).
    var motion: Animation? {
        animations && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .snappy(duration: 0.25) : nil
    }
}

struct StatusIcon: View {
    @EnvironmentObject var store: Store
    let status: String?
    let conclusion: String?

    var body: some View {
        let (symbol, color): (String, Color) = {
            guard status == "completed" else {
                return status == "in_progress" ? ("arrow.triangle.2.circlepath", .orange) : ("clock", .yellow)
            }
            switch conclusion {
            case "success": return ("checkmark.circle.fill", .green)
            case "failure", "timed_out", "startup_failure": return ("xmark.circle.fill", .red)
            case "cancelled": return ("slash.circle", .secondary)
            case "skipped": return ("arrow.right.circle", .secondary)
            default: return ("circle", .secondary)
            }
        }()
        // Colour is reserved for status; the shape carries the same meaning.
        Image(systemName: symbol).foregroundStyle(color)
            // A run in progress turns, like the menubar icon (unless animations are off).
            .symbolEffect(.rotate, options: .repeat(.continuous),
                          isActive: status == "in_progress" && store.motion != nil)
            .accessibilityLabel(status == "completed" ? outcome(conclusion) : (status == "in_progress" ? "running" : "queued"))
    }
}

/// An inline problem with a way out: what went wrong, plus Retry.
struct Problem: View {
    let text: String
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Label {
                Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            Spacer(minLength: 4)
            Button("Retry", action: retry).controlSize(.small)
        }
        .font(.callout)
    }
}

/// The standard macOS search field (magnifier, clear button), filtering as you type.
struct SearchField: NSViewRepresentable {
    @Binding var text: String
    let prompt: String

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = prompt
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.changed(_:)) // also fires for the clear button
        field.sendsSearchStringImmediately = true
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        if field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        private let text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        @objc func changed(_ sender: NSSearchField) { text.wrappedValue = sender.stringValue }

        func controlTextDidChange(_ note: Notification) {
            if let field = note.object as? NSSearchField { text.wrappedValue = field.stringValue }
        }
    }
}

/// The repo owner's avatar, with a neutral symbol while it loads or if there is none.
struct RepoIcon: View {
    let url: URL?

    var body: some View {
        AsyncImage(url: url) { image in
            image.resizable().interpolation(.high)
        } placeholder: {
            Image(systemName: "shippingbox").foregroundStyle(.secondary)
        }
        .frame(width: 16, height: 16)
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .accessibilityHidden(true)
    }
}

/// Opens a link and closes the panel so the destination isn't covered.
@MainActor func openAndDismiss(_ url: URL) {
    NSWorkspace.shared.open(url)
    StatusController.shared?.closePanel()
}

func duration(_ start: Date?, _ end: Date?) -> String {
    guard let start, let end else { return "" }
    return Duration.seconds(max(0, end.timeIntervalSince(start)))
        .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))
}

// MARK: Panel
//
// Two layers, as Liquid Glass asks. Content layer: standard lists, text and fields, with no
// painted backgrounds, so the popover's own system material shows through. Functional layer:
// the popover itself, which the system draws in Liquid Glass. Its controls are plain system
// buttons: custom glass inside a glass popover stacked the material and dropped button labels.

struct ContentView: View {
    @EnvironmentObject var store: Store
    @State private var pickingRepos = false
    @State private var addingAccount = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Group {
                if !store.signedIn || addingAccount {
                    SignInView { addingAccount = false }
                } else if pickingRepos {
                    RepoPicker()
                } else {
                    RunList { pickingRepos = true }
                }
            }
            controls
        }
        .frame(width: 380)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { store.markSeen() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in store.markSeen() }
        .onChange(of: store.signedIn) { pickingRepos = false }
    }

    /// Title on the leading side, Settings top right, where people look for it.
    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(!store.signedIn ? "Workflow Tracker" : addingAccount ? "Add Account"
                    : pickingRepos ? "Watched Repos" : "Workflow Runs")
                    .font(.headline)
                if store.signedIn, let updated = store.lastUpdated {
                    Text("Updated \(updated.formatted(date: .omitted, time: .shortened))")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if store.signedIn, addingAccount {
                Button("Cancel") { addingAccount = false }.keyboardShortcut(.cancelAction)
            } else if store.signedIn, pickingRepos {
                Button("Done") { pickingRepos = false }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            if store.signedIn, !addingAccount, !pickingRepos, !store.watched.isEmpty {
                Button { store.toggleCollapseAll() } label: {
                    Image(systemName: store.allCollapsed ? "rectangle.expand.vertical" : "rectangle.compress.vertical")
                        .frame(width: 16, height: 16)
                }
                .help(store.allCollapsed ? "Expand All" : "Collapse All")
                .accessibilityLabel(store.allCollapsed ? "Expand All" : "Collapse All")
            }
            if store.signedIn {
                Button { Task { await store.poll() } } label: {
                    Group {
                        if store.isPolling {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .frame(width: 16, height: 16)
                }
                .disabled(store.isPolling)
                .help("Refresh Now")
                .accessibilityLabel("Refresh")
            }
            settingsMenu
        }
        .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 6)
    }

    /// Only appears when there is something to say; otherwise the list runs to the bottom edge.
    @ViewBuilder private var controls: some View {
        let notificationsOff = store.signedIn && store.notificationsDenied
        if notificationsOff || store.notice != nil {
            VStack(alignment: .leading, spacing: 6) {
                if notificationsOff {
                    HStack {
                        Label("Notifications are off for Workflow Tracker.", systemImage: "bell.slash")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Settings…") {
                            openAndDismiss(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
                        }
                        .controlSize(.small)
                    }
                }
                if let notice = store.notice {
                    Text(notice).foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .padding(10)
        }
    }

    /// Pull-down button: infrequent settings and app-level actions.
    private var settingsMenu: some View {
        Menu {
            if store.signedIn {
                Button("Watched Repos…") { addingAccount = false; pickingRepos = true }
                Button("Add Account…") { addingAccount = true }
                Divider()
                Picker("Poll Every", selection: $store.interval) {
                    ForEach(Store.intervals, id: \.self) { Text("\(Int($0)) Seconds").tag($0) }
                }
                Toggle("Pause When Screen Is Locked", isOn: $store.pauseWhenLocked)
                Picker("Finished Runs per Repo", selection: $store.historyCount) {
                    ForEach(Store.historyCounts, id: \.self) { Text($0 == 1 ? "Latest Only" : "\($0)").tag($0) }
                }
            }
            Toggle("Launch at Login", isOn: Binding(
                get: { SMAppService.mainApp.status == .enabled },
                set: { on in
                    do {
                        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                        store.notice = nil
                    } catch {
                        store.notice = "Couldn't change Launch at Login: \(error.localizedDescription)"
                    }
                    store.objectWillChange.send()
                }))
            Toggle("Animations", isOn: $store.animations)
            Divider()
            ForEach(store.accounts, id: \.self) { login in
                Button("Sign Out of \(login)…", role: .destructive) { StatusController.shared?.confirmSignOut(login) }
            }
            Button("Quit Workflow Tracker") { NSApp.terminate(nil) }
        } label: {
            Label("Settings", systemImage: "gearshape").labelStyle(.iconOnly)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden) // gear only, the same width as Refresh
        .fixedSize()
    }
}

struct SignInView: View {
    @EnvironmentObject var store: Store
    @State private var token = ""
    @State private var busy = false
    /// Called once GitHub accepts the token.
    var done: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(store.signedIn ? "Add a GitHub Account" : "Sign In to GitHub", systemImage: "person.badge.key").font(.title3)
            if store.signedIn {
                Text("Signed in as \(store.accounts.joined(separator: ", ")). A token for a different GitHub user is added beside them; a token for the same user replaces the saved one.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Paste a personal access token. A classic token with the repo scope covers personal and organization repos. A fine-grained token needs Actions read access and covers one owner.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SecureField("Personal access token", text: $token)
                .textFieldStyle(.roundedBorder)
                .onSubmit(submit)
            if let error = store.signInError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Button("Create a Token…") { openAndDismiss(URL(string: "https://github.com/settings/tokens")!) }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                // The one prominent action in this view.
                Button(store.signedIn ? "Add Account" : "Sign In", action: submit)
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || token.isEmpty)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
    }

    private func submit() {
        guard !busy, !token.isEmpty else { return }
        busy = true
        Task {
            let accepted = await store.signIn(token: token)
            busy = false
            if accepted {
                token = ""
                done()
            }
        }
    }
}

/// A scroll view exactly as tall as its content, up to `maxHeight`. It only scrolls past that.
struct FittingScroll<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder let content: Content
    @State private var height: CGFloat = 120

    var body: some View {
        ScrollView {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .frame(height: min(max(height, 1), maxHeight))
        .scrollBounceBehavior(.basedOnSize)
        .scrollEdgeEffectStyle(.soft, for: .bottom)
    }
}

struct RepoPicker: View {
    @EnvironmentObject var store: Store
    @State private var search = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SearchField(text: $search, prompt: "Filter repositories")
                .padding(.horizontal, 12)
            if let error = store.reposError, store.repos.isEmpty {
                Problem(text: error) { Task { await store.loadRepos() } }
                    .padding(.horizontal, 12)
            } else if !store.reposLoaded {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.vertical, 24)
            } else if store.repos.isEmpty {
                ContentUnavailableView("No Repositories", systemImage: "tray",
                                       description: Text("This token can't see any repositories. Sign out and use a token with access to the repos you want."))
                    .frame(height: 200)
            } else {
                let groups = store.accounts.map { login in
                    (login: login, repos: (store.reposByAccount[login] ?? []).filter {
                        search.isEmpty || $0.full_name.localizedCaseInsensitiveContains(search)
                    })
                }.filter { !$0.repos.isEmpty }
                if groups.isEmpty {
                    ContentUnavailableView.search(text: search).frame(height: 200)
                } else {
                    FittingScroll(maxHeight: 360) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(groups, id: \.login) { group in
                                // With one account the heading would only repeat the obvious.
                                if store.accounts.count > 1 {
                                    Text(group.login).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                                        .padding(.top, 4)
                                }
                                ForEach(group.repos) { repo in
                                    Toggle(isOn: Binding(
                                        get: { store.isWatched(repo.full_name, account: group.login) },
                                        set: { on in
                                            store.setWatched(repo.full_name, account: group.login, on)
                                            Task { await store.poll() }
                                        })) {
                                        HStack(spacing: 6) {
                                            RepoIcon(url: store.avatar(for: repo.full_name))
                                            Text(repo.full_name)
                                        }
                                    }
                                    .toggleStyle(.checkbox)
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                    }
                }
            }
        }
        .padding(.top, 4).padding(.bottom, 12)
        .task { if !store.reposLoaded { await store.loadRepos() } }
    }
}

struct RunList: View {
    @EnvironmentObject var store: Store
    let pickRepos: () -> Void

    var body: some View {
        if store.watched.isEmpty {
            ContentUnavailableView {
                Label("No Repos Watched", systemImage: "eye.slash")
            } description: {
                Text("Choose the repositories whose workflow runs you want to follow.")
            } actions: {
                Button("Choose Repos", action: pickRepos)
            }
            .frame(height: 220)
        } else {
            // An outline: repo, then run, then job, then step, with standard disclosure triangles.
            FittingScroll(maxHeight: 420) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(store.watched, id: \.self) { RepoSection(repo: $0) }
                }
                .padding(.horizontal, 12).padding(.bottom, 12)
                .animation(store.motion, value: store.collapsed)
                .animation(store.motion, value: store.expanded)
            }
        }
    }
}

/// One repo: a header that folds its runs away. Folded, the header carries the latest
/// run's status on the trailing side, so a collapsed repo still answers "is it OK?".
struct RepoSection: View {
    @EnvironmentObject var store: Store
    let repo: String

    var body: some View {
        let isCollapsed = store.collapsed.contains(repo)
        DisclosureGroup(isExpanded: Binding(
            get: { !store.collapsed.contains(repo) },
            set: { open in if open { store.collapsed.remove(repo) } else { store.collapsed.insert(repo) } })) {
            VStack(alignment: .leading, spacing: 6) {
                let runs = store.visibleRuns(repo)
                if let error = store.repoErrors[repo] {
                    Problem(text: error) { Task { await store.poll() } }
                } else if store.runs[repo] == nil {
                    ProgressView().controlSize(.small)
                } else if runs.isEmpty {
                    Text("No workflow runs").foregroundStyle(.secondary)
                }
                ForEach(runs) { RunRow(run: $0) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 18).padding(.top, 4) // runs sit under their repo, not beside it
        } label: {
            HStack(spacing: 6) {
                RepoIcon(url: store.avatar(for: repo))
                Text(repo).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if isCollapsed { summary }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if isCollapsed { store.collapsed.remove(repo) } else { store.collapsed.insert(repo) }
            }
        }
        .padding(.top, 4)
    }

    /// Latest run's status, or why there isn't one.
    @ViewBuilder private var summary: some View {
        if store.repoErrors[repo] != nil {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                .accessibilityLabel("Can't update")
        } else if let all = store.runs[repo] {
            if let latest = all.first {
                StatusIcon(status: latest.status, conclusion: latest.conclusion)
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }
}

struct RunRow: View {
    @EnvironmentObject var store: Store
    let run: Run

    var body: some View {
        DisclosureGroup(isExpanded: Binding(
            get: { store.expanded.contains(run.id) },
            set: { open in if open != store.expanded.contains(run.id) { store.toggle(run) } })) {
            VStack(alignment: .leading, spacing: 5) {
                if let jobs = store.jobs[run.id] {
                    if jobs.isEmpty {
                        Text("No jobs").foregroundStyle(.secondary)
                    }
                    ForEach(jobs) { JobRow(job: $0) }
                } else if store.jobErrors.contains(run.id) {
                    Problem(text: "Couldn't load jobs.") { Task { await store.loadJobs(run) } }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 18).padding(.top, 4)
        } label: {
            HStack(spacing: 8) {
                StatusIcon(status: run.status, conclusion: run.conclusion)
                VStack(alignment: .leading, spacing: 1) {
                    Text(run.display_title ?? run.name ?? "Workflow").lineLimit(1).truncationMode(.middle)
                    Text([run.name, run.head_branch, run.actor?.login].compactMap { $0 }.joined(separator: " · "))
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                Group {
                    if run.isDone {
                        // "18 min. ago": when it finished, not how long it took.
                        Text(run.updated_at.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))
                            .help("Finished \(run.updated_at.formatted(date: .abbreviated, time: .shortened))")
                    } else {
                        Text(run.run_started_at ?? run.created_at, style: .timer)
                    }
                }
                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                Button { openAndDismiss(run.html_url) } label: {
                    Image(systemName: "arrow.up.right.square")
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.borderless).help("Open on GitHub").accessibilityLabel("Open on GitHub")
            }
            .contentShape(Rectangle())
            .onTapGesture { store.toggle(run) } // the whole row toggles, not just the triangle
        }
    }
}

struct JobRow: View {
    @EnvironmentObject var store: Store
    let job: Job
    @State private var open: Bool

    init(job: Job) {
        self.job = job
        // A failed job opens to its steps: that's what you came to see.
        _open = State(initialValue: job.conclusion == "failure")
    }

    var body: some View {
        let steps = job.steps ?? []
        if steps.isEmpty {
            line(job.name, job.status, job.conclusion, duration(job.started_at, job.completed_at))
        } else {
            DisclosureGroup(isExpanded: $open) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(steps) { step in
                        line(step.name, step.status, step.conclusion, duration(step.started_at, step.completed_at))
                            .font(.callout)
                    }
                }
                .padding(.leading, 18).padding(.top, 3)
            } label: {
                line(job.name, job.status, job.conclusion, duration(job.started_at, job.completed_at))
                    .contentShape(Rectangle())
                    .onTapGesture { open.toggle() }
            }
            .animation(store.motion, value: open)
        }
    }

    private func line(_ name: String, _ status: String?, _ conclusion: String?, _ time: String) -> some View {
        HStack(spacing: 6) {
            StatusIcon(status: status, conclusion: conclusion)
            Text(name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            Text(time).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}
