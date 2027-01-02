import ComposableArchitecture
import Foundation

/// The items that only the person can settle, in the bell popover (docs-ai 103.032).
@Reducer
struct NeedsYouFeature {
  @ObservableState
  struct State: Equatable {
    /// Also has an item that ended while the person wrote or sent an answer, until the person knows that.
    var items: [NeedsYouItem] = []
    /// The items that the store does not have.
    var ended: Set<String> = []
    /// By the version of the item. A draft stays when the popover closes.
    var drafts: [String: String] = [:]
    var sending: Set<String> = []
    var failures: [String: NeedsYouFailure] = [:]
    /// "Cancel Task" was clicked and needs a second step, because nobody can undo it.
    var confirming: Set<String> = []
    /// The versions that took over the draft or the refused answer of an older version.
    var renewed: Set<String> = []
    /// The items with an open text field in a row of the Missions page (docs-ai 103.045). In the popover each field
    /// is open.
    var writing: Set<String> = []
    /// The answers on their way from such a row. Only there a refusal opens the field, because it takes the focus.
    var answeredInRow: Set<String> = []
    /// The item that the popover must show. It stays until a popover has it.
    var shown: String?
    /// "Open Pane" found a pane this many times. The popover closes at each one.
    var openedPaneCount = 0
    /// The rows of the section for old results. A row does not change its section while the person uses it.
    var oldVersions: Set<String> = []

    var current: [NeedsYouItem] { items.filter { !oldVersions.contains($0.version) } }
    var old: [NeedsYouItem] { items.filter { oldVersions.contains($0.version) } }
    /// The Missions with an item that is not in the section for old results.
    var currentMissionIDs: Set<String> { Set(current.filter { !isLost($0) }.compactMap(\.missionID)) }
    /// The bell has its color only then.
    var callsPerson: Bool { items.contains { !$0.isQuiet } }

    /// The answer went to nobody, and no answer is possible.
    func isLost(_ item: NeedsYouItem) -> Bool {
      ended.contains(item.version) && !sending.contains(item.version)
    }

    func canSend(_ answer: NeedsYouAnswer, to item: NeedsYouItem) -> Bool {
      !sending.contains(item.version) && !ended.contains(item.version)
        && NeedsYouDecision(answer, to: item, text: drafts[item.version, default: ""]) != nil
    }

    fileprivate mutating func remove(_ version: String) {
      items.removeAll { $0.version == version }
      ended.remove(version)
      drafts[version] = nil
      failures[version] = nil
      confirming.remove(version)
      renewed.remove(version)
      writing.remove(version)
      answeredInRow.remove(version)
      if shown == version { shown = nil }
      oldVersions.remove(version)
    }

    private func isInUse(_ version: String) -> Bool {
      drafts[version] != nil || failures[version] != nil || sending.contains(version) || confirming.contains(version)
        || writing.contains(version)
    }

    fileprivate mutating func sortOutOldResults() {
      oldVersions = Set(
        items.filter { item in
          item.isQuiet && !isLost(item) && (oldVersions.contains(item.version) || !isInUse(item.version))
        }.map(\.version))
    }

    /// One item has one row, so its new version takes the draft of the old one. The person must send it again.
    fileprivate mutating func renew(_ item: NeedsYouItem) {
      let old = items.filter { $0.id == item.id && $0.version != item.version && !sending.contains($0.version) }
      for version in old.map(\.version) {
        let draft = drafts[version]
        if draft != nil || failures[version] == .changed { renewed.insert(item.version) }
        if writing.contains(version) { writing.insert(item.version) }
        remove(version)
        if let draft, drafts[item.version] == nil { drafts[item.version] = draft }
      }
    }
  }

  enum Action: Equatable {
    case itemsChanged([NeedsYouItem])
    case draftChanged(version: String, String)
    case answerTapped(NeedsYouAnswer, version: String)
    case rowAnswerTapped(NeedsYouAnswer, version: String)
    case cancelConfirmed(version: String)
    case cancelKept(version: String)
    case answerFinished(version: String, NeedsYouFailure?)
    case openPaneTapped(version: String)
    case dismissTapped(version: String)
    case writingStarted(version: String)
    case writingEnded(version: String)
    case showTapped(version: String)
    /// The popover has the item, or no popover can come.
    case showEnded
    case popoverClosed
    case delegate(Delegate)
  }

