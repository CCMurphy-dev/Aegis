import AppKit

extension SpacemanSnapshot {
    /// Resolve active workspaces by physical UUID. Hidden workspaces use the
    /// configured monitor, falling back to main when it is disconnected.
    func spaces(screens: [WMDisplay], fallback: [String], hideEmpty: Bool = true,
                labels: [String: String] = [:], fullscreen: Set<Int> = []) -> [WMSpace] {
        let occupied = Set(tiles.map(\.workspace))
        return workspaces(fallback: fallback).compactMap { workspace in
            let active = displays.first { $0.workspace == workspace }
            guard !hideEmpty || active != nil || occupied.contains(workspace) else { return nil }
            let monitor = config.monitor(for: workspace)
            let uuid = active?.id ?? displays.first { $0.name == monitor }?.id ?? monitor
            let display = screens.first { $0.uuid.caseInsensitiveCompare(uuid) == .orderedSame }
                ?? (monitor == "secondary" ? screens.dropFirst().first : nil)
            let label = labels[workspace.name]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let index = display?.index ?? 1
            return WMSpace(
                id: workspace.index, index: workspace.index, display: index,
                label: label.isEmpty ? workspace.name : label, layoutType: .tiling,
                isFocused: active != nil, isFullscreen: active != nil && fullscreen.contains(index)
            )
        }
    }
}

final class SpacemanAdapter: WindowManagerProtocol {
    let name = "Spaceman"
    let capabilities: WMCapabilities = []
    let eventRouter: EventRouter
    private let service: SpacemanService
    private var polling: Task<Void, Never>?
    private var selection: Task<Void, Never>?
    private var snapshot: SpacemanSnapshot?
    private var spaces: [WMSpace] = []
    private var windows: [WMWindow] = []
    private var displays: [WMDisplay] = []
    private var screens: [WMDisplay] = []
    private var fullscreen = Set<Int>()

    init(eventRouter: EventRouter, service: SpacemanService = SpacemanService()) {
        self.eventRouter = eventRouter
        self.service = service
    }

    func start() {
        guard polling == nil else { return }
        refreshDisplays()
        NotificationCenter.default.addObserver(
            self, selector: #selector(refreshDisplays),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(refreshDisplays),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
        )
        polling = Task { [weak self, service] in
            var failures = 0
            while !Task.isCancelled, self != nil {
                do {
                    let state = try await service.read()
                    guard !Task.isCancelled else { return }
                    self?.apply(state)
                    failures = 0
                } catch {
                    guard !Task.isCancelled else { return }
                    failures += 1
                    // Don't flash an empty row during a switch. Never keep
                    // presenting a paused or persistently unreachable agent.
                    if case SpacemanError.paused = error { failures = 3 }
                    if failures >= 3 || self?.snapshot == nil { self?.apply(nil) }
                }
                try? await Task.sleep(for: .milliseconds(750))
            }
        }
    }

