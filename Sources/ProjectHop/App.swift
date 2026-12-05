import AppKit
import Carbon
import Combine
import OSLog
import QuartzCore
import SwiftUI

@main
struct ProjectHop {
    @MainActor
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let verification = arguments.count == 2 && arguments[0] == "--verify-spaces"
            ? URL(fileURLWithPath: arguments[1]) : nil
        if verification == nil && arguments != ["--show-switcher"] && !arguments.isEmpty && !(arguments.count == 1 && arguments[0].hasPrefix("-psn_")) {
            Task {
                do {
                    try await WindowCommand.run(arguments)
                    exit(EXIT_SUCCESS)
                } catch {
                    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                    exit(EXIT_FAILURE)
                }
            }
            dispatchMain()
        }
        let app = NSApplication.shared
        let delegate = GroupBarApp(verification: verification)
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

private final class GroupPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class GroupBarApp: NSObject, NSApplicationDelegate {
    private let system = SpaceSystem()
    private let setupPreference = "firstLaunchSetup.v1"
    private let sideDockPreference = "sideDockEnabled.v1"
    private let projectFocusPreference = "hideAppsOutsideProject.v1"
    private let automaticNamingPreference = "localAutomaticWindowNaming.v1"
    private let focusLog = Logger(subsystem: "fr.groupesespaces.v2", category: "WindowFocus")
    private let verification: URL?
    private let verificationDomain: String?
    private let preferences: UserDefaults
    private lazy var projectAppVisibility = ProjectAppVisibility(system: system, store: store)
    private var activeProject: UUID?
    private var isQuitting = false
    private lazy var store = GroupStore(system: system, defaults: preferences, importSideDock: verification == nil)
    private lazy var nativeSwitcher = NativeSwitcher(store: store, preferences: preferences, activate: { [weak self] window in
        self?.openWindow(window)
    }, projectMode: { [weak self] in
        self?.projectMode ?? (false, nil)
    }, activateProject: { [weak self] in
        self?.activateProject($0)
    }, report: { [weak self] message in
        self?.store.message = message
        self?.showBar()
    }, organize: { [weak self] origin in
        self?.showProjectEditor(from: origin)
    })
    private lazy var sideDock = SideDockController(
        store: store,
        activate: { [weak self] in self?.openWindow($0) },
        projectMode: { [weak self] in self?.projectMode ?? (false, nil) },
        activateProject: { [weak self] in self?.activateProject($0) },
        authorize: { [weak self] in self?.authorizeWindows() },
        canReveal: { [weak self] in
            guard let self else { return false }
            return !self.nativeSwitcher.isVisible && self.panel?.isVisible != true
                && self.setupPanel?.isVisible != true && (self.switchTask == nil || self.projectActivationTask != nil)
        }
    )
    private var panel: GroupPanel?
    private var statusItem: NSStatusItem?
    private var namingObservation: AnyCancellable?
    private var projectObservation: AnyCancellable?
    private var automaticNamingTimer: Timer?
    private var hotkeyTap: CFMachPort?
    private var hotkeySource: CFRunLoopSource?
    private var setupPanel: GroupPanel?
    private var refreshTimer: Timer?
    private var morphTimer: Timer?
    private var measuredEditorHeight: CGFloat?
    private var outsideMonitor: Any?
    private var escapeMonitor: Any?
    private var switchTask: Task<Void, Never>?
    private var projectActivationTask: Task<Void, Never>?
    private var closingWindows: Set<String> = []
    private var selectionGeneration = 0

