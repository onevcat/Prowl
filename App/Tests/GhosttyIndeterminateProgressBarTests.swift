import AppKit
import Testing

@testable import Prowl

@MainActor
struct GhosttyIndeterminateProgressBarTests {
  private func makeBar(width: CGFloat) -> GhosttyIndeterminateProgressBarView {
    let bar = GhosttyIndeterminateProgressBarView(frame: CGRect(x: 0, y: 0, width: width, height: 2))
    bar.layout()
    return bar
  }

  @Test func segmentSlidesAcrossTheRemainingWidth() throws {
    let bar = makeBar(width: 400)

    let animation = try #require(bar.slideAnimation)
    #expect(bar.segmentFrame == CGRect(x: 0, y: 0, width: 100, height: 2))
    #expect(animation.fromValue as? CGFloat == 0)
    #expect(animation.toValue as? CGFloat == 300)
    #expect(animation.repeatCount == .infinity)
    #expect(animation.preferredFrameRateRange == GhosttyIndeterminateProgressBarView.frameRateRange)
  }

  @Test func resizeUpdatesTheTravelAndKeepsThePhase() throws {
    let bar = makeBar(width: 400)
    let start = try #require(bar.slideAnimation).beginTime

    bar.setFrameSize(CGSize(width: 800, height: 2))
    bar.layout()

    let animation = try #require(bar.slideAnimation)
    #expect(animation.toValue as? CGFloat == 600)
    #expect(animation.beginTime == start)
  }

  @Test func layoutWithTheSameWidthKeepsTheAnimation() throws {
    let bar = makeBar(width: 400)
    let animation = try #require(bar.slideAnimation)

    bar.layout()

    #expect(bar.slideAnimation === animation)
  }

  @Test func reduceMotionShowsAStaticFullWidthBar() {
    let bar = makeBar(width: 400)

    bar.update(color: .controlAccentColor, reduceMotion: true)
    #expect(bar.slideAnimation == nil)
    #expect(bar.segmentFrame.width == 400)

    bar.update(color: .controlAccentColor, reduceMotion: false)
    #expect(bar.slideAnimation != nil)
    #expect(bar.segmentFrame.width == 100)
  }

  @Test func emptyWidthHasNoAnimation() {
    #expect(makeBar(width: 0).slideAnimation == nil)
  }
}
