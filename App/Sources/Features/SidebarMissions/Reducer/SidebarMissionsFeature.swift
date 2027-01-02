import ComposableArchitecture
import Foundation

/// The two pages of the sidebar.
nonisolated enum SidebarPage: String, CaseIterable, Sendable {
  case repositories
  case missions
}

/// The row that the page must show. A second click on the same mark scrolls again.
nonisolated struct MissionReveal: Equatable, Sendable {
  let count: Int
  let missionID: MissionRow.ID
}

/// The Missions page of the sidebar, and the marks of the worktrees (docs-ai 103.045).
@Reducer
struct SidebarMissionsFeature {
  @ObservableState
  struct State: Equatable {
    private(set) var rows: [MissionRow]
    private(set) var coordinators: [MissionCoordinator]
    /// False while the switch of Missions is off. Then the sidebar has no sign of them. It is apart from the rows,
    /// because the list of repositories reads it and must not draw itself again for each change of a Mission.
    private(set) var isOn: Bool
    /// The setting of the person.
    var showsMissions: Bool
    /// The rows in the order of the screen.
    private(set) var page: MissionPage
    private(set) var marks: [Worktree.ID: MissionWorktreeMark]
    /// The Missions that Needs You does not have in its section for old results. It does not move an item while the
    /// person uses it, so the row must stay too.
    private(set) var currentIDs: Set<MissionRow.ID> = []
    /// The pointer moves above the list, so no row changes its place.
    var isOrderHeld = false
    /// The row whose text field has the focus. It must not move, and the hotkeys of the sidebar are off.
    private(set) var writingID: MissionRow.ID?

    @Shared(.appStorage("sidebarPage")) var selectedPage: SidebarPage = .repositories
    var expandedIDs: Set<MissionRow.ID> = []
    /// The coordinators whose Missions are hidden.
    var closedCoordinatorIDs: Set<MissionCoordinator.ID> = []
    var reveal: MissionReveal?
    /// The row to which a mark led, for a moment.
    var highlightedID: MissionRow.ID?
    /// The Missions whose lead starts because of a click.
    var recovering: Set<MissionRow.ID> = []
    /// Why the last click did not bring the lead back.
    var failures: [MissionRow.ID: String] = [:]
    /// The coordinators whose failure is about Resume. It is over when the agent runs again.
    var resumeFailures: Set<MissionCoordinator.ID> = []
    /// The planned closes that the last click did not postpone, by the ID of their timer. A row can lose its notice for
    /// a moment, and then the same plan comes back.
    var keepOpenFailures: [MissionRow.ID: UUID] = [:]
    var closed = ClosedMissionList()
    /// The Missions that a click in Recently Closed opens, until they have a row.
    var arriving: Set<MissionRow.ID> = []
    /// Why such a Mission has no lead, or who did not come back.
    var reopenNotes: [MissionRow.ID: String] = [:]
    @Presents var closedLog: ClosedMissionLogFeature.State?
    @Presents var adoption: MissionAdoptionFeature.State?
    @Presents var newMission: NewMissionFeature.State?
    /// The text of a form that closed without a start.
    var newMissionDraft = ""
    /// The same for Edit and Retry, by the row.
    var retryDrafts: [MissionCoordinator.ID: String] = [:]
    /// Counts the starts, so that only the last one can change what the person sees.
    var newMissionStart = 0
    @Presents var removal: AlertState<RemovalAlert>?

    init(rows: [MissionRow]? = nil, coordinators: [MissionCoordinator] = [], showsMissions: Bool = true) {
      (self.rows, self.coordinators, self.showsMissions) = (rows ?? [], coordinators, showsMissions)
      isOn = rows != nil
      page = .init(missions: rows ?? [], coordinators: coordinators)
      marks = MissionWorktreeMark.marks(for: rows ?? [])
    }

    var isVisible: Bool { isOn && showsMissions }
    var isWriting: Bool { writingID != nil }

    func failure(of row: MissionRow) -> String? {
      var messages = [failures[row.id], reopenNotes[row.id]].compactMap(\.self)
      if let timerID = row.closeNotice?.timerID, keepOpenFailures[row.id] == timerID {
        messages.append(
          String(
            localized: "Prowl could not save the new time, so it can still close this Mission as planned. Try again."))
      }
      return messages.isEmpty ? nil : messages.joined(separator: " ")
    }

    func mark(in worktreeID: Worktree.ID) -> MissionWorktreeMark? {
      isVisible ? marks[PathPolicy.trimmingTrailingSlashes(worktreeID)] : nil
    }

    mutating func select(_ page: SidebarPage) {
      guard isVisible, selectedPage != page else { return }
      $selectedPage.withLock { $0 = page }
    }

    mutating func update(_ rows: [MissionRow], coordinators: [MissionCoordinator]) {
      (self.rows, self.coordinators) = (rows, coordinators)
      if !isOn { isOn = true }
      markWorktrees()
      if let writingID, !rows.contains(where: { $0.id == writingID }) { self.writingID = nil }
      sort()
    }

