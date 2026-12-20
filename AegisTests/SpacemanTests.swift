import XCTest
@testable import Aegis

@MainActor
final class SpacemanTests: XCTestCase {
    private let configuration = #"""
    {
      "settings": {"workspace_order":[1,2,3,4,5,6,7,8,9,"B","T","E","M",10,"Z"],"per_display_workspaces":false},
      "workspaces":[{"workspace":"E","monitor":"external"},{"workspace":"M","monitor":"disconnected"}],
      "rules":[{"workspace":"B"},{"workspace":"T"},{}]
    }
    """#
    private let live = #"""
    {
      "active_workspaces":[1],
      "displays":[{"id":"main-uuid","name":"Built-in","workspace":1}],
      "focused":{"app":{"pid":424242,"launched_at":123},"window_id":42},
      "tiles":[
        {"workspace":1,"window":{"app":{"pid":424242,"launched_at":123},"window_id":41}},
        {"workspace":1,"window":{"app":{"pid":424242,"launched_at":123},"window_id":42}}
      ],
      "floating":[{"workspace":"E","window":{"app":{"pid":424242,"launched_at":123},"window_id":43}}]
    }
    """#

    private func savedState() -> String {
        func slot(_ id: Int) -> String {
            #"{"binding":{"state":"bound","app":{"pid":424242,"launched_at":123},"window_id":\#(id)}}"#
        }
        var slots = Array(repeating: "[]", count: 30)
        slots[0] = "[\(slot(41)),\(slot(42))]"
        slots[9] = "[\(slot(44))]"
        slots[11] = "[\(slot(45)),\(slot(46))]"
        slots[12] = #"[{"binding":{"state":"unresolved"}}]"#
        slots[29] = "[\(slot(47))]"
        return #"{"active":[["Main",1],["Secondary",6]],"slots":[\#(slots.joined(separator: ","))]}"#
    }

    private func snapshot(debug: String? = nil, saved: String? = nil, version: String = "0.3.11",
                          rejected: Set<UInt32> = []) throws -> SpacemanSnapshot {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try SpacemanSnapshot(
            config: decoder.decode(SpacemanConfig.self, from: Data(configuration.utf8)),
            version: version,
            debug: decoder.decode(SpacemanDebug.self, from: Data((debug ?? live).utf8)),
            saved: try? decoder.decode(SpacemanSavedState.self, from: Data((saved ?? savedState()).utf8)),
            ownsWindow: { !rejected.contains($0.windowId) }
        )
    }

    func testOrderedWorkspacesAndWindowIdentity() throws {
        let state = try snapshot()
        let spaces = state.spaces(screens: [], fallback: ["10"], hideEmpty: false)
        XCTAssertEqual(spaces.compactMap(\.label), (1...9).map(String.init) + ["B", "T", "E", "M", "10"])
        XCTAssertEqual(spaces.suffix(5).map(\.index), [12, 30, 15, 23, 10])
        XCTAssertEqual(state.tiles.map(\.window.windowId), [41, 42, 43, 44, 45, 46, 47])
        XCTAssertEqual(state.focused?.windowId, 42)
        XCTAssertEqual(state.floating, [43])
        let visible = state.spaces(screens: [], fallback: [], labels: ["B": "Web"])
        XCTAssertEqual(visible.compactMap(\.label), ["1", "Web", "T", "E", "10"])
        XCTAssertEqual(visible.first { $0.label == "Web" }?.index, 12)
    }

    func testActiveEmptyAndMonitorAssignment() throws {
        let debug = #"""
        {"active_workspaces":[1,"B"], "tiles":[], "floating":[], "focused":null,
         "displays":[{"id":"EXTERNAL","name":"Studio","workspace":"B"},
                     {"id":"MAIN-UUID","name":"Built-in","workspace":1}]}
        """#
        let state = try snapshot(debug: debug)
        let screens = ["main-uuid", "external"].enumerated().map {
            WMDisplay(id: $0, uuid: $1, index: $0 + 1, frame: .zero, spaces: [], hasFocus: false)
        }
        let spaces = state.spaces(screens: screens, fallback: [], hideEmpty: false)
        XCTAssertEqual(spaces.filter { $0.display == 2 }.compactMap(\.label), ["6","7","8","9","B","E","10"])
        XCTAssertEqual(state.spaces(screens: screens, fallback: []).compactMap(\.label), ["1","B"])
        XCTAssertTrue(state.spaces(screens: [screens[0]], fallback: []).allSatisfy { $0.display == 1 })
    }

    func testCompatibleDevelopmentBuildKeepsOccupiedHiddenWorkspaces() throws {
        let state = try snapshot(version: "0.0.0-dev-438")
        let visible = state.spaces(screens: [], fallback: [])
        XCTAssertEqual(visible.compactMap(\.label), ["1", "B", "T", "E", "10"])
        XCTAssertEqual(state.tiles.filter { $0.workspace.name == "B" }.map(\.window.windowId), [45, 46])
    }

    func testPrivateStateRequiresKnownBindingsMatchingActiveLaneAndVisibleTiles() throws {
        let staleLane = savedState().replacingOccurrences(of: #"["Main",1]"#, with: #"["Main",2]"#)
        let staleTile = savedState().replacingOccurrences(of: #""window_id":42"#, with: #""window_id":99"#)
        let unknownBinding = savedState().replacingOccurrences(of: "unresolved", with: "unknown")
        for state in try [snapshot(saved: "{"), snapshot(saved: staleLane), snapshot(saved: staleTile),
                          snapshot(saved: unknownBinding, version: "0.0.0-dev-438")] {
            XCTAssertEqual(state.tiles.map(\.window.windowId), [41, 42, 43])
        }
        let stale = try snapshot(rejected: [42, 46])
        XCTAssertNil(stale.focused)
        XCTAssertEqual(stale.tiles.map(\.window.windowId), [41, 43, 44, 45, 47])
        XCTAssertThrowsError(try snapshot(debug: live.replacingOccurrences(of: #""workspace":1"#, with: #""workspace":11"#)))
    }

    func testExactWindowAndWorkspaceSelectionWithFakeCLI() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("workspace-state.json")
        try Data(savedState().utf8).write(to: file)
        let workspace = expectation(description: "Switch to named workspace")
        let window = expectation(description: "Select second window")
        let service = SpacemanService(directory: directory, windowCheck: { { _ in true } }) { [configuration, live] args in
            switch args {
            case ["ctl", "status"]: return Data(#"{"mode":"automatic","busy":false,"active_workspaces":[1]}"#.utf8)
            case ["config", "show", "--json"]: return Data(configuration.utf8)
            case ["ctl", "settings"]: return Data(#"{"version":"0.0.0-dev-438"}"#.utf8)
            case ["ctl", "debug"]: return Data(live.utf8)
            case ["ctl", "switch", "T"]: workspace.fulfill()
            case ["ctl", "switch-target", "B", "--window", "46"]: window.fulfill()
            default: XCTFail("Unexpected command \(args)")
            }
            return Data()
        }
        let state = try await service.read()
        let target = try XCTUnwrap(state.tiles.first { $0.window.windowId == 46 })
        try await service.select(.workspace(XCTUnwrap(SpacemanWorkspace("T"))))
        try await service.select(.window(target))
        try Data("{}".utf8).write(to: file)
        try await service.select(.window(target)) // stale click must not send a second command
        await fulfillment(of: [workspace, window], timeout: 1)
    }

    func testPausedBusyAndUnavailableSkipCommands() async throws {
        for status in ["paused", "busy", "unavailable"] {
            let service = SpacemanService(run: { args in
                XCTAssertEqual(args, ["ctl", "status"])
                if status == "unavailable" { throw SpacemanError.unavailable }
                let mode = status == "paused" ? "paused" : "automatic"
                return Data(#"{"mode":"\#(mode)","busy":true,"active_workspaces":[1]}"#.utf8)
            })
            do {
                try await service.select(.workspace(XCTUnwrap(SpacemanWorkspace("B"))))
                XCTFail("Should reject selection")
            } catch is SpacemanError { }
        }
    }

    func testAdapterPublishesWindowFocusAndOccupancyChanges() async throws {
        let router = EventRouter()
        let adapter = SpacemanAdapter(eventRouter: router)
        let focus = expectation(description: "Focus-only update")
        let spaces = expectation(description: "Row populated then cleared")
        spaces.expectedFulfillmentCount = 2
        router.subscribe(to: .windowsChanged) { _ in focus.fulfill() }
        router.subscribe(to: .spaceChanged) { _ in spaces.fulfill() }

        let first = try snapshot()
        adapter.apply(first)
        adapter.apply(first)
        XCTAssertEqual(adapter.getWindowIconsForSpace(12).map(\.id), [45, 46])
        XCTAssertEqual(adapter.getWindowIconsForSpace(1).filter(\.hasFocus).map(\.id), [42])
        let changed = live.replacingOccurrences(of: #""window_id":42},"#, with: #""window_id":41},"#)
        adapter.apply(try snapshot(debug: changed))
        XCTAssertEqual(adapter.getWindowIconsForSpace(1).filter(\.hasFocus).map(\.id), [41])
        adapter.apply(nil)
        XCTAssertTrue(adapter.getAllWindows().isEmpty)
        XCTAssertTrue(adapter.getCurrentSpaces().isEmpty)
        await fulfillment(of: [focus, spaces], timeout: 1)
    }

    func testExplicitSelectionCreatesBarOnlyAdapter() {
        let adapter = WindowManagerFactory.create(type: .spaceman, eventRouter: EventRouter())
        XCTAssertTrue(adapter is SpacemanAdapter)
        XCTAssertTrue(adapter.capabilities.isEmpty)
        XCTAssertTrue(adapter.getAllWindows().isEmpty)
    }
}
