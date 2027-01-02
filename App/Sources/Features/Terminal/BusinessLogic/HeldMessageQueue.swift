import Foundation
import ProwlCLIShared

private let heldMessageLogger = ProwlLogger("HeldMessageQueue")

/// Messages that wait until their target agent can take them (`prowl message`, docs-ai 103 A2):
/// first in, first out for each target pane. The owner of the data folder also keeps them in the
/// coordination store, so each change has an event. A second instance keeps them in memory only.
///
/// A message leaves the queue when it is delivered or when its target cannot take it any more.
/// Inbox pointers are transient too, but dropping one never deletes its durable item.
@MainActor
final class HeldMessageQueue {
  typealias Message = CoordinationStore.HeldMessage

  enum Attempt: Equatable {
    case delivered
    /// The target cannot take the message now. Try again later.
    case hold
    /// The target can never take it, nor any message after it. `cause` is the event actor.
    case drop(cause: String)
    /// This message ends here and the next one may go; `cause` is the event actor.
    case discard(cause: String)
  }

  enum EnqueueFailure: Error, Equatable {
    case full
    case storage
  }

  nonisolated static let capacityPerTarget = 50
  /// Clearing a draft or finishing an input method changes no agent state, so a timer retries
  /// while any message waits.
  nonisolated static let retryInterval: Duration = .seconds(1)
  nonisolated static let paneClosedCause = "app.pane-closed"
  nonisolated static let agentGoneCause = "app.agent-gone"
  /// Prowl typed the line and could not confirm its Enter. Typing it again could repeat it or
  /// bring back text someone removed, so it is not retried.
  nonisolated static let unconfirmedCause = "app.unconfirmed"

  /// Delivers one message if its target can take it now; set by `MessageCommandHandler`.
  var attempt: @MainActor (Message) async -> Attempt = { _ in .hold }

  // Task pointers share FIFO and capacity with messages. The bound task is already
  // durable; restart interrupts it, so no second held-message row is needed.
  weak var tasks: AgentDispatchStore?
  /// The end of each line for a pane. A member of a Mission can forget its card in a compaction.
  var reminder: (String) -> String = { _ in "" }
  #if DEBUG
    var checkpoint = InboxCheckpoint.privateInstance()
  #endif

  /// The text of the person in a pane, for the line about an open question (docs-ai 103.042).
  struct AnswerInput {
    /// The pane, and the start of the hook that reported the end of the turn.
    var takeText: (UUID, Date?) -> Date? = { _, _ in nil }
    var isQueued: (UUID, Date) -> Bool = { _, _ in false }
    var reminded: (UUID, AnswerReminder) -> Void = { _, _ in }
  }
  var answers = AnswerInput()
  /// The lines that each question got. In memory only.
  private var answerReminders: [String: Int] = [:]

  /// True while a resume of the agent waits for its session.
  var isResuming: (String) -> Bool = { _ in false }

  /// Take one snapshot before publishing the location. A locked read retries without ever pasting twice.
  /// `listsOpenWork` is false for an agent that kept its conversation: it knows what it owes.
  func restoreInbox(
    _ agentID: String, at pane: UUID, moved: [InboxItem.TaskVersion], listsOpenWork: Bool = true
  ) throws {
    guard let store else { return }
    let target = pane.uuidString
    let unread = try store.unreadInbox(for: agentID, forDelivery: true)
    var pointers = moved.compactMap { version -> Message? in
      // A return while the roster was catching up already has its own pointer.
      let id = version.id
      guard let item = tasks?.snapshot(dispatchID: id), item.record.state == .pending,
        let binding = item.binding, binding.agentID == agentID, binding.surfaceID == pane,
        let task = binding.task, task.assignment == version.assignment
      else { return nil }
      return Message(
        id: id, sender: task.giver, target: target,
        text: AgentDispatchPrompt.pointer(id: id, task: task),
        isTask: true, assignment: task.assignment, isRedelivery: true)
    }
    for item in unread where item.wake {
      var pointer = InboxPointer.message(item, recipient: agentID, target: target)
      pointer.isReminder = item.state == .delivered
      pointer.isRedelivery = true
      pointers.append(pointer)
    }
    let owed =
      listsOpenWork ? try store.obligations(of: agentID, hasBackgroundWork: background.contains(target)) : []
    let interrupted = listsOpenWork ? try store.interruptedTasks(givenBy: agentID, isResuming: isResuming) : []
    // The same pane can already hold an unread pointer from the previous conversation.
    // Keep inline messages in order. Only replace the pointers represented in this recovery.
    let replacing = Set(unread.filter(\.wake).map(\.id))
    func replaced(_ message: Message) -> Bool {
      message.recipient == agentID && (message.isRedelivery || replacing.contains(message.id))
        && submitting[target]?.contains(message.id) != true
    }
    queues[target]?.removeAll(where: replaced)
    dueReminders[target]?.removeAll(where: replaced)
    awaitingTurnEnd[target]?.removeAll(where: replaced)
    store.locateInbox(agentID: agentID, at: pane)
    // Recovery owns one slot even without a digest. Otherwise a task and a regular
    // message would pass through separate submissions and start two turns.
    let recovery = AgentRecovery(owner: agentID, pointers: pointers, obligations: owed, interrupted: interrupted)
    guard recovery.eventCount > 0 else { return }
    let message = Message(
      id: UUID().uuidString, sender: "Prowl", target: target, text: "", recipient: agentID,
      isRedelivery: true, recovery: recovery)
    dueReminders[target, default: []].append(message)
    admitReminders(target)
    startRetrying()
    flushSoon(target)
  }

