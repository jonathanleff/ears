import Foundation
import Testing

/// How long app tests wait for asynchronous work they started. These tests run on the
/// main actor beside dozens of AppKit editor, layout and snapshot tests, which together
/// keep the main thread busy for several seconds at the start of a parallel run. A
/// waiting test gets no turn meanwhile, so a single 10 ms sleep can return seconds late
/// and a short wall-clock deadline expires before the condition is checked again. The
/// work being waited for takes milliseconds; the deadline only bounds a real hang.
let appTestWaitTimeout: Duration = .seconds(30)

/// Polls `condition` every 10 ms until it holds. On timeout it records an issue at the
/// caller and returns, so the test fails at the wait instead of carrying on in the wrong
/// state and failing later for a reason that hides the cause.
@MainActor
func waitUntil(
    timeout: Duration = appTestWaitTimeout,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @MainActor () async throws -> Bool
) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while try await !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("Condition was not met within \(timeout).", sourceLocation: sourceLocation)
            return
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor
@Test func waitUntilRecordsAnIssueWhenTheConditionNeverHolds() async throws {
    try await withKnownIssue {
        try await waitUntil(timeout: .milliseconds(50)) { false }
    }
}
