import CoreServices
import Foundation

/// A terminal application AgentLight can script: find the agent's tab, open a new window.
public enum TerminalApp: String, Codable, CaseIterable, Sendable {
    case terminal, ghostty, iterm, rex

    public var bundleId: String {
        switch self {
        case .terminal: "com.apple.Terminal"
        case .ghostty: "com.mitchellh.ghostty"
        case .iterm: "com.googlecode.iterm2"
        case .rex: "com.superlogical.rex"
        }
    }

    public var displayName: String {
        switch self {
        case .terminal: "Terminal"
        case .ghostty: "Ghostty"
        case .iterm: "iTerm2"
        case .rex: "Rex"
        }
    }

    /// By `__CFBundleIdentifier`, else by `TERM_PROGRAM`.
    public static func from(bundleId: String?, termProgram: String?) -> TerminalApp? {
        if let bundleId { return allCases.first { $0.bundleId == bundleId } }
        switch termProgram {
        case "Apple_Terminal": return .terminal
        case "ghostty": return .ghostty
        case "iTerm.app": return .iterm
        case "rex": return .rex
        default: return nil
        }
    }

    /// argv: tty → "ok" or "notfound". Nil for Rex: its tabs live in its server, which knows no ttys —
    /// Rex finds the agent by `REX_BLOCK` instead (Step.rex).
    public var focusScript: String? {
        switch self {
        case .terminal: TerminalFocus.terminalTabScript
        case .ghostty: TerminalFocus.ghosttyFocusScript
        case .iterm: TerminalFocus.itermFocusScript
        case .rex: nil
        }
    }

    /// argv: a shell command to run in a new window
    public var runScript: String {
        switch self {
        case .terminal: TerminalFocus.terminalRunScript
        case .ghostty: TerminalFocus.ghosttyRunScript
        case .iterm: TerminalFocus.itermRunScript
        case .rex: TerminalFocus.rexRunScript
        }
    }
}

/// Focusing the agent's terminal from a button, docs/05-host-macos.md §5.6.
/// Only decisions and script texts here; process launching lives in the daemon (FocusRunner).
public enum TerminalFocus {
    /// One step of the chain. The first successful one wins.
    public enum Step: Equatable, Sendable {
        /// switch tmux window/pane; outputs the client tty to look the tab up by
        case tmux(pane: String, socket: String?)
        /// a scriptable terminal: the tab (in Ghostty and iTerm2 also the split) by tty
        case tab(app: TerminalApp, tty: String?)
        /// a Rex block (split): `rex block focus`, then bring Rex to the front showing its session
        case rex(block: String, server: String?)
        /// terminal without scripting: just bring the app to the front
        case activateApp(bundleId: String)
        /// the agent is dead and there's no tab — open `claude --resume` in a new window
        case resume(app: TerminalApp, cwd: String, sessionId: String)
    }

    /// `newWindowApp` — where `new_window` opens `claude --resume` (config `terminal_app`).
    public static func plan(for s: SessionRecord, order: [String], newWindowApp: TerminalApp = .terminal,
                            isAlive: (Int32) -> Bool) -> [Step] {
        let t = s.terminal
        var steps: [Step] = []
        for name in order {
            switch name {
            case "tmux":
                if let pane = t?.tmuxPane { steps.append(.tmux(pane: pane, socket: t?.tmuxSocket)) }
            case "native":
                let app = TerminalApp.from(bundleId: t?.appBundleId, termProgram: t?.termProgram)
                if app == .rex {
                    // no block (a hook from before Rex support): at least the app
                    steps.append(t?.rexBlock.map { .rex(block: $0, server: t?.rexServer) }
                                 ?? .activateApp(bundleId: TerminalApp.rex.bundleId))
                } else if let app {
                    steps.append(.tab(app: app, tty: t?.tty))
                } else if let bundleId = t?.appBundleId {
                    steps.append(.activateApp(bundleId: bundleId))
                } else if t?.tty != nil {
                    // terminal unknown: ask every running one for the tty
                    steps += TerminalApp.allCases.filter { $0.focusScript != nil }.map { .tab(app: $0, tty: t?.tty) }
                }
            case "new_window":
                // don't spawn a second `--resume` of a live agent — only if the process is definitely dead
                let dead = s.claudePid.map { !isAlive($0) } ?? false
                if dead, let cwd = s.cwd { steps.append(.resume(app: newWindowApp, cwd: cwd, sessionId: s.sessionId)) }
            default:
                continue
            }
        }
        return steps
    }

    /// New agent from an empty slot: `SessionStart` reads AGENTLIGHT_PREFER_SLOT and takes this slot.
    public static func launchCommand(cwd: String, slot: Int) -> String {
        "cd \(shellQuote(cwd)) && AGENTLIGHT_PREFER_SLOT=\(slot) claude"
    }