  var awaitingRecovery: (UUID) -> Bool = { _ in false }
  var delivering: Set<String> = []
  var hasUnconfirmedInput: @MainActor (TabTarget) -> Bool = { _ in false }

  let store: CoordinationStore?
  private let clock: any Clock<Duration>
  private let collect: @MainActor () async -> Void
  private var queues: [String: [Message]] = [:]
  private var turns: [String: AgentTurnTracker] = [:]
  /// The panes that Prowl opened for an agent whose first turn did not begin yet.
  private var launches: [String: (date: Date, isSeen: Bool)] = [:]
  static let launchGrace: TimeInterval = 60
  /// `activity(in:)` can have a new value for an agent. A store commit reports the rest.
  var activityChanged: () -> Void = {}
  private var background: Set<String> = []
  private var working: Set<String> = []
  /// They show a prompt. The turn did not end, so they are also in `working`.
  private var blocked: Set<String> = []
  private var permissions: [String: String] = [:]
  private var failed: Set<String> = []
  private var awaitingTurnEnd: [String: [Message]] = [:]
  // A full queue defers reminders until older entries leave. Never displace a task.
  private var dueReminders: [String: [Message]] = [:]
  private var submitting: [String: Set<String>] = [:]
  // Once Enter has been sent or a message has left its queue, a failed commit retries only the
  // write in this process.
  private let pendingWrites: CoordinationPendingWrites
  private var flushing: Set<String> = []
  private var retry: Task<Void, Never>?

  // An entry exists only between a pointer paste and its submission or failure.
  private var afterPaste: [String: [@MainActor () -> Void]] = [:]

  func paste(for message: Message) -> AgentPromptDelivery.Paste {
    if let recovery = message.recovery {
      let ids = recovery.tasks.map(\.id)
      return .init(
        didInsert: {
          for id in ids { self.afterPaste[id] = [] }
          #if DEBUG
            if !recovery.inbox.isEmpty { self.checkpoint?.reached(.pasted) }
          #endif
        },
        didSubmit: { for id in ids { self.finishPaste(id) } })
    }
    if let reminder = message.answers {
      // At once with Enter: the turn that it starts can run a command before the delivery returns.
      return .init(didSubmit: {
        for id in reminder.questions { self.answerReminders[id, default: 0] += 1 }
        if let pane = UUID(uuidString: message.target) { self.answers.reminded(pane, reminder) }
      })
    }
    #if DEBUG
      if message.recipient != nil, let checkpoint {
        return .init(didInsert: { checkpoint.reached(.pasted) })
      }
    #endif
    guard message.isTask else { return .init() }
    return .init(
      didInsert: { self.afterPaste[message.id] = [] },
      didSubmit: { self.finishPaste(message.id) })
  }

  func abandon(dispatchID: String, reason: String) async throws -> AgentDispatchMutationResult {
    guard let tasks else { throw AgentDispatchStoreError.notFound }
    return try await afterSubmission(dispatchID) {
      try tasks.abandon(dispatchID: dispatchID, reason: reason)
    }
  }

  func afterSubmission<T: Sendable>(_ id: String, _ operation: @escaping @MainActor () throws -> T) async throws -> T {
    guard afterPaste[id] != nil else { return try operation() }
    // The delivery task submits the paste. The waiting command still owns the decision.
    let actor = CoordinationStore.actor
    let identity = CoordinationStore.eventActor
    return try await withCheckedThrowingContinuation { continuation in
      afterPaste[id]?.append {
        CoordinationStore.$actor.withValue(actor) {
          CoordinationStore.$eventActor.withValue(identity) {
            continuation.resume(with: Result { try operation() })
          }
        }
      }
    }
  }

  private func finishPaste(_ id: String) {
    // Commit before yielding the main actor to a task read triggered by Enter.
    for settle in afterPaste.removeValue(forKey: id) ?? [] { settle() }
  }

  init(
    store: CoordinationStore?, pendingWrites: CoordinationPendingWrites = CoordinationPendingWrites(),
    clock: any Clock<Duration> = ContinuousClock(),
    collect: @escaping @MainActor () async -> Void = { try? await Task.sleep(for: .milliseconds(150)) }
  ) {
    self.store = store
    self.clock = clock
    self.collect = collect
    self.pendingWrites = pendingWrites
    pendingWrites.didQueue = { [weak self] in self?.startRetrying() }
  }

  /// A message or a delivery acknowledgement is still outstanding.
  var isRetrying: Bool { retry != nil }

  func messages(for target: String) -> [Message] {
    // A draft can hold the first line indefinitely. Reclaim settled pointers behind
    // it before checking order or capacity, without touching durable messages.
    queues[target]?.removeAll { [tasks] in $0.isTask && tasks?.isPendingTask($0.id, assignment: $0.assignment) != true }
    if queues[target]?.count == Self.capacityPerTarget || dueReminders[target] != nil {
      reclaimSpace(target)
    }
    if queues[target]?.isEmpty == true {
      queues[target] = nil
      stopRetryingIfEmpty()
    }
    return queues[target] ?? []
  }