  @CasePathable
  enum Delegate: Equatable {
    case openPane(AgentPane)
  }

  @Dependency(TerminalClient.self) private var terminalClient

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .itemsChanged(let items):
        for item in items { state.renew(item) }
        let open = Set(items.map(\.version))
        // The end of an item and the answer about it come in any order.
        let kept = state.items.filter { item in
          let version = item.version
          return !open.contains(version)
            && (state.ended.contains(version) || state.sending.contains(version)
              || state.failures[version] == .changed || state.drafts[version] != nil)
        }
        state.items = (kept + items).sorted { $0.time < $1.time }
        state.ended = Set(kept.map(\.version))
        let versions = open.union(state.ended)
        state.drafts = state.drafts.filter { versions.contains($0.key) }
        state.failures = state.failures.filter { versions.contains($0.key) }
        state.confirming.formIntersection(open)
        state.renewed.formIntersection(versions)
        state.writing.formIntersection(versions)
        if state.shown.map(open.contains) == false { state.shown = nil }
        state.sortOutOldResults()
        return .none

      case .draftChanged(let version, let text):
        state.drafts[version] = text.isEmpty ? nil : text
        return .none

      case .rowAnswerTapped(let answer, let version):
        guard let item = state.items.first(where: { $0.version == version }), state.canSend(answer, to: item)
        else { return .none }
        // "Cancel Task" sends nothing before its second step.
        if answer != .cancel { state.answeredInRow.insert(version) }
        return .send(.answerTapped(answer, version: version))

      case .answerTapped(.cancel, let version):
        guard let item = state.items.first(where: { $0.version == version }), state.canSend(.cancel, to: item)
        else { return .none }
        state.confirming.insert(version)
        return .none

      case .answerTapped(let answer, let version):
        return send(answer, version: version, state: &state)

      case .cancelConfirmed(let version):
        guard state.confirming.remove(version) != nil else { return .none }
        return send(.cancel, version: version, state: &state)

      case .cancelKept(let version):
        state.confirming.remove(version)
        return .none

      case .answerFinished(let version, let failure):
        state.sending.remove(version)
        let isFromRow = state.answeredInRow.remove(version) != nil
        guard state.items.contains(where: { $0.version == version }) else { return .none }
        if let failure {
          state.failures[version] = failure
          if isFromRow, case .gateReason = failure { state.writing.insert(version) }
          // The new version came while the answer was on its way.
          if let item = state.items.first(where: { $0.version == version }), state.ended.contains(version),
            let new = state.items.first(where: { $0.id == item.id && !state.ended.contains($0.version) })
          {
            state.renew(new)
          }
        } else {
          // The next list from the store has no such item. Until then nobody can answer it again.
          state.remove(version)
        }
        return .none

      case .dismissTapped(let version):
        guard state.ended.contains(version), !state.sending.contains(version) else { return .none }
        state.remove(version)
        return .none

      case .writingStarted(let version):
        guard state.items.contains(where: { $0.version == version && $0.takesText }) else { return .none }
        state.writing.insert(version)
        return .none

      case .writingEnded(let version):
        state.writing.remove(version)
        return .none

      case .showTapped(let version):
        guard state.items.contains(where: { $0.version == version }) else { return .none }
        state.shown = version
        return .none

      case .showEnded:
        state.shown = nil
        return .none

      case .popoverClosed:
        state.confirming = []
        state.sortOutOldResults()
        return .none

      case .openPaneTapped(let version):
        guard let item = state.items.first(where: { $0.version == version }) else { return .none }
        return .run { send in
          guard let pane = await terminalClient.pane(of: item) else { return }
          await send(.delegate(.openPane(pane)))
        }

      case .delegate(.openPane):
        state.openedPaneCount += 1
        return .none
      }
    }
  }

  private func send(_ answer: NeedsYouAnswer, version: String, state: inout State) -> Effect<Action> {
    guard let item = state.items.first(where: { $0.version == version }), state.canSend(answer, to: item),
      let decision = NeedsYouDecision(answer, to: item, text: state.drafts[version, default: ""])
    else { return .none }
    state.sending.insert(version)
    state.failures[version] = nil
    return .run { send in
      await send(.answerFinished(version: version, await terminalClient.answerNeedsYou(decision)))
    }
  }
}
