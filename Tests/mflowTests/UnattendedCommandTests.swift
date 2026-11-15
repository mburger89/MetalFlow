import Foundation
import Testing
import MetalFlowCore
@testable import mflow

@Suite struct UnattendedCommandTests {
    private func run(_ status: RunStatus, unattended: UnattendedPolicy?) -> Run {
        Run(id: RunID(rawValue: "ID1"), flow: BuiltinFlows.fixGitHubIssue, title: "Fix #7", repo: URL(fileURLWithPath: "/repo"),
            baseBranch: "main", branch: "mflow/7", worktree: URL(fileURLWithPath: "/wt"), status: status, unattended: unattended)
    }

    @Test func parsesEachPolicy() throws {
        for policy in UnattendedPolicy.allCases {
            #expect(try parseArguments(["--unattended", policy.rawValue]).unattended == policy)
        }
        #expect(try parseArguments(["7"]).unattended == nil)
    }

    @Test func aBadValueIsAUsageError() {
        for args in [["--unattended", "sometimes"], ["--unattended"]] {
            var message: String?
            do { _ = try parseArguments(args) } catch let e as UsageError { message = e.message } catch {}
            #expect(message != nil)
            if message != nil {
                let report = failureReport(UsageError(message: message ?? ""))
                #expect(report.code == 64)
            }
        }
    }

    @Test func followUpRejectsTheOption() throws {
        let a = try parseArguments(["--unattended", "auto"])
        #expect(throws: UsageError.self) { try rejectOptions(a, for: "follow-up") }
    }

    @Test func aParkedUnattendedRunExits75() {
        #expect(exitCode(for: run(.needsYou, unattended: .park)) == 75)
        #expect(exitCode(for: run(.needsYou, unattended: .auto)) == 75)
    }

    @Test func withoutTheFlagNeedsYouExitsZero() {
        #expect(exitCode(for: run(.needsYou, unattended: nil)) == 0)
    }

    @Test func otherEndsKeepTheirCodes() {
        #expect(exitCode(for: run(.failed("x"), unattended: .fail)) == 1)
        #expect(exitCode(for: run(.cancelled, unattended: .park)) == 1)
        #expect(exitCode(for: run(.completed, unattended: .park)) == 0)
        #expect(exitCode(for: run(.merged("a"), unattended: .auto)) == 0)
    }

    @Test func showPrintsThePolicy() {
        #expect(runSummary(run(.running, unattended: .auto)).contains("unattended: auto"))
        #expect(!runSummary(run(.running, unattended: nil)).contains { $0.hasPrefix("unattended:") })
    }

    @Test func usageDocumentsTheFlagAndExit75() {
        #expect(usageText.contains("--unattended park|auto|fail"))
        #expect(usageText.contains("75"))
    }
}
