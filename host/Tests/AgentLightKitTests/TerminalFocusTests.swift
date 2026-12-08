import Foundation
import XCTest
@testable import AgentLightKit

final class TerminalFocusTests: XCTestCase {
    let order = ["tmux", "native", "new_window"]

    func session(_ term: TerminalRef?, pid: Int32? = 42) -> SessionRecord {
        var s = SessionRecord(sessionId: "sid", cwd: "/p/it's", state: .idle, at: Date())
        s.terminal = term
        s.claudePid = pid
        return s
    }

    func testTerminalAppByTTY() {
        let s = session(TerminalRef(termProgram: "Apple_Terminal", appBundleId: "com.apple.Terminal", tty: "/dev/ttys004"))
        XCTAssertEqual(TerminalFocus.plan(for: s, order: order) { _ in true }, [.tab(app: .terminal, tty: "/dev/ttys004")])
    }

    func testGhosttyByTTY() {
        let byBundle = session(TerminalRef(termProgram: "ghostty", appBundleId: "com.mitchellh.ghostty", tty: "/dev/ttys001"))
        XCTAssertEqual(TerminalFocus.plan(for: byBundle, order: order) { _ in true }, [.tab(app: .ghostty, tty: "/dev/ttys001")])
        let byTermProgram = session(TerminalRef(termProgram: "ghostty", tty: "/dev/ttys001"))
        XCTAssertEqual(TerminalFocus.plan(for: byTermProgram, order: order) { _ in true }, [.tab(app: .ghostty, tty: "/dev/ttys001")])
    }

    func testITermByTTY() {
        let s = session(TerminalRef(termProgram: "iTerm.app", appBundleId: "com.googlecode.iterm2",
                                    itermSessionId: "w0t1p0:ABC", tty: "/dev/ttys002"))
        XCTAssertEqual(TerminalFocus.plan(for: s, order: order) { _ in true }, [.tab(app: .iterm, tty: "/dev/ttys002")])
    }

    /// Rex sets no bundle id and its server knows no ttys: the block from REX_BLOCK.
    func testRexByBlock() {
        let s = session(TerminalRef(termProgram: "rex", rexBlock: "block:01a2", rexServer: "unix:///rex.sock", tty: "/dev/ttys002"))
        XCTAssertEqual(TerminalFocus.plan(for: s, order: order) { _ in true },
                       [.rex(block: "block:01a2", server: "unix:///rex.sock")])
        XCTAssertEqual(TerminalFocus.plan(for: s, order: order, newWindowApp: .rex) { _ in false },
                       [.rex(block: "block:01a2", server: "unix:///rex.sock"),
                        .resume(app: .rex, cwd: "/p/it's", sessionId: "sid")])
    }

    func testRexWithoutBlockIsJustActivated() {
        let s = session(TerminalRef(termProgram: "rex", tty: "/dev/ttys002"))
        XCTAssertEqual(TerminalFocus.plan(for: s, order: order) { _ in true }, [.activateApp(bundleId: "com.superlogical.rex")])
    }

    func testTmuxGoesFirstThenTerminalTab() {
        let s = session(TerminalRef(termProgram: "tmux", appBundleId: "com.apple.Terminal", tmuxPane: "%3",
                                    tmuxSocket: "/tmp/tmux-501/default", tty: "/dev/ttys009"))
        XCTAssertEqual(TerminalFocus.plan(for: s, order: order) { _ in true },
                       [.tmux(pane: "%3", socket: "/tmp/tmux-501/default"), .tab(app: .terminal, tty: "/dev/ttys009")])
    }

    /// Under tmux TERM_PROGRAM is "tmux", but __CFBundleIdentifier still names the terminal.
    func testTmuxInGhostty() {
        let s = session(TerminalRef(termProgram: "tmux", appBundleId: "com.mitchellh.ghostty", tmuxPane: "%1", tty: "/dev/ttys003"))
        XCTAssertEqual(TerminalFocus.plan(for: s, order: order) { _ in true },
                       [.tmux(pane: "%1", socket: nil), .tab(app: .ghostty, tty: "/dev/ttys003")])
    }

    func testUnscriptableTerminalIsJustActivated() {
        let s = session(TerminalRef(termProgram: "vscode", appBundleId: "com.microsoft.VSCode", tty: "/dev/ttys001"))
        XCTAssertEqual(TerminalFocus.plan(for: s, order: order) { _ in true }, [.activateApp(bundleId: "com.microsoft.VSCode")])
    }

    func testUnknownTerminalWithTTYAsksEveryApp() {
        let s = session(TerminalRef(tty: "/dev/ttys008"))
        XCTAssertEqual(TerminalFocus.plan(for: s, order: order) { _ in true },
                       [.tab(app: .terminal, tty: "/dev/ttys008"), .tab(app: .ghostty, tty: "/dev/ttys008"),
                        .tab(app: .iterm, tty: "/dev/ttys008")])
    }

    func testResumeOnlyWhenAgentIsDead() {
        let s = session(TerminalRef(appBundleId: "com.apple.Terminal", tty: "/dev/ttys004"))
        XCTAssertEqual(TerminalFocus.plan(for: s, order: order) { _ in false },
                       [.tab(app: .terminal, tty: "/dev/ttys004"), .resume(app: .terminal, cwd: "/p/it's", sessionId: "sid")])
        XCTAssertEqual(TerminalFocus.plan(for: session(nil, pid: nil), order: order) { _ in false }, [])
    }

    func testResumeOpensInConfiguredTerminal() {
        let s = session(TerminalRef(appBundleId: "com.apple.Terminal", tty: "/dev/ttys004"))
        XCTAssertEqual(TerminalFocus.plan(for: s, order: order, newWindowApp: .ghostty) { _ in false }.last,
                       .resume(app: .ghostty, cwd: "/p/it's", sessionId: "sid"))
    }

    func testTerminalAppFrom() {
        XCTAssertEqual(TerminalApp.from(bundleId: "com.googlecode.iterm2", termProgram: "tmux"), .iterm)
        XCTAssertEqual(TerminalApp.from(bundleId: nil, termProgram: "Apple_Terminal"), .terminal)
        XCTAssertEqual(TerminalApp.from(bundleId: nil, termProgram: "rex"), .rex)
        XCTAssertNil(TerminalApp.from(bundleId: "dev.zed.Zed", termProgram: "zed"))
        XCTAssertNil(TerminalApp.from(bundleId: nil, termProgram: "WezTerm"))
    }

    func testShellQuoting() {
        XCTAssertEqual(TerminalFocus.launchCommand(cwd: "/p/it's here", slot: 2),
                       "cd '/p/it'\\''s here' && AGENTLIGHT_PREFER_SLOT=2 claude")
    }
}