  /// A blocked task can hide already-read pointers behind it. Keep an active
  /// paste intact until submitBatch reconciles the result of Enter.
  private func reclaimSpace(_ target: String) {
    guard let store, dueReminders[target] != nil || queues[target]?.contains(where: { $0.recipient != nil }) == true
    else { return }
    let owner = inboxOwner(target)
    let active = submitting[target] ?? []
    do {
      let unread = try owner.map { Set(try store.unreadInbox(for: $0, forDelivery: true).map(\.id)) } ?? []
      func obsolete(_ entry: Message) -> Bool {
        if entry.isTask { return tasks?.isPendingTask(entry.id, assignment: entry.assignment) != true }
        guard let recipient = entry.recipient else { return false }
        return recipient != owner || entry.isInboxPointer && !unread.contains(entry.id)
      }
      queues[target]?.removeAll { !active.contains($0.id) && obsolete($0) }
      dueReminders[target]?.removeAll { obsolete($0) }
    } catch {
      heldMessageLogger.warning("Could not check inbox capacity.", error: error)
    }
    admitReminders(target)
  }

  private func admitReminders(_ target: String) {
    guard let due = dueReminders[target] else { return }
    let space = Self.capacityPerTarget - (queues[target]?.count ?? 0)
    queues[target, default: []].append(contentsOf: due.prefix(space))
    if due.count <= space {
      dueReminders[target] = nil
    } else {
      dueReminders[target]?.removeFirst(space)
    }
  }

  func reason(for target: TabTarget) -> DeliveryQueueReason? {
    hasUnconfirmedInput(target) ? .unconfirmedInput : nil
  }

  func reason(forDispatch id: String, target: TabTarget) -> DeliveryQueueReason? {
    guard let reason = reason(for: target) else { return nil }
    func matches(_ pointer: Message) -> Bool {
      pointer.isTask && pointer.id == id && tasks?.isPendingTask(id, assignment: pointer.assignment) == true
    }
    func holdsPointer(_ message: Message) -> Bool {
      matches(message) || message.recovery?.pointers.contains(where: matches) == true
    }
    // A full queue can still have a recovery waiting for its slot.
    let pane = target.pane.id
    let held =
      queues[pane]?.contains(where: holdsPointer) == true || dueReminders[pane]?.contains(where: holdsPointer) == true
    return held ? reason : nil
  }

  func holds(target: String, task: AgentDispatchBinding.Assignment? = nil) -> Bool {
    if let task, store?.pauses.holds(task) == true { return true }
    return !messages(for: target).isEmpty || paused(target)
  }

  /// This is a hold, not a stale pointer. `isCurrent` returning false would discard the line.
  private func paused(_ target: String) -> Bool {
    guard let store, !store.pauses.isEmpty, let pane = UUID(uuidString: target) else { return false }
    do {
      switch try store.missionPane(at: pane) {
      case .member(let member): return store.pauses.holds(member.missionID)
      case .other(let id, _): return store.pauses.holds(id)
      case .coordinator, .none: return false
      }
    } catch {
      // A transient read failure must not let a paste through. The normal retry checks again.
      return true
    }
  }

  func isCurrent(_ message: Message) -> Bool {
    if let owner = message.recipient {
      #if DEBUG
        if checkpoint?.paused == true { return false }
      #endif
      return inboxOwner(message.target) == owner && queues[message.target]?.first?.id == message.id
        && isQueued(message.answers, in: message.target)
    }
    return queues[message.target]?.first == message
      && (!message.isTask || tasks?.isPendingTask(message.id, assignment: message.assignment) == true)
  }

  /// The person can type, or the session can change, while the line waits, also between its text and its Enter.
  private func isQueued(_ reminder: AnswerReminder?, in target: String) -> Bool {
    guard let reminder else { return true }
    return UUID(uuidString: target).map { answers.isQueued($0, reminder.textTime) } == true
  }

  func inboxOwner(_ pane: String) -> String? {
    guard let surface = UUID(uuidString: pane) else { return nil }
    return store?.inboxOwner(at: surface)
  }

  // A return can commit withdrawals for its own destination. Let the task take
  // the slot it checked before admitting any notices from that same transaction.
  private var deferredNotices: [TaskNotice]?

  func deferringNotices<T>(_ operation: () throws -> T) rethrows -> T {
    guard deferredNotices == nil else { return try operation() }
    deferredNotices = []
    defer {
      let notices = deferredNotices ?? []
      deferredNotices = nil
      for notice in notices { offerNotice(notice) }
    }
    return try operation()
  }

  /// Inbox notices are already durable. Overflow waits behind older pointers, just like a reminder.
  func offerNotice(_ notice: TaskNotice) {
    if deferredNotices != nil {
      deferredNotices?.append(notice)
      return
    }
    #if DEBUG
      checkpoint?.reached(.queued)
    #endif
    guard notice.item.wake, let target = store?.inboxPane(for: notice.recipient)?.uuidString else { return }
    let pointer = InboxPointer.message(notice.item, recipient: notice.recipient, target: target)
    let first = !holds(target: target)
    dueReminders[target, default: []].append(pointer)
    admitReminders(target)
    startRetrying()
    if first {
      collectingNotices.insert(target)
      Task { [weak self] in await self?.flush(target) }
    }
  }

  private var collectingNotices: Set<String> = []

  func enqueueInbox(_ item: InboxItem, body: String, target: String, recipient: String) throws -> Message {
    guard let store, inboxOwner(target) == recipient else {
      throw EnqueueFailure.storage
    }
    guard messages(for: target).count < Self.capacityPerTarget else { throw EnqueueFailure.full }
    try store.enqueueInbox(item, for: recipient, body: body)
    #if DEBUG
      checkpoint?.reached(.queued)
    #endif
    let pointer = InboxPointer.message(item, recipient: recipient, target: target)
    queues[target, default: []].append(pointer)
    startRetrying()
    return pointer
  }

