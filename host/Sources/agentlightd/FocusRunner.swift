import AgentLightKit
import AppKit

/// Runs a TerminalFocus.Step chain in the background: osascript is a separate process, so
/// the TCC dialog "AgentLight wants to control Terminal" doesn't freeze the daemon and the menu bar.
final class FocusRunner {
    private let queue = DispatchQueue(label: "agentlight.focus")
    /// under launchd PATH is minimal — find tmux ourselves
    private static let tmuxCandidates = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]

    /// `app` — where a new window opens if the agent is dead (config `terminal_app`).
    func focus(_ s: SessionRecord, order: [String], app: TerminalApp, done: @escaping (String) -> Void) {
        let steps = TerminalFocus.plan(for: s, order: order, newWindowApp: app, isAlive: TerminalCapture.isAlive)
        let name = s.projectName
        queue.async {
            let result = Self.run(steps)
            Log.info("focus \(name): \(result)")
            DispatchQueue.main.async { done(result) }
        }
    }

    func launch(cwd: String, slot: Int, app: TerminalApp) {
        let cmd = TerminalFocus.launchCommand(cwd: cwd, slot: slot)
        queue.async {
            let r = Self.osascript(app, app.runScript, [cmd])
            Log.info("new agent in slot \(slot) (\(cwd)) in \(app.displayName): \(r.ok ? "ok" : r.output)")
        }
    }

    /// A background session no tab is showing: `claude attach` in a new window.
    /// A second screen on the same session is safe — attach only shows it, doesn't take it over.
    func attach(job: String, cwd: String?, name: String, app: TerminalApp, done: @escaping (String) -> Void) {
        let cmd = TerminalFocus.attachCommand(cwd: cwd, job: job)
        queue.async {
            let r = Self.osascript(app, app.runScript, [cmd])
            let result = r.ok ? "background session without a window — opened claude attach \(job)" : "attach: \(r.output)"
            Log.info("focus \(name): \(result)")
            DispatchQueue.main.async { done(result) }
        }
    }

    private static func run(_ steps: [TerminalFocus.Step]) -> String {
        guard !steps.isEmpty else { return "nothing to focus: no tty and unknown terminal" }
        var clientTTY: String?
        var log: [String] = []
        for step in steps {
            switch step {
            case .tmux(let pane, let socket):
                guard let tty = tmux(pane: pane, socket: socket) else {
                    log.append("tmux: failed")
                    continue
                }
                clientTTY = tty
                log.append("tmux: \(pane) → client \(tty)")
            case .tab(let app, let tty):
                guard let tty = clientTTY ?? tty else { continue }
                // osascript would launch a terminal that isn't running just to search it
                guard let script = app.focusScript else { continue }
                guard isRunning(app.bundleId) else {
                    log.append("\(app.displayName) not running")
                    continue
                }
                let r = osascript(app, script, [tty])
                if r.ok && r.output == "ok" { return (log + ["\(app.displayName): tab \(tty)"]).joined(separator: "; ") }
                log.append("\(app.displayName): \(r.output.isEmpty ? "error" : r.output) (\(tty))")
                // scripting refused (no permission, Ghostty's macos-applescript = false) — at least the app
                if !r.ok, activate(app.bundleId) {
                    return (log + ["brought \(app.displayName) to front"]).joined(separator: "; ")
                }
            case .rex(let block, let server):
                let rex = TerminalApp.rex
                guard isRunning(rex.bundleId) else {
                    log.append("Rex not running")
                    continue
                }
                switch rexFocus(block: block, server: server) {
                case .shown:
                    if activate(rex.bundleId) { return (log + ["Rex: \(block)"]).joined(separator: "; ") }
                    log.append("Rex: couldn't bring it to front")
                case .focused(let session, let why):
                    // the app keeps its own selected tab: at least bring it up showing the session
                    log.append("Rex: tab not switched — \(why)")
                    let r = osascript(rex, TerminalFocus.rexShowScript, [session])
                    if r.ok && r.output == "ok" { return (log + ["Rex: \(block)"]).joined(separator: "; ") }
                    log.append("Rex: \(r.output.isEmpty ? "error" : r.output) (\(session))")
                case .gone:
                    // the tab was closed — on to new_window
                    log.append("Rex: \(block) not found")
                    continue
                case .failed(let why):
                    log.append("Rex: \(why)")
                }
                if activate(rex.bundleId) { return (log + ["brought Rex to front"]).joined(separator: "; ") }
            case .activateApp(let bundleId):
                if activate(bundleId) { return (log + ["brought \(bundleId) to front"]).joined(separator: "; ") }
                log.append("\(bundleId) not running")
            case .resume(let app, let cwd, let sid):
                let r = osascript(app, app.runScript, [TerminalFocus.resumeCommand(cwd: cwd, sessionId: sid)])
                if r.ok { return (log + ["agent is dead — opened claude --resume"]).joined(separator: "; ") }
                log.append("resume: \(r.output)")
            }
        }
        return log.joined(separator: "; ")
    }

    /// Switch the tmux window and pane; return the tty of the client looking at it.
    private static func tmux(pane: String, socket: String?) -> String? {
        guard let bin = tmuxCandidates.first(where: FileManager.default.isExecutableFile) else { return nil }
        let sock = socket.map { ["-S", $0] } ?? []
        guard exec(bin, sock + ["select-window", "-t", pane]).ok,
              exec(bin, sock + ["select-pane", "-t", pane]).ok else { return nil }
        let session = exec(bin, sock + ["display-message", "-p", "-t", pane, "#{session_name}"]).output
        let clients = exec(bin, sock + ["list-clients", "-F", "#{client_tty} #{session_name}"]).output
        return clients.split(separator: "\n")
            .map { $0.split(separator: " ", maxSplits: 1).map(String.init) }
            .first { $0.count == 2 && $0[1] == session }?[0]
    }

    private enum RexFocus {
        /// Rex.app shows the block's tab, the split is focused
        case shown
        /// the split is focused in the server, but the app's tab couldn't be switched; the session to show
        case focused(session: String, why: String)
        case gone
        case failed(String)
    }

    /// The server focuses the split (`block focus`), but every client keeps its own selected tab:
    /// Rex.app switches it itself with its `session.select` action — which it accepts from outside only
    /// with Remote Control on (Rex → Settings → General).
    private static func rexFocus(block: String, server: String?) -> RexFocus {
        guard let cli = rexCLI() else { return .failed("rex CLI not found") }
        // a server that isn't running is not ours to start
        let env = server.map { ["REX_SERVER": $0] } ?? [:]
        func rex(_ args: [String]) -> (ok: Bool, status: Int32, output: String) {
            exec(cli, ["--autostart=false"] + args, env: env)
        }
        let inspect = rex(["block", "inspect", block, "--json"])
        guard inspect.ok else { return inspect.status == 3 ? .gone : .failed(inspect.output) }
        struct Inspect: Decodable {
            struct Block: Decodable { let window_id: String }
            let session_id: String
            let block: Block
        }
        guard let info = try? JSONDecoder().decode(Inspect.self, from: Data(inspect.output.utf8)) else {
            return .failed("rex block inspect: unexpected output")
        }
        let focus = rex(["block", "focus", block])
        guard focus.ok else { return .failed(focus.output) }

        struct Clients: Decodable {
            struct Client: Decodable {
                struct Info: Decodable { let kind: String?; let platform: String? }
                let client_id: String
                let info: Info?
                let session_ids: [String]?
            }
            let clients: [Client]
        }
        let list = rex(["client", "ls", "--json"])
        let apps = (try? JSONDecoder().decode(Clients.self, from: Data(list.output.utf8)))?.clients.filter {
            $0.info?.kind == "app" && $0.info?.platform == "macos" && ($0.session_ids ?? []).contains(info.session_id)
        } ?? []
        guard !apps.isEmpty else { return .focused(session: info.session_id, why: "Rex.app isn't attached to the session") }
        var why = ""
        for app in apps {
            let r = rex(["-C", app.client_id, "do", "session.select",
                         "session_id=\(info.session_id)", "window_id=\(info.block.window_id)"])
            if r.ok { return .shown }
            why = r.output
        }
        if why.contains("Remote Control") {
            Log.warn("Rex: the button can't switch Rex's tab — turn on Remote Control in Rex → Settings → General")
        }
        return .focused(session: info.session_id, why: why)
    }

    /// The CLI of the Rex server that runs now, else the one inside Rex.app.
    private static func rexCLI() -> String? {
        var candidates = [NSHomeDirectory()
            + "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"]
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: TerminalApp.rex.bundleId) {
            candidates.append(app.appendingPathComponent("Contents/Helpers/Rex Server.rex/Contents/MacOS/rex").path)
        }
        return candidates.first(where: FileManager.default.isExecutableFile)
    }

    private static func isRunning(_ bundleId: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).isEmpty
    }

    private static func activate(_ bundleId: String) -> Bool {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId),
              isRunning(bundleId) else { return false }
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var ok = false
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { app, _ in
            ok = app != nil
            sem.signal()
        }
        sem.wait()
        return ok
    }

    private static func osascript(_ app: TerminalApp, _ script: String, _ args: [String]) -> (ok: Bool, output: String) {
        let r = exec("/usr/bin/osascript", ["-"] + args, stdin: script)
        if !r.ok, r.output.contains("-1743") {
            Log.warn("no Automation → \(app.displayName) permission: System Settings → Privacy & Security → Automation → AgentLight")
        }
        return (r.ok, r.output)
    }

    private static func exec(_ tool: String, _ args: [String], stdin: String? = nil,
                             env: [String: String] = [:]) -> (ok: Bool, status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        if !env.isEmpty { p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 } }
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        let input = Pipe()
        if stdin != nil { p.standardInput = input }
        do { try p.run() } catch { return (false, -1, "\(error)") }
        if let stdin {
            input.fileHandleForWriting.write(Data(stdin.utf8))
            try? input.fileHandleForWriting.close()
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return (p.terminationStatus == 0, p.terminationStatus, text)
    }
}
