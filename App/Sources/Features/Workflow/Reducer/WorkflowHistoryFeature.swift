import AppKit
import ComposableArchitecture
import Foundation
import ProwlCLIShared
import UniformTypeIdentifiers

/// This app has no store, so it does not know which runs the history holds (docs-ai 103.016).
struct WorkflowHistoryUnavailable: Error, CustomStringConvertible {
  let limit: WorkflowRunIndexClient.Limit
  var description: String { limit.message }
}

struct WorkflowHistoryOperations: DependencyKey, Sendable {
  var preview: @MainActor @Sendable () async throws -> WorkflowHistoryPreview
  /// Removes one finished run on explicit request (Workflow History › Delete Run).
  var delete: @MainActor @Sendable (URL) async throws -> Void
  /// Removes every finished run that is not in use (Settings › Clear History).
  var clear: @MainActor @Sendable () async throws -> WorkflowHistoryCleanup
  /// Automatic retention, at launch and after each run. Does nothing in an app without the store.
  var maintain: @MainActor @Sendable () async throws -> Void
  var export: @MainActor @Sendable (URL) async throws -> URL?

  static var liveValue: Self {
    Self(
      preview: { try await withHistory { try $0.preview(now: $1) } },
      delete: { directory in
        try await withHistory { try $0.delete(directory, now: $1) }
        guard let id = UUID(uuidString: directory.lastPathComponent) else { return }
        @Dependency(WorkflowRunIndexClient.self) var index
        try index.delete([id])
      },
      clear: {
        let result = try await withHistory { try $0.clear(now: $1) }
        @Dependency(WorkflowRunIndexClient.self) var index
        try index.delete(result.removed + result.missing)
        return result
      },
      maintain: {
        @Dependency(WorkflowRunIndexClient.self) var index
        guard index.limit() == nil, let result = try await withHistory({ try $0.maintenance(now: $1) }) else { return }
        try index.delete(result.removed + result.missing)
      },
      export: { directory in
        @Dependency(WorkflowRunIndexClient.self) var index
        guard let id = UUID(uuidString: directory.lastPathComponent), let row = try index.find(id) else {
          throw WorkflowHistoryError.protectedRun
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = "workflow-\(directory.lastPathComponent).zip"
        guard await panel.begin() == .OK, let destination = panel.url else { return nil }
        try await archive(row, at: directory, to: destination)
        return destination
      })
  }

  @MainActor
  static func archive(_ row: WorkflowHistoryIndex, at directory: URL, to destination: URL) async throws {
    let history = WorkflowHistory(storage: .configured, runs: [row.historyRun])
    let status = try WorkflowRunRecord.makeEncoder().encode(row)
    try await Task.detached(priority: .utility) {
      try history.export(directory, to: destination, status: status)
    }.value
  }

  /// Folder work runs off the main actor, with a snapshot of the rows. The callers delete rows only
  /// after the folders are gone, so a crash leaves a row that the next cleanup reports as missing.
  @MainActor
  private static func withHistory<Value: Sendable>(
    _ operation: @escaping @Sendable (WorkflowHistory, Date) throws -> Value
  ) async throws -> Value {
    @Dependency(WorkflowRunIndexClient.self) var index
    @Dependency(\.date.now) var now
    if let limit = index.limit() { throw WorkflowHistoryUnavailable(limit: limit) }
    let protected = try index.protectedRuns()
    let runs = try index.all().map { row -> WorkflowHistoryRun in
      guard protected.contains(row.id) else { return row.historyRun }
      return WorkflowHistoryRun(
        id: row.id, directory: row.directory, name: row.name, root: row.root, state: "running",
        startedAt: row.startedAt, finishedAt: nil)
    }
    let history = WorkflowHistory(storage: .configured, runs: runs)
    let timestamp = now
    return try await Task.detached(priority: .utility) { try operation(history, timestamp) }.value
  }

  static let testValue = Self(
    preview: { WorkflowHistoryPreview(entries: [], now: Date(timeIntervalSince1970: 0)) },
    delete: { _ in }, clear: { WorkflowHistoryCleanup() }, maintain: {}, export: { _ in nil })
}

/// The Settings › Workflows history summary: how much the archive holds and a way to clear it.
/// Retention itself is automatic (`WorkflowHistoryPreview.retention`) and not a user setting.
@Reducer
struct WorkflowHistoryFeature {
  @ObservableState
  struct State: Equatable {
    var preview = WorkflowHistoryPreview(entries: [], now: Date(timeIntervalSince1970: 0))
    var hasLoaded = false
    var isBusy = false
    var error: String?
    var result: String?
    @Presents var alert: AlertState<Alert>?

