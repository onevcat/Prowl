import ComposableArchitecture
import SwiftUI

/// The form of New Mission (docs-ai 103.045).
struct NewMissionView: View {
  @Bindable var store: StoreOf<NewMissionFeature>
  /// The height of the window. A small screen could otherwise hide the buttons.
  var maximumHeight = CGFloat.infinity
  @FocusState private var isTextFocused: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    HeightLimit(maximum: maximumHeight) {
      VStack(alignment: .leading, spacing: 0) {
        ScrollView {
          form
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 14)
        }
        .scrollBounceBehavior(.basedOnSize)
        Divider()
        footer
          .padding([.horizontal, .bottom], 20)
          .padding(.top, 14)
      }
    }
    .frame(width: 520)
    .interactiveDismissDisabled(store.isStarting)
    .onAppear { isTextFocused = true }
    .task(id: store.profile) { await store.send(.profileShown).finish() }
    .task(id: store.codexProfiles) { await store.send(.codexProfilesShown).finish() }
  }

  private var form: some View {
    VStack(alignment: .leading, spacing: 14) {
      VStack(alignment: .leading, spacing: 4) {
        Text(store.retryID == nil ? "New Mission" : "Edit and Retry")
          .font(.title3)
        introduction
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      requestField
      if store.profiles.isEmpty {
        // A Profile that cannot be the coordinator can still be a lead.
        place
        missingProfile
      } else {
        options
      }
      notes
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  /// Always visible: the note about the last list, what stops the start, and the buttons.
  private var footer: some View {
    VStack(alignment: .leading, spacing: 14) {
      if store.showsOptions, let coordinator = store.coordinatorOutsideLimit {
        Text("This list is only for the members of the Missions. The coordinator still uses “\(coordinator.name)”.")
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("new-mission-coordinator-profile")
      }
      if let user = store.worktreeUser {
        Text("The Mission “\(user)” uses this worktree. Close it first, or let a coordinator decide.")
          .foregroundStyle(.red)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("new-mission-in-use")
      }
      if store.endOfPause != nil { pause }
      if let failure = store.failure {
        Text(verbatim: failure)
          .foregroundStyle(.red)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("new-mission-failure")
      }
      HStack {
        Spacer()
        Button("Cancel") { store.send(.cancelTapped) }
          .keyboardShortcut(.cancelAction)
          .disabled(store.isStarting)
          .help("Close the form (Esc)")
        Button("Start") { store.send(.startTapped) }
          .keyboardShortcut(.return, modifiers: .command)
          .buttonStyle(.borderedProminent)
          .disabled(!store.canStart)
          .help(store.leadWorktree == nil ? "Start the coordinator (⌘Return)" : "Start the Mission (⌘Return)")
          .accessibilityIdentifier("new-mission-start")
      }
    }
  }

  private var introduction: Text {
    guard let worktree = store.leadWorktree else {
      return Text("A coordinator splits your text into Missions and chooses where each one works.")
    }
    return Text("One Mission starts in “\(worktree.name)”. Its lead gets your text, and no coordinator starts.")
  }

  private var requestField: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("What do you want done?")
        .font(.callout.weight(.semibold))
      TextEditor(text: $store.text)
        .font(.body)
        .scrollContentBackground(.hidden)
        .padding(6)
        // Less in a short window, so that more of Options is visible.
        .frame(height: min(130, max(60, maximumHeight / 5)))
        .background(.background, in: .rect(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
        .focused($isTextFocused)
        .accessibilityLabel("What do you want done?")
        .accessibilityIdentifier("new-mission-text")
    }
  }

  @ViewBuilder private var place: some View {
    if let worktree = store.currentWorktree {
      Picker("Where", selection: $store.usesCurrentWorktree) {
        Text("Let the Coordinator Decide").tag(false)
        Text("Only “\(worktree.shortName)”").tag(true)
      }
      .fixedSize()
      .help("Let a coordinator choose the worktrees, or start one Mission in the worktree that you look at")
      .accessibilityIdentifier("new-mission-place")
    }
  }

  private var opening: Animation? {
    reduceMotion ? nil : .easeInOut(duration: 0.25)
  }

  private var options: some View {
    VStack(alignment: .leading, spacing: 0) {
      // Not a `DisclosureGroup`: only its arrow takes clicks, and it removes its content at once when it closes.
      Button {
        store.showsOptions.toggle()
      } label: {
        HStack(spacing: 8) {
          Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .rotationEffect(.degrees(store.showsOptions ? 90 : 0))
            .frame(width: 10)
            .accessibilityHidden(true)
          Text("Options")
          if !store.showsOptions {
            Text(verbatim: optionsSummary)
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.tail)
          }
        }
        .animation(opening, value: store.showsOptions)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .help(store.showsOptions ? "Hide the options" : "Show the options")
      .accessibilityValue(store.showsOptions ? Text("Expanded") : Text("Collapsed"))
      .accessibilityIdentifier("new-mission-options")
      Revealed(isShown: store.showsOptions, animation: opening) {
        VStack(alignment: .leading, spacing: 12) {
          place
          Picker(store.leadWorktree == nil ? "Coordinator" : "Lead", selection: profileSelection) {
            ForEach(store.profiles) { profile in
              Text(verbatim: profile.name).tag(Optional(profile.id))
            }
          }
          .fixedSize()
          .help(
            store.leadWorktree == nil ? "The Agent Profile of the coordinator" : "The Agent Profile of the lead"
          )
          .accessibilityIdentifier("new-mission-profile")
          if store.leadWorktree == nil {
            if !store.repositories.isEmpty {
              repositories
            } else if store.hasNoRepository {
              Text("The repositories for this request are not in Prowl. Add one first.")
                .font(.callout)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
            }
            missionProfiles
          }
        }
        .padding(.top, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
  }

  private var profileSelection: Binding<UUID?> {
    Binding {
      store.profile?.id
    } set: {
      store.send(.profileChosen($0))
    }
  }

  private var repositories: some View {
    checklist("The Missions can work in", rows: store.repositories.map { _ in 21 }, isEmpty: store.hasNoRepository) {
      ForEach(store.repositories) { repository in
        Toggle(isOn: isSelected(repository.id)) {
          Text(verbatim: repository.name)
            .lineLimit(1)
            .truncationMode(.middle)
        }
        .help(Text(verbatim: repository.id))
      }
    }
  }

  @ViewBuilder private var missionProfiles: some View {
    checklist(
      "The Missions can use", rows: store.missionProfiles.map { $0.descriptionSummary == nil ? 21 : 36 },
      isEmpty: store.hasNoProfile
    ) {
      ForEach(store.missionProfiles) { profile in
        Toggle(
          isOn: Binding {
            store.state.isPermitted(profile)
          } set: { _ in
            store.send(.missionProfileToggled(profile.id))
          }
        ) {
          VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
              Text(verbatim: profile.name)
                .truncationMode(.middle)
              Text(verbatim: [profile.model, profile.reasoningEffort].compactMap(\.self).joined(separator: " · "))
                .foregroundStyle(.secondary)
            }
            if let summary = profile.descriptionSummary {
              Text(verbatim: summary)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
          .lineLimit(1)
        }
        .help(
          profile.descriptionSummary == nil
            ? Text("Let the coordinator use this Agent Profile for a member")
            : Text(verbatim: profile.description ?? "")
        )
      }
    }
    .accessibilityIdentifier("new-mission-profiles")
  }

  private func checklist(
    _ title: LocalizedStringKey, rows heights: [CGFloat], isEmpty: Bool, @ViewBuilder content: () -> some View
  ) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title)
      ScrollView {
        VStack(alignment: .leading, spacing: 4, content: content)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(8)
      }
      .scrollIndicatorsFlash(onAppear: true)
      .frame(height: Self.listHeight(rows: heights))
      .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
      if isEmpty {
        Text("Select at least one.")
          .font(.callout)
          .foregroundStyle(.red)
      }
    }
  }

  /// The height of a list with these rows. A list that does not show all of them ends in the middle of one, so that a
  /// person sees that more follow.
  static func listHeight(rows: [CGFloat]) -> CGFloat {
    let padding: CGFloat = 8
    let all = rows.reduce(0, +) + 2 * padding
    guard all > 150 else { return all }
    var (top, height) = (padding, padding)
    for row in rows where top + row / 2 <= 150 {
      height = top + row / 2
      top += row
    }
    return height
  }

  private func isSelected(_ id: String) -> Binding<Bool> {
    Binding {
      !store.excluded.contains(id)
    } set: { _ in
      store.send(.repositoryToggled(id))
    }
  }

  private var optionsSummary: String {
    if let worktree = store.leadWorktree {
      return [store.profile?.name, worktree.name].compactMap(\.self).joined(separator: " · ")
    }
    let count = store.repositories.count - store.excluded.count
    let all = store.repositories.count
    let places =
      store.hasNoRepository
      ? String(localized: "No repository")
      : count == all ? String(localized: "All repositories") : String(localized: "\(count) of \(all) repositories")
    return [store.profile?.name, places, profilesSummary].compactMap(\.self).joined(separator: " · ")
  }

  /// Only with a limit, because the line is short.
  private var profilesSummary: String? {
    guard store.permittedProfiles != nil else { return nil }
    let permitted = store.missionProfiles.filter(store.state.isPermitted).count
    return String(localized: "\(permitted) of \(store.missionProfiles.count) profiles")
  }

  private var missingProfile: some View {
    notice(
      store.leadWorktree == nil
        ? Text(
          """
          No Agent Profile can be the coordinator. Enable or add one for an agent whose sessions Prowl can continue, \
          such as Claude Code or Codex.
          """)
        : Text("No Agent Profile is enabled. Enable or add one.")
    ) {
      Button("Open Settings") { store.send(.settingsTapped) }
        .help("Open Agent Profiles in Settings")
        .accessibilityIdentifier("new-mission-settings")
    }
  }

  private var pause: some View {
    notice(Text("All Missions are paused, so none can start.")) {
      Button("Resume All") { store.send(.resumeAllTapped) }
        .help("End the pause of all Missions. A Mission with its own pause stays paused.")
        .accessibilityIdentifier("new-mission-resume-all")
    }
  }

  private func notice(_ text: Text, @ViewBuilder button: () -> some View) -> some View {
    HStack(spacing: 10) {
      Image(systemName: "exclamationmark.triangle")
        .foregroundStyle(.orange)
        .accessibilityHidden(true)
      text
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
      button()
        .fixedSize()
    }
    .padding(10)
    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
  }

  @ViewBuilder private var notes: some View {
    let trust = store.asksTrust ? store.profile?.runtime : nil
    if trust != nil || store.lacksNetwork {
      VStack(alignment: .leading, spacing: 4) {
        if let trust {
          let name = AgentRuntimeAdapterRegistry.displayName(for: trust)
          if store.leadWorktree == nil {
            Text("\(name) may first ask if you trust the folder of the coordinator. Answer in its pane.")
          } else {
            Text("\(name) may first ask if you trust this folder. Answer in its pane.")
          }
        }
        if store.lacksNetwork {
          Text(
            """
            Codex has no network access here. Installing dependencies, git push and gh will fail. To permit them, \
            allow network access in Codex.
            """)
        }
      }
      .font(.callout)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }
  }
}

/// Its content at its own height, up to a maximum. A `ScrollView` in it then gets less.
private struct HeightLimit: Layout {
  let maximum: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let content = subviews.first else { return .zero }
    let size = content.sizeThatFits(.init(width: proposal.width, height: nil))
    return CGSize(width: size.width, height: min(size.height, maximum))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    subviews.first?.place(at: bounds.origin, proposal: .init(bounds.size))
  }
}

/// Opens and closes its content like a blind: the content stays in its place, and the edge below it moves. The sheet
/// follows, because the height is different in each frame. macOS does not animate the size of a sheet itself.
private struct Revealed<Content: View>: View {
  let isShown: Bool
  let animation: Animation?
  @ViewBuilder let content: Content
  @State private var fraction: CGFloat
  /// Also true while the content closes.
  @State private var hasContent: Bool
  @State private var changes = 0

  init(isShown: Bool, animation: Animation?, @ViewBuilder content: () -> Content) {
    self.isShown = isShown
    self.animation = animation
    self.content = content()
    _fraction = State(initialValue: isShown ? 1 : 0)
    _hasContent = State(initialValue: isShown)
  }

  var body: some View {
    RevealedHeight(fraction: fraction) {
      if hasContent { content }
    }
    .clipped()
    .overlay { LateClickShield(isShown: isShown) }
    .allowsHitTesting(isShown)
    .onChange(of: isShown) {
      if isShown { hasContent = true }
      changes += 1
      let change = changes
      withAnimation(animation) {
        fraction = isShown ? 1 : 0
      } completion: {
        // A quick second press replaces this animation, and its completion then comes while the next one still runs.
        if change == changes, !isShown { hasContent = false }
      }
    }
  }
}

/// The sheet stays centered, so its content moves up when it opens, and the second click of a double-click on the
/// button lands on a control that was not there before. This view takes the later clicks of a multi-click that did
/// not start on the content. The system ends a multi-click when the pointer moves away, so a click on another control
/// works at once.
private struct LateClickShield: NSViewRepresentable {
  let isShown: Bool

  func makeNSView(context: Context) -> LateClickShieldView { LateClickShieldView() }

  func updateNSView(_ nsView: LateClickShieldView, context: Context) {
    if !isShown { nsView.reset() }
  }
}

final class LateClickShieldView: NSView {
  private var hasFirstClick = false

  func reset() { hasFirstClick = false }

  /// AppKit can ask more than once for the same click.
  func stops(clickCount: Int) -> Bool {
    if clickCount <= 1 { hasFirstClick = true }
    return !hasFirstClick
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    guard let event = NSApp.currentEvent, event.type == .leftMouseDown, let hit = super.hitTest(point) else {
      return nil
    }
    return stops(clickCount: event.clickCount) ? hit : nil
  }

  override func mouseDown(with event: NSEvent) {}
}

private struct RevealedHeight: Layout {
  var fraction: CGFloat

  var animatableData: CGFloat {
    get { fraction }
    set { fraction = newValue }
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let content = subviews.first else { return .zero }
    let size = content.sizeThatFits(.init(width: proposal.width, height: nil))
    return CGSize(width: size.width, height: size.height * fraction)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    subviews.first?.place(at: bounds.origin, proposal: .init(width: bounds.width, height: nil))
  }
}

/// Shows the form over the window, and never higher than the window.
struct NewMissionSheet: ViewModifier {
  @Binding var store: StoreOf<NewMissionFeature>?
  @State private var windowHeight = CGFloat.infinity

  func body(content: Content) -> some View {
    content
      .onGeometryChange(for: CGFloat.self, of: \.size.height) { windowHeight = $0 }
      .sheet(item: $store) { NewMissionView(store: $0, maximumHeight: windowHeight) }
  }
}
