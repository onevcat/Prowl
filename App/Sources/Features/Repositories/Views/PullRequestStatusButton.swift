import SwiftUI

struct PullRequestStatusButton: View {
  let model: PullRequestStatusModel
  let codeHost: CodeHost
  @Environment(CommandKeyObserver.self) private var commandKeyObserver
  @Environment(\.resolvedKeybindings) private var resolvedKeybindings

  var body: some View {
    PullRequestChecksPopoverButton(pullRequest: model.pullRequest) {
      let breakdown = model.checkBreakdown
      let showsChecksRing = breakdown.total > 0 && model.state != "MERGED"
      HStack(spacing: 6) {
        PullRequestBadgeView(
          text: model.badgeText,
          color: model.badgeColor
        )
        .layoutPriority(1)
        if showsChecksRing {
          PullRequestChecksRingView(breakdown: breakdown)
        }
        Text(commandKeyObserver.isPressed ? openPullRequestLabel : model.statusText)
          .lineLimit(1)
      }
    }
    .font(.caption)
  }

  private var openPullRequestLabel: String {
    let base = String(localized: "Open on \(codeHost.displayName)")
    let shortcut = AppShortcuts.resolvedShortcut(
      for: AppShortcuts.CommandID.openPullRequest,
      in: resolvedKeybindings
    )?.display
    if let shortcut {
      return "\(base) \(shortcut)"
    }
    return base
  }
}

struct PullRequestStatusModel: Equatable {
  let pullRequest: GithubPullRequest
  let number: Int
  let state: String?
  let title: String
  let checkBreakdown: PullRequestCheckBreakdown
  let detailText: String?
  /// GitLab did not answer the last time, so the status can be old.
  let isUnchecked: Bool

  init?(pullRequest: GithubPullRequest?, isUnchecked: Bool = false) {
    guard
      let pullRequest,
      Self.shouldDisplay(state: pullRequest.state, number: pullRequest.number)
    else {
      return nil
    }
    self.pullRequest = pullRequest
    self.number = pullRequest.number
    let state = pullRequest.state.uppercased()
    self.state = state
    // A merge is final.
    self.isUnchecked = isUnchecked && state != "MERGED"
    self.title = pullRequest.title
    if state == "MERGED" {
      self.detailText = nil
      self.checkBreakdown = PullRequestCheckBreakdown(checks: [])
      return
    }
    if state == "CLOSED" {
      self.detailText = nil
      self.checkBreakdown = PullRequestCheckBreakdown(checks: [])
      return
    }
    let isDraft = pullRequest.isDraft
    let prefix = isDraft ? "(Drafted) " : ""
    let mergeReadiness = PullRequestMergeReadiness(pullRequest: pullRequest)
    let breakdown = pullRequest.checkBreakdown
    self.checkBreakdown = breakdown
    let checksDetail: String?
    if breakdown.total == 0 {
      checksDetail = nil
    } else {
      let checksLabel = breakdown.total == 1 ? "check" : "checks"
      checksDetail = breakdown.summaryText + " \(checksLabel)"
    }
    if mergeReadiness.isBlocking {
      if let checksDetail {
        self.detailText = prefix + mergeReadiness.label + " - " + checksDetail
      } else {
        self.detailText = prefix + mergeReadiness.label
      }
      return
    }
    if let checksDetail {
      self.detailText = prefix + checksDetail
    } else {
      self.detailText = isDraft ? "(Drafted)" : nil
    }
  }

  var statusText: String {
    let text = detailText ?? title
    return isUnchecked ? String(localized: "Not updated - \(text)") : text
  }

  var badgeText: String {
    PullRequestBadgeStyle.style(state: state, reference: pullRequest.reference)?.text ?? pullRequest.reference
  }

  var badgeColor: Color {
    PullRequestBadgeStyle.style(state: state, reference: pullRequest.reference)?.color ?? .secondary
  }

  static func shouldDisplay(state: String?, number: Int?) -> Bool {
    guard number != nil else {
      return false
    }
    let uppercasedState = state?.uppercased()
    return uppercasedState != nil && uppercasedState != "UNKNOWN"
  }
}