    mutating func setCurrentIDs(_ ids: Set<MissionRow.ID>) {
      guard currentIDs != ids else { return }
      currentIDs = ids
      guard rows.contains(where: \.isQuiet) else { return }
      markWorktrees()
      sort()
    }

    private var shownRows: [MissionRow] {
      rows.map { row in
        var row = row
        if currentIDs.contains(row.id) { row.isQuiet = false }
        return row
      }
    }

    private mutating func markWorktrees() {
      let marks = MissionWorktreeMark.marks(for: shownRows)
      if marks != self.marks { self.marks = marks }
    }

    mutating func sort() {
      let new = MissionPage(missions: shownRows, coordinators: coordinators)
      page = isOrderHeld || isWriting ? new.keepingOrder(of: page) : new
    }

    mutating func setWriting(_ isWriting: Bool, in id: MissionRow.ID) {
      if isWriting {
        guard rows.contains(where: { $0.id == id }) else { return }
        writingID = id
      } else if writingID == id {
        writingID = nil
        sort()
      }
    }
  }

  enum Action: Equatable {
    case rowsChanged([MissionRow], coordinators: [MissionCoordinator] = [])
    case pageSelected(SidebarPage)
    case rowTapped(MissionRow.ID)
    case chevronTapped(MissionRow.ID)
    case markTapped(Worktree.ID)
    case highlightEnded
    case orderHeld(Bool)
    case writingChanged(MissionRow.ID, Bool)
    case agentTapped(AgentPane)
    case recoveryTapped(MissionRow.ID, MissionRecovery)
    case recoveryFinished(MissionRow.ID, failure: String?)
    /// With the notice that the person saw.
    case keepOpenTapped(MissionRow.ID, MissionCloseNotice)
    case keepOpenFinished(MissionRow.ID, timerID: UUID, MissionKeepOpenResult)
    case closed(ClosedAction)
    case closedLog(PresentationAction<ClosedMissionLogFeature.Action>)
    case newParentTapped(MissionRow.ID)
    case adoptionOffered(MissionAdoptionOffer)
    case adoption(PresentationAction<MissionAdoptionFeature.Action>)
    case newMissionTapped
    case newMissionOffered([NewMissionRepository], NewMissionWorktree?, retrying: MissionCoordinator.ID?)
    case retryOffered(MissionCoordinator.ID, NewMissionRequest, [NewMissionRepository])
    case newMission(PresentationAction<NewMissionFeature.Action>)
    case newMissionSaved(NewMissionRequest, retrying: MissionCoordinator.ID?, start: Int)
    case newMissionStarted(NewMissionLead, AgentPane?)
    case coordinatorActTapped(MissionCoordinator.ID, MissionCoordinatorAction)
    case coordinatorActFinished(MissionCoordinator.ID, failure: String?, isResume: Bool = false)
    case removal(PresentationAction<RemovalAlert>)
    case delegate(Delegate)
  }

  @CasePathable
  enum Delegate: Equatable {
    case openPane(AgentPane)
    /// The form needs the repositories, which this feature does not have.
    case newMissionRequested(retrying: MissionCoordinator.ID?)
    case newMissionSaved(start: Int)
    case newMissionOpened(AgentPane, start: Int)
    case openProfileSettings
  }

  private nonisolated enum CancelID { case highlight }

  @Dependency(TerminalClient.self) var terminalClient
  @Dependency(\.continuousClock) var clock

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .rowsChanged(let rows, let coordinators):
        let old = state.rows
        state.update(rows, coordinators: coordinators)
        state.expandedIDs.formIntersection(rows.map(\.id))
        state.closedCoordinatorIDs.formIntersection(coordinators.map(\.id))
        state.retryDrafts = state.retryDrafts.filter { id, _ in coordinators.contains { $0.id == id } }
        // The next loss of the lead has nothing to do with this failure.
        state.failures = state.failures.filter { [resumes = state.resumeFailures] id, _ in
          rows.contains { $0.id == id && !$0.recoveries.isEmpty }
            || coordinators.contains { $0.id == id && !$0.actions.isEmpty && ($0.isGone || !resumes.contains(id)) }
        }
        state.resumeFailures.formIntersection(state.failures.keys)
        state.keepOpenFailures = state.keepOpenFailures.filter { id, timerID in
          rows.contains { $0.id == id && ($0.closeNotice?.timerID ?? timerID) == timerID }
        }
        state.dropReopenNotes(from: old)
        return followClosed(&state, from: Set(old.map(\.id)))

      case .pageSelected(let page):
        state.select(page)
        return .none

      case .rowTapped(let id):
        return open(id, state: &state)

