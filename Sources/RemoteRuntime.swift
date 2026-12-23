import Foundation

struct MiniRuntime {
    let checkedAt = Date()
    let catalog: MiniCatalog
    let ports: Set<Int>
    let liveKeys: Set<String>

    init(result: CommandResult, cachedCatalog: MiniCatalog?, offlineDetail: String? = nil) throws {
        guard result.status == 0 else {
            let detail: String
            if let offlineDetail, !offlineDetail.isEmpty {
                detail = offlineDetail
            } else {
                detail = result.status == 255 ? "Check the macmini SSH connection." : "Check the Mini's launcher catalog and TCP listeners."
            }
            throw Self.failure(detail)
        }
        let sections = result.output.components(separatedBy: "\nswitchboard-catalog\n")
        let lines = sections[0].split(separator: "\n")
        guard sections.count == 2, lines.first == "switchboard-mini-v2",
              lines.count >= 2, lines[1].hasPrefix("stamp "), Self.validStamp(lines[1].dropFirst(6)) else {
            throw Self.failure("The Mini returned an invalid status response.")
        }
        let stamp = String(lines[1].dropFirst(6))
        if sections[1].isEmpty {
            guard let cachedCatalog, cachedCatalog.stamp == stamp else {
                throw Self.failure("The Mini returned no launcher catalog.")
            }
            catalog = cachedCatalog
        } else {
            catalog = MiniCatalog(stamp: stamp, projects: try Controller.parseCatalog(sections[1]))
        }
        ports = Set(lines.compactMap { Controller.tcpPort($0, loopbackOnly: true, allowWildcard: true) })
        liveKeys = Set(lines.dropFirst(2).filter { $0.first == "k" }.map { String($0.dropFirst()) })
    }

    static func validStamp(_ stamp: Substring) -> Bool {
        !stamp.isEmpty && stamp.utf8.count <= 100 && stamp.utf8.allSatisfy { (48...57).contains($0) || $0 == 58 || $0 == 46 }
    }

    private static func failure(_ detail: String) -> NSError {
        NSError(domain: "Switchboard", code: 13, userInfo: [NSLocalizedDescriptionKey: detail])
    }
}

struct MiniCatalog {
    let stamp: String
    let projects: [Project]
}

struct HostCatalogCache {
    private var attributes: [FileAttributeKey: Any] = [:]
    private var projects: [Project] = []

    mutating func read(root: URL, force: Bool = false) throws -> [Project] {
        let launcher = root.appendingPathComponent("project-dev.sh").resolvingSymlinksInPath()
        let observed = try FileManager.default.attributesOfItem(atPath: launcher.path)
        let keys: [FileAttributeKey] = [.systemNumber, .systemFileNumber, .modificationDate, .creationDate, .size]
        if !force, !projects.isEmpty, keys.allSatisfy({ (observed[$0] as? NSObject) == (attributes[$0] as? NSObject) }) {
            return projects
        }
        let updated = try Controller.catalog(root: root)
        attributes = observed
        projects = updated
        return updated
    }
}

struct ClientTunnels {
    var status = RemoteStatus()
    var devPorts: Set<Int> = []

    static func sshListenerPIDs(_ listeners: String) -> [Int] {
        var pid: Int?
        var pids: [Int] = []
        for line in listeners.split(separator: "\n") {
            if line.first == "p" { pid = Int(line.dropFirst()) }
            if line == "cssh", let pid { pids.append(pid) }
        }
        return pids
    }