  func enqueue(_ message: Message) throws {
    guard messages(for: message.target).count < Self.capacityPerTarget else { throw EnqueueFailure.full }
    do {
      if !message.isTask && message.recipient == nil { try store?.hold(message) }
    } catch {
      heldMessageLogger.warning("Could not store a held message.", error: error)
      throw EnqueueFailure.storage
    }
    queues[message.target, default: []].append(message)
    startRetrying()
  }

  /// Prowl opened a pane for an agent. Its first state comes later, or never when the command fails.
  func agentLaunched(in target: String, at date: Date = .now) {
    launches[target] = (date, false)
    activityChanged()
  }

  /// The time until the next launch is over. Then its agent is unseen, or it stopped.
  func timeToLaunchEnd(at date: Date = .now) -> TimeInterval? {
    launches.values.map { Self.launchGrace - date.timeIntervalSince($0.date) }.filter { $0 > 0 }.min()
  }

  func personEdited(_ pane: UUID) {
    store?.notePaneActivity(pane, person: true, pendingWrites: pendingWrites)
  }

  /// Ignore repeated observations and launch timeouts. Only changes in actual work renew activity.
  private func workState(_ target: String) -> MemberActivity {
    .init(
      isWorking: working.contains(target), hasBackgroundWork: background.contains(target),
      isBlocked: blocked.contains(target))
  }

  private func recordTransition(_ target: String, from previous: MemberActivity) {
    guard workState(target) != previous, let pane = UUID(uuidString: target) else { return }
    store?.notePaneActivity(pane, person: false, pendingWrites: pendingWrites)
  }

  /// The target's agent changed: try its messages now rather than at the next tick.
  func targetChanged(
    _ target: String, state: AgentDisplayState, reason: AgentStateDecisionReason? = nil, hookCountsTurns: Bool = false,
    at date: Date = .now,
    turnEnd: () -> AgentTurnEnd = { .finished }
  ) {
    let previous = workState(target)
    defer {
      recordTransition(target, from: previous)
      activityChanged()
    }
    if [.working, .done].contains(state) {
      launches[target] = nil
    } else if let launch = launches[target], !launch.isSeen {
      // An agent that comes late did not have its time for the first turn.
      let isLate = date.timeIntervalSince(launch.date) >= Self.launchGrace
      launches[target] = (isLate ? date : launch.date, true)
    }
    let end = turns[target, default: .init()].displayed(state, hookCounts: hookCountsTurns, end: turnEnd)
    if let end {
      if end == .settled { background.remove(target) }
      turnEnded(target, end)
    }
    if state == .blocked { blocked.insert(target) } else { blocked.remove(target) }
    let permission =
      reason == .programStatus(.blocked(.permission)) || reason == .programStatus(.childBlocked(.permission))
    permissionChanged(in: target, active: state == .blocked && permission)
    switch state {
    case .working:
      failed.remove(target)
      working.insert(target)
    case .blocked: break
    case .idle, .done:
      if working.remove(target) != nil, let pending = awaitingTurnEnd.removeValue(forKey: target) {
        dueReminders[target, default: []].append(contentsOf: pending)
        startRetrying()
      }
    }
    flushSoon(target)
  }

  /// A prompt is a level, not a new request on each screen update. A delayed write must still belong to it.
  private func permissionChanged(in target: String, active: Bool) {
    guard let store, let pane = UUID(uuidString: target) else { return }
    if active {
      guard permissions[target] == nil else { return }
      let id = UUID().uuidString
      permissions[target] = id
      let failure = "Could not notify the lead of a permission request."
      pendingWrites.save(id: id, onFailure: failure, retry: .afterAnyFailure) { [weak self] in
        guard self?.permissions[target] == id else { return }
        try store.notifyLeadOfPermission(at: pane, id: id)
      }
    } else if let id = permissions.removeValue(forKey: target) {
      store.endPermissionNotice(id: id, pendingWrites: pendingWrites)
    }
  }

  /// What the agent of the pane does now, as far as its screen and its hooks tell.
  func activity(in target: String, at date: Date = .now) -> MemberActivity {
    let launch = launches[target].flatMap { launch -> MemberActivity.Launch? in
      let isRecent = date.timeIntervalSince(launch.date) < Self.launchGrace
      if launch.isSeen { return isRecent ? .ready : nil }
      return isRecent ? .opening : .unseen
    }
    return .init(
      launch: launch, isWorking: working.contains(target),
      hasBackgroundWork: background.contains(target), isBlocked: blocked.contains(target),
      failed: failed.contains(target), heldMessages: delivering.contains(target) ? 0 : messages(for: target).count)
  }

  /// The hook of a runtime that names its turns reports the end of one. Returns false for a turn that ended before.
  @discardableResult
  func hookEndedTurn(_ target: String, turn: AgentTurnTracker.Turn, end: AgentTurnEnd) -> Bool {
    defer { activityChanged() }
    launches[target] = nil
    let owner = inboxOwner(target)
    let waiting = turns[target, default: .init()].hookEnded(turn) { unread($0, for: owner) }
    guard let waiting else { return false }
    // The hook can be the only observation of a short turn. The tracker already rejected duplicates.
    if let pane = UUID(uuidString: target) {
      store?.notePaneActivity(pane, person: false, pendingWrites: pendingWrites)
    }
    if turn.hasBackgroundWork { background.insert(target) } else { background.remove(target) }
    turnEnded(
      target, end, hasBackgroundWork: turn.hasBackgroundWork, except: waiting, hookStartedAt: turn.hookStartedAt)
    flushSoon(target)
    return true
  }

