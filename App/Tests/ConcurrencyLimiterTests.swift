import Testing

@testable import Prowl

struct ConcurrencyLimiterTests {
  private struct Failure: Error {}

  @Test func aFailedOperationReleasesItsSlot() async throws {
    let limiter = ConcurrencyLimiter(limit: 1)
    await #expect(throws: Failure.self) {
      try await limiter.run { throw Failure() }
    }
    #expect(await limiter.run { 1 } == 1)
  }
}
