import Foundation
import Testing
@testable import xcsym

/// End-to-end wiring tests for `RequestProcessor.handle(.planRename)`.
///
/// The planner's own logic has its unit tests in `RenamePlannerTests`.
@Suite("RequestProcessor.planRename", .serialized)
struct RequestProcessorTests {
    @Test("planRename answers with a plan for the canary fixture")
    func planRenameOnCanary() async throws {
        let fixture = try FixtureBuilder.buildCanaryIndex()
        let packageRoot = URL(fileURLWithPath: fixture.sourceDir)
            .deletingLastPathComponent() // Sources/CanaryApp -> Sources
            .deletingLastPathComponent() // Sources -> package root

        // Resolve UserService's USR by first looking up the symbol.
        let processor = RequestProcessor()
        let lookup = await processor.handle(Request(
            op: "findSymbol",
            indexStorePath: fixture.storePath,
            symbolName: "UserService"
        ))
        let userServiceUSR = try #require(lookup.symbols?.first?.usr)

        let response = await processor.handle(Request(
            op: "planRename",
            projectPath: packageRoot.path,
            indexStorePath: fixture.storePath,
            usr: userServiceUSR,
            newName: "AccountService"
        ))

        let plan = try #require(response.renamePlan)
        #expect(plan.refusal == nil)
        #expect(!plan.ranges.isEmpty)
        #expect(plan.warnings.isEmpty)
        #expect(plan.summary.greenIndexstore == plan.ranges.count)
    }

    @Test("planRename returns a refusal on an invalid identifier")
    func refusal() async throws {
        let fixture = try FixtureBuilder.buildCanaryIndex()
        let processor = RequestProcessor()

        let response = await processor.handle(Request(
            op: "planRename",
            indexStorePath: fixture.storePath,
            usr: "s:irrelevant",
            newName: "class" // Swift keyword -> invalid_identifier refusal
        ))

        let plan = try #require(response.renamePlan)
        #expect(plan.refusal?.reason == "invalid_identifier")
        #expect(plan.ranges.isEmpty)
        #expect(plan.warnings.isEmpty)
    }
}