  private func turnEnded(
    _ target: String, _ end: AgentTurnEnd, hasBackgroundWork: Bool = false, except waiting: Set<String> = [],
    hookStartedAt: Date? = nil
  ) {
    switch end {
    case .failed: failed.insert(target)
    case .finished, .interrupted: failed.remove(target)
    case .settled: break
    }
    guard let owner = inboxOwner(target), let pane = UUID(uuidString: target), !awaitingRecovery(pane) else { return }
    // Last, because a line in the queue starts one more turn for the obligations.
    defer { if end == .finished { remindOfAnswers(owner, in: pane, hookStartedAt: hookStartedAt) } }
    if let store, end == .finished || end == .failed {
      pendingWrites.save(id: "coordinator-turn:" + owner, onFailure: "Could not record the turn of a coordinator.") {
        try store.coordinatorTurnEnded(agentID: owner)
      }
    }
    reclaimSpace(target)
    // A held child must not make every turn of the parent stop counting. A line from another
    // child that is on its way still starts one more turn, and only that turn counts.
    var pending = messages(for: target)
    if let overflow = dueReminders[target] { pending += overflow }
    if let store, !store.pauses.isEmpty {
      do {
        pending = try pending.filter { try !sourcePaused($0, in: store) }
      } catch {
        heldMessageLogger.warning("Could not check pauses at turn end.", error: error)
        return
      }
    }
    guard !pending.contains(where: { $0.recovery != nil }) else { return }
    let counts = pending.isEmpty && !paused(target) && !delivering.contains(target)
    advanceObligations(of: owner, end, hasBackgroundWork: hasBackgroundWork, counts: counts, except: waiting)
  }

  /// The person typed here, and maybe answered. The agent alone knows if the text was about the question.
  private func remindOfAnswers(_ owner: String, in pane: UUID, hookStartedAt: Date?) {
    guard let store, let text = answers.takeText(pane, hookStartedAt) else { return }
    let target = pane.uuidString
    do {
      let questions = try store.questionsToPerson(from: owner, at: pane, before: text)
        .filter { answerReminders[$0, default: 0] < AnswerReminder.limit }
      guard !questions.isEmpty else { return }
      dueReminders[target, default: []].append(
        Message(
          id: UUID().uuidString, sender: "Prowl", target: target, text: "", recipient: owner,
          answers: .init(questions: questions, textTime: text)))
      admitReminders(target)
      startRetrying()
    } catch {
      heldMessageLogger.warning("Could not check the open questions to the person.", error: error)
    }
  }

  /// The agent has the line of a task. The line is not an inbox item, so nothing records a read.
  func taskDelivered(_ id: String, to target: String, recovered: Bool = false) {
    turns[target]?.delivered(id, at: .now)
    guard let binding = tasks?.snapshot(dispatchID: id)?.binding, binding.task?.mission != nil else { return }
    if !recovered { recordWake(for: binding.agentID, obligations: [id]) }
    tasks?.recordTaskEvent("task.delivered", of: id, actor: "app")
  }

  /// The holder read the task. Only the first read of an assignment is an event, and only in a Mission.
  func taskRead(_ item: AgentDispatchSnapshot, by pane: UUID) {
    guard let binding = item.binding, binding.surfaceID == pane, binding.task?.mission != nil,
      item.record.state == .pending
    else { return }
    tasks?.recordTaskEvent("task.read", of: item.record.id, actor: TaskParty.pane(pane).stored)
  }

  /// A task line is not an inbox item, so it stays unread here.
  private func unread(_ items: Set<String>, for owner: String?) -> Set<String> {
    guard let store, let owner else { return items }
    do {
      return try items.filter { try store.inboxEntry(id: $0, for: owner)?.0.state != .read }
    } catch {
      heldMessageLogger.warning("Could not check the items of a turn.", error: error)
      return items
    }
  }

  private func flushSoon(_ target: String) {
    guard holds(target: target) else { return }
    Task { [weak self] in await self?.flush(target) }
  }

  func targetClosed(_ target: String) {
    drop(target, cause: Self.paneClosedCause)
  }

  /// At once, not at the next attempt: a new agent in the same pane must not get these lines.
  func targetAgentGone(_ target: String) {
    drop(target, cause: Self.agentGoneCause)
  }

  func flush(_ target: String) async {
    _ = await flush(target, collecting: nil)
  }

  func collectAndFlush(_ pointer: Message) async -> Bool {
    await flush(pointer.target, collecting: pointer.id)
  }

  private func flush(_ target: String, collecting firstID: String?) async -> Bool {
    #if DEBUG
      if checkpoint?.paused == true { return false }
    #endif
    guard flushing.insert(target).inserted else { return false }
    defer {
      flushing.remove(target)
      stopRetryingIfEmpty()
    }
    // Reserve the pane before waiting. Roster callbacks and retry ticks must
    // neither split this batch nor consume the first sender's delivery result.
    let notice = collectingNotices.remove(target) != nil
    if firstID != nil || notice { await collect() }
    return await drain(target, reporting: firstID)
  }

  private func sourcePaused(_ message: Message, in store: CoordinationStore) throws -> Bool {
    if let recovery = message.recovery {
      return try recovery.splitForDelivery(in: store).ready.eventCount == 0
    }
    if message.answers != nil { return false }
    if let owner = message.recipient { return try store.holdsInbox(message.id, for: owner) }
    return try message.isTask && store.holdsTask(message.id)
  }

