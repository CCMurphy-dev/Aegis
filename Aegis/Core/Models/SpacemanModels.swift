import Foundation

// Spaceman 0.3.11 src/workspace/id.rs: slots are 1–10, then A–Z.
// Neither display order nor the presence of empty workspaces changes these IDs.
nonisolated struct SpacemanWorkspace: Decodable, Hashable {
    static let names = (1...10).map(String.init) + "ABCDEFGHIJKLMNOPQRSTUVWXYZ".map(String.init)
    let index: Int
    var name: String { Self.names[index - 1] }

    init?(_ name: String) {
        guard let offset = Self.names.firstIndex(of: name) else { return nil }
        index = offset + 1
    }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        let raw = try (try? value.decode(Int.self)).map(String.init) ?? value.decode(String.self)
        guard let workspace = Self(raw) else { throw SpacemanError.inconsistent }
        self = workspace
    }
}

nonisolated enum SpacemanError: Error { case unavailable, paused, inconsistent }

nonisolated struct SpacemanConfig: Decodable, Equatable {
    struct Settings: Decodable, Equatable {
        let workspaceOrder: [SpacemanWorkspace]
        let perDisplayWorkspaces: Bool
    }
    struct Assignment: Decodable, Equatable {
        let workspace: SpacemanWorkspace?
        let monitor: String?
    }
    let settings: Settings
    let workspaces: [Assignment]
    let rules: [Assignment]

    func orderedWorkspaces(inUse: Set<SpacemanWorkspace>, fallback: [String]) -> [SpacemanWorkspace] {
        let canonical = SpacemanWorkspace.names.compactMap(SpacemanWorkspace.init)
        var enabled = inUse.union(canonical.prefix(10))
        enabled.formUnion((workspaces + rules).compactMap(\.workspace))
        let order = settings.workspaceOrder.isEmpty ? fallback.compactMap(SpacemanWorkspace.init) : settings.workspaceOrder
        // Listing a letter in workspace_order alone doesn't enable it.
        return (order + canonical).filter { enabled.remove($0) != nil }
    }

    func monitor(for workspace: SpacemanWorkspace) -> String {
        workspaces.first { $0.workspace == workspace }?.monitor
            ?? ((6...10).contains(workspace.index) ? "secondary" : "main")
    }
}

nonisolated struct SpacemanWindow: Decodable, Hashable {
    struct App: Decodable, Hashable {
        let pid: Int32
        let launchedAt: UInt64
    }
    let app: App
    let windowId: UInt32
}

nonisolated struct SpacemanDebug: Decodable {
    struct Display: Decodable, Equatable {
        let id: String
        let name: String
        let workspace: SpacemanWorkspace
    }
    struct Tile: Decodable, Hashable {
        let workspace: SpacemanWorkspace
        let window: SpacemanWindow
    }
    let displays: [Display]
    let activeWorkspaces: [SpacemanWorkspace]
    let focused: SpacemanWindow?
    let tiles: [Tile]
    let floating: [Tile]
}

// Private persistence, read only for hidden tiles. Never restore unresolved
// bindings or infer the active workspace or focus from this file.
nonisolated struct SpacemanSavedState: Decodable {
    struct Slot: Decodable {
        struct Binding: Decodable {
            enum State: String, Decodable { case bound, unresolved }
            let state: State
            let app: SpacemanWindow.App?
            let windowId: UInt32?
        }
        let binding: Binding
    }
    struct Lane: Decodable {
        let workspace: SpacemanWorkspace

        init(from decoder: Decoder) throws {
            var pair = try decoder.unkeyedContainer()
            _ = try pair.superDecoder() // Display selector can be a string or an object.
            workspace = try pair.decode(SpacemanWorkspace.self)
        }
    }
    let active: [Lane]
    let slots: [[Slot]]

    func hiddenTiles(matching debug: SpacemanDebug) -> [SpacemanDebug.Tile] {
        guard (10...SpacemanWorkspace.names.count).contains(slots.count),
              Set(active.map(\.workspace)).isSuperset(of: debug.activeWorkspaces) else { return [] }
        var saved: [SpacemanDebug.Tile] = []
        var ids = Set<UInt32>()
        for (offset, slots) in slots.enumerated() {
            guard let workspace = SpacemanWorkspace(SpacemanWorkspace.names[offset]) else { continue }
            for slot in slots where slot.binding.state == .bound {
                guard let app = slot.binding.app, let id = slot.binding.windowId,
                      ids.insert(id).inserted else { return [] }
                saved.append(.init(workspace: workspace, window: .init(app: app, windowId: id)))
            }
        }
        // A switch or a partial save can leave the file a generation behind.
        let visible = Set(debug.activeWorkspaces)
        guard Set(saved.filter { visible.contains($0.workspace) }) == Set(debug.tiles) else { return [] }
        return saved.filter { !visible.contains($0.workspace) }
    }
}

nonisolated struct SpacemanSnapshot: Equatable {
    let config: SpacemanConfig
    let version: String
    let displays: [SpacemanDebug.Display]
    let tiles: [SpacemanDebug.Tile]
    let floating: Set<UInt32>
    let focused: SpacemanWindow?

    init(config: SpacemanConfig, version: String, debug: SpacemanDebug,
         saved: SpacemanSavedState?, ownsWindow: (SpacemanWindow) -> Bool) throws {
        let active = Set(debug.activeWorkspaces)
        guard !active.isEmpty, active.count == debug.displays.count,
              active == Set(debug.displays.map(\.workspace)),
              Set(debug.displays.map { $0.id.lowercased() }).count == debug.displays.count,
              debug.tiles.allSatisfy({ active.contains($0.workspace) }),
              !config.settings.perDisplayWorkspaces || debug.displays.count == 1
        else { throw SpacemanError.inconsistent }

        self.config = config
        self.version = version
        displays = debug.displays
        let hidden = saved?.hiddenTiles(matching: debug) ?? []
        var seen = Set<UInt32>()
        tiles = (debug.tiles + debug.floating + hidden).filter { tile in
            let window = tile.window
            return window.windowId > 0 && window.app.pid > 0 && ownsWindow(window)
                && seen.insert(window.windowId).inserted
        }
        floating = Set(debug.floating.map(\.window.windowId))
        focused = tiles.first { active.contains($0.workspace) && $0.window == debug.focused }?.window
    }

    func workspaces(fallback: [String]) -> [SpacemanWorkspace] {
        let used = Set(displays.map(\.workspace) + tiles.map(\.workspace))
        return config.orderedWorkspaces(inUse: used, fallback: fallback)
    }

    enum Target {
        case workspace(SpacemanWorkspace)
        case window(SpacemanDebug.Tile)
    }

    // Re-check the exact identity against a fresh snapshot before dispatch.
    // A stale click must never fall back to another window in the same app.
    func arguments(for target: Target) -> [String]? {
        switch target {
        case .workspace(let workspace):
            guard workspaces(fallback: []).contains(workspace) else { return nil }
            return ["ctl", "switch", workspace.name]
        case .window(let tile):
            guard tiles.contains(tile) else { return nil }
            return ["ctl", "switch-target", tile.workspace.name, "--window", String(tile.window.windowId)]
        }
    }
}
