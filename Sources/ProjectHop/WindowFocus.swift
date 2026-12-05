import AppKit
import ApplicationServices
import Darwin
import Security
import Synchronization

enum WindowFocus {
    private typealias GetID = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private typealias CreateFromToken = @convention(c) (CFData) -> Unmanaged<AXUIElement>?

    private struct WindowKey: Hashable {
        let pid: pid_t
        let id: CGWindowID
    }

    private struct WindowHandle: @unchecked Sendable {
        let element: AXUIElement
    }

    private static let knownWindows = Mutex<[WindowKey: WindowHandle]>([:])

    static var isTrusted: Bool { AXIsProcessTrusted() }
    static let isSandboxed: Bool = {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, "com.apple.security.app-sandbox" as CFString, nil) as? Bool == true
    }()

    enum Result: String, Sendable {
        case focused, notAuthorized, unavailable, missingWindow, raiseFailed, differentWindow, applicationNotActive

        var description: String {
            switch self {
            case .focused: "Fenêtre au premier plan."
            case .notAuthorized: "Cette version attend l’autorisation Accessibilité."
            case .unavailable: "macOS ne permet pas d’identifier la fenêtre."
            case .missingWindow: "La fenêtre n’est pas encore accessible sur ce bureau."
            case .raiseFailed: "L’app n’a pas pu afficher cette fenêtre."
            case .differentWindow: "L’app a gardé une autre fenêtre au premier plan."
            case .applicationNotActive: "La fenêtre est visible, mais macOS n’a pas activé son application."
            }
        }
    }

    @MainActor
    static func requestAccess() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) { openSettings() }
    }

    @MainActor
    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    static func raise(pid: pid_t, id: CGWindowID, minimized: Bool) -> Result {
        guard isTrusted else { return .notAuthorized }
        guard let getID = getWindowID else { return .unavailable }
        let key = WindowKey(pid: pid, id: id)
        guard let window = resolveWindow(key, getID: getID) else {
            return .missingWindow
        }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.4)
        remember(window, for: key)
        if minimized {
            _ = AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        _ = AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        guard AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success else {
            return .raiseFailed
        }

        var focused: CFTypeRef?
        if AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &focused) == .success,
           let focused, CFGetTypeID(focused) == AXUIElementGetTypeID(),
           let focusedID = windowID(unsafeDowncast(focused, to: AXUIElement.self), getID) {
            return focusedID == id ? .focused : .differentWindow
        }
        return frontVisibleWindowID(pid: pid) == id ? .focused : .differentWindow
    }

    static func raiseForSpaceTransition(pid: pid_t, id: CGWindowID) async -> AXError {
        let task = Task.detached(priority: .userInitiated) {
            guard isTrusted, let getID = getWindowID else { return AXError.apiDisabled }
            let key = WindowKey(pid: pid, id: id)
            guard let window = resolveWindow(key, getID: getID), !Task.isCancelled else { return AXError.invalidUIElement }
            AXUIElementSetMessagingTimeout(window, 0.25)
            let result = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            if result == .success {
                remember(window, for: key)
            } else if result == .invalidUIElement {
                _ = knownWindows.withLock { $0.removeValue(forKey: key) }
            }
            return result
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    static func requestClose(pid: pid_t, id: CGWindowID) -> AXError {
        guard isTrusted else { return .apiDisabled }
        guard let getID = getWindowID else { return .notImplemented }
        guard let window = resolveWindow(WindowKey(pid: pid, id: id), getID: getID) else { return .invalidUIElement }
        AXUIElementSetMessagingTimeout(window, 0.25)
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &value)
        guard result == .success else { return result }
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return .noValue }
        let button = unsafeDowncast(value, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(button, 0.5)
        return AXUIElementPerformAction(button, kAXPressAction as CFString)
    }

    struct FullScreenWindow: @unchecked Sendable {
        enum Change: Sendable {
            case requested, alreadyInState, unavailable
        }

        fileprivate let element: AXUIElement
        private static let attribute = "AXFullScreen"

        var isFullScreen: Bool? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, Self.attribute as CFString, &value) == .success else { return nil }
            return value as? Bool
        }

        func request(_ enabled: Bool, matching id: CGWindowID) -> Change {
            guard currentID() == id, let fullScreen = isFullScreen else { return .unavailable }
            if fullScreen == enabled { return .alreadyInState }
            let result = AXUIElementSetAttributeValue(element, Self.attribute as CFString,
                                                       enabled ? kCFBooleanTrue : kCFBooleanFalse)
            return result == .success || result == .cannotComplete ? .requested : .unavailable
        }

        func currentID() -> CGWindowID? {
            guard let getID = WindowFocus.getWindowID else { return nil }
            return WindowFocus.windowID(element, getID)
        }

        func enterUsingButton(matching id: CGWindowID) -> Bool {
            guard currentID() == id, isFullScreen == false, let getID = WindowFocus.getWindowID else { return false }
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXFullScreenButtonAttribute as CFString, &value) == .success,
                  let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
            let button = unsafeDowncast(value, to: AXUIElement.self)
            AXUIElementSetMessagingTimeout(button, 0.25)
            var owner: CFTypeRef?
            guard AXUIElementCopyAttributeValue(button, kAXWindowAttribute as CFString, &owner) == .success,
                  let owner, CFGetTypeID(owner) == AXUIElementGetTypeID(),
                  WindowFocus.windowID(unsafeDowncast(owner, to: AXUIElement.self), getID) == id,
                  currentID() == id, isFullScreen == false else { return false }
            let result = AXUIElementPerformAction(button, kAXPressAction as CFString)
            return result == .success || result == .cannotComplete
        }
    }

    static func fullScreenWindow(for window: SpaceWindow) -> FullScreenWindow? {
        guard isTrusted, let getID = getWindowID,
              let element = resolveWindow(WindowKey(pid: window.ownerPID, id: window.id), getID: getID) else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.25)
        let handle = FullScreenWindow(element: element)
        return handle.isFullScreen == true ? handle : nil
    }

    private static func resolveWindow(_ key: WindowKey, getID: GetID) -> AXUIElement? {
        let cached = knownWindows.withLock { $0[key] }?.element
        let application = AXUIElementCreateApplication(key.pid)
        AXUIElementSetMessagingTimeout(application, 0.25)
        return cached.flatMap { windowID($0, getID) == key.id ? $0 : nil }
            ?? elements(of: application).first { windowID($0, getID) == key.id }
            ?? findOffSpaceWindow(key, getID: getID)
    }

    private static func findOffSpaceWindow(_ key: WindowKey, getID: GetID) -> AXUIElement? {
        // AXWindows can omit windows on other Spaces. Resolve the exact window root through its AX token.
        guard let createFromToken, let token = CFDataCreateMutable(nil, 20) else { return nil }
        CFDataSetLength(token, 20)
        guard let bytes = CFDataGetMutableBytePtr(token) else { return nil }
        let buffer = UnsafeMutableRawBufferPointer(start: bytes, count: 20)
        buffer.storeBytes(of: key.pid, toByteOffset: 0, as: pid_t.self)
        buffer.storeBytes(of: UInt32(0), toByteOffset: 4, as: UInt32.self)
        buffer.storeBytes(of: UInt32(0x636f636f), toByteOffset: 8, as: UInt32.self)
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(250))
        var elementID: UInt64 = 0
        while !Task.isCancelled, ContinuousClock.now < deadline {
            withUnsafeBytes(of: &elementID) { tokenID in
                buffer[12..<20].copyBytes(from: tokenID)
            }
            elementID += 1
            guard let element = createFromToken(token)?.takeRetainedValue() else { continue }
            AXUIElementSetMessagingTimeout(element, 0.05)
            guard windowID(element, getID) == key.id else { continue }
            var role: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success,
               role as? String == kAXWindowRole {
                return element
            }
        }
        return nil
    }

    private static func remember(_ window: AXUIElement, for key: WindowKey) {
        knownWindows.withLock { windows in
            if windows[key] == nil, windows.count >= 32, let cachedKey = windows.keys.first {
                windows.removeValue(forKey: cachedKey)
            }
            windows[key] = WindowHandle(element: window)
        }
    }

    static func visibleWindowIDs(pid: pid_t) -> [CGWindowID] {
        let rows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard row[kCGWindowOwnerPID as String] as? pid_t == pid,
                  row[kCGWindowLayer as String] as? Int == 0 else { return nil }
            return row[kCGWindowNumber as String] as? CGWindowID
        }
    }

    static func frontVisibleWindowID(pid: pid_t) -> CGWindowID? {
        visibleWindowIDs(pid: pid).first
    }

    @concurrent
    static func confirmsFrontWindow(pid: pid_t, among ids: Set<CGWindowID>) async -> Bool {
        guard !Task.isCancelled else { return false }
        let visible = visibleWindowIDs(pid: pid)
        guard let front = visible.first, ids.contains(front) else { return false }
        // Accessibility can still report the window on the previous Space after a switch.
        if let focused = focusedWindowID(pid: pid), focused != front, visible.contains(focused) { return false }
        return true
    }

    static func isWindowVisible(pid: pid_t, id: CGWindowID) -> Bool {
        visibleWindowIDs(pid: pid).contains(id)
    }

    static func focusedWindowID(pid: pid_t) -> CGWindowID? {
        guard isTrusted, let getID = getWindowID else { return nil }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.4)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let window = unsafeDowncast(value, to: AXUIElement.self)
        guard let id = windowID(window, getID) else { return nil }
        remember(window, for: WindowKey(pid: pid, id: id))
        return id
    }

    static func titles(pid: pid_t, ids: Set<CGWindowID>) -> [CGWindowID: String] {
        guard isTrusted, let getID = getWindowID else { return [:] }
        var titles: [CGWindowID: String] = [:]
        for id in ids {
            // AXWindows can omit windows on other Spaces.
            let key = WindowKey(pid: pid, id: id)
            guard let window = resolveWindow(key, getID: getID) else { continue }
            AXUIElementSetMessagingTimeout(window, 0.25)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &value) == .success,
                  let title = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else { continue }
            titles[id] = title
        }
        return titles
    }

    private static func elements(of application: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &value) == .success
        else { return [] }
        return value as? [AXUIElement] ?? []
    }

    private static let getWindowID: GetID? = {
        let path = "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"
        guard let framework = dlopen(path, RTLD_LAZY),
              let address = dlsym(framework, "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(address, to: GetID.self)
    }()

    private static let createFromToken: CreateFromToken? = {
        let path = "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"
        guard let framework = dlopen(path, RTLD_LAZY),
              let address = dlsym(framework, "_AXUIElementCreateWithRemoteToken") else { return nil }
        return unsafeBitCast(address, to: CreateFromToken.self)
    }()

    private static func windowID(_ element: AXUIElement, _ getID: GetID) -> CGWindowID? {
        var id: CGWindowID = 0
        return getID(element, &id) == .success ? id : nil
    }
}