  /// Preserve order among eligible lines and among holds. Include overflow so a full queue from
  /// one child cannot prevent delivery of another child's result. No pointer leaves the queue here.
  private func deferPausedSources(_ target: String) throws -> Set<String> {
    guard let store, !store.pauses.isEmpty, let queued = queues[target] else { return [] }
    var ready: [Message] = []
    var held: [Message] = []
    for message in queued + (dueReminders[target] ?? []) {
      if try sourcePaused(message, in: store) { held.append(message) } else { ready.append(message) }
    }
    guard !held.isEmpty else { return [] }
    let sorted = ready + held
    queues[target] = Array(sorted.prefix(queued.count))
    if sorted.count > queued.count { dueReminders[target] = Array(sorted.dropFirst(queued.count)) }
    return Set(held.map(\.id))
  }

  private func drain(_ target: String, reporting firstID: String?) async -> Bool {
    var submitted = false
    while true {
      if let pane = UUID(uuidString: target), awaitingRecovery(pane) { break }
      admitReminders(target)
      guard !paused(target), let held = try? deferPausedSources(target), let message = queues[target]?.first,
        !held.contains(message.id)
      else { break }
      if !isCurrent(message) {
        removeFirst(of: target)
        continue
      }
      if let recovery = message.recovery {
        guard await submitRecovery(message, recovery) else { break }
        continue
      }
      if let reminder = message.answers {
        guard await submitAnswerReminder(message, reminder) else { break }
        continue
      }
      if let recipient = message.recipient {
        guard let batch = pendingBatch(target, recipient: recipient, excluding: held) else { break }
        if batch.isEmpty { continue }
        guard let delivered = await submitBatch(batch) else { break }
        if let firstID, delivered.contains(firstID) { submitted = true }
        continue
      }
      guard await submitSingle(message) else { break }
    }
    return submitted
  }

  /// Its own line and its own turn: only this turn can pass an old answer on. False means that the target is busy.
  private func submitAnswerReminder(_ message: Message, _ pending: AnswerReminder) async -> Bool {
    guard let store, let owner = message.recipient, let pane = UUID(uuidString: message.target) else { return false }
    var reminder = pending
    do {
      // The person can answer in the app while the line waits.
      let open = try store.questionsToPerson(from: owner, at: pane, before: pending.textTime)
      reminder.questions = pending.questions.filter(open.contains)
    } catch {
      heldMessageLogger.warning("Could not check the open questions to the person.", error: error)
      return false
    }
    guard !reminder.questions.isEmpty else {
      removeFirst(of: message.target)
      return true
    }
    let line = Message(
      id: message.id, sender: message.sender, target: message.target, text: reminder.line, recipient: owner,
      answers: reminder)
    let result = await attempt(line)
    guard queues[message.target]?.first?.id == message.id else { return true }
    switch result {
    case .hold: return false
    case .drop(let cause):
      drop(message.target, cause: cause)
      return false
    case .delivered, .discard: removeFirst(of: message.target)
    }
    return true
  }

  private func submitSingle(_ message: Message) async -> Bool {
    let target = message.target
    // On failure settle the queue exit (including app.unconfirmed) before waking callers.
    defer { if message.isTask { finishPaste(message.id) } }
    let result = await attempt(message)
    // The pane closed during the attempt and took the queue with it.
    guard queues[target]?.first == message else { return true }
    switch result {
    case .hold:
      return false
    case .delivered:
      if message.isTask { taskSubmitted(message) }
      removeFirst(of: target)
      remove(message, exit: .delivered)
    case .discard(let cause):
      heldMessageLogger.info("Dropped held message \(message.id) for pane \(target): \(cause)")
      removeFirst(of: target)
      remove(message, exit: .dropped(cause: cause))
    case .drop(let cause):
      drop(target, cause: cause)
      return false
    }
    return true
  }

  /// A digest, unread originals and renewed task pointers share one paste and one Enter.
  /// Retry only before insertion. After insertion each part has its usual terminal outcome.
  private func submitRecovery(_ message: Message, _ pending: AgentRecovery) async -> Bool {
    guard let store else { return false }
    let target = message.target
    let current: AgentRecovery
    let held: AgentRecovery?
    let isMember: Bool
    do {
      (current, held) = try pending.pendingAssignments(in: tasks)
        .current(store: store, hasBackgroundWork: background.contains(target), isResuming: isResuming)
        .splitForDelivery(in: store)
      isMember = try store.openMissionMember(agentID: current.owner) != nil
    } catch {
      heldMessageLogger.warning("Could not recheck the agent's obligations.", error: error)
      return false
    }
    func finishRecovery() {
      if let held { queues[target]?[0].recovery = held } else { removeFirst(of: target) }
    }
    let silent = silentNotices(for: target)
    guard let text = current.line(silent: silent, isMember: isMember) else {
      finishRecovery()
      return true
    }
    let line = Message(
      id: message.id, sender: message.sender, target: target, text: text, recipient: current.owner,
      isRedelivery: true, recovery: current)
    submitting[target] = [message.id]
    defer {
      submitting[target] = nil
      for task in current.tasks { finishPaste(task.id) }
    }
    let result = await attempt(line)
    guard queues[target]?.first?.id == message.id else { return true }
    switch result {
    case .hold: return false
    case .drop(let cause):
      drop(target, cause: cause)
      return false
    case .discard(let cause):
      finishRecovery()
      for task in current.tasks { remove(task, exit: .dropped(cause: cause)) }
      if current.eventCount > current.tasks.count { recordRedelivery(target, droppedBecause: cause) }
      finishSilent(silent, submitted: false)
    case .delivered:
      finishRecovery()
      // Ordinary unread reminders also need a fresh working → idle transition.
      working.remove(target)
      turns[target, default: .init()].recovered(at: .now)
      for task in current.tasks { taskSubmitted(task) }
      if current.eventCount > current.tasks.count { recordRedelivery(target) }
      recordBatch(current.inbox)
      finishSilent(silent, submitted: true)
    }
    return true
  }

