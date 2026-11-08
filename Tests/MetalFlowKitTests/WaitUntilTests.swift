import Testing

@MainActor
@Suite struct WaitUntilTests {
    @Test func reportsFalseAtTheDeadline() async {
        let held = await pollUntil(timeout: .milliseconds(10)) { false }
        #expect(!held)
    }

    @Test func returnsAsSoonAsTheConditionHolds() async {
        var calls = 0
        let held = await pollUntil(timeout: .seconds(5)) {
            calls += 1
            return calls == 3
        }
        #expect(held && calls == 3)
    }
}
