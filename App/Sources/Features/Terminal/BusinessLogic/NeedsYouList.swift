import Foundation
import ProwlCLIShared

private let needsYouLogger = ProwlLogger("NeedsYou")

/// Reads the items of the person again after each commit of the store, and sends the answers of the app.
@MainActor
final class NeedsYouList {
  private let store: CoordinationStore?
  private(set) var items: [NeedsYouItem] = []
  /// The items that need no reminder. Nil until the first read: the items of the last launch are not new.
  private var known: Set<String>?
  private var isScheduled = false
  private let clock: any Clock<Duration>
  private var reminderWake: Task<Void, Never>?
  let reminders = ResultReminderClock()
  private static let retry: TimeInterval = 60

  /// All items, and the ones that the person did not get yet.
  var changed: (_ items: [NeedsYouItem], _ new: [NeedsYouItem]) -> Void = { _, _ in }
  /// Decides about a task as the person does, in the handler of `prowl task`.
  var decide: (TaskInput, NeedsYouDecision.Subject) async -> NeedsYouFailure? = { _, _ in .other }

  /// Brings the lead of a Mission back. Returns nil then, or why it is not back.
  var recover: (_ mission: String, MissionRecovery) async -> String? = { _, _ in NeedsYouFailure.other.message }

  init(store: CoordinationStore?, clock: any Clock<Duration> = ContinuousClock()) {
    self.store = store
    self.clock = clock
  }

  deinit { reminderWake?.cancel() }

  /// Without the switch of Missions this never runs, and the app shows no item.
  func start() {
    store?.database.didCommit.append { [weak self] in self?.schedule() }
    refresh()
  }

  /// One command can commit more than one time, and a commit can be inside of a longer change.
  private func schedule() {
    guard !isScheduled else { return }
    isScheduled = true
    Task { [weak self] in
      self?.isScheduled = false
      self?.refresh()
    }
  }

  func refresh() {
    guard let store else { return }
    let current: [NeedsYouItem]
    var new: [NeedsYouItem] = []
    do {
      current = try store.needsYou()
      if let known {
        // An item of a paused Mission stays unknown, so the read after the pause gives its reminder.
        new = try current.filter { try !known.contains($0.version) && !store.holdsReminder(of: $0) }
      } else {
        // A reopen shows an old pause again, and the person already knows it.
        known = try Set((current + store.pausesForThePerson(isClosed: true)).map(\.version))
      }
    } catch {
      needsYouLogger.warning("Could not read the items for the person.", error: error)
      // A pause can be among the items that nobody read, so the time since the last read does not count.
      reminders.stop()
      wake(after: Self.retry)
      return
    }
    known?.formUnion(new.map(\.version))
    countReminders(of: current, in: store)
    guard current != items || !new.isEmpty else { return }
    items = current
    changed(current, new)
  }

  private func countReminders(of items: [NeedsYouItem], in store: CoordinationStore) {
    do {
      try wake(after: reminders.update(items, isHeld: store.holdsReminder, in: store))
    } catch {
      needsYouLogger.warning("Could not count the time of a reminder.", error: error)
      wake(after: Self.retry)
    }
  }

  private func wake(after wait: TimeInterval?) {
    reminderWake?.cancel()
    guard let wait else { return }
    reminderWake = Task { [weak self, clock] in
      guard (try? await clock.sleep(for: .seconds(wait))) != nil, !Task.isCancelled else { return }
      self?.refresh()
    }
  }

  func saveReminders() {
    guard let store else { return }
    do {
      try reminders.save(in: store)
    } catch {
      needsYouLogger.warning("Could not save the time of the reminders.", error: error)
    }
  }

  func answer(_ decision: NeedsYouDecision) async -> NeedsYouFailure? {
    switch decision {
    case .text(let question, let text):
      guard let store else { return .other }
      guard MessageInput(question: .reply(id: question), text: text).validationErrorMessage == nil else {
        return .invalidText
      }
      do {
        let person = TaskParty.person.stored
        // The store sends a late reply as a message. But an approval of a question that ended is not for an agent.
        guard try store.question(id: question).state == .open else { return .changed }
        _ = try CoordinationStore.$actor.withValue(person) {
          try store.replyToQuestion(id: question, by: CoordinationStore.personID, sender: person, text: text)
        }
        return nil
      } catch {
        return NeedsYouFailure(error)
      }
    case .task(let action, let task, let attempt, let subject, let reason):
      return await decide(
        TaskInput(
          action: action, id: task.id, assignment: task.assignment, submission: task.submission, reason: reason,
          attempt: attempt),
        subject)
    case .continueMission(let mission, let pause):
      guard let store else { return .other }
      do {
        // A late click must not end a different pause.
        guard try store.pausesForThePerson().contains(where: { $0.id == pause }) else { return .changed }
        try store.setPaused(false, missionID: mission)
        return nil
      } catch {
        return NeedsYouFailure(error)
      }
    case .recover(let mission, let event, let recovery):
      guard let store else { return .other }
      do {
        // A late click must not replace a lead that came back, also when it is gone again.
        let lost = try store.lostLeadsForThePerson().first { $0.id == mission }
        guard case .leadGone(event, let recoveries)? = lost?.kind, recoveries.contains(recovery) else {
          return .changed
        }
      } catch {
        return NeedsYouFailure(error)
      }
      return await recover(mission, recovery).map(NeedsYouFailure.recovery)
    }
  }
}
