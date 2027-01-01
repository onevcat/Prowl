import SwiftUI

struct EmptyTerminalPaneView: View {
  let message: String
  /// The first tab is on its way.
  let isOpeningTab: Bool
  /// The view around this one asks for the first tab only when it appears, so the first frame cannot know of it.
  @State private var hasAppeared = false

  var body: some View {
    VStack {
      if hasAppeared, !isOpeningTab {
        Text(message)
          .font(.headline)
        Text("Use the plus button to open a terminal.")
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .multilineTextAlignment(.center)
    .onAppear { hasAppeared = true }
  }
}
