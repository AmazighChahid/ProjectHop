import AppKit

@MainActor
final class ProjectAppVisibility {
    private struct Selection {
        let projectPIDs: Set<pid_t>
        let applicationsToHide: [NSRunningApplication]
    }

    private struct SuspendedWindow {
        let window: SpaceWindow
        let handle: WindowFocus.FullScreenWindow
        let displayID: String
        let desktopWindowID: CGWindowID
    }

    private let system: SpaceSystem
    private let store: GroupStore
    private var selection: Selection?
    private var updatePending = false
    private var update: Task<Void, Never>?
    private var hiddenApps: Set<NSRunningApplication> = []
    private var suspendedWindows: [NSRunningApplication: [SuspendedWindow]] = [:]

    init(system: SpaceSystem, store: GroupStore) {
        self.system = system
        self.store = store
    }

    var needsRestoration: Bool { update != nil || !hiddenApps.isEmpty || !suspendedWindows.isEmpty }
    var isUpdating: Bool { update != nil }

    func showOnly(projectPIDs: Set<pid_t>, among applications: [NSRunningApplication]) {
        selection = Selection(projectPIDs: projectPIDs, applicationsToHide: applications)
        scheduleUpdate()
    }

    func revealProject(projectPIDs: Set<pid_t>) -> Bool {
        let willRestoreWindows = update != nil || hiddenApps.union(suspendedWindows.keys).contains {
            projectPIDs.contains($0.processIdentifier)
        }
        selection = Selection(projectPIDs: projectPIDs, applicationsToHide: [])
        if willRestoreWindows { scheduleUpdate() }
        return willRestoreWindows
    }

    func restoreAll() {
        selection = nil
        if needsRestoration { scheduleUpdate() }
    }

    func waitForUpdate() async {
        await update?.value
    }

    private func scheduleUpdate() {
        updatePending = true
        guard update == nil else { return }
        // Finish each window transition before acting on a newer selection.
        update = Task {
            while updatePending {
                updatePending = false
                await applySelection()
            }
            update = nil
        }
    }

    private func shouldKeep(_ app: NSRunningApplication) -> Bool {
        selection?.projectPIDs.contains(app.processIdentifier) ?? true
    }

    private func shouldHide(_ app: NSRunningApplication) -> Bool {
        selection?.applicationsToHide.isEmpty == false && !shouldKeep(app)
    }

    private func applySelection() async {
        for app in hiddenApps.union(suspendedWindows.keys) where app.isTerminated || shouldKeep(app) {
            await restore(app)
        }
        guard let selection, !selection.applicationsToHide.isEmpty, let currentSpaces = system.readSpaces() else { return }
        let fullScreenSpaces = currentSpaces.filter { $0.kind == .fullScreen }
        if !fullScreenSpaces.isEmpty { store.refresh(includeWindows: true, includeNames: false) }
        var fullScreenApps: [(app: NSRunningApplication, spaces: [DesktopSpace])] = []
        for app in selection.applicationsToHide where app.activationPolicy == .regular && !app.isHidden && !app.isTerminated {
            guard shouldHide(app) else { continue }
            let spaces = fullScreenSpaces.filter { space in
                if let bundleID = space.bundleID, bundleID == app.bundleIdentifier { return true }
                return store.windows?.bySpace[space.id]?.contains { window in
                    window.ownerPID == app.processIdentifier && space.fullScreenWindowIDs.contains(window.id)
                } == true
            }
            if spaces.isEmpty { hide(app) }
            else { fullScreenApps.append((app, spaces)) }
        }
        // Full-screen transitions can take time. The ordinary hide requests have already been sent.
        for (app, spaces) in fullScreenApps where !app.isHidden && !app.isTerminated {
            guard shouldHide(app) else { continue }
            guard await leaveFullScreen(app, in: spaces) else {
                await restore(app)
                continue
            }
            hide(app)
        }
    }

    private func hide(_ app: NSRunningApplication) {
        guard shouldHide(app), !app.isTerminated else { return }
        // On macOS 27.2 the request can return false before the app becomes hidden.
        _ = app.hide()
        hiddenApps.insert(app)
    }

