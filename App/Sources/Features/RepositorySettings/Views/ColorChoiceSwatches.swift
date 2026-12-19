import AppKit
import SwiftUI

/// The row of color swatches for a `RepositoryColorChoice`: the presets, a custom color and
/// "no color". The repository and the Agent Profile settings use it.
struct ColorChoiceSwatches: View {
  let selection: RepositoryColorChoice?
  let onSelect: (RepositoryColorChoice?) -> Void

  /// Retains the AppKit controller that drives the shared color panel for the
  /// custom-color swatch. `NSColorPanel` keeps its target weakly, so this must
  /// outlive each presentation — `@State` ties it to the view's lifetime.
  @State private var colorPanel = ColorPanelController()

  /// Diameter of the colored swatch itself.
  private let swatchDotSize: CGFloat = 20
  /// Diameter of the "selected" ring drawn around the swatch. The
  /// (ring − dot) / 2 gap (3pt) lives between the dot's edge and the
  /// ring's inside, matching macOS-native color pickers.
  private let swatchRingSize: CGFloat = 26
  /// Outer slot every swatch occupies in the HStack so the row layout
  /// stays stable whether or not a swatch is selected (without a fixed
  /// slot the selection ring would expand the cell and shove its
  /// neighbors aside on hover/select).
  private let swatchSlotSize: CGFloat = 28
  private let swatchRingLineWidth: CGFloat = 1.5

  var body: some View {
    HStack(spacing: 6) {
      ForEach(RepositoryColorChoice.presets, id: \.self) { choice in
        colorSwatch(for: choice)
      }
      customColorSwatch
      noColorSwatch
    }
  }

  @ViewBuilder
  private func colorSwatch(for choice: RepositoryColorChoice) -> some View {
    let isSelected = selection == choice
    Button {
      onSelect(choice)
    } label: {
      swatchSlot(isSelected: isSelected) {
        Circle()
          .fill(choice.color)
          .frame(width: swatchDotSize, height: swatchDotSize)
      }
      .help(choice.displayName)
      .accessibilityLabel(choice.displayName)
      .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }
    .buttonStyle(.plain)
  }

  /// Trailing swatch for a free, user-picked color, styled like iOS's color
  /// picker: a rainbow ring (the "any color" affordance) around the chosen
  /// color. macOS has no built-in style for this, so the wheel is hand-drawn;
  /// tapping opens the system color panel via `ColorPanelController`, which
  /// streams the picked color back through `onSelect`.
  @ViewBuilder
  private var customColorSwatch: some View {
    let isSelected = isCustomColorSelected
    Button {
      colorPanel.onColorChange = { newColor in
        onSelect(.custom(TintColor(newColor)))
      }
      colorPanel.present(initialColor: currentCustomColor)
    } label: {
      swatchSlot(isSelected: isSelected) {
        customColorWheel
      }
      .help("Custom color — pick any color")
      .accessibilityLabel("Custom color")
      .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }
    .buttonStyle(.plain)
  }

  /// A solid rainbow dot when no custom color is set (the "pick any color"
  /// affordance); once a custom color is chosen, that color sits in the middle
  /// with a small gap to a thin rainbow rim.
  @ViewBuilder
  private var customColorWheel: some View {
    let rainbow = AngularGradient(
      colors: [.red, .orange, .yellow, .green, .cyan, .blue, .purple, .pink, .red],
      center: .center
    )
    if case .custom(let tint) = selection {
      ZStack {
        Circle()
          .strokeBorder(rainbow, lineWidth: 2)
          .frame(width: swatchDotSize, height: swatchDotSize)
        Circle()
          .fill(tint.color)
          .frame(width: swatchDotSize - 8, height: swatchDotSize - 8)
      }
    } else {
      Circle()
        .fill(rainbow)
        .frame(width: swatchDotSize, height: swatchDotSize)
    }
  }

  private var isCustomColorSelected: Bool {
    if case .custom = selection { return true }
    return false
  }

  /// Seeds the system color panel: the current custom color, or — when no
  /// custom color is in use — the currently selected preset color,
  /// falling back to the accent tint when no color is set at all.
  private var currentCustomColor: Color {
    selection?.color ?? .accentColor
  }

  @ViewBuilder
  private var noColorSwatch: some View {
    let isSelected = selection == nil
    Button {
      onSelect(nil)
    } label: {
      swatchSlot(isSelected: isSelected) {
        Circle()
          .stroke(
            Color.secondary.opacity(0.5),
            style: StrokeStyle(lineWidth: 1, dash: [2, 2])
          )
          .frame(width: swatchDotSize, height: swatchDotSize)
          .overlay {
            Image(systemName: "slash.circle")
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
              .accessibilityHidden(true)
          }
      }
      .help("No color")
      .accessibilityLabel("No color")
      .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }
    .buttonStyle(.plain)
  }

  /// Centers the swatch content in a fixed-size slot and overlays a
  /// selection ring on top, sized larger than the swatch so a 3pt
  /// transparent gap separates the swatch's edge from the ring's
  /// inside — mirroring macOS-native color picker selection chrome.
  /// The slot bounds stay constant whether selected or not so swatch
  /// row layout doesn't reflow on selection change.
  @ViewBuilder
  private func swatchSlot<Content: View>(
    isSelected: Bool, @ViewBuilder content: () -> Content
  ) -> some View {
    ZStack {
      content()
      if isSelected {
        Circle()
          .stroke(Color.primary, lineWidth: swatchRingLineWidth)
          .frame(width: swatchRingSize, height: swatchRingSize)
      }
    }
    .frame(width: swatchSlotSize, height: swatchSlotSize)
  }
}

/// Thin AppKit controller that opens the shared `NSColorPanel` for the custom
/// color swatch and forwards live color changes back to SwiftUI. macOS has no
/// SwiftUI API to present the color panel from an arbitrary control, so this
/// drives it directly. `NSColorPanel` holds its target weakly, so the owner
/// must keep this controller alive (see `ColorChoiceSwatches`).
@MainActor
private final class ColorPanelController: NSObject {
  /// Invoked continuously while the user adjusts the panel's color.
  var onColorChange: ((Color) -> Void)?

  func present(initialColor: Color) {
    let panel = NSColorPanel.shared
    panel.showsAlpha = false
    panel.color = NSColor(initialColor)
    panel.setTarget(self)
    panel.setAction(#selector(colorDidChange(_:)))
    panel.makeKeyAndOrderFront(nil)
  }

  @objc private func colorDidChange(_ sender: NSColorPanel) {
    onColorChange?(Color(nsColor: sender.color))
  }
}
