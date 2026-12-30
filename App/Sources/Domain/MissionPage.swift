import Foundation
import ProwlCLIShared

/// The list of the Missions page: groups in their order, and the mark of its tab (docs-ai 103.045).
nonisolated struct MissionPage: Equatable, Sendable {
  enum Row: Equatable, Identifiable, Sendable {
    case mission(MissionRow)
    case coordinator(MissionCoordinator)
  }

  struct Child: Equatable, Identifiable, Sendable {
    let row: MissionRow
    /// Only for a Mission whose parent is not the root, because all children have one indentation.
    var parentName: String?

    var id: String { row.id }
  }

  /// A root with all Missions below it. The root stays first.
  struct Group: Equatable, Identifiable, Sendable {
    let root: Row
    var children: [Child] = []

    var id: String { root.id }
  }

  enum TabMark: Equatable, Sendable {
    /// The number of rows that need the person. A row with two questions counts once.
    case needsPerson(Int)
    /// A Mission completed, and the person did not see that.
    case new
  }

  let groups: [Group]
  let tabMark: TabMark?

  init(missions: [MissionRow], coordinators: [MissionCoordinator] = []) {
    let all = coordinators.map(Row.coordinator) + missions.map(Row.mission)
    let ids = Set(all.map(\.id))
    let below = Dictionary(grouping: missions) { $0.parentID ?? "" }
    let names = Dictionary(missions.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })

    func descendants(of id: String) -> [MissionRow] {
      (below[id] ?? []).flatMap { [$0] + descendants(of: $0.id) }
    }
    // A parent that has no row, for example a closed one, must not hide its Missions.
    let roots = all.filter { $0.parentID.map(ids.contains) != true }
    let groups = roots.map { root in
      let children = descendants(of: root.id).sorted { $0.place < $1.place }.map { row in
        Child(row: row, parentName: row.parentID == root.id ? nil : row.parentID.flatMap { names[$0] })
      }
      return (group: Group(root: root, children: children), place: min(root.place, children.first?.row.place))
    }
    self.groups = groups.sorted { $0.place < $1.place }.map(\.group)

    let ranks = all.map(\.place.rank)
    let count = ranks.count(where: \.needsPerson)
    tabMark = count > 0 ? .needsPerson(count) : ranks.contains(.new) ? .new : nil
  }

  /// All rows from the top, also those of a closed group.
  var rowIDs: [String] { groups.flatMap { [$0.id] + $0.children.map(\.id) } }

  private init(groups: [Group], tabMark: TabMark?) {
    (self.groups, self.tabMark) = (groups, tabMark)
  }

  /// The new rows in the old order, for the time in which the person can be about to click one. A new group is
  /// the last one, and a new child is the last one of its group. Thus only the groups after a new child move down.
  func keepingOrder(of old: MissionPage) -> MissionPage {
    let children = old.groups.flatMap(\.children).map(\.id)
    let groups = groups.map { Group(root: $0.root, children: $0.children.sorted(like: children)) }
    return .init(groups: groups.sorted(like: old.groups.map(\.id)), tabMark: tabMark)
  }
}

nonisolated extension Array where Element: Identifiable, Element.ID == String {
  fileprivate func sorted(like ids: [String]) -> [Element] {
    let places = Dictionary(zip(ids, ids.indices), uniquingKeysWith: { first, _ in first })
    let ordered = enumerated().sorted { left, right in
      (places[left.element.id] ?? .max, left.offset) < (places[right.element.id] ?? .max, right.offset)
    }
    return ordered.map(\.element)
  }
}

private nonisolated func min(_ place: MissionListPlace, _ other: MissionListPlace?) -> MissionListPlace {
  other.map { Swift.min(place, $0) } ?? place
}

nonisolated extension MissionPage.Row {
  var id: String {
    switch self {
    case .mission(let row): row.id
    case .coordinator(let row): row.id
    }
  }

  var place: MissionListPlace {
    switch self {
    case .mission(let row): row.place
    case .coordinator(let row): row.place
    }
  }

  fileprivate var parentID: String? { if case .mission(let row) = self { row.parentID } else { nil } }
}

// MARK: - Order

