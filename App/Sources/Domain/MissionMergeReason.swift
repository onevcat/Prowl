import Foundation

/// A failed check explains one pending result. Never use it as evidence to close a Mission.
nonisolated enum MissionMergeReason: Error, Equatable {
  case remotes, unavailable, unverified, ambiguous, closed, revision, checkout, human, missing, dirtyAtDelivery
  case busy, paused, work, protectedPane

  func text(afterMerge: Bool, gitlab: Bool) -> String {
    let message: String
    switch self {
    case .remotes:
      message =
        gitlab
        ? String(
          localized:
            "Prowl can’t identify one of the remotes to confirm a unique merge request. Review the result manually.")
        : String(
          localized:
            "Prowl can’t identify one of the remotes to confirm a unique pull request. Review the result manually.")
    case .unverified:
      message =
        gitlab
        ? String(
          localized: "Prowl couldn’t verify an open merge request for this result before the merge. Review it manually."
        )
        : String(
          localized: "Prowl couldn’t verify an open pull request for this result before the merge. Review it manually.")
    case .unavailable: message = String(localized: "Prowl couldn’t check the merge. It will try again on refresh.")
    case .ambiguous:
      message = String(localized: "Prowl couldn’t confirm a single match for this result. Review it manually.")
    case .closed:
      message =
        gitlab
        ? String(localized: "The merge request closed without merging. Review the result manually.")
        : String(localized: "The pull request closed without merging. Review the result manually.")
    case .revision:
      message = String(localized: "The revision has changed since the result was reported. Review it manually.")
    case .checkout:
      message = String(localized: "The worktree changed or has uncommitted changes. Check it before closing.")
    case .human: message = String(localized: "Someone entered input after the report. Review the result manually.")
    case .missing:
      message = String(localized: "Prowl couldn’t verify the Git revision at delivery. Review the result manually.")
    case .dirtyAtDelivery:
      message = String(
        localized: "The worktree had uncommitted changes when the result was reported. Review it manually.")
    case .busy: message = String(localized: "The Mission is still active.")
    case .paused: message = String(localized: "The Mission is paused.")
    case .work: message = String(localized: "The Mission still has unfinished work.")
    case .protectedPane: message = String(localized: "A pane still needs your attention before it can close.")
    }
    return afterMerge ? String(localized: "The Mission stayed open after the merge. \(message)") : message
  }
}