    init(verification: URL?) {
        self.verification = verification
        if verification != nil {
            let domain = "fr.groupesespaces.v2.test.\(UUID().uuidString)"
            verificationDomain = domain
            preferences = UserDefaults(suiteName: domain)!
            preferences.set(true, forKey: "importedProjectSnapshot")
        } else {
            verificationDomain = nil
            preferences = .standard
        }
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let verification {
            Task { await verifyCrossSpaceFixture(at: verification) }
            return
        }
        if preferences.object(forKey: automaticNamingPreference) == nil {
            preferences.set(preferences.bool(forKey: "claudeNamingAtLaunch.v1"), forKey: automaticNamingPreference)
            preferences.removeObject(forKey: "claudeNamingAtLaunch.v1")
        }
        let automaticNaming = preferences.bool(forKey: automaticNamingPreference)
        if automaticNaming { startAutomaticNaming() }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem = item
        registerHotkey()
        let menu = NSMenu()
        let organize = NSMenuItem(title: "Organiser les projets", action: #selector(toggleBar), keyEquivalent: "")
        organize.target = self
        menu.addItem(organize)
        let select = NSMenuItem(title: "Ouvrir le sélecteur", action: #selector(showNativeSwitcher), keyEquivalent: "\t")
        select.keyEquivalentModifierMask = .option
        select.target = self
        menu.addItem(select)
        let dock = NSMenuItem(title: "Dock latéral", action: #selector(toggleSideDock(_:)), keyEquivalent: "")
        dock.target = self
        let dockEnabled = preferences.object(forKey: sideDockPreference) as? Bool ?? true
        dock.state = dockEnabled ? .on : .off
        menu.addItem(dock)
        sideDock.setEnabled(dockEnabled)
        let projectFocus = NSMenuItem(title: "Masquer les apps hors projet",
                                      action: #selector(toggleProjectFocus(_:)), keyEquivalent: "")
        projectFocus.target = self
        projectFocus.state = preferences.bool(forKey: projectFocusPreference) ? .on : .off
        projectFocus.toolTip = "Clique sur l’icône d’un projet pour masquer les autres apps."
        menu.addItem(projectFocus)
        projectObservation = store.$groups.sink { [weak self] groups in
            guard let self, let activeProject, !groups.contains(where: { $0.id == activeProject }) else { return }
            activateProject(nil)
        }
        let accessibility = NSMenuItem(title: "Configurer l’Accessibilité…", action: #selector(authorizeWindows), keyEquivalent: "")
        accessibility.target = self
        menu.addItem(accessibility)
        menu.addItem(.separator())
        let autoName = NSMenuItem(title: "Nommer les nouvelles fenêtres", action: #selector(toggleAutomaticNaming(_:)),
                                  keyEquivalent: "")
        autoName.target = self
        autoName.state = automaticNaming ? .on : .off
        autoName.toolTip = "Utilise le modèle local d’Apple pour nommer les fenêtres qui s’ouvrent ensuite."
        menu.addItem(autoName)
        let namingStatus = NSMenuItem(title: "Aucun nommage", action: nil, keyEquivalent: "")
        menu.addItem(namingStatus)
        namingObservation = store.$namingStatus.sink { [weak button = item.button, weak namingStatus] status in
            let active = status?.isActive == true
            let time = status?.startedAt.map { "\($0.formatted(date: .omitted, time: .standard)) · " } ?? ""
            let text = status?.text ?? "Aucun nommage"
            namingStatus?.title = text
            button?.toolTip = "ProjectHop · \(time)\(text)"
            button?.image = active
                ? NSImage(systemSymbolName: "sparkles", accessibilityDescription: text)
                : ProjectHopIcon.menuBarImage
            button?.setAccessibilityLabel(active ? text : "ProjectHop")
        }
        menu.addItem(.separator())
        if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            menu.addItem(NSMenuItem(title: "Version \(version)", action: nil, keyEquivalent: ""))
        }
        menu.addItem(withTitle: "Quitter ProjectHop", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(spaceDidChange),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
        )
        if !preferences.bool(forKey: setupPreference) || !WindowFocus.isTrusted {
            showSetup(openAccessibility: !WindowFocus.isTrusted)
        } else if ProcessInfo.processInfo.arguments.contains("--show-switcher") {
            showNativeSwitcher()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if setupPanel?.isVisible == true {
            setupPanel?.makeKeyAndOrderFront(nil)
        } else {
            showNativeSwitcher()
        }
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if verification == nil { registerHotkey() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        isQuitting = true
        projectActivationTask?.cancel()
        switchTask?.cancel()
        guard projectAppVisibility.needsRestoration else { return .terminateNow }
        projectAppVisibility.restoreAll()
        Task {
            await projectAppVisibility.waitForUpdate()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        hideBar()
        switchTask?.cancel()
        stopAutomaticNaming()
        if verification == nil { sideDock.setEnabled(false) }
        nativeSwitcher.dismiss()
        if let hotkeySource { CFRunLoopRemoveSource(CFRunLoopGetMain(), hotkeySource, .commonModes) }
        if let hotkeyTap { CFMachPortInvalidate(hotkeyTap) }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func toggleBar() {
        if setupPanel?.isVisible == true {
            setupPanel?.makeKeyAndOrderFront(nil)
        } else if panel?.isVisible == true {
            hideBar()
        } else {
            showProjectEditor()
        }
    }

    @objc private func toggleSideDock(_ sender: NSMenuItem) {
        guard !sideDock.isBusy else { return }
        let enabled = sender.state != .on
        preferences.set(enabled, forKey: sideDockPreference)
        sender.state = enabled ? .on : .off
        sideDock.setEnabled(enabled)
    }

    @objc private func toggleProjectFocus(_ sender: NSMenuItem) {
        let enabled = sender.state != .on
        preferences.set(enabled, forKey: projectFocusPreference)
        sender.state = enabled ? .on : .off
        if !enabled {
            cancelProjectActivation()
            activeProject = nil
            projectAppVisibility.restoreAll()
        }
        nativeSwitcher.refreshProjectChoices()
        sideDock.refreshProjectChoices()
    }

    private var projectMode: (enabled: Bool, active: UUID?) {
        (preferences.bool(forKey: projectFocusPreference), activeProject)
    }

    private func activateProject(_ project: UUID?) {
        guard !isQuitting, projectMode.enabled else { return }
        let started = CACurrentMediaTime()
        cancelProjectActivation()
        switchTask?.cancel()
        activeProject = nil
        guard let project else {
            projectAppVisibility.restoreAll()
            return
        }
        store.refresh(includeWindows: true, includeNames: false)
        let projectPIDs = Set(store.projectWindows(in: project).map(\.ownerPID))
        guard !projectPIDs.isEmpty else {
            projectAppVisibility.restoreAll()
            return
        }
        activeProject = project
        let willRestoreWindows = projectAppVisibility.revealProject(projectPIDs: projectPIDs)
        projectActivationTask = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.projectActivationTask = nil } }
            await self.projectAppVisibility.waitForUpdate()
            guard !Task.isCancelled else { return }
            self.focusLog.notice("Project apps revealed in \(Int((CACurrentMediaTime() - started) * 1000), privacy: .public) ms since project selection")
            let reachedProject = await self.focusProject(project, refreshWindows: willRestoreWindows)
            guard !Task.isCancelled else { return }
            if reachedProject {
                self.focusLog.notice("Project window visible in \(Int((CACurrentMediaTime() - started) * 1000), privacy: .public) ms since project selection")
                self.projectAppVisibility.showOnly(projectPIDs: projectPIDs, among: NSWorkspace.shared.runningApplications)
                await self.projectAppVisibility.waitForUpdate()
                guard !Task.isCancelled else { return }
                self.focusLog.notice("Project apps masked in \(Int((CACurrentMediaTime() - started) * 1000), privacy: .public) ms since project selection")
                if await self.isProjectInFront(self.store.projectWindows(in: project)) { return }
                if await self.focusProject(project) { return }
                guard !Task.isCancelled else { return }
            }
            self.activeProject = nil
            self.projectAppVisibility.restoreAll()
            self.store.message = "Impossible d’afficher une fenêtre du projet."
            self.nativeSwitcher.refreshProjectChoices()
            self.sideDock.refreshProjectChoices()
        }
    }

    private func focusProject(_ project: UUID, refreshWindows: Bool = true) async -> Bool {
        guard !Task.isCancelled else { return false }
        if refreshWindows { store.refresh(includeWindows: true, includeNames: false) }
        let windows = store.projectWindows(in: project)
        if await isProjectInFront(windows) { return true }
        guard !Task.isCancelled else { return false }
        let target = windows.first { !$0.isMinimized && store.location(for: $0)?.isActive == true }
            ?? windows.first { !$0.isMinimized }
            ?? windows.first
        guard let target else { return false }
        openWindow(target, fromProjectButton: true)
        await switchTask?.value
        guard !Task.isCancelled else { return false }
        return await isProjectInFront(windows)
    }

    private func isProjectInFront(_ windows: [SpaceWindow]) async -> Bool {
        guard !Task.isCancelled, let app = NSWorkspace.shared.frontmostApplication, isForeground(app) else { return false }
        let pid = app.processIdentifier
        let ids = Set(windows.filter { $0.ownerPID == pid }.map(\.id))
        guard !ids.isEmpty else { return false }
        let fullScreen = system.readSpaces()?.filter { $0.kind == .fullScreen && $0.isActive } ?? []
        if fullScreen.contains(where: { !$0.fullScreenWindowIDs.isDisjoint(with: ids) }) { return true }
        return await WindowFocus.confirmsFrontWindow(pid: pid, among: ids)
            && !Task.isCancelled && isForeground(app)
    }

    private func cancelProjectActivation() {
        guard let projectActivationTask else { return }
        projectActivationTask.cancel()
        self.projectActivationTask = nil
        switchTask?.cancel()
    }

    @objc private func toggleAutomaticNaming(_ sender: NSMenuItem) {
        let enabled = sender.state != .on
        preferences.set(enabled, forKey: automaticNamingPreference)
        sender.state = enabled ? .on : .off
        if enabled { startAutomaticNaming() }
        else { stopAutomaticNaming() }
    }

    private func startAutomaticNaming() {
        store.startAutomaticNaming()
        let timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.store.nameNewWindows() }
        }
        timer.tolerance = 0.4
        automaticNamingTimer = timer
    }

    private func stopAutomaticNaming() {
        guard let automaticNamingTimer else { return }
        automaticNamingTimer.invalidate()
        self.automaticNamingTimer = nil
        store.stopAutomaticNaming()
    }

    private func showProjectEditor(from origin: CGRect? = nil) {
        nativeSwitcher.dismiss()
        showBar(from: origin)
    }

    @objc private func showNativeSwitcher() {
        guard setupPanel?.isVisible != true, !sideDock.isBusy else { return }
        sideDock.dismiss()
        hideBar()
        nativeSwitcher.show()
    }

    @objc private func authorizeWindows() {
        showSetup(openAccessibility: !WindowFocus.isTrusted)
    }

    private func handleShortcut(backwards: Bool) {
        guard setupPanel?.isVisible != true, !sideDock.isBusy else { return }
        sideDock.dismiss()
        hideBar()
        nativeSwitcher.shortcut(backwards: backwards)
    }

    private func showSetup(openAccessibility: Bool = false) {
        sideDock.dismiss()
        nativeSwitcher.dismiss()
        if let setupPanel {
            NSApp.activate()
            setupPanel.makeKeyAndOrderFront(nil)
            if openAccessibility { WindowFocus.openSettings() }
            return
        }
        hideBar()
        let panel = GroupPanel(
            contentRect: NSRect(x: 0, y: 0, width: 470, height: 236),
            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false
        )
        panel.title = "Configuration de ProjectHop"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: SetupView(
            finish: { [weak self] in self?.finishSetup() },
            accessGranted: { [weak self] in self?.registerHotkey() }
        ))
        panel.contentView = view
        panel.setContentSize(view.fittingSize)
        panel.center()
        if let screen = panel.screen {
            let frame = screen.visibleFrame
            panel.setFrameTopLeftPoint(NSPoint(x: frame.minX + 24, y: frame.midY + panel.frame.height / 2))
        }
        setupPanel = panel
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        if openAccessibility { WindowFocus.openSettings() }
    }

    private func finishSetup() {
        let firstSetup = !preferences.bool(forKey: setupPreference)
        preferences.set(true, forKey: setupPreference)
        setupPanel?.close()
        setupPanel = nil
        registerHotkey()
        if firstSetup {
            showProjectEditor()
        } else {
            showNativeSwitcher()
        }
    }

    @objc private func spaceDidChange() {
        if !projectAppVisibility.isUpdating, projectActivationTask == nil { sideDock.dismiss() }
        store.refresh(includeWindows: panel?.isVisible == true)
    }

    private func showBar(from origin: CGRect? = nil) {
        if verification == nil { sideDock.dismiss() }
        store.refresh(includeWindows: true)
        if let panel, panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
            return
        }

        let center = origin.map { CGPoint(x: $0.midX, y: $0.midY) } ?? NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let available = CGSize(width: visible.width - 32, height: visible.height - 32)
        let size = GroupBar.openingSize(for: store, available: available)
        let target = CGRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2,
                            width: size.width, height: size.height).integral
        let source = PanelMotion.isEnabled ? origin : nil
        let windowFrame = source.map { target.union($0).integral } ?? target
        let panel = GroupPanel(contentRect: windowFrame, styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        panel.title = "Organiser les projets — ProjectHop"
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false

        let bounds = CGRect(origin: .zero, size: windowFrame.size)
        let content = NSView(frame: bounds)
        let editorFrame = target.offsetBy(dx: -windowFrame.minX, dy: -windowFrame.minY)
        let initialFrame = source?.offsetBy(dx: -windowFrame.minX, dy: -windowFrame.minY) ?? editorFrame
        let backdrop = NSVisualEffectView(frame: initialFrame)
        backdrop.material = .popover
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.maskImage = Self.editorMask
        content.addSubview(backdrop)

        let host = NSHostingView(rootView: GroupBar(
            store: store,
            openWindow: { [weak self] in self?.openWindow($0) },
            closeWindow: { [weak self] in self?.closeWindow($0) },
            close: { [weak self] in self?.hideBar() },
            openSetup: { [weak self] in self?.authorizeWindows() },
            resize: { [weak self, weak panel] height in
                DispatchQueue.main.async {
                    guard let self, let panel, self.panel === panel else { return }
                    self.measuredEditorHeight = height
                    self.resizeEditor(panel, within: visible)
                }
            }
        ))
        host.sizingOptions = []
        host.frame = editorFrame
        content.addSubview(host)
        panel.contentView = content
        self.panel = panel

        if source != nil {
            host.alphaValue = 0
        } else {
            backdrop.autoresizingMask = [.width, .height]
            host.autoresizingMask = [.width, .height]
        }
        panel.makeKeyAndOrderFront(nil)

        if source != nil {
            let started = CACurrentMediaTime()
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self, weak panel, weak host, weak backdrop] timer in
                let finished = MainActor.assumeIsolated {
                    guard let self, let panel, let host, let backdrop else {
                        return true
                    }
                    let progress = min(1, (CACurrentMediaTime() - started) / PanelMotion.morphDuration)
                    backdrop.frame = PanelMotion.morphFrame(from: initialFrame, to: editorFrame, progress: progress)
                    host.alphaValue = max(0, (progress - 0.65) / 0.35)
                    if progress == 1 {
                        self.morphTimer = nil
                        if windowFrame != target {
                            let finalBounds = CGRect(origin: .zero, size: target.size)
                            panel.setFrame(target, display: false)
                            backdrop.frame = finalBounds
                            host.frame = finalBounds
                        }
                        backdrop.autoresizingMask = [.width, .height]
                        host.autoresizingMask = [.width, .height]
                        self.resizeEditor(panel, within: visible)
                    }
                    return progress == 1
                }
                if finished { timer.invalidate() }
            }
            morphTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let panel = self.panel, !panel.frame.contains(NSEvent.mouseLocation) else { return }
                self.hideBar()
            }
        }
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let number = event.windowNumber
            let key = Int(event.keyCode)
            let handled = MainActor.assumeIsolated {
                guard let self, number == self.panel?.windowNumber, key == kVK_Escape else { return false }
                self.hideBar()
                return true
            }
            return handled ? nil : event
        }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.store.refresh(includeWindows: true) }
        }
    }

    private static let editorMask: NSImage = {
        let radius = GroupBar.cornerRadius
        let side = radius * 2 + 1
        let mask = NSImage(size: CGSize(width: side, height: side), flipped: false) { rect in
            NSColor.white.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        mask.resizingMode = .stretch
        return mask
    }()

    private func resizeEditor(_ panel: GroupPanel, within visible: CGRect) {
        guard morphTimer == nil, let measuredEditorHeight else { return }
        let height = min(measuredEditorHeight, GroupBar.maximumHeight, visible.height - 32)
        guard panel.frame.height != height else { return }
        var frame = panel.frame
        let top = min(frame.maxY, visible.maxY - 16)
        frame.origin.y = max(visible.minY + 16, top - height)
        frame.size.height = height
        panel.setFrame(frame, display: true)
    }

    private func hideBar() {
        panel?.orderOut(nil)
        panel = nil
        morphTimer?.invalidate()
        morphTimer = nil
        measuredEditorHeight = nil
        refreshTimer?.invalidate()
        refreshTimer = nil
        if let outsideMonitor { NSEvent.removeMonitor(outsideMonitor) }
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        outsideMonitor = nil
        escapeMonitor = nil
    }

    private func closeWindow(_ selected: SpaceWindow) {
        guard !closingWindows.contains(selected.key) else { return }
        store.refresh(includeWindows: true)
        guard let window = store.windows?.all.first(where: { $0.key == selected.key }) else { return }
        closingWindows.insert(window.key)
        store.message = nil
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                WindowFocus.requestClose(pid: window.ownerPID, id: window.id)
            }.value
            guard let self else { return }
            self.closingWindows.remove(window.key)
            self.store.refresh(includeWindows: true)
            guard result != .success, self.store.windows?.all.contains(where: { $0.key == window.key }) == true else { return }
            self.store.message = switch result {
            case .apiDisabled: "Autorise ProjectHop dans Accessibilité pour fermer cette fenêtre."
            case .attributeUnsupported, .noValue, .actionUnsupported: "Cette fenêtre ne propose pas de bouton de fermeture accessible."
            case .cannotComplete: "L’app n’a pas confirmé la fermeture. Vérifie si elle demande d’enregistrer."
            default: "ProjectHop n’a pas pu fermer cette fenêtre."
            }
        }
    }

    private func openWindow(_ selected: SpaceWindow, fromProjectButton: Bool = false) {
        let selectedAt = CACurrentMediaTime()
        if !fromProjectButton { store.refresh(includeWindows: true) }
        guard let window = store.windows?.all.first(where: { $0.key == selected.key }) else {
            store.message = "Cette fenêtre a été fermée."
            return
        }
        if !fromProjectButton { cancelProjectActivation() }
        let space = store.location(for: window)
        let singleWindowApplication = store.windows?.all.contains {
            $0.ownerPID == window.ownerPID && $0.id != window.id
        } == false
        let sandboxed = WindowFocus.isSandboxed
        let useDockSwipe = !singleWindowApplication && !window.isMinimized
        let swipeFirst = projectMode.enabled
        let skipDelay = swipeFirst || (sandboxed ? useDockSwipe : fromProjectButton)
        let delay: Duration = skipDelay ? .zero : .milliseconds(80)
        beginSelection(delay: delay, keepDock: fromProjectButton) {
            guard let application = NSRunningApplication(processIdentifier: window.ownerPID) else { return }
            if application.isHidden { application.unhide() }
            var usedDockSwipe = false
            if let space, !self.system.isCurrent(space) {
                let swipe = {
                    let elapsed = Int((CACurrentMediaTime() - selectedAt) * 1000)
                    self.focusLog.notice("Dock swipe requested for window \(window.id, privacy: .public) at \(elapsed, privacy: .public) ms since selection")
                    return await self.system.swipeTo(space)
                }
                if swipeFirst { usedDockSwipe = await swipe() }
                var reachedSpace = usedDockSwipe
                guard !Task.isCancelled else { return }
                let changesApplication = NSWorkspace.shared.frontmostApplication?.processIdentifier != window.ownerPID
                let usingAppSwitcherMode = singleWindowApplication && changesApplication
                if !reachedSpace, WindowFocus.isTrusted, !window.isMinimized, !sandboxed || usingAppSwitcherMode {
                    var requested = changesApplication && self.system.requestActivation(
                        pid: window.ownerPID, windowID: window.id, usingAppSwitcherMode: usingAppSwitcherMode
                    )
                    var idleTimeout = Duration.milliseconds(650)
                    if !usingAppSwitcherMode {
                        let result = await WindowFocus.raiseForSpaceTransition(pid: window.ownerPID, id: window.id)
                        guard !Task.isCancelled else { return }
                        self.focusLog.notice("AXRaise before switching to space \(space.windowServerID, privacy: .public), window \(window.id, privacy: .public): \(result.rawValue, privacy: .public)")
                        requested = requested || result == .success
                        if fromProjectButton, !sandboxed, space.kind == .desktop, result != .success {
                            idleTimeout = .milliseconds(120)
                        }
                    }
                    if requested {
                        reachedSpace = await self.system.waitForSpaceTransition(to: space, idleTimeout: idleTimeout)
                    }
                }
                guard !Task.isCancelled else { return }
                if !reachedSpace, !swipeFirst, useDockSwipe || fromProjectButton {
                    reachedSpace = await swipe()
                    usedDockSwipe = reachedSpace
                }
                if !reachedSpace, fromProjectButton, !sandboxed {
                    reachedSpace = await self.visit(space)
                }
                guard !Task.isCancelled else { return }
                guard reachedSpace else {
                    self.focusLog.notice("Space \(space.windowServerID, privacy: .public) not reached for window \(window.id, privacy: .public)")
                    if fromProjectButton { self.store.message = "Impossible d’afficher le bureau du projet." }
                    return
                }
            }
            guard !Task.isCancelled else { return }
            guard space.map(self.system.isCurrent) != false else { return }
            if sandboxed {
                let result = await self.confirmWindowInSandbox(window, in: space, application: application)
                guard !Task.isCancelled else { return }
                let elapsed = Int((CACurrentMediaTime() - selectedAt) * 1000)
                self.focusLog.notice("window \(window.id, privacy: .public) \(result.rawValue, privacy: .public) in \(elapsed, privacy: .public) ms since selection (WindowServer)")
                if result == .focused {
                    self.store.refresh()
                } else {
                    self.store.message = result.description
                }
                return
            }
            if fromProjectButton {
                _ = self.system.requestActivation(
                    pid: window.ownerPID, windowID: window.id, usingAppSwitcherMode: singleWindowApplication
                )
            }
            if !self.isForeground(application) {
                NSApp.yieldActivation(to: application)
                _ = application.activate(from: .current)
            }
            var result = WindowFocus.Result.missingWindow
            for attempt in 0..<(fromProjectButton ? 4 : 3) {
                if !fromProjectButton || attempt > 0 { try? await Task.sleep(for: .milliseconds(100)) }
                guard !Task.isCancelled, space.map(self.system.isCurrent) != false else { return }
                if WindowFocus.isTrusted {
                    result = await Task.detached(priority: .userInitiated) {
                        WindowFocus.raise(pid: window.ownerPID, id: window.id, minimized: window.isMinimized)
                    }.value
                } else {
                    // AppKit can already select the right window when the app is brought forward on its Space.
                    result = WindowFocus.frontVisibleWindowID(pid: window.ownerPID) == window.id
                        ? .focused : .notAuthorized
                }
                guard !Task.isCancelled, space.map(self.system.isCurrent) != false else { return }
                if usedDockSwipe, result == .missingWindow,
                   WindowFocus.frontVisibleWindowID(pid: window.ownerPID) == window.id {
                    result = .focused
                }
                let reachedWindow = fromProjectButton
                    ? await WindowFocus.confirmsFrontWindow(pid: window.ownerPID, among: [window.id])
                    : result == .focused && WindowFocus.isWindowVisible(pid: window.ownerPID, id: window.id)
                guard !Task.isCancelled, space.map(self.system.isCurrent) != false else { return }
                let rightApplication = self.isForeground(application)
                if reachedWindow && rightApplication {
                    self.focusLog.notice("window \(window.id, privacy: .public) focused")
                    self.store.refresh()
                    return
                }
                if result == .focused { result = rightApplication ? .differentWindow : .applicationNotActive }
                if !rightApplication {
                    _ = application.activate(from: .current)
                }
            }
            self.focusLog.notice("window \(window.id, privacy: .public) \(result.rawValue, privacy: .public)")
            self.store.message = result.description
        }
    }

    private func confirmWindowInSandbox(_ window: SpaceWindow, in space: DesktopSpace?,
                                        application: NSRunningApplication) async -> WindowFocus.Result {
        var result = WindowFocus.Result.applicationNotActive
        for attempt in 0..<13 {
            let activeSpace = space.flatMap { target in
                system.readSpaces()?.first { $0.id == target.id && $0.isActive }
            }
            guard !Task.isCancelled, space == nil || activeSpace != nil else { return .differentWindow }
            if isForeground(application) {
                // A dedicated full-screen Space identifies its owner even when CGWindowList omits it.
                if activeSpace?.fullScreenWindowIDs == [window.id]
                    || WindowFocus.frontVisibleWindowID(pid: window.ownerPID) == window.id {
                    return .focused
                }
                result = .missingWindow
            } else {
                result = .applicationNotActive
                if attempt == 2 {
                    NSApp.yieldActivation(to: application)
                    if !system.requestActivation(pid: window.ownerPID, windowID: window.id, usingAppSwitcherMode: false) {
                        _ = application.activate(from: .current)
                    }
                }
            }
            try? await Task.sleep(for: .milliseconds(16))
        }
        return result
    }

    private func isForeground(_ application: NSRunningApplication) -> Bool {
        let workspace = NSWorkspace.shared
        let pid = application.processIdentifier
        return workspace.frontmostApplication?.processIdentifier == pid
            && (application.activationPolicy != .regular || workspace.menuBarOwningApplication?.processIdentifier == pid)
    }

    private func beginSelection(delay: Duration, keepDock: Bool, _ action: @escaping @MainActor () async -> Void) {
        switchTask?.cancel()
        if verification == nil, !keepDock { sideDock.dismiss() }
        hideBar()
        store.message = nil
        selectionGeneration += 1
        let generation = selectionGeneration
        switchTask = Task { [weak self] in
            defer {
                if self?.selectionGeneration == generation { self?.switchTask = nil }
            }
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            await action()
        }
    }

    private func visit(_ space: DesktopSpace) async -> Bool {
        guard !Task.isCancelled, system.switchTo(space) else { return false }
        for _ in 0..<12 {
            guard !Task.isCancelled else { return false }
            if system.isCurrent(space), !system.isTransitioning(on: space.displayID) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        return false
    }

    private func verifyCrossSpaceFixture(at url: URL) async {
        var originalSpace: String?
        var status: Int32 = 0
        defer {
            nativeSwitcher.dismiss()
            hideBar()
            if let originalSpace, let space = system.readSpaces()?.first(where: { $0.id == originalSpace }) {
                _ = system.switchTo(space)
            }
            if let verificationDomain { preferences.removePersistentDomain(forName: verificationDomain) }
            fflush(nil)
            exit(status)
        }
        do {
            let fixture = try JSONDecoder().decode(CrossSpaceFixture.self, from: Data(contentsOf: url))
            originalSpace = fixture.originalSpace
            print("Mode Accessibilité : \(WindowFocus.isTrusted ? "autorisé" : "vérification WindowServer")")
            guard fixture.targets.count == 2, fixture.targets[0].space != fixture.targets[1].space else {
                throw VerificationError(message: "Deux Spaces distincts sont requis.")
            }

            store.refresh(includeWindows: true)
            var groups: [UUID] = []
            for target in fixture.targets {
                let owner = target.ownerPID ?? fixture.pid
                guard let window = store.windows?.all.first(where: { $0.id == target.window && $0.ownerPID == owner }),
                      store.location(for: window)?.id == target.space else {
                    throw VerificationError(message: "La fenêtre \(target.window) ne se trouve pas sur le Space attendu.")
                }
                let group = store.addGroup()
                store.renameGroup(group, to: target.name)
                guard store.assignWindow(window.key, to: group) else {
                    throw VerificationError(message: "Affectation au projet impossible.")
                }
                groups.append(group)
            }

            let keyboardTest = WindowFocus.isTrusted && CGPreflightPostEventAccess()
                && NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").count == 1
            if keyboardTest {
                registerHotkey()
                Self.postTestKey(kVK_Tab, flags: .maskAlternate)
                for _ in 0..<12 {
                    if nativeSwitcher.isVisible { break }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                guard nativeSwitcher.isVisible else {
                    throw VerificationError(message: "⌥ Tab n’a pas ouvert le sélecteur.")
                }
                print("⌥ Tab reçu · sélecteur ouvert")
                nativeSwitcher.dismiss()
            }
            for index in [0, 1, 0] {
                let target = fixture.targets[index]
                let initial = keyboardTest ? 1 - index : index
                guard nativeSwitcher.show(filter: .project(groups[initial])) else {
                    throw VerificationError(message: "Le sélecteur n’a pas pu s’ouvrir.")
                }
                if keyboardTest {
                    if index == 0 {
                        Self.postTestKey(kVK_UpArrow, flags: [])
                    } else {
                        Self.postTestKey(kVK_PageDown, flags: .maskSecondaryFn)
                    }
                    for _ in 0..<12 {
                        if nativeSwitcher.selectedWindow?.id == target.window { break }
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                }
                guard nativeSwitcher.selectedWindow?.id == target.window else {
                    throw VerificationError(message: "Le filtre \(target.name) ne sélectionne pas la bonne fenêtre.")
                }
                if keyboardTest { print("Carrousel clavier · \(target.name)") }
                nativeSwitcher.commit()
                await switchTask?.value
                let owner = target.ownerPID ?? fixture.pid
                let focusFile = url.deletingLastPathComponent().appending(path: "key-window.txt")
                var observed = ""
                var matchedSpace: DesktopSpace?
                for _ in 0..<20 {
                    let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                    let menuPID = NSWorkspace.shared.menuBarOwningApplication?.processIdentifier
                    let reportedKey = (try? String(contentsOf: focusFile, encoding: .utf8)).flatMap(UInt32.init)
                    let focused = WindowFocus.isTrusted ? WindowFocus.focusedWindowID(pid: owner) : reportedKey
                    let activeSpace = system.readSpaces()?.first(where: { $0.id == target.space && $0.isActive })
                    let visible = activeSpace?.kind == .fullScreen
                        ? WindowFocus.isWindowVisible(pid: owner, id: target.window)
                        : WindowFocus.frontVisibleWindowID(pid: owner) == target.window
                    if frontPID == owner, menuPID == owner, focused == target.window, visible, let activeSpace {
                        matchedSpace = activeSpace
                        break
                    }
                    observed = "PID \(String(describing: frontPID)), menu \(String(describing: menuPID)), fenêtre active \(String(describing: focused)), visible \(visible), Space actif \(activeSpace != nil)"
                    try? await Task.sleep(for: .milliseconds(60))
                }
                guard let matchedSpace else {
                    throw VerificationError(message: "Attendu fenêtre \(target.window) sur \(target.space), obtenu \(observed).")
                }
                print("PASS \(target.name) · PID \(owner) · fenêtre \(target.window) · Space \(matchedSpace.windowServerID) · menu \(owner)")
            }
        } catch {
            print("ÉCHEC \(error)")
            status = 1
        }
    }

    private struct VerificationError: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    private static func postTestKey(_ key: Int, flags: CGEventFlags) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
        }
    }

    private func registerHotkey() {
        guard hotkeyTap == nil, WindowFocus.isTrusted else { return }
        let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
                 | (CGEventMask(1) << CGEventType.keyUp.rawValue)
                 | (CGEventMask(1) << CGEventType.scrollWheel.rawValue)
                 | (CGEventMask(1) << CGEventType.mouseMoved.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let app = Unmanaged<GroupBarApp>.fromOpaque(context).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    MainActor.assumeIsolated {
                        if let tap = app.hotkeyTap { CGEvent.tapEnable(tap: tap, enable: true) }
                    }
                    return Unmanaged.passUnretained(event)
                }

                if type == .mouseMoved {
                    let point = event.location
                    MainActor.assumeIsolated { app.nativeSwitcher.handlePointerMove(quartzPoint: point) }
                    return Unmanaged.passUnretained(event)
                }

                if type == .scrollWheel {
                    guard let scroll = NSEvent(cgEvent: event) else { return Unmanaged.passUnretained(event) }
                    let delta = CGPoint(x: scroll.scrollingDeltaX, y: scroll.scrollingDeltaY)
                    let phase = scroll.phase
                    let momentum = !scroll.momentumPhase.isEmpty
                    let handled = MainActor.assumeIsolated {
                        app.nativeSwitcher.handleScroll(delta: delta, phase: phase, momentum: momentum)
                    }
                    return handled ? nil : Unmanaged.passUnretained(event)
                }

                let flags = event.flags
                guard flags.intersection([.maskCommand, .maskControl]).isEmpty else {
                    return Unmanaged.passUnretained(event)
                }
                let key = Int(event.getIntegerValueField(.keyboardEventKeycode))
                if key == kVK_Tab && flags.contains(.maskAlternate) {
                    let configuring = MainActor.assumeIsolated {
                        app.setupPanel?.isVisible == true || app.sideDock.isBusy
                    }
                    guard !configuring else { return Unmanaged.passUnretained(event) }
                    if type == .keyDown {
                        let backwards = flags.contains(.maskShift)
                        DispatchQueue.main.async { app.handleShortcut(backwards: backwards) }
                    }
                    return nil
                }
                if type == .keyDown {
                    let handled = MainActor.assumeIsolated {
                        guard let action = NativeSwitcher.ArrowAction(key) else { return false }
                        return app.nativeSwitcher.handleNavigation(action)
                    }
                    if handled { return nil }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            store.message = "Le raccourci ⌥ Tab est indisponible. Ouvre le sélecteur depuis la barre des menus."
            focusLog.notice("Option+Tab indisponible")
            return
        }
        hotkeyTap = tap
        hotkeySource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        focusLog.notice("Option+Tab actif")
    }
}