    init(processes: String, listeners: String) {
        var devPIDs: Set<Int> = []
        var dockerPIDs: Set<Int> = []
        for line in processes.split(separator: "\n") {
            let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard fields.count == 3, let pid = Int(fields[0]),
                  (String(fields[1]) as NSString).lastPathComponent == "ssh" else { continue }
            let arguments = fields[2].split(whereSeparator: \.isWhitespace)
            guard arguments.contains("-N") else { continue }
            if arguments.last == "macmini-tunnel" {
                devPIDs.insert(pid)
            } else if arguments.last == "macmini",
                      fields[2].contains(" -S \(FileManager.default.homeDirectoryForCurrentUser.path)/.ssh/project-docker-macmini.ctl ") {
                dockerPIDs.insert(pid)
            }
        }
        var pid: Int?
        for line in listeners.split(separator: "\n") {
            if line.first == "p" {
                pid = Int(line.dropFirst())
            } else if let pid, let port = Controller.tcpPort(line, loopbackOnly: true) {
                if devPIDs.contains(pid) {
                    devPorts.insert(port)
                    status.devTunnelPID = min(pid, status.devTunnelPID ?? pid)
                } else if dockerPIDs.contains(pid) {
                    status.dockerTunnelPID = min(pid, status.dockerTunnelPID ?? pid)
                }
            }
        }
        status.devTunnelActive = status.devTunnelPID != nil
        status.dockerTunnelActive = status.dockerTunnelPID != nil
    }
}

extension Controller {
    static let listenerArguments = ["-w", "-nP", "-a", "-iTCP", "-sTCP:LISTEN", "-Fpcn"]
    static let miniPathExport = #"export PATH="$HOME/.local/share/mise/shims:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH""#

    static func miniSSHArguments(_ script: String) -> [String] {
        ["-n", "-T", "-o", "ConnectTimeout=4", "-o", "BatchMode=yes", "-o", "ClearAllForwardings=yes", "macmini", script]
    }

