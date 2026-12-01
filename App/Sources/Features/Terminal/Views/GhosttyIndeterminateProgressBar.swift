import AppKit
import SwiftUI

/// The sliding strip for a progress report without a value.
///
/// Core Animation moves the strip in the render server. A SwiftUI animation here updates the
/// view graph on the main thread for each display frame while an agent works.
struct GhosttyIndeterminateProgressBar: NSViewRepresentable {
  let color: NSColor
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func makeNSView(context: Context) -> GhosttyIndeterminateProgressBarView {
    let view = GhosttyIndeterminateProgressBarView()
    view.update(color: color, reduceMotion: reduceMotion)
    return view
  }

  func updateNSView(_ nsView: GhosttyIndeterminateProgressBarView, context: Context) {
    nsView.update(color: color, reduceMotion: reduceMotion)
  }
}

@MainActor
final class GhosttyIndeterminateProgressBarView: NSView {
  private static let animationKey = "ghostty-indeterminate-progress-slide"
  private static let segmentFraction: CGFloat = 0.25
  private static let trackAlpha: CGFloat = 0.3
  private static let sweepDuration: TimeInterval = 1.2
  /// WindowServer composites the window again for each animation frame, so its cost follows
  /// the frame rate and not the size of the strip.
  static let frameRateRange = CAFrameRateRange(minimum: 24, maximum: 30, preferred: 30)

  private let segmentLayer = CALayer()
  private var currentColor = NSColor.controlAccentColor
  private var currentReduceMotion = false
  private var animationStartTime: CFTimeInterval?
  private var animatedWidth: CGFloat?

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.masksToBounds = true
    segmentLayer.anchorPoint = .zero
    layer?.addSublayer(segmentLayer)
    applyColors()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  var slideAnimation: CABasicAnimation? {
    segmentLayer.animation(forKey: Self.animationKey) as? CABasicAnimation
  }

  var segmentFrame: CGRect {
    segmentLayer.frame
  }

  func update(color: NSColor, reduceMotion: Bool) {
    if currentColor != color {
      currentColor = color
      applyColors()
    }
    guard currentReduceMotion != reduceMotion else { return }
    currentReduceMotion = reduceMotion
    updateSegment()
  }

  override func layout() {
    super.layout()
    updateSegment()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    // AppKit can drop layer animations when it moves the view between windows.
    animatedWidth = nil
    updateSegment()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    applyColors()
  }

  private func updateSegment() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }

    let width = bounds.width
    let segmentWidth = currentReduceMotion ? width : width * Self.segmentFraction
    segmentLayer.bounds = CGRect(x: 0, y: 0, width: segmentWidth, height: bounds.height)
    segmentLayer.position = .zero

    guard width > 0, !currentReduceMotion else {
      segmentLayer.removeAnimation(forKey: Self.animationKey)
      animationStartTime = nil
      animatedWidth = nil
      return
    }
    guard animatedWidth != width || slideAnimation == nil else { return }
    animatedWidth = width

    // A fixed start time keeps the phase when a resize replaces the animation.
    let startTime = animationStartTime ?? segmentLayer.convertTime(CACurrentMediaTime(), from: nil)
    animationStartTime = startTime
    let animation = CABasicAnimation(keyPath: "position.x")
    animation.fromValue = 0
    animation.toValue = width - segmentWidth
    animation.beginTime = startTime
    animation.duration = Self.sweepDuration
    animation.autoreverses = true
    animation.repeatCount = .infinity
    animation.isRemovedOnCompletion = false
    animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    animation.preferredFrameRateRange = Self.frameRateRange
    segmentLayer.add(animation, forKey: Self.animationKey)
  }

  private func applyColors() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    effectiveAppearance.performAsCurrentDrawingAppearance {
      layer?.backgroundColor = currentColor.withAlphaComponent(Self.trackAlpha).cgColor
      segmentLayer.backgroundColor = currentColor.cgColor
    }
    CATransaction.commit()
  }
}
