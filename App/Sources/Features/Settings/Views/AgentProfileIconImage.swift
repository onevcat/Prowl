import SwiftUI

/// The stored icon and color of a profile, and its runtime fallback. Keeping this value separate
/// from `TabIconSource` leaves `AgentProfile` free of terminal-view concerns.
struct AgentProfileIconSource: Equatable, Hashable, Sendable {
  let profileID: AgentProfile.ID
  let icon: RepositoryIconSource?
  let color: RepositoryColorChoice?
  let runtime: AgentProfileRuntime

  init(profile: AgentProfile) {
    profileID = profile.id
    icon = profile.icon
    color = profile.color
    runtime = profile.runtime
  }
}

extension AgentProfile {
  var iconSource: AgentProfileIconSource {
    AgentProfileIconSource(profile: self)
  }
}

enum AgentProfileIconResolver {
  /// The symbol or the brand icon. An image is not a `TabIconSource`; `AgentProfileIconImage`
  /// draws it.
  static func source(for iconSource: AgentProfileIconSource) -> TabIconSource {
    if let symbol = iconSource.icon?.symbolName {
      return TabIconSource(systemSymbol: symbol)
    }
    return brandIcon(for: iconSource.runtime)
  }

  static func brandIcon(for runtime: AgentProfileRuntime) -> TabIconSource {
    CommandIconMap.iconForFirstToken(runtime.iconLookupToken) ?? TabIconSource(systemSymbol: "sparkles")
  }
}

struct AgentProfileIconImage: View {
  let source: AgentProfileIconSource
  let pointSize: CGFloat

  var body: some View {
    if let icon = source.icon, icon.storedImageFilename != nil {
      RepositoryIconImage(
        agentProfileIcon: icon,
        profileID: source.profileID,
        tintColor: source.color?.color,
        size: pointSize
      )
    } else if let color = source.color {
      // The brand icons are template images, so they take the color too.
      tabIcon.foregroundStyle(color.color)
    } else {
      tabIcon
    }
  }

  private var tabIcon: some View {
    TabIconImage(
      rawName: AgentProfileIconResolver.source(for: source).storageString,
      pointSize: pointSize
    )
  }
}