/// The parts of the list, the first one on top.
nonisolated enum MissionRank: Int, Comparable, Sendable {
  /// The person started it in New Mission, and it does not run yet.
  case newStart
  case needsYou, problem
  /// Completed, and the person did not see that.
  case new
  case inProgress
  case paused
  /// A result waits for the person, and its reminder had its time.
  case oldResult
  /// Completed and seen.
  case done

  var needsPerson: Bool { self == .needsYou || self == .problem }

  static func < (left: Self, right: Self) -> Bool { left.rawValue < right.rawValue }
}

/// The latest event is first in each part. The ID only makes the order of two rows without an event stable.
nonisolated struct MissionListPlace: Comparable, Sendable {
  let rank: MissionRank
  let sequence: Int
  let id: String

  static func < (left: Self, right: Self) -> Bool {
    (left.rank, right.sequence, left.id) < (right.rank, left.sequence, right.id)
  }
}

/// The last event of a Mission in the log.
nonisolated struct MissionLastEvent: Equatable, Sendable {
  let sequence: Int
  let time: Date
}

nonisolated extension MissionRow {
  var rank: MissionRank {
    switch summary.state {
    case .needsYou: isQuiet ? .oldResult : .needsYou
    // The person made the pause and needs no call.
    case .problem: summary.isOnlyPausedByPerson ? .paused : .problem
    case .completed: isLeadWorking ? .inProgress : summary.isSeen == false ? .new : .done
    case .running, .waiting: isNewStart ? .newStart : .inProgress
    }
  }

  var place: MissionListPlace { .init(rank: rank, sequence: lastEvent?.sequence ?? 0, id: id) }

  /// The reason of the summary. No task records the work after the accept, so the summary does not know it.
  var reason: String {
    rank == .inProgress && summary.state == .completed
      ? String(localized: "The lead is working again.") : summary.text
  }
}

// MARK: - Worktrees

/// The Mission that a worktree, a folder or a workspace shows in its own row: the most urgent one.
nonisolated struct MissionWorktreeMark: Equatable, Sendable {
  let missionID: String
  let missionName: String
  let rank: MissionRank
  let reason: String

  static func marks(for missions: [MissionRow]) -> [Worktree.ID: Self] {
    Dictionary(grouping: missions, by: \.worktreeID).compactMapValues { missions in
      missions.min { $0.place < $1.place }.map { row in
        .init(missionID: row.id, missionName: row.name, rank: row.rank, reason: row.reason)
      }
    }
  }
}

// MARK: - Coordinator

/// An agent that started Missions and is in none itself. It has no worktree and no team of its own.
nonisolated struct MissionCoordinator: Equatable, Identifiable, Sendable {
  let id: String
  /// The row takes its name from the Profile.
  let profileID: String?
  let runtime: String?
  let state: MissionSummaryState
  /// Nil when no pane is open.
  var pane: AgentPane?
  /// The latest one of its Missions, because the log has no event of a coordinator.
  var lastEvent: MissionLastEvent?
  /// The person started it in New Mission, and it does not run yet.
  var isNewStart = false

  var rank: MissionRank {
    switch state {
    case .needsYou: .needsYou
    case .problem: .problem
    case .running, .waiting: isNewStart ? .newStart : .inProgress
    case .completed: .done
    }
  }

  var place: MissionListPlace { .init(rank: rank, sequence: lastEvent?.sequence ?? 0, id: id) }

  var reason: String {
    switch state {
    case .needsYou: String(localized: "It shows a prompt in its pane and waits for your answer.")
    case .problem: String(localized: "It is gone, and its Missions are not completed.")
    case .running where isNewStart: String(localized: "Starting the coordinator…")
    case .running: String(localized: "It is working.")
    case .waiting: String(localized: "It waits for its Missions.")
    case .completed: String(localized: "All its Missions are completed.")
    }
  }
}

nonisolated extension MissionSummaryState {
  /// The state of the coordinator itself. The states of its Missions are in their own rows.
  init(coordinator activity: MemberActivity, isGone: Bool, hasOpenWork: Bool) {
    self =
      if isGone {
        hasOpenWork ? .problem : .completed
      } else if activity.isBlocked {
        .needsYou
      } else if activity.isWorking {
        .running
      } else {
        hasOpenWork ? .waiting : .completed
      }
  }
}
