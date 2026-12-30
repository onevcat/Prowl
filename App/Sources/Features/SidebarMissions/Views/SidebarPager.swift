import ComposableArchitecture
import SwiftUI

/// The tabs in the line of the "Repositories" header (docs-ai 103.045).
struct SidebarPageTabs<Accessory: View>: View {
  let store: StoreOf<SidebarMissionsFeature>
  /// The control at the end of the line on the page of the repositories. The other page has New Mission there.
  @ViewBuilder let accessory: Accessory
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    HStack(spacing: 14) {
      tab(.repositories, "Repos", help: "Show the repositories") { EmptyView() }
      tab(.missions, "Missions", help: "Show the Missions") {
        if let mark = store.page.tabMark { SidebarMissionTabMark(mark: mark) }
      }
      Spacer(minLength: 0)
      switch store.selectedPage {
      case .repositories: accessory
      case .missions:
        Button("New Mission", systemImage: "plus") { store.send(.newMissionTapped) }
          .labelStyle(.iconOnly)
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
          .frame(width: 24, height: 24)
          .contentShape(.rect)
          .help("Describe work, and a coordinator splits it into Missions")
          .accessibilityIdentifier("new-mission")
      }
    }
    .frame(maxWidth: .infinity, minHeight: 26, alignment: .center)
    .padding(.leading, 12)
    .padding(.trailing, 7)
    .padding(.top, 2)
    .padding(.bottom, 4)
  }

  private func tab(
    _ page: SidebarPage, _ title: LocalizedStringKey, help: LocalizedStringKey, @ViewBuilder mark: () -> some View
  ) -> some View {
    let isSelected = store.selectedPage == page
    return Button {
      store.send(.pageSelected(page), animation: reduceMotion ? nil : .easeOut(duration: 0.25))
    } label: {
      HStack(spacing: 5) {
        Text(title)
          .font(.callout.weight(.semibold))
          .foregroundStyle(isSelected ? .primary : .tertiary)
        mark()
      }
      .lineLimit(1)
      .fixedSize()
      .frame(height: 24)
      .overlay(alignment: .bottom) {
        Capsule()
          .fill(isSelected ? Color.accentColor : .clear)
          .frame(height: 2)
      }
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .help(help)
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    .accessibilityIdentifier("sidebar-page-\(page.rawValue)")
  }
}

private struct SidebarMissionTabMark: View {
  let mark: MissionPage.TabMark

  var body: some View {
    switch mark {
    case .needsPerson(let count):
      HStack(spacing: 2) {
        Image(systemName: "exclamationmark.bubble.fill")
        Text(verbatim: "\(count)")
          .monospacedDigit()
      }
      .font(.caption.weight(.semibold))
      .foregroundStyle(.red)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(count == 1 ? Text("1 needs you") : Text("\(count) need you"))
    case .new:
      Circle()
        .fill(.blue)
        .frame(width: 7, height: 7)
        .accessibilityElement()
        .accessibilityLabel("A Mission is completed")
    }
  }
}

/// Two pages side by side. A horizontal swipe follows the fingers, and each page has its own vertical scroll.
struct SidebarPager<Repositories: View, Missions: View>: View {
  let store: StoreOf<SidebarMissionsFeature>
  @ViewBuilder let repositories: Repositories
  @ViewBuilder let missions: Missions
  @State private var isMoving = false

  var body: some View {
    ScrollViewReader { scrollProxy in
      ScrollView(.horizontal) {
        HStack(spacing: 0) {
          page(.repositories) { repositories }
          page(.missions) { missions }
        }
        .scrollTargetLayout()
      }
      .scrollTargetBehavior(.paging)
      .scrollIndicators(.never)
      .scrollPosition(id: selection)
      .onScrollPhaseChange { _, phase in isMoving = phase != .idle }
      // `scrollPosition` does not apply its first value, and when the sidebar gets much wider in one step, the paging
      // can stop at the other page.
      .onScrollGeometryChange(for: CGFloat.self, of: \.containerSize.width) { _, _ in
        scrollProxy.scrollTo(store.selectedPage, anchor: .leading)
      }
    }
  }

  private var selection: Binding<SidebarPage?> {
    Binding(
      get: { store.selectedPage },
      set: { page in
        guard let page, page != store.selectedPage else { return }
        store.send(.pageSelected(page))
      })
  }

  private func page(_ page: SidebarPage, @ViewBuilder content: () -> some View) -> some View {
    let isHidden = store.selectedPage != page
    return content()
      // The hidden page takes no focus. While the pages move it is in view, and must not be dim.
      .disabled(isHidden && !isMoving)
      .accessibilityHidden(isHidden)
      .containerRelativeFrame(.horizontal)
      .id(page)
  }
}