      case .chevronTapped(let id):
        if state.coordinators.contains(where: { $0.id == id }) {
          if state.closedCoordinatorIDs.remove(id) == nil { state.closedCoordinatorIDs.insert(id) }
          return .none
        }
        guard let row = state.rows.first(where: { $0.id == id }) else { return .none }
        guard state.expandedIDs.remove(id) == nil else {
          state.reopenNotes[id] = nil
          return .none
        }
        state.expandedIDs.insert(id)
        return markSeen(row)

      case .markTapped(let worktreeID):
        guard let id = state.mark(in: worktreeID)?.missionID else { return .none }
        state.select(.missions)
        return reveal(id, state: &state)

      case .highlightEnded:
        state.highlightedID = nil
        return .none

      case .orderHeld(let isHeld):
        guard state.isOrderHeld != isHeld else { return .none }
        state.isOrderHeld = isHeld
        guard !isHeld else { return .none }
        state.sort()
        return readOldClosed(&state)

      case .writingChanged(let id, let isWriting):
        state.setWriting(isWriting, in: id)
        return .none

      case .agentTapped(let pane):
        return .send(.delegate(.openPane(pane)))

      case .recoveryTapped(let id, let recovery):
        guard state.rows.first(where: { $0.id == id })?.recoveries.contains(recovery) == true,
          state.recovering.insert(id).inserted
        else { return .none }
        state.failures[id] = nil
        state.reopenNotes[id] = nil
        return .run { send in
          await send(.recoveryFinished(id, failure: await terminalClient.recoverMission(id, recovery)))
        }

      case .recoveryFinished(let id, let failure):
        state.recovering.remove(id)
        guard state.rows.contains(where: { $0.id == id }) else { return .none }
        state.failures[id] = failure
        return .none

      case .keepOpenTapped(let id, let notice):
        state.keepOpenFailures[id] = nil
        return .run { send in
          let result = await terminalClient.keepMissionOpen(id, notice)
          await send(.keepOpenFinished(id, timerID: notice.timerID, result))
        }

      case .keepOpenFinished(let id, let timerID, let result):
        guard result == .retry, state.rows.contains(where: { $0.id == id }) else { return .none }
        state.keepOpenFailures[id] = timerID
        return .none

      case .closed(let action):
        return reduceClosed(&state, action)

      case .newParentTapped(let id):
        guard state.rows.first(where: { $0.id == id })?.isParentGone == true else { return .none }
        return .run { send in
          guard let offer = await terminalClient.missionAdoption(id) else { return }
          await send(.adoptionOffered(offer))
        }

      case .adoptionOffered(let offer):
        state.adoption = .init(offer: offer)
        return .none

      case .adoption, .closedLog, .delegate:
        return .none

      case .newMissionTapped, .newMissionOffered, .retryOffered, .newMission, .newMissionSaved,
        .newMissionStarted:
        return reduceNewMission(&state, action)

      case .coordinatorActTapped, .coordinatorActFinished, .removal:
        return reduceCoordinatorActs(&state, action)
      }
    }
    .ifLet(\.$closedLog, action: \.closedLog) { ClosedMissionLogFeature() }
    .ifLet(\.$adoption, action: \.adoption) { MissionAdoptionFeature() }
    .ifLet(\.$newMission, action: \.newMission) { NewMissionFeature() }
    .ifLet(\.$removal, action: \.removal)
  }

  /// Scrolls to the row and marks it for a moment.
  func reveal(_ id: MissionRow.ID, state: inout State) -> Effect<Action> {
    if let group = state.page.groups.first(where: { $0.children.contains { $0.id == id } }) {
      state.closedCoordinatorIDs.remove(group.id)
    }
    state.reveal = .init(count: (state.reveal?.count ?? 0) + 1, missionID: id)
    state.highlightedID = id
    return .run { send in
      try await clock.sleep(for: .milliseconds(1_500))
      await send(.highlightEnded)
    }
    .cancellable(id: CancelID.highlight, cancelInFlight: true)
  }

  /// Shows the pane that the row tells the person to look at, else the one of the lead. With no lead, the row itself
  /// has what the person can do.
  private func open(_ id: MissionRow.ID, state: inout State) -> Effect<Action> {
    if let coordinator = state.coordinators.first(where: { $0.id == id }) {
      if let pane = coordinator.pane { return .send(.delegate(.openPane(pane))) }
      state.closedCoordinatorIDs.remove(id)
      return .none
    }
    guard let row = state.rows.first(where: { $0.id == id }) else { return .none }
    if let pane = row.reasonPane ?? (row.recoveries.isEmpty ? row.leadPane : nil) {
      return .merge(markSeen(row), .send(.delegate(.openPane(pane))))
    }
    state.expandedIDs.insert(id)
    return markSeen(row)
  }

  private func markSeen(_ row: MissionRow) -> Effect<Action> {
    guard row.summary.isSeen == false else { return .none }
    return .run { _ in await terminalClient.markMissionSeen(row.id) }
  }
}