  private func taskSubmitted(_ message: Message) {
    tasks?.submittedResumedPointer(message.id, assignment: message.assignment)
    if message.isRedelivery { recordRedelivery(message.target) }
    taskDelivered(message.id, to: message.target, recovered: message.isRedelivery)
  }

  /// nil means the target is still busy. A discarded paste stays unread and is
  /// never typed twice in this pane, even if the user empties the composer.
  private func submitBatch(_ batch: [Message]) async -> [String]? {
    guard let first = batch.first else { return [] }
    let target = first.target
    let ids = batch.map(\.id)
    let silent = silentNotices(for: target)
    let pointer = Message(
      id: first.id, sender: first.sender, target: target, text: InboxPointer.line(ids + silent.map(\.id)),
      recipient: first.recipient)
    submitting[target] = Set(ids)
    defer { submitting[target] = nil }
    let result = await attempt(pointer)
    guard queues[target]?.starts(with: batch) == true else { return [] }
    switch result {
    case .hold: return nil
    case .drop(let cause):
      drop(target, cause: cause)
      return []
    case .discard, .delivered:
      for _ in batch { removeFirst(of: target) }
      guard result == .delivered else {
        finishSilent(silent, submitted: false)
        return []
      }
      let obligations = batch.filter(\.countsAsWake).map(\.id)
      if !obligations.isEmpty { recordWake(for: first.recipient, obligations: obligations) }
      recordBatch(batch)
      finishSilent(silent, submitted: true)
      return ids
    }
  }

  private func recordWake(for agentID: String?, obligations: [String]) {
    // The agent belongs to one Mission for life. Its pane can disappear before the write succeeds.
    guard let store, let agentID else { return }
    let time = Date.now
    pendingWrites.save(
      id: "wake:" + UUID().uuidString, onFailure: "Could not record an automatic wake.", retry: .afterAnyFailure
    ) {
      guard let member = try store.missionMember(agentID: agentID) else { return }
      try store.recordWake(in: member.missionID, obligations: obligations, agent: agentID, at: time)
    }
  }

  private func recordBatch(_ batch: [Message]) {
    guard !batch.isEmpty else { return }
    #if DEBUG
      checkpoint?.reached(.submitted)
    #endif
    for entry in batch {
      #if DEBUG
        if checkpoint?.paused == true { break }
      #endif
      recordSubmission(entry)
    }
  }

  /// Only adjacent pointers can share a line. A task or inline message is a FIFO boundary.
  /// Recheck reads at the last opportunity before insertion, including for reminders.
  private func pendingBatch(_ target: String, recipient: String, excluding held: Set<String>) -> [Message]? {
    guard let store else { return nil }
    do {
      let unread = try store.unreadInbox(for: recipient, forDelivery: true)
      let ids = Set(unread.map(\.id))
      queues[target]?.removeAll { $0.recipient == recipient && $0.isInboxPointer && !ids.contains($0.id) }
      guard let messages = queues[target], !messages.isEmpty else {
        queues[target] = nil
        return []
      }
      return Array(messages.prefix { $0.recipient == recipient && $0.isInboxPointer && !held.contains($0.id) })
    } catch {
      heldMessageLogger.warning("Could not check unread items.", error: error)
      return nil
    }
  }

  /// Silent items do not occupy queue slots or start a turn. Only attach them
  /// to a real delivery, never to a retry of an unconfirmed paste.
  private var unconfirmedSilent: Set<String> = []

  func silentNotices(for target: String) -> [Message] {
    guard let recipient = inboxOwner(target), let store else { return [] }
    do {
      return try store.unreadInbox(for: recipient)
        .filter {
          guard !$0.wake && $0.state == .queued && !pendingWrites.contains($0.id) && !unconfirmedSilent.contains($0.id)
          else { return false }
          return try !store.holdsDelivery(of: $0)
        }
        .prefix(Self.capacityPerTarget)
        .map { InboxPointer.message($0, recipient: recipient, target: target) }
    } catch {
      heldMessageLogger.warning("Could not collect silent notices.", error: error)
      return []
    }
  }

  func finishSilent(_ notices: [Message], submitted: Bool) {
    if submitted {
      for notice in notices { commitSubmission(notice) }
    } else {
      unconfirmedSilent.formUnion(notices.map(\.id))
    }
  }

  private func recordSubmission(_ pointer: Message) {
    if pointer.isReminder {
      if pointer.isRedelivery { turns[pointer.target]?.delivered(pointer.id, at: .now) }
      return
    }
    // An obligation has its own durable nudge, even after an early read.
    if pointer.hasNudge {
      commitSubmission(pointer)
      return
    }
    var reminder = pointer
    reminder.isReminder = true
    reminder.isRedelivery = false
    awaitingTurnEnd[pointer.target, default: []].append(reminder)
    commitSubmission(pointer)
  }