    private func leaveFullScreen(_ app: NSRunningApplication, in spaces: [DesktopSpace]) async -> Bool {
        for space in spaces {
            let windows = (store.windows?.bySpace[space.id] ?? []).filter {
                $0.ownerPID == app.processIdentifier && space.fullScreenWindowIDs.contains($0.id)
            }
            if windows.isEmpty, app.bundleIdentifier != nil, space.bundleID == app.bundleIdentifier { return false }
            for window in windows {
                guard shouldHide(app) else { return true }
                guard let handle = await Task.detached(operation: { WindowFocus.fullScreenWindow(for: window) }).value,
                      shouldHide(app) else { return false }
                store.suspendFullScreenSpace(space, for: window)
                let change = await Task.detached { handle.request(false, matching: window.id) }.value
                guard change != .unavailable,
                      let desktop = await waitForFullScreenChange(handle, from: window.id,
                                                                   on: space.displayID, entering: false) else {
                    store.finishFullScreenRestore(for: window)
                    return false
                }
                if change == .requested {
                    suspendedWindows[app, default: []].append(SuspendedWindow(
                        window: window, handle: handle, displayID: space.displayID, desktopWindowID: desktop.id
                    ))
                } else {
                    store.finishFullScreenRestore(for: window)
                }
            }
        }
        return true
    }

    private func restore(_ app: NSRunningApplication) async {
        let wasHidden = hiddenApps.remove(app) != nil
        if !app.isTerminated, wasHidden || (app.isHidden && suspendedWindows[app] != nil) {
            _ = app.unhide()
            for _ in 0..<20 where app.isHidden && !app.isTerminated {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if wasHidden, app.isHidden, !app.isTerminated { hiddenApps.insert(app) }
        }
        guard let windows = suspendedWindows[app] else { return }
        var remaining: [SuspendedWindow] = []
        for suspended in windows {
            if app.isTerminated {
                store.finishFullScreenRestore(for: suspended.window)
                continue
            }
            if !app.isHidden {
                let space = await restoreFullScreen(suspended, in: app)
                store.finishFullScreenRestore(for: suspended.window, in: space)
            } else {
                remaining.append(suspended)
            }
        }
        suspendedWindows[app] = remaining.isEmpty ? nil : remaining
    }

    private func restoreFullScreen(_ suspended: SuspendedWindow, in app: NSRunningApplication) async -> DesktopSpace? {
        let handle = suspended.handle
        let id = suspended.desktopWindowID
        guard await Task.detached(operation: { handle.currentID() == id }).value else { return nil }
        if !app.isActive || !WindowFocus.isWindowVisible(pid: app.processIdentifier, id: id) {
            if !system.requestActivation(pid: app.processIdentifier, windowID: id, usingAppSwitcherMode: false) {
                NSApp.yieldActivation(to: app)
                _ = app.activate(from: .current)
            }
            _ = await WindowFocus.raiseForSpaceTransition(pid: app.processIdentifier, id: id)
            for _ in 0..<16 {
                if app.isActive && WindowFocus.isWindowVisible(pid: app.processIdentifier, id: id) { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        let change = await Task.detached { handle.request(true, matching: id) }.value
        if change != .unavailable,
           let space = await waitForFullScreenChange(handle, from: id, on: suspended.displayID, entering: true)?.space {
            return space
        }
        guard !app.isHidden, !system.isTransitioning(on: suspended.displayID),
              await Task.detached(operation: { handle.enterUsingButton(matching: id) }).value else { return nil }
        return await waitForFullScreenChange(handle, from: id, on: suspended.displayID, entering: true)?.space
    }

    private func waitForFullScreenChange(_ handle: WindowFocus.FullScreenWindow, from originalID: CGWindowID,
                                         on displayID: String, entering: Bool) async -> (id: CGWindowID, space: DesktopSpace?)? {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            let state = await Task.detached { (id: handle.currentID(), fullScreen: handle.isFullScreen) }.value
            if let id = state.id, state.fullScreen == entering, let spaces = system.readSpaces() {
                let fullScreen = spaces.first {
                    $0.fullScreenWindowIDs.contains(id)
                        || (!entering && $0.fullScreenWindowIDs.contains(originalID))
                }
                if (fullScreen != nil) == entering,
                   !system.isTransitioning(on: fullScreen?.displayID ?? displayID) {
                    return (id, fullScreen)
                }
            }
            try? await Task.sleep(for: .milliseconds(75))
        }
        return nil
    }
}
