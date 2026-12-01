import Foundation

struct MiniRuntime {
    let checkedAt = Date()
    let ports: Set<Int>
    let liveKeys: Set<String>

    init?(result: CommandResult) {
        guard result.status == 0 else { return nil }
        let lines = result.output.split(separator: "\n")
        guard lines.first == "switchboard-ports-v1" else { return nil }
        ports = Controller.listeningPorts(result.output)
        liveKeys = Set(lines.dropFirst().filter { $0.first == "k" }.map { String($0.dropFirst()) })
    }
}

struct ClientTunnels {
    var status = RemoteStatus()
    var devPorts: Set<Int> = []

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
            } else if let pid, line.hasPrefix("n127.0.0.1:") || line.hasPrefix("n[::1]:"),
                      let suffix = line.split(separator: ":").last, let port = Int(suffix) {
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
    static let listenerArguments = ["-w", "-nP", "-a", "-iTCP", "-sTCP:LISTEN", "-Fpn"]

    static func miniSSHArguments(_ script: String) -> [String] {
        ["-n", "-T", "-o", "ConnectTimeout=4", "-o", "BatchMode=yes", "-o", "ClearAllForwardings=yes", "macmini", script]
    }

    static func miniRuntime(root: URL) -> MiniRuntime? {
        // The launcher can record a PID before its ports bind. A stale file alone
        // is insufficient, and a process started outside the launcher can still serve.
        let script = #"""
        listeners=$(/usr/sbin/lsof -w -nP -a -iTCP -sTCP:LISTEN -Fn)
        result=$?
        if [ "$result" -ne 0 ] && { [ "$result" -ne 1 ] || [ -n "$listeners" ]; }; then exit "$result"; fi
        printf 'switchboard-ports-v1\n%s\n' "$listeners"
        for file in /tmp/project-dev-logs/*-dev.pid; do
          [ -f "$file" ] || continue
          IFS= read -r pid < "$file" || continue
          case "$pid" in ''|*[!0-9]*) continue ;; esac
          [ "$pid" -gt 1 ] 2>/dev/null && kill -0 "$pid" 2>/dev/null || continue
          key=${file##*/}
          printf 'k%s\n' "${key%-dev.pid}"
        done
        """#
        let invocation = "/bin/sh -c " + shellQuote(script)
        guard let result = try? command("/usr/bin/ssh", miniSSHArguments(invocation), root: root, timeout: 10, includeStderr: false) else { return nil }
        return MiniRuntime(result: result)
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
        let script = #"cd "$HOME/Projects" && NO_OPEN=1 exec /bin/bash ./project-dev.sh "# + args.joined(separator: " ")
        return miniSSHArguments(script)
    }

    static func validRemoteKey(_ key: String) -> Bool {
        !key.isEmpty && !key.hasPrefix("-") && key.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }
}
