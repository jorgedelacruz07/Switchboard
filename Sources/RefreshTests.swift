import Foundation

func refreshSelfTest() throws {
    var checks = 0
    func check(_ condition: @autoclosure () -> Bool, _ name: String) throws {
        checks += 1
        guard condition() else { throw NSError(domain: "RefreshTests", code: 1, userInfo: [NSLocalizedDescriptionKey: name]) }
    }
    let now = Date()
    // Git runs on its own five-minute cadence, never on the one-minute tick.
    try check(RefreshPolicy.gitRefreshInterval == 300, "Git cadence is five minutes")
    try check(RefreshPolicy.shouldRefreshGit(lastGitRefresh: nil, force: false, fromMenuOpen: false, now: now), "First Git refresh runs")
    try check(!RefreshPolicy.shouldRefreshGit(lastGitRefresh: now.addingTimeInterval(-299), force: false, fromMenuOpen: false, now: now), "Timer waits five minutes")
    try check(RefreshPolicy.shouldRefreshGit(lastGitRefresh: now.addingTimeInterval(-300), force: false, fromMenuOpen: false, now: now), "Timer refreshes after five minutes")
    try check(!RefreshPolicy.shouldRefreshGit(lastGitRefresh: now.addingTimeInterval(-59), force: false, fromMenuOpen: true, now: now), "Menu open respects its Git cooldown")
    try check(RefreshPolicy.shouldRefreshGit(lastGitRefresh: now.addingTimeInterval(-60), force: false, fromMenuOpen: true, now: now), "Menu open refreshes stale Git")
    try check(RefreshPolicy.shouldRefreshGit(lastGitRefresh: now, force: true, fromMenuOpen: false, now: now), "Explicit refresh forces Git")
    try check(!RefreshPolicy.shouldRunMenuOpenRefresh(lastSnapshot: now.addingTimeInterval(-5), now: now), "Rapid menu opens reuse the snapshot")
    try check(RefreshPolicy.shouldRunMenuOpenRefresh(lastSnapshot: now.addingTimeInterval(-15), now: now), "Menu open refreshes an older snapshot")

    // A cached Git map is re-applied without a new snapshot.
    let project = Project(key: "registry-demo", directory: "Demo", ports: [], webPort: 0, launcherManaged: false)
    let git = ProjectGitStatus(dirty: 2, ahead: 1, behind: 0, branch: "main", repos: [])
    let applied = Controller.applying(["demo": git], to: [ProjectStatus(project: project, state: .off, listening: [])])
    try check(applied.first?.git?.dirty == 2, "Git map keyed by registry id applies")
    try check(Controller.applying([:], to: applied).first?.git == nil, "An empty map clears stale Git data")

    let packet = """
    switchboard-mini-v2
    stamp 1:2:3.01:4.01:5
    n[::1]:3001
    n127.0.0.1:5173
    n192.0.2.10:5174
    kworker
    switchboard-catalog
    demo\tMini Demo\t3001\t5173
    worker\tWorker\t\t
    """
    let mini = try MiniRuntime(result: CommandResult(status: 0, output: packet), cachedCatalog: nil)
    let demo = mini.catalog.projects[0]
    try check(demo.directory == "Mini Demo" && mini.ports == [3001, 5173], "Mini catalog and loopback listener evidence")
    let marker = "\nswitchboard-catalog\n"
    let cachedResponse = packet.components(separatedBy: marker)[0] + marker
    let cached = try MiniRuntime(result: CommandResult(status: 0, output: cachedResponse), cachedCatalog: mini.catalog)
    try check(cached.catalog.projects.first?.directory == "Mini Demo", "Unchanged Mini launcher reuses its cached catalog")
    let wrongStamp = cachedResponse.replacingOccurrences(of: "3.01", with: "3.02")
    try check((try? MiniRuntime(result: CommandResult(status: 0, output: wrongStamp), cachedCatalog: mini.catalog)) == nil, "Subsecond launcher change invalidates cache")
    try check((try? MiniRuntime(result: CommandResult(status: 255, output: packet), cachedCatalog: mini.catalog)) == nil, "Failed SSH status cannot use the last catalog as live evidence")
    try check(Controller.clientState(project: demo, mini: nil, forwarded: [3001, 5173]).state == .unavailable, "Offline Mini cannot look stopped or ready")
    try check(Controller.clientState(project: mini.catalog.projects[1], mini: mini, forwarded: []).state == .on, "Portless Mini task follows live PID")

    let processes = """
      40 /usr/bin/ssh /usr/bin/ssh -N macmini-tunnel
      50 /bin/bash /bin/bash ssh -N macmini-tunnel
      60 /usr/bin/ssh /usr/bin/ssh -N another-host
    """
    let listeners = "p40\ncssh\nn127.0.0.1:5173\nn*:3001\np50\ncbash\nn127.0.0.1:3001\np60\ncssh\nn127.0.0.1:3001\n"
    try check(ClientTunnels.sshListenerPIDs(listeners) == [40, 60], "Only SSH listener processes are inspected")
    let tunnel = ClientTunnels(processes: processes, listeners: listeners)
    let partial = Controller.clientState(project: demo, mini: mini, forwarded: tunnel.devPorts)
    try check(tunnel.devPorts == [5173] && tunnel.status.devTunnelPID == 40, "Foreign and wildcard ports are excluded from the Air tunnel")
    try check(partial.state == .partial && partial.listening == [5173] && MenuModel.stateLabel(partial, role: .client) == "Mini Running · Tunnel Partial", "A forwarded frontend with missing API keeps the partial state")
    let noTunnel = Controller.clientState(project: demo, mini: mini, forwarded: [])
    try check(MenuModel.stateLabel(noTunnel, role: .client) == "Mini Running · Tunnel Unavailable", "Healthy Mini has distinct missing tunnel state")
    try check(Controller.clientState(project: demo, mini: mini, forwarded: [3001, 5173]).state == .on, "Full Mini and Air listeners are ready")

    let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: workspace) }
    let launcher = workspace.appendingPathComponent("project-dev.sh")
    func writeLauncher(_ directory: String) throws {
        try "printf 'run\\n' >> calls\nprintf 'demo\\t\(directory)\\t\\t5173\\n'\n".write(to: launcher, atomically: true, encoding: .utf8)
    }
    var hostCatalog = HostCatalogCache()
    try writeLauncher("Original")
    let original = try hostCatalog.read(root: workspace)
    let reused = try hostCatalog.read(root: workspace)
    let callsFile = workspace.appendingPathComponent("calls")
    let before = try String(contentsOf: callsFile, encoding: .utf8)
    try check(original.first?.directory == "Original" && reused.first?.directory == "Original" && before == "run\n", "Unchanged Mini launcher is invoked once")
    try writeLauncher("Modified")
    let modified = try hostCatalog.read(root: workspace)
    let forced = try hostCatalog.read(root: workspace, force: true)
    let after = try String(contentsOf: callsFile, encoding: .utf8)
    try check(modified.first?.directory == "Modified" && forced.first?.directory == "Modified" && after == "run\nrun\nrun\n", "Launcher replacement and explicit refresh reload the catalog")

    // Every spawned command is bounded.
    let root = FileManager.default.temporaryDirectory
    let started = Date()
    var timedOut = false
    do { _ = try Controller.command("/bin/sleep", ["5"], root: root, timeout: 0.3) } catch ControllerError.timedOut { timedOut = true }
    try check(timedOut && Date().timeIntervalSince(started) < 3, "Hung command is stopped at its timeout")
    let fast = try Controller.command("/bin/echo", ["ok"], root: root, timeout: 5)
    try check(fast.status == 0 && fast.output == "ok\n", "Fast command keeps output and status")
    let log = root.appendingPathComponent("switchboard-refresh-test-\(UUID().uuidString).log")
    defer { try? FileManager.default.removeItem(at: log) }
    var actionTimedOut = false
    do { _ = try Controller.executeCommand(root: root, executable: "/bin/sleep", arguments: ["5"], log: log, timeout: 0.3) } catch ControllerError.timedOut { actionTimedOut = true }
    let logText = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
    try check(actionTimedOut && logText.contains("without completion"), "Hung action is stopped and logged")
    print("Switchboard: refresh cadence and command timeout checks passed (\(checks)).")
}
