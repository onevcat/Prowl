import AppKit
import ComposableArchitecture
import Foundation
import ProwlCLIShared

@Reducer
struct WorkflowStepHistoryFeature {
  @ObservableState
  struct State: Equatable {
    var context = WorkflowHistoryContext()
    var selectedScope = WorkflowHistoryScope.pane
    var entries: [WorkflowHistoryIndex] = []
    var directories: [UUID: URL] = [:]
    var liveRuns: [UUID: WorkflowRun] = [:]
    var selectedID: UUID?
    var detail: WorkflowRunRecord?
    var removedIDs: Set<UUID> = []
    var limit = 10
    /// Set when this app has no store: the list has only its own runs, and none can be deleted.
    var storeLimit: WorkflowRunIndexClient.Limit?
    var error: String?
    var openRequest = 0
    var isPresented = false

    var filteredEntries: [WorkflowHistoryIndex] {
      entries.filter { entry in
        switch selectedScope {
        case .pane: entry.matches(paneID: context.paneID, session: context.session)
        case .worktree: entry.worktreeID == context.worktreeID
        case .all: true
        }
      }.sorted {
        let leftActive = ["running", "needs_attention"].contains($0.state)
        let rightActive = ["running", "needs_attention"].contains($1.state)
        if leftActive != rightActive { return leftActive }
        if $0.startedAt != $1.startedAt { return $0.startedAt > $1.startedAt }
        return $0.id.uuidString > $1.id.uuidString
      }
    }
    var visibleEntries: [WorkflowHistoryIndex] { Array(filteredEntries.prefix(limit)) }
    var hasMore: Bool { filteredEntries.count > limit }
    var selectedDirectory: URL? { selectedID.flatMap { directories[$0] } }
    var selectedLiveRun: WorkflowRun? {
      selectedID.flatMap { liveRuns[$0] }.flatMap { $0.status.isTerminal ? nil : $0 }
    }
  }

  enum Action: Equatable {
    case openRequested
    case context(WorkflowHistoryContext)
    case liveRuns([WorkflowRun])
    case refresh
    case failed(String)
    case setScope(WorkflowHistoryScope)
    case loadMore
    case select(UUID)
    case detailLoaded(UUID, WorkflowRunRecord)
    case setPresented(Bool)
    case output(WorkflowHistoryOutputIntent)
    /// Delete Run in the detail's More menu, after the user confirmed.
    case deleteRun(UUID)
    case runDeleted(UUID)
  }

  @Dependency(WorkflowHistoryStorageKey.self) var storage
  @Dependency(WorkflowHistoryOperations.self) var operations
  @Dependency(WorkflowRunIndexClient.self) var runIndex
  nonisolated private enum CancelID: Hashable, Sendable { case detail }

  var body: some Reducer<State, Action> {
    Reduce<State, Action> { state, action in
      switch action {
      case .openRequested:
        state.openRequest += 1
        return .none
      case .context(let context):
        state.context = context
        if !state.isPresented { state.selectedScope = context.paneID == nil ? .worktree : .pane }
        return .none
      case .liveRuns(let runs):
        state.liveRuns = Dictionary(
          runs.filter { !state.removedIDs.contains($0.id) }.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        for run in runs where !state.removedIDs.contains(run.id) {
          let index = WorkflowHistoryIndex(run: run)
          state.entries.removeAll { $0.id == run.id }
          state.entries.append(index)
          state.directories[run.id] = run.runDirectory
          if state.selectedID == run.id { state.detail = WorkflowRunRecord(run: run) }
        }
        return .none
      case .refresh:
        state.storeLimit = runIndex.limit()
        let rows: [WorkflowHistoryIndex]
        do { rows = try runIndex.all() } catch {
          state.error = String(describing: error)
          return .none
        }
        let storedIDs = Set(rows.map(\.id))
        // A finished run without a row was deleted, here or by the automatic cleanup.
        let removed = state.liveRuns.values.filter { $0.status.isTerminal && !storedIDs.contains($0.id) }.map(\.id)
        state.removedIDs.formUnion(removed)
        for id in removed { state.liveRuns.removeValue(forKey: id) }
        state.entries =
          rows.filter { state.liveRuns[$0.id] == nil } + state.liveRuns.values.map { WorkflowHistoryIndex(run: $0) }
        state.directories = Dictionary(
          rows.map { ($0.id, storage.baseURL.appending(path: $0.directory)) }, uniquingKeysWith: { _, last in last }
        ).merging(state.liveRuns.mapValues(\.runDirectory)) { _, live in live }
        if let id = state.selectedID, !storedIDs.contains(id), state.liveRuns[id] == nil {
          state.detail = nil
          state.error = String(localized: "This run is no longer available.")
        }
        return selectDefault(&state)
      case .failed(let message):
        state.error = message
        return .none
      case .setScope(let scope):
        state.selectedScope = scope
        state.limit = 10
        return .none
      case .loadMore:
        state.limit += 10
        return .none
      case .select(let id):
        state.selectedID = id
        state.error = nil
        if let run = state.liveRuns[id] {
          state.detail = WorkflowRunRecord(run: run)
          return .cancel(id: CancelID.detail)
        }
        state.detail = nil
        guard let row = state.entries.first(where: { $0.id == id }) else { return .none }
        return .run { [storage] send in
          do {
            let record = try await Task.detached(priority: .utility) {
              try WorkflowRunStore.readRecord(row, storage: storage, limit: 64 * 1024 * 1024)
            }.value
            await send(.detailLoaded(id, record))
          } catch {
            await send(.failed(String(localized: "Run details are unavailable: \(String(describing: error))")))
          }
        }.cancellable(id: CancelID.detail, cancelInFlight: true)
      case .detailLoaded(let id, let detail):
        if state.selectedID == id, state.liveRuns[id] == nil { state.detail = detail }
        return .none
      case .setPresented(let presented):
        state.isPresented = presented
        if presented { return selectDefault(&state) }
        state.selectedID = nil
        state.detail = nil
        return .cancel(id: CancelID.detail)
      case .output(let intent):
        return .run { [storage, operations] send in
          do { try await WorkflowHistoryOutput.open(intent, storage: storage, operations: operations) } catch {
            await send(
              .failed(String(localized: "Could not complete the output action: \(String(describing: error))")))
          }
        }
      case .deleteRun(let id):
        guard state.storeLimit == nil, let directory = state.directories[id],
          state.liveRuns[id]?.status.isTerminal != false
        else {
          return .none
        }
        state.error = nil
        return .run { [operations] send in
          do {
            try await operations.delete(directory)
            await send(.runDeleted(id))
          } catch {
            await send(.failed(String(localized: "Could not delete the run: \(String(describing: error))")))
          }
        }
      case .runDeleted(let id):
        state.entries.removeAll { $0.id == id }
        state.directories.removeValue(forKey: id)
        state.liveRuns.removeValue(forKey: id)
        state.removedIDs.insert(id)
        if state.selectedID == id {
          state.selectedID = nil
          state.detail = nil
        }
        return .merge(.cancel(id: CancelID.detail), selectDefault(&state))
      }
    }
  }

  private func selectDefault(_ state: inout State) -> Effect<Action> {
    guard state.isPresented, state.selectedID == nil else { return .none }
    let entries = state.filteredEntries
    guard let selected = entries.first(where: { $0.state == "needs_attention" }) ?? entries.first else { return .none }
    return .send(.select(selected.id))
  }
}
