import AppKit
import ComposableArchitecture
import SwiftUI
import UniformTypeIdentifiers

/// Inline section that drives a repository's icon and color choice.
/// Hosted at the top of `RepositorySettingsView`'s Form. The actual SF
/// Symbol picker is presented as a sheet via `TabIconPickerView`,
/// parameterised with `RepositoryIconPresets.presets` so the shared
/// picker code surfaces repo-flavored vocabulary instead of the
/// terminal one used by tab icons.
///
/// All mutations go through `RepositorySettingsFeature` actions —
/// never via direct `store.appearance.* = ...` writes — so the
/// `store_state_mutation_in_views` SwiftLint rule stays clean and
/// reducer tests can exercise every code path.
struct RepositoryAppearancePickerView: View {
  @Bindable var store: StoreOf<RepositorySettingsFeature>

  @State private var isHoveringIconTile = false

  private let previewSize: CGFloat = 40

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      iconRow
      colorRow
      if let message = store.appearanceImportError {
        importErrorBanner(message: message)
      }
    }
    .sheet(isPresented: $store.isSymbolPickerPresented) {
      TabIconPickerView(
        initialIcon: currentSymbolName,
        defaultIcon: TabIconSource(systemSymbol: "folder.fill"),
        title: "Repository Icon",
        subtitle:
          """
          Pick a preset or enter any SF Symbol name. SVG and SF Symbol icons are tinted \
          with the repo color; bitmap formats keep their own colors.
          """,
        presets: RepositoryIconPresets.presets,
        suggestionsSection: { symbolName in
          AnyView(
            RepositorySymbolSuggestionsSection(
              phase: store.symbolSuggestions,
              onSuggest: {
                if case .loaded = store.symbolSuggestions {
                  store.send(.regenerateSuggestionsTapped)
                } else {
                  store.send(.suggestIconTapped)
                }
              },
              onPick: { symbolName.wrappedValue = $0 }
            )
          )
        },
        onApply: { applySymbolFromPicker($0) },
        onCancel: { dismissSymbolPicker() }
      )
    }
  }

  // MARK: - Icon row

  @ViewBuilder
  private var iconRow: some View {
    HStack(alignment: .center, spacing: 12) {
      iconMenu
      VStack(alignment: .leading, spacing: 4) {
        Text("Icon")
          .font(.headline)
        Text(iconHelpText)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 0)
    }
  }

  /// Click target + menu trigger for the icon. The whole preview tile
  /// is the action surface — clicking opens a popover menu with the
  /// three options. Drops the trailing button cluster so narrow
  /// Settings windows don't truncate "Choose Symbol…" / "Clear Icon".
  /// Pattern matches macOS native flows (System Settings user picture,
  /// Finder "Get Info" icon).
  ///
  /// Implementation notes — `.buttonStyle(.plain)` (NOT
  /// `.menuStyle(.borderlessButton)`) is critical: the borderless
  /// menu style applies its own padding and a system tint that
  /// silently overrides the icon's `foregroundStyle`, so the user's
  /// chosen color stops appearing on the preview. Plain button style
  /// lets the label render exactly as authored. Hover detection,
  /// overlay border, pointer style, and tooltip all sit on the
  /// **outer** Menu — `.onHover` placed inside the Menu's label is
  /// swallowed by the menu's pointer interception.
  @ViewBuilder
  private var iconMenu: some View {
    Menu {
      Button("Choose Symbol…") {
        store.send(.chooseSymbolTapped)
      }
      Button("Suggest an Icon…") {
        store.send(.suggestIconTapped)
      }
      Button("Choose Image…") {
        presentImageImporter()
      }
      if store.appearance.icon != nil {
        Divider()
        Button("Clear Icon", role: .destructive) {
          store.send(.setAppearanceIcon(nil))
        }
      }
    } label: {
      iconPreviewTile
    }
    .buttonStyle(.plain)
    .menuIndicator(.hidden)
    .fixedSize()
    .overlay {
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .stroke(
          Color.accentColor.opacity(isHoveringIconTile ? 0.65 : 0),
          lineWidth: 1.5
        )
    }
    .onHover { isHoveringIconTile = $0 }
    .pointerStyle(.link)
    .animation(.easeOut(duration: 0.12), value: isHoveringIconTile)
    .help("Click the icon preview to pick a symbol or import an image")
  }

  /// Visual label for the menu trigger. The frame is locked to
  /// `previewSize × previewSize` so the row layout (and the title /
  /// description text alignment to its right) doesn't shift when the
  /// inner content swaps between the user's icon and the
  /// no-icon placeholder. `.contentShape` confines the click hit-test
  /// to the rounded rectangle so clicks just outside the visible
  /// tile don't open the menu.
  ///
  /// When no icon is set, a dashed border replaces the questionmark's
  /// silence with a "drop zone"-style affordance — the same pattern
  /// macOS uses for empty avatar / drag-target slots — so users see
  /// the tile is interactive even before they hover.
  @ViewBuilder
  private var iconPreviewTile: some View {
    let frame = RoundedRectangle(cornerRadius: 8, style: .continuous)
    let fill = Color.secondary.opacity(0.12)
    let hasIcon = store.appearance.icon != nil
    Group {
      if let icon = store.appearance.icon {
        RepositoryIconImage(
          icon: icon,
          repositoryRootURL: store.localRootURL,
          tintColor: tintColor,
          size: 22
        )
      } else {
        Image(systemName: "questionmark")
          .font(.system(size: 16, weight: .semibold))
          .foregroundStyle(.tertiary)
          .accessibilityHidden(true)
      }
    }
    .frame(width: previewSize, height: previewSize)
    .background(fill, in: frame)
    .overlay {
      if !hasIcon {
        frame.stroke(
          Color.secondary.opacity(0.55),
          style: StrokeStyle(lineWidth: 1, dash: [3, 3])
        )
      }
    }
    .contentShape(.rect(cornerRadius: 8, style: .continuous))
    .accessibilityLabel("Icon picker")
  }

  private var iconHelpText: String {
    switch store.appearance.icon {
    case .userImage(let filename) where !filename.lowercased().hasSuffix(".svg"):
      return String(localized: "Bitmap icons keep their original colors and ignore the repo color.")
    case .userImage:
      return String(localized: "User-provided SVGs are tinted with the repo color.")
    case .detectedImage:
      return String(localized: "Detected automatically from this project's assets. It keeps its original colors.")
    case .sfSymbol:
      return String(localized: "SF Symbols pick up the repo color when one is set.")
    case .bundledAsset:
      return String(localized: "Bundled icons keep their original artwork.")
    case nil:
      return String(localized: "No icon set. Click the icon preview to pick a symbol or import an image.")
    }
  }

  private var tintColor: Color {
    store.appearance.color?.color ?? .accentColor
  }

  private var currentSymbolName: String? {
    if case .sfSymbol(let name) = store.appearance.icon {
      return name
    }
    return nil
  }

  // MARK: - Color row

  @ViewBuilder
  private var colorRow: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .center, spacing: 12) {
        Text("Color")
          .font(.headline)
          .frame(width: previewSize, alignment: .center)
        ColorChoiceSwatches(selection: store.appearance.color) {
          store.send(.setAppearanceColor($0))
        }
        Spacer(minLength: 0)
      }
      Text(
        "Tints the row in the sidebar, the shelf spine background, and the canvas card title bar."
      )
      .font(.caption)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      .padding(.leading, previewSize + 12)
    }
  }

  // MARK: - Error banner

  @ViewBuilder
  private func importErrorBanner(message: String) -> some View {
    HStack(spacing: 6) {
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundStyle(.orange)
        .accessibilityHidden(true)
      Text(message)
        .font(.caption)
        .foregroundStyle(.primary)
      Spacer(minLength: 0)
      Button("Dismiss") {
        store.send(.dismissAppearanceImportError)
      }
      .buttonStyle(.plain)
      .font(.caption)
      .foregroundStyle(.secondary)
    }
    .padding(.vertical, 4)
    .padding(.horizontal, 8)
    .background(
      RoundedRectangle(cornerRadius: 6, style: .continuous)
        .fill(Color.orange.opacity(0.12))
    )
  }

  // MARK: - Actions

  private func applySymbolFromPicker(_ name: String?) {
    dismissSymbolPicker()
    if let name {
      store.send(.setAppearanceIcon(.sfSymbol(name)))
    } else {
      store.send(.setAppearanceIcon(nil))
    }
  }

  /// Dismissal goes through the reducer so an in-flight suggestion run
  /// is cancelled in one place.
  private func dismissSymbolPicker() {
    store.send(.symbolPickerDismissed)
  }

  // Uses `NSOpenPanel` (rather than SwiftUI's `.fileImporter`) so the
  // panel can open at the repo's working directory — most users keep
  // their icon assets next to the project. Accepts any image UTType —
  // PNG / JPEG / WebP / HEIC / TIFF / GIF / etc. all flow through the
  // same `NSImage(contentsOf:)` render path. SVG is listed explicitly
  // because it's a structured-text format that doesn't always conform
  // to `.image` in older UTType conformance tables. Anything that fails
  // to decode falls back to the dashed placeholder at render time.
  private func presentImageImporter() {
    let panel = NSOpenPanel()
    panel.directoryURL = store.localRootURL
    panel.allowedContentTypes = [.image, .svg]
    panel.canChooseDirectories = false
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = false
    panel.prompt = String(localized: "Choose")
    panel.message = String(localized: "Choose an image to use as this repository's icon.")

    panel.begin { response in
      guard response == .OK, let url = panel.url else { return }
      store.send(.importUserImage(url))
    }
  }
}