  private func commitSubmission(_ pointer: Message) {
    // The tracker exists: a pane is ready for a line only when the roster has its agent, and
    // `targetChanged` runs before the roster gets the agent.
    turns[pointer.target]?.delivered(pointer.id, at: .now)
    guard let recipient = pointer.recipient, let store else { return }
    pendingWrites.save(id: pointer.id, onFailure: "Could not record inbox delivery.", retry: .afterAnyFailure) {
      [weak self] in
      try store.markInboxDelivered(id: pointer.id, for: recipient)
      #if DEBUG
        self?.checkpoint?.reached(.delivered)
      #endif
    }
  }

  /// A turn ends once, so a lock must not lose it. The write waits behind a delivery that the
  /// same lock stopped, because the turn counts only after that delivery.
  private func advanceObligations(
    of owner: String, _ end: AgentTurnEnd, hasBackgroundWork: Bool, counts: Bool, except waiting: Set<String>
  ) {
    let failure = "Could not advance obligations at turn end."
    do {
      try store?.turnEnded(
        for: owner, end, hasBackgroundWork: hasBackgroundWork, counts: counts, except: waiting,
        isSubmitted: pendingWrites.contains
      ) { record, write in
        pendingWrites.save(id: "turn:" + record, onFailure: failure, write)
      }
    } catch {
      heldMessageLogger.warning(failure, error: error)
    }
  }

  func flushAll() async {
    pendingWrites.retry()
    for target in queues.keys.sorted() {
      await flush(target)
    }
    stopRetryingIfEmpty()
  }

  private func removeFirst(of target: String) {
    queues[target]?.removeFirst()
    if queues[target]?.isEmpty == true { queues[target] = nil }
  }

  private func recordRedelivery(_ target: String, droppedBecause cause: String? = nil) {
    guard let store, let owner = inboxOwner(target) else { return }
    let kind = cause == nil ? "agent.redelivered" : "agent.redelivery_dropped"
    pendingWrites.save(id: "redelivery:" + UUID().uuidString, onFailure: "Could not record redelivery.") {
      try store.event(kind, id: owner, actor: cause ?? "app")
    }
  }

  private func drop(_ target: String, cause: String) {
    let previous = workState(target)
    defer { recordTransition(target, from: previous) }
    turns[target] = nil
    launches[target] = nil
    working.remove(target)
    blocked.remove(target)
    failed.remove(target)
    permissionChanged(in: target, active: false)
    let hadBackgroundWork = background.remove(target) != nil
    awaitingTurnEnd[target] = nil
    collectingNotices.remove(target)
    let dropped = (queues.removeValue(forKey: target) ?? []) + (dueReminders.removeValue(forKey: target) ?? [])
    guard !dropped.isEmpty else { return }
    for message in dropped {
      if let recovery = message.recovery, let store {
        // Take the assignment snapshot before the pane's tasks become interrupted.
        // Retry the store reads and the events together if a lock delays the write.
        let pending = recovery.pendingAssignments(in: tasks)
        pendingWrites.save(id: message.id, onFailure: "Could not record a dropped redelivery.") {
          let current = try pending.current(store: store, hasBackgroundWork: hadBackgroundWork)
          try current.recordDrop(in: store, cause: cause)
        }
      } else {
        remove(message, exit: .dropped(cause: cause))
      }
    }
    stopRetryingIfEmpty()
  }

  private func remove(_ message: Message, exit: CoordinationStore.HeldMessageExit) {
    if message.isTask {
      guard case .dropped(let cause) = exit,
        tasks?.isPendingTask(message.id, assignment: message.assignment) == true
      else { return }
      if message.isRedelivery {
        // A lost launch can resume again. An unconfirmed paste must never be repeated.
        if cause == Self.paneClosedCause || cause == Self.agentGoneCause { return }
        recordRedelivery(message.target, droppedBecause: cause)
      }
      tasks?.dropPointer(id: message.id, cause: cause)
      return
    }
    guard message.recipient == nil, let store else { return }
    // Until this commits, the row looks held, and the next owner would record it as dropped by a restart.
    pendingWrites.save(id: message.id, onFailure: "Could not remove a held message from the store.") {
      try store.removeHeldMessage(id: message.id, exit: exit)
    }
  }

  private func startRetrying() {
    guard retry == nil else { return }
    retry = Task { [weak self, clock] in
      while !Task.isCancelled {
        do { try await clock.sleep(for: Self.retryInterval) } catch { return }
        guard let self else { return }
        await self.flushAll()
      }
    }
  }

  private func stopRetryingIfEmpty() {
    guard queues.isEmpty && pendingWrites.isEmpty else { return }
    retry?.cancel()
    retry = nil
  }
}

@MainActor
enum InboxPointer {
  static func attaching(_ silent: [CoordinationStore.HeldMessage], to task: String) -> String {
    silent.isEmpty ? task : task + " " + line(silent.map(\.id))
  }

  static func line(_ ids: [String]) -> String {
    "[Prowl] Run " + ids.map { "prowl inbox read \($0)" }.joined(separator: " and ")
  }

  static func message(_ item: InboxItem, recipient: String, target: String) -> CoordinationStore.HeldMessage {
    .init(
      id: item.id, sender: item.sender, target: target, text: line([item.id]), recipient: recipient,
      hasNudge: [.question, .submission, .reminder, .missionPaused].contains(item.kind),
      countsAsWake: item.kind != .missionPaused)
  }
}
