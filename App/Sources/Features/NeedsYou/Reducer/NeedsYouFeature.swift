import ComposableArchitecture
import Foundation

/// The items that only the person can settle, in the bell popover (docs-ai 103.032).
@Reducer
struct NeedsYouFeature {
  @ObservableState
  struct State: Equatable {
    var items: [NeedsYouItem] = []
    /// By the version of the item. A draft stays when the popover closes.
    var drafts: [String: String] = [:]
    var sending: Set<String> = []
    var failures: [String: NeedsYouFailure] = [:]

    func canSend(_ answer: NeedsYouAnswer, to item: NeedsYouItem) -> Bool {
      !sending.contains(item.version)
        && NeedsYouDecision(answer, to: item, text: drafts[item.version, default: ""]) != nil
    }
  }

  enum Action: Equatable {
    case itemsChanged([NeedsYouItem])
    case draftChanged(version: String, String)
    case answerTapped(NeedsYouAnswer, version: String)
    case answerFinished(version: String, NeedsYouFailure?)
    case openPaneTapped(version: String)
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
        state.items = items
        let versions = Set(items.map(\.version))
        state.drafts = state.drafts.filter { versions.contains($0.key) }
        state.failures = state.failures.filter { versions.contains($0.key) }
        return .none

      case .draftChanged(let version, let text):
        state.drafts[version] = text.isEmpty ? nil : text
        return .none

      case .answerTapped(let answer, let version):
        guard let item = state.items.first(where: { $0.version == version }), state.canSend(answer, to: item),
          let decision = NeedsYouDecision(answer, to: item, text: state.drafts[version, default: ""])
        else { return .none }
        state.sending.insert(version)
        state.failures[version] = nil
        return .run { send in
          await send(.answerFinished(version: version, await terminalClient.answerNeedsYou(decision)))
        }

      case .answerFinished(let version, let failure):
        state.sending.remove(version)
        guard state.items.contains(where: { $0.version == version }) else { return .none }
        if let failure {
          state.failures[version] = failure
        } else {
          // The next list from the store has no such item. Until then nobody can answer it again.
          state.items.removeAll { $0.version == version }
          state.drafts[version] = nil
        }
        return .none

      case .openPaneTapped(let version):
        guard let agentID = state.items.first(where: { $0.version == version })?.agentID else { return .none }
        return .run { send in
          guard let pane = await terminalClient.agentPane(agentID) else { return }
          await send(.delegate(.openPane(pane)))
        }

      case .delegate:
        return .none
      }
    }
  }
}
