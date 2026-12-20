import AppKit

/// Serialize reads and clicks off the main thread. The terminal HUD is not a
/// JSON subscription, so poll ctl and cache configuration until it changes.
actor SpacemanService {
    private struct Status: Decodable {
        let mode: String
        let busy: Bool
        let activeWorkspaces: [SpacemanWorkspace]
    }
    private struct Settings: Decodable { let version: String }

    private let directory: URL
    private let run: @Sendable ([String]) throws -> Data
    private let windowCheck: @Sendable () throws -> (SpacemanWindow) -> Bool
    private let decoder: JSONDecoder
    private var cached: (config: SpacemanConfig, version: String, modified: Date?, socket: Date?)?

    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Spaceman"),
         windowCheck: @escaping @Sendable () throws -> (SpacemanWindow) -> Bool = { try SpacemanService.liveWindows() },
         run: @escaping @Sendable ([String]) throws -> Data = { try SpacemanService.command($0) }) {
        self.directory = directory
        self.windowCheck = windowCheck
        self.run = run
        decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
    }

    private func settings() throws -> (SpacemanConfig, String) {
        func modified(_ name: String) -> Date? {
            try? directory.appendingPathComponent(name)
                .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
        let date = modified("config.toml")
        let socket = modified("control.sock")
        if let cached, cached.modified == date, cached.socket == socket {
            return (cached.config, cached.version)
        }
        let config = try decoder.decode(SpacemanConfig.self, from: run(["config", "show", "--json"]))
        let version = try decoder.decode(Settings.self, from: run(["ctl", "settings"])).version
        cached = (config, version, date, socket)
        return (config, version)
    }

    func read() throws -> SpacemanSnapshot {
        try Task.checkCancellation()
        let status = try decoder.decode(Status.self, from: run(["ctl", "status"]))
        guard status.mode == "automatic" else { throw SpacemanError.paused }
        guard !status.busy else { throw SpacemanError.inconsistent }
        let (config, version) = try settings()
        let debug = try decoder.decode(SpacemanDebug.self, from: run(["ctl", "debug"]))
        guard Set(status.activeWorkspaces) == Set(debug.activeWorkspaces) else { throw SpacemanError.inconsistent }
        // Release and development builds can share the same private format.
        // Validate the decoded slots against live tiles on every read.
        let url = directory.appendingPathComponent("workspace-state.json")
        let saved = try? decoder.decode(SpacemanSavedState.self, from: Data(contentsOf: url))

        return try SpacemanSnapshot(config: config, version: version, debug: debug,
                                    saved: saved, ownsWindow: windowCheck())
    }

    private nonisolated static func liveWindows() throws -> (SpacemanWindow) -> Bool {
        // Include parked windows. Only ownership metadata is needed, never
        // screen contents or titles. Spaceman records launch dates in ms.
        guard let windows = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]]
        else { throw SpacemanError.unavailable }
        var owners: [UInt32: pid_t] = [:]
        for window in windows {
            if let id = window[kCGWindowNumber as String] as? UInt32 {
                owners[id] = window[kCGWindowOwnerPID as String] as? pid_t
            }
        }
        return { window in
            guard owners[window.windowId] == window.app.pid,
                  let app = NSRunningApplication(processIdentifier: window.app.pid), !app.isTerminated
            else { return false }
            guard let date = app.launchDate else { return true }
            return UInt64((date.timeIntervalSince1970 * 1000).rounded()) == window.app.launchedAt
        }
    }

    func select(_ target: SpacemanSnapshot.Target) throws {
        guard let arguments = try read().arguments(for: target) else { return }
        try Task.checkCancellation()
        _ = try run(arguments)
    }

    private nonisolated static func command(_ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/Applications/Spaceman.app/Contents/MacOS/spaceman")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let timeout = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2, execute: timeout)
        defer { timeout.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw SpacemanError.unavailable }
        return data
    }
}