    var runCount: Int { preview.entries.count }
    var totalBytes: Int64 { preview.totalBytes }
    /// Finished runs an explicit Clear may remove; live runs stay.
    var removableCount: Int { preview.entries.count(where: \.removable) }
  }

  enum Action: Equatable {
    case refresh
    case loaded(WorkflowHistoryPreview)
    case failed(String)
    case clearTapped
    case cleared(WorkflowHistoryCleanup)
    case alert(PresentationAction<Alert>)
  }

  enum Alert: Equatable {
    case confirmClear
  }

  @Dependency(WorkflowHistoryOperations.self) var operations

  var body: some Reducer<State, Action> {
    Reduce<State, Action> { state, action in
      switch action {
      case .refresh:
        guard !state.isBusy else { return .none }
        state.isBusy = true
        state.error = nil
        return .run { send in
          do { await send(.loaded(try await operations.preview())) } catch {
            await send(.failed(String(describing: error)))
          }
        }
      case .loaded(let preview):
        state.error = nil
        state.isBusy = false
        state.hasLoaded = true
        state.preview = preview
        return .none
      case .failed(let message):
        state.isBusy = false
        state.error = message
        return .none
      case .clearTapped:
        guard !state.isBusy, state.removableCount > 0 else { return .none }
        let count = state.removableCount
        state.alert = AlertState {
          TextState(String(localized: "Clear Workflow History?"))
        } actions: {
          ButtonState(role: .cancel) { TextState(String(localized: "Cancel")) }
          ButtonState(role: .destructive, action: .confirmClear) { TextState(String(localized: "Clear History")) }
        } message: {
          let message =
            if count == 1 {
              String(
                localized:
                  "1 finished run will be deleted. Runs that are still active are kept. This cannot be undone.",
                comment: "Clear workflow history confirmation: singular (1 run)"
              )
            } else {
              String(
                format: String(
                  localized:
                    "%lld finished runs will be deleted. Runs that are still active are kept. This cannot be undone.",
                  comment: "Clear workflow history confirmation: plural (N runs)"
                ),
                count
              )
            }
          return TextState(message)
        }
        return .none
      case .alert(.presented(.confirmClear)):
        guard !state.isBusy else { return .none }
        state.isBusy = true
        state.error = nil
        state.result = nil
        return .run { send in
          do { await send(.cleared(try await operations.clear())) } catch {
            await send(.failed(String(describing: error)))
          }
        }
      case .alert:
        return .none
      case .cleared(let cleanup):
        state.isBusy = true
        let count = cleanup.removed.count
        state.result =
          if count == 1 {
            String(localized: "Removed 1 run.", comment: "Workflow history clear result: singular")
          } else {
            String(
              format: String(localized: "Removed %lld runs.", comment: "Workflow history clear result: plural"),
              count
            )
          }
        state.error = cleanup.failures.isEmpty ? nil : cleanup.failures.joined(separator: "\n")
        return .run { send in
          do { await send(.loaded(try await operations.preview())) } catch {
            await send(.failed(String(describing: error)))
          }
        }
      }
    }
    .ifLet(\.$alert, action: \.alert)
  }
}