    static func tailscaleOfflineHint(root: URL) -> String? {
        let candidates = ["/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
        guard let executable = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }),
              let result = try? command(executable, ["status"], root: root, timeout: 2) else { return nil }
        let lowered = result.output.lowercased()
        if lowered.contains("tailscale is stopped") || lowered.contains("logged out") || lowered.contains("not running") {
            return "Tailscale is stopped on this Mac. Connect Tailscale to reach macmini."
        }
        return nil
    }

    static func miniRuntime(root: URL, cachedCatalog: MiniCatalog? = nil) throws -> MiniRuntime {
        // The launcher can record a PID before its ports bind. A stale file alone
        // is insufficient, and a process started outside the launcher can still serve.
        let script = #"""
        cd "$HOME/Projects" || exit 2
        stamp=$(/usr/bin/stat -L -f '%d:%i:%Fm:%Fc:%z' ./project-dev.sh) || exit 2
        catalog=
        if [ "$stamp" != "$1" ]; then
          catalog=$(ROOT="$PWD" NO_COLOR=1 /bin/bash ./project-dev.sh catalog) || exit 2
          [ -n "$catalog" ] || exit 2
        fi
        listeners=$(/usr/sbin/lsof -w -nP -a -iTCP -sTCP:LISTEN -Fn)
        result=$?
        if [ "$result" -ne 0 ] && { [ "$result" -ne 1 ] || [ -n "$listeners" ]; }; then exit "$result"; fi
        printf 'switchboard-mini-v2\nstamp %s\n%s\n' "$stamp" "$listeners"
        for file in /tmp/project-dev-logs/*-dev.pid; do
          [ -f "$file" ] || continue
          IFS= read -r pid < "$file" || continue
          case "$pid" in ''|*[!0-9]*) continue ;; esac
          [ "$pid" -gt 1 ] 2>/dev/null && kill -0 "$pid" 2>/dev/null || continue
          key=${file##*/}
          printf 'k%s\n' "${key%-dev.pid}"
        done
        printf 'switchboard-catalog\n'
        if [ -n "$catalog" ]; then printf '%s\n' "$catalog"; fi
        """#
        let invocation = "/bin/sh -c " + shellQuote(script) + " switchboard " + shellQuote(cachedCatalog?.stamp ?? "")
        let result = try command("/usr/bin/ssh", miniSSHArguments(invocation), root: root, timeout: 10, includeStderr: false)
        let offlineHint = result.status == 255 ? tailscaleOfflineHint(root: root) : nil
        return try MiniRuntime(result: result, cachedCatalog: cachedCatalog, offlineDetail: offlineHint)
    }

    static func clientState(project: Project, mini: MiniRuntime?, forwarded: Set<Int>, git: ProjectGitStatus? = nil) -> ProjectStatus {
        guard !project.archived, project.hasServer else {
            return state(project: project, listening: [], launcherAlive: false, git: git)
        }
        guard let mini else { return ProjectStatus(project: project, state: .unavailable, listening: [], git: git) }
        let miniState = state(project: project, listening: mini.ports, launcherAlive: mini.liveKeys.contains(project.key), git: git)
        guard project.launcherManaged, !project.ports.isEmpty else { return miniState }
        let ready = miniState.listening.filter { forwarded.contains($0) }
        let state: ProjectState = miniState.state == .on && ready.count < project.ports.count ? .partial : miniState.state
        return ProjectStatus(project: project, state: state, listening: ready, tunnelListening: !ready.isEmpty,
                             git: git, miniListening: miniState.listening)
    }

    static func remoteDevControl(action: String, key: String, projects: [Project]) -> [String]? {
        guard action == "stop" || action == "restart", validRemoteKey(key),
              let args = arguments(action: action, key: key, projects: projects.filter { !$0.archived }) else { return nil }
        let script = miniPathExport + #" && cd "$HOME/Projects" && NO_COLOR=1 NO_OPEN=1 exec /bin/bash ./project-dev.sh "# + args.joined(separator: " ")
        return miniSSHArguments(script)
    }

    static func remoteQuickArguments(key: String, projects: [Project]) -> [String]? {
        guard validRemoteKey(key),
              projects.contains(where: { $0.key == key && $0.launcherManaged && !$0.archived }) else { return nil }
        let script = miniPathExport + #" && cd "$HOME/Projects" && NO_COLOR=1 PAGER=cat GIT_PAGER=cat exec /bin/bash ./project-dev.sh quick "# + key
        return miniSSHArguments(script)
    }

    static func remoteDeployArguments(key: String, projects: [Project]) -> [String]? {
        guard validRemoteKey(key),
              projects.contains(where: { $0.key == key && $0.launcherManaged && !$0.archived }) else { return nil }
        let script = miniPathExport + #" && cd "$HOME/Projects" && NO_COLOR=1 exec /bin/bash ./project-deploy.sh "# + key
        return miniSSHArguments(script)
    }

    static func remoteLogsArguments(key: String, maxLines: Int = 250) -> [String]? {
        guard validRemoteKey(key) else { return nil }
        let count = max(1, min(maxLines, 1000))
        let script = """
        file="/tmp/project-dev-logs/\(key)-dev.log"
        if [ ! -f "$file" ]; then
          printf 'No remote logs found at %s on macmini. Start this project first.\\n' "$file"
          exit 0
        fi
        /usr/bin/tail -n \(count) "$file"
        """
        return miniSSHArguments(script)
    }

    static func remoteLogs(root: URL, key: String, maxLines: Int = 250) throws -> String {
        guard let args = remoteLogsArguments(key: key, maxLines: maxLines) else {
            throw NSError(domain: "Switchboard", code: 15, userInfo: [NSLocalizedDescriptionKey: "Invalid project key for remote logs."])
        }
        let result = try command("/usr/bin/ssh", args, root: root, timeout: 8)
        guard result.status == 0 else {
            let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw NSError(domain: "Switchboard", code: Int(result.status), userInfo: [
                NSLocalizedDescriptionKey: detail.isEmpty ? "Could not read remote logs from macmini." : detail
            ])
        }
        return String(result.output.suffix(50000))
    }

    static func validRemoteKey(_ key: String) -> Bool {
        !key.isEmpty && !key.hasPrefix("-") && key.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }
}
