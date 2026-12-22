import Testing

struct TestWaitingTests {
  @Test func aLongWaitSleepsBetweenPolls() async {
    var polls = 0
    await withKnownIssue {
      await waitUntil(minimumPolls: 10, timeout: .milliseconds(200)) {
        polls += 1
        return false
      }
    }
    // One poll in 5 ms gives about 50 polls. A wait that only yields makes thousands.
    #expect(polls >= 10)
    #expect(polls <= 60)
  }
}