    func stop() {
        polling?.cancel()
        polling = nil
        selection?.cancel()
        selection = nil
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func refreshDisplays() {
        screens = NSScreen.screens.enumerated().compactMap { offset, screen in
            guard let id = DisplayScreenMatcher.displayID(for: screen),
                  let uuid = DisplayScreenMatcher.getScreenUUID(screen) else { return nil }
            return WMDisplay(id: Int(id), uuid: uuid, index: offset + 1,
                             frame: screen.frame, spaces: [], hasFocus: false)
        }
        fullscreen = Self.fullscreenDisplays(screens)
        apply(snapshot)
    }

    /// Check only on native Space and topology changes. A maximized tile
    /// should never hide the bar merely because it covers the screen.
    private static func fullscreenDisplays(_ screens: [WMDisplay]) -> Set<Int> {
        guard AXIsProcessTrusted(),
              let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                     kCGNullWindowID) as? [[String: Any]] else { return [] }
        var bounds: [CGWindowID: CGRect] = [:]
        var pids = Set<pid_t>()
        for row in rows {
            guard row[kCGWindowLayer as String] as? Int == 0,
                  let id = row[kCGWindowNumber as String] as? CGWindowID,
                  let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                  let frame = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: frame) else { continue }
            bounds[id] = rect
            pids.insert(pid)
        }
        var result = Set<Int>()
        for pid in pids {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.1)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
                  let windows = value as? [AXUIElement] else { continue }
            for window in windows {
                var id: CGWindowID = 0
                var full: CFTypeRef?
                guard _AXUIElementGetWindow(window, &id) == .success, let rect = bounds[id],
                      AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &full) == .success,
                      full as? Bool == true else { continue }
                let center = CGPoint(x: rect.midX, y: rect.midY)
                if let screen = screens.first(where: { CGDisplayBounds(CGDirectDisplayID($0.id)).contains(center) }) {
                    result.insert(screen.index)
                }
            }
        }
        return result
    }

    func apply(_ state: SpacemanSnapshot?) {
        let config = AegisConfig.shared
        let nextSpaces = state?.spaces(screens: screens, fallback: config.workspaceOrder,
                                       hideEmpty: config.hideEmptyWorkspaces,
                                       labels: config.workspaceLabelOverrides, fullscreen: fullscreen) ?? []
        let focusedTile = state?.tiles.first { $0.window == state?.focused }
        let focusedDisplay = nextSpaces.first { $0.index == focusedTile?.workspace.index }?.display
        let nextDisplays = screens.map { screen in
            WMDisplay(id: screen.id, uuid: screen.uuid, index: screen.index, frame: screen.frame,
                      spaces: nextSpaces.filter { $0.display == screen.index }.map(\.index),
                      hasFocus: screen.index == (focusedDisplay ?? 1))
        }
        let displaysChanged = nextDisplays.count != displays.count || zip(nextDisplays, displays).contains {
            $0.id != $1.id || $0.uuid != $1.uuid || $0.frame != $1.frame
        }
        let spacesChanged = nextSpaces != spaces
        let windowsChanged = state != snapshot
        displays = nextDisplays
        spaces = nextSpaces
        snapshot = state
        if windowsChanged {
            windows = state?.tiles.map { tile in
                let app = NSRunningApplication(processIdentifier: tile.window.app.pid)
                let name = app?.localizedName ?? app?.bundleIdentifier ?? "Window"
                let visible = state?.displays.contains { $0.workspace == tile.workspace } == true
                return WMWindow(
                    id: Int(tile.window.windowId), pid: tile.window.app.pid, title: name,
                    app: app?.bundleIdentifier ?? name,
                    appName: name, space: tile.workspace.index, frame: nil,
                    hasFocus: state?.focused == tile.window, stackIndex: 0,
                    isMinimized: false, isHidden: false, isVisible: visible,
                    isFloating: state?.floating.contains(tile.window.windowId) == true, isFullscreen: false
                )
            } ?? []
        }
        if displaysChanged || spacesChanged { eventRouter.publish(.spaceChanged) }
        else if windowsChanged { eventRouter.publish(.windowsChanged) }
    }

    func getCurrentSpaces() -> [WMSpace] { spaces }
    func getSpacesForDisplay(_ displayIndex: Int) -> [WMSpace] { spaces.filter { $0.display == displayIndex } }
    func getFocusedSpace() -> WMSpace? {
        let focused = windows.first(where: \.hasFocus)?.space
        return spaces.first { $0.index == focused } ?? spaces.first(where: \.isFocused)
    }
    func getFocusedSpaceIndex() -> Int { getFocusedSpace()?.index ?? 0 }
    func spaceHasFocusedWindow(_ spaceIndex: Int) -> Bool { windows.contains { $0.space == spaceIndex && $0.hasFocus } }
    func getCurrentDisplays() -> [WMDisplay] { displays }
    func getAllWindows() -> [WMWindow] { windows }
    func getWindowsForSpace(_ spaceIndex: Int) -> [WMWindow] { windows.filter { $0.space == spaceIndex } }
    func getWindow(_ id: Int) -> WMWindow? { windows.first { $0.id == id } }
    func getWindowSpace(_ windowId: Int) -> Int? { getWindow(windowId)?.space }
    func getVersion() -> String { snapshot?.version ?? "Unavailable" }

    func getWindowIconsForSpace(_ spaceIndex: Int) -> [WindowIcon] {
        let excluded = AegisConfig.shared.excludedApps
        var icons = getWindowsForSpace(spaceIndex).compactMap { window -> WindowIcon? in
            guard !excluded.contains(window.app), !excluded.contains(window.appName) else { return nil }
            return WindowIcon(
                id: window.id, pid: window.pid, title: window.title, app: window.app,
                appName: window.appName,
                icon: NSRunningApplication(processIdentifier: window.pid)?.icon ?? NSImage(named: NSImage.applicationIconName),
                frame: nil, hasFocus: window.hasFocus, stackIndex: 0, isMinimized: false, isHidden: false
            )
        }
        // Keep the focus dot on a visible icon even in a collapsed +N row.
        let limit = AegisConfig.shared.maxAppIconsPerSpace
        if limit > 0, let index = icons.firstIndex(where: \.hasFocus), index >= limit {
            icons.insert(icons.remove(at: index), at: limit - 1)
        }
        return icons
    }

    func getAppIconsForSpace(_ spaceIndex: Int) -> [NSImage] {
        var seen = Set<String>()
        return getWindowIconsForSpace(spaceIndex).compactMap { seen.insert($0.app).inserted ? $0.icon : nil }
    }

    func getAppIcon(for appName: String) -> NSImage? {
        guard let window = windows.first(where: { $0.app == appName || $0.appName == appName }) else { return nil }
        return NSRunningApplication(processIdentifier: window.pid)?.icon
    }

    private func select(_ target: SpacemanSnapshot.Target) {
        guard polling != nil else { return }
        selection?.cancel()
        selection = Task { [weak self, service] in
            try? await service.select(target)
            try? await Task.sleep(for: .milliseconds(100))
            guard let state = try? await service.read(), !Task.isCancelled else { return }
            self?.apply(state)
        }
    }

    func focusSpace(_ index: Int) {
        guard spaces.contains(where: { $0.index == index }),
              let workspace = snapshot?.workspaces(fallback: []).first(where: { $0.index == index }) else { return }
        select(.workspace(workspace))
    }

    func focusWindow(_ id: Int) {
        guard let tile = snapshot?.tiles.first(where: { $0.window.windowId == id }) else { return }
        select(.window(tile))
    }

    // Only workspace selection and exact window selection are supported.
    func focusWindowByAppName(_ appName: String) -> Bool { false }
    func moveWindow(_ id: Int, toSpace index: Int) {}
    func moveWindowAndFocus(_ id: Int, toSpace index: Int) {}
    func moveWindowToSpace(_ windowId: Int, spaceIndex: Int, insertBeforeWindowId: Int?, shouldStack: Bool) {}
    func toggleLayout() {}
}