    public static func resumeCommand(cwd: String, sessionId: String) -> String {
        "cd \(shellQuote(cwd)) && claude --resume \(shellQuote(sessionId))"
    }

    public static func attachCommand(cwd: String?, job: String) -> String {
        (cwd.map { "cd \(shellQuote($0)) && " } ?? "") + "claude attach \(shellQuote(job))"
    }

    public static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// macOS Terminal exposes native tabs to AppleScript as separate one-tab "windows"
    /// (checked 2026-10-16: 2 physical windows → 5 windows). So we go through all windows and all
    /// tabs, and raise via `index` — which also switches the tab within the group.
    public static let terminalTabScript = """
    on run argv
      set theTTY to item 1 of argv
      tell application "Terminal"
        repeat with w in windows
          repeat with t in tabs of w
            if tty of t is theTTY then
              if miniaturized of w then set miniaturized of w to false
              set selected tab of w to t
              set index of w to 1
              activate
              return "ok"
            end if
          end repeat
        end repeat
      end tell
      return "notfound"
    end run
    """

    /// argv: command for the new window
    public static let terminalRunScript = """
    on run argv
      tell application "Terminal"
        do script (item 1 of argv)
        activate
      end tell
      return "ok"
    end run
    """

    /// Ghostty 1.3+ (`macos-applescript = true`, the default). Every split is a `terminal` with its own tty;
    /// `focus` selects its tab and brings the window to the front.
    public static let ghosttyFocusScript = """
    on run argv
      set theTTY to item 1 of argv
      tell application id "com.mitchellh.ghostty"
        repeat with t in terminals
          if tty of t is theTTY then
            focus t
            activate
            return "ok"
          end if
        end repeat
      end tell
      return "notfound"
    end run
    """

    /// `initial input` types the command into the user's login shell, like `do script` in Terminal
    /// (`command` would skip the shell's rc files, and with them the PATH to `claude`).
    public static let ghosttyRunScript = """
    on run argv
      tell application id "com.mitchellh.ghostty"
        new window with configuration {initial input:(item 1 of argv) & linefeed}
        activate
      end tell
      return "ok"
    end run
    """

    /// iTerm2: windows → tabs → sessions (splits), each session has a tty. Not checked live.
    public static let itermFocusScript = """
    on run argv
      set theTTY to item 1 of argv
      tell application id "com.googlecode.iterm2"
        repeat with w in windows
          repeat with t in tabs of w
            repeat with s in sessions of t
              if tty of s is theTTY then
                select w
                select t
                select s
                activate
                return "ok"
              end if
            end repeat
          end repeat
        end repeat
      end tell
      return "notfound"
    end run
    """

    public static let itermRunScript = """
    on run argv
      tell application id "com.googlecode.iterm2"
        set w to (create window with default profile)
        tell current session of w to write text (item 1 of argv)
        activate
      end tell
      return "ok"
    end run
    """

    /// Rex 1.0: AppleScript sees sessions only (no windows or blocks) — the block is focused with the
    /// `rex` CLI first. A session's AppleScript id is "<host>/<server session id>"; `show` brings Rex
    /// to the front showing it. argv: the server's session id → "ok" or "notfound"
    public static let rexShowScript = """
    on run argv
      set sid to item 1 of argv
      tell application id "com.superlogical.rex"
        repeat with s in sessions
          if (id of s) ends with ("/" & sid) then
            show s
            return "ok"
          end if
        end repeat
      end tell
      return "notfound"
    end run
    """

    /// `run command` types the command into a new tab's login shell, like `do script` in Terminal
    /// (`rex run` would start it without the shell's rc files, and the tab would close when claude exits).
    public static let rexRunScript = """
    on run argv
      tell application id "com.superlogical.rex"
        run command (item 1 of argv)
        activate
      end tell
      return "ok"
    end run
    """

    /// Automation → <terminal> permission of the current process, without a TCC dialog.
    /// Only meaningful in the daemon: a CLI run from a terminal would check the terminal's own rights.
    public enum Automation: String, Codable, Sendable {
        case granted, denied
        /// no dialog yet — it will appear on the first press
        case notAsked
        /// the terminal isn't running — TCC doesn't answer about an app that isn't running
        case unknown
    }

    public static func automationStatus(for app: TerminalApp) -> Automation {
        var target = AEAddressDesc()
        let id = Array(app.bundleId.utf8)
        guard AECreateDesc(DescType(typeApplicationBundleID), id, id.count, &target) == noErr else { return .unknown }
        defer { AEDisposeDesc(&target) }
        switch AEDeterminePermissionToAutomateTarget(&target, AEEventClass(typeWildCard), AEEventID(typeWildCard), false) {
        case noErr: return .granted
        case OSStatus(errAEEventNotPermitted): return .denied
        case OSStatus(errAEEventWouldRequireUserConsent): return .notAsked
        default: return .unknown
        }
    }
}
