import Foundation
import Testing

@testable import Prowl

struct CallerPaneResolverTests {
  @Test func resolvesDirectAndNestedCallerAncestry() {
    let pane = CallerPane(worktreeID: "wt", surfaceID: UUID())
    let parents: [pid_t: pid_t] = [400: 300, 300: 200, 200: 100]

    #expect(
      CallerPaneResolver.pane(
        forCallerProcess: 100,
        paneByShellPID: [100: pane],
        parentProcessID: { parents[$0] },
        processStartDate: { _ in nil }
      ) == pane
    )
    #expect(
      CallerPaneResolver.pane(
        forCallerProcess: 400,
        paneByShellPID: [100: pane],
        parentProcessID: { parents[$0] },
        processStartDate: { _ in nil }
      ) == pane
    )
  }

  @Test func resolvesFromAnAncestrySnapshotAfterTheCallerIsGone() throws {
    let pane = CallerPane(worktreeID: "wt", surfaceID: UUID())
    let callerStart = Date(timeIntervalSince1970: 100)
    let agentStart = Date(timeIntervalSince1970: 90)
    let identities = [
      CallerProcessIdentity(processID: 400, startedAt: callerStart),
      CallerProcessIdentity(processID: 300, startedAt: agentStart),
      CallerProcessIdentity(processID: 100, startedAt: nil),
    ]

    let resolved = try #require(
      CallerPaneResolver.pane(
        forCallerProcessAncestry: identities,
        paneByShellPID: [100: pane]
      )
    )

    #expect(resolved.surfaceID == pane.surfaceID)
    #expect(
      resolved.processAncestry == [
        LocalProcessGeneration(pid: 400, startedAt: callerStart),
        LocalProcessGeneration(pid: 300, startedAt: agentStart),
      ]
    )
  }

  @Test func unresolvedAndCyclicAncestryNeverGuess() {
    let focusedButUnrelated = CallerPane(worktreeID: "focused", surfaceID: UUID())

    #expect(
      CallerPaneResolver.pane(
        forCallerProcess: 400,
        paneByShellPID: [100: focusedButUnrelated],
        parentProcessID: { _ in nil },
        processStartDate: { _ in nil }
      ) == nil
    )
    #expect(
      CallerPaneResolver.pane(
        forCallerProcess: 400,
        paneByShellPID: [100: focusedButUnrelated],
        parentProcessID: { $0 },
        processStartDate: { _ in nil }
      ) == nil
    )
  }

  @Test func ancestryWalkIsBounded() {
    let pane = CallerPane(worktreeID: "wt", surfaceID: UUID())

    #expect(
      CallerPaneResolver.pane(
        forCallerProcess: 100,
        paneByShellPID: [67: pane],
        parentProcessID: { $0 - 1 },
        processStartDate: { _ in nil }
      ) == nil
    )
    #expect(
      CallerPaneResolver.pane(
        forCallerProcess: 100,
        paneByShellPID: [69: pane],
        parentProcessID: { $0 - 1 },
        processStartDate: { _ in nil }
      ) == pane
    )
  }

  // Codex's shared daemon keeps the TUI that started it as its parent. A command from any
  // other pane must not resolve to that starter pane through the daemon.
  @Test func walkStopsAtTheCodexDaemonInsteadOfReachingTheStarterPane() {
    let starterPane = CallerPane(worktreeID: "starter", surfaceID: UUID())
    // prowl(400) -> sh(350) -> daemon(300) -> starter TUI(200) -> starter shell(100)
    let parents: [pid_t: pid_t] = [400: 350, 350: 300, 300: 200, 200: 100]

    let walk = CallerPaneResolver.processWalk(
      forCallerProcess: 400,
      parentProcessID: { parents[$0] },
      processStartDate: { _ in nil },
      isCodexDaemon: { $0 == 300 }
    )

    #expect(walk.ancestry.map(\.processID) == [400, 350])
    #expect(walk.codexDaemon?.processID == 300)
    #expect(
      CallerPaneResolver.pane(
        forCallerProcess: 400,
        paneByShellPID: [100: starterPane],
        parentProcessID: { parents[$0] },
        processStartDate: { _ in nil },
        isCodexDaemon: { $0 == 300 }
      ) == nil
    )
  }

  @Test func codexDaemonCallerResolvesOnlyThroughItsMappedPane() {
    let starterPane = CallerPane(worktreeID: "starter", surfaceID: UUID())
    let drivingPane = CallerPane(worktreeID: "driver", surfaceID: UUID())
    let started = Date(timeIntervalSince1970: 1_000)
    let callerStart = Date(timeIntervalSince1970: 1_100)
    let daemon = CallerProcessIdentity(processID: 300, startedAt: nil)
    let ancestry = [CallerProcessIdentity(processID: 400, startedAt: callerStart)]
    let mapped = CLICommandContext(
      callerProcessID: 400,
      callerProcessAncestry: ancestry,
      codexDaemonCaller: CodexDaemonCaller(
        daemon: daemon, threadID: "thread",
        pane: CodexThreadPane(surfaceID: drivingPane.surfaceID, sessionStartedAt: started))
    )
    let unmapped = CLICommandContext(
      callerProcessID: 400,
      callerProcessAncestry: ancestry,
      codexDaemonCaller: CodexDaemonCaller(daemon: daemon, threadID: "thread", pane: nil)
    )
    let panes: [pid_t: CallerPane] = [100: starterPane, 500: drivingPane]

    let resolved = CallerPaneResolver.pane(for: mapped, paneByShellPID: panes)
    #expect(resolved?.surfaceID == drivingPane.surfaceID)
    #expect(resolved?.worktreeID == "driver")
    #expect(resolved?.codexSessionStartedAt == started)
    #expect(resolved?.processAncestry == [LocalProcessGeneration(pid: 400, startedAt: callerStart)])
    #expect(CallerPaneResolver.pane(for: unmapped, paneByShellPID: panes) == nil)
  }

  /// prowl(400) lost its parent, or runs below a tool(350). The leader of its session is the login process(100) of a
  /// pane, or a tool(200) in that pane.
  private struct Session {
    var parents: [pid_t: pid_t] = [400: 1, 200: 150, 150: 100, 100: 50, 50: 1]
    var starts: [pid_t: TimeInterval] = [50: 1, 100: 10, 150: 20, 200: 30, 350: 35, 400: 40]
    var leader: pid_t? = 100
    var daemon: pid_t?

    var context: CLICommandContext {
      let start = { (pid: pid_t) in starts[pid].map(Date.init(timeIntervalSince1970:)) }
      return CLICommandContext(
        peer: 400,
        walk: CallerPaneResolver.processWalkWithSession(
          forCallerProcess: 400, sessionLeader: { $0 == 400 ? leader : nil }, leaderStartDate: start,
          parentProcessID: { parents[$0] },
          // 100 is the `login` of the pane. It runs as root, so the ordinary call cannot read it.
          processStartDate: { $0 == 100 ? nil : start($0) }, isCodexDaemon: { $0 == daemon }),
        environmentValue: { "\($1) of \($0)" })
    }
  }

  @Test(arguments: [100, 200] as [pid_t]) func aDetachedCallerIsInThePaneOfItsSession(leader: pid_t) throws {
    let pane = CallerPane(worktreeID: "wt", surfaceID: UUID())
    var session = Session()
    session.leader = leader
    let found = try #require(CallerPaneResolver.pane(for: session.context, paneByShellPID: [100: pane]))
    #expect(found.surfaceID == pane.surfaceID)
    // It is not a descendant of the agent there.
    #expect(found.processAncestry == [LocalProcessGeneration(pid: 400, startedAt: Date(timeIntervalSince1970: 40))])
    #expect(!found.belongs(to: LocalProcessGeneration(pid: 150, startedAt: Date(timeIntervalSince1970: 20))))
    // The leader is alive, but its pane is closed.
    #expect(CallerPaneResolver.pane(for: session.context, paneByShellPID: [:]) == nil)
  }

  @Test func theProcessTreeComesBeforeTheSession() {
    let (tree, other) = (UUID(), UUID())
    var session = Session()
    session.parents[400] = 350
    session.parents[350] = 1
    let panes: [pid_t: CallerPane] = [
      350: CallerPane(worktreeID: "wt", surfaceID: tree), 100: CallerPane(worktreeID: "wt", surfaceID: other),
    ]
    #expect(CallerPaneResolver.pane(for: session.context, paneByShellPID: panes)?.surfaceID == tree)
  }

  @Test func aSessionLeaderMustBeAliveAndOlderThanTheCaller() {
    let panes: [pid_t: CallerPane] = [100: CallerPane(worktreeID: "wt", surfaceID: UUID())]
    func isFound(_ change: (inout Session) -> Void) -> Bool {
      var session = Session()
      change(&session)
      return CallerPaneResolver.pane(for: session.context, paneByShellPID: panes) != nil
    }
    #expect(isFound { _ in })
    #expect(!isFound { $0.starts[100] = nil })
    #expect(!isFound { $0.starts[100] = 41 })
    #expect(!isFound { $0.starts[400] = nil })
    #expect(!isFound { $0.leader = nil })
    // A new session: the caller is its own leader.
    #expect(!isFound { $0.leader = 400 })
  }

  @Test func theStartOfARootProcessIsKnown() throws {
    // launchd runs as root, as the `login` of a pane does.
    #expect(ProcessDetection.processStartDate(pid: 1) == nil)
    #expect(ProcessDetection.liveProcessStartDate(pid: 1) != nil)
    #expect(ProcessDetection.liveProcessStartDate(pid: getpid()) == ProcessDetection.processStartDate(pid: getpid()))
  }

  @Test func aSessionBelowTheCodexDaemonShowsNoPaneAndNoToken() {
    var session = Session()
    session.leader = 200
    session.daemon = 150
    let context = session.context
    #expect(context.codexDaemonCaller?.threadID == "CODEX_THREAD_ID of 400")
    #expect(context.memberToken == nil)
    let panes: [pid_t: CallerPane] = [100: CallerPane(worktreeID: "wt", surfaceID: UUID())]
    #expect(CallerPaneResolver.pane(for: context, paneByShellPID: panes) == nil)
  }

  /// With the switch for Missions off, the server uses this walk.
  @Test func theOrdinaryWalkDoesNotLookAtTheSession() {
    let session = Session()
    let walk = CallerPaneResolver.processWalk(
      forCallerProcess: 400, parentProcessID: { session.parents[$0] },
      processStartDate: { session.starts[$0].map(Date.init(timeIntervalSince1970:)) }, isCodexDaemon: { _ in false })
    let context = CLICommandContext(peer: 400, walk: walk, environmentValue: { _, _ in nil })
    let panes: [pid_t: CallerPane] = [100: CallerPane(worktreeID: "wt", surfaceID: UUID())]
    #expect(CallerPaneResolver.pane(for: context, paneByShellPID: panes) == nil)
  }

  @Test func theServerReadsTheMemberTokenExceptBelowTheCodexDaemon() {
    func token(daemon: Bool) -> String? {
      CLICommandContext(
        peer: 400,
        walk: CallerProcessWalk(
          ancestry: [CallerProcessIdentity(processID: 400, startedAt: nil)],
          codexDaemon: daemon ? CallerProcessIdentity(processID: 300, startedAt: nil) : nil),
        environmentValue: { $0 == 400 && $1 == "PROWL_MEMBER_TOKEN" ? "member" : nil }
      ).memberToken
    }
    #expect(token(daemon: false) == "member")
    #expect(token(daemon: true) == nil)
  }

  @Test func codexSessionProvesOnlyTheTUIThatStartedIt() {
    let tuiStart = Date(timeIntervalSince1970: 1_000)
    let tui = LocalProcessGeneration(pid: 200, startedAt: tuiStart)
    func caller(sessionStartedAt: Date?) -> CallerPane {
      CallerPane(worktreeID: "wt", surfaceID: UUID(), codexSessionStartedAt: sessionStartedAt)
    }

    #expect(caller(sessionStartedAt: tuiStart.addingTimeInterval(2)).belongs(to: tui))
    #expect(!caller(sessionStartedAt: tuiStart.addingTimeInterval(-60)).belongs(to: tui))
    #expect(!caller(sessionStartedAt: tuiStart.addingTimeInterval(600)).belongs(to: tui))
    #expect(!caller(sessionStartedAt: nil).belongs(to: tui))
    #expect(CallerPane(worktreeID: "wt", surfaceID: UUID(), processAncestry: [tui]).belongs(to: tui))
  }
}
