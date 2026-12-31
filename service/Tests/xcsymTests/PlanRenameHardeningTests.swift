import Foundation
import MCP
import Testing
@testable import xcsym

/// plan_rename's tiers say which ranges can be applied as they stand (#10).
/// A range is green only when the old name stands at that line and column of
/// the file as it is now.
@Suite("plan_rename hardening", .serialized)
struct PlanRenameHardeningTests {
    /// Ranges of the plan in `result`, as JSON objects.
    static func ranges(_ text: String) throws -> [[String: Any]] {
        let start = try #require(text.range(of: "```json\n"))
        let end = try #require(text.range(of: "\n```", range: start.upperBound ..< text.endIndex))
        let json = try JSONSerialization.jsonObject(with: Data(text[start.upperBound ..< end.lowerBound].utf8))
        return try #require((json as? [String: Any])?["ranges"] as? [[String: Any]])
    }

    static func plan(_ store: String, _ processor: RequestProcessor) async throws -> String {
        let symbols = await processor.handle(Request(op: "findSymbol", indexStorePath: store, symbolName: "fetchUser(id:)"))
        let usr = try #require(symbols.symbols?.first?.usr)
        return await StalenessTests.text(Dispatcher.handle(
            name: "plan_rename",
            arguments: ["usr": .string(usr), "newName": .string("loadUser"), "indexStorePath": .string(store)],
            processor: processor
        ))
    }

    @Test("a range whose line no longer holds the name is red, with the reason")
    func shiftedRangeIsRed() async throws {
        let package = try FixtureBuilder.copyCanaryPackage()
        defer { try? FileManager.default.removeItem(at: package) }
        let sources = package.appendingPathComponent("Sources/CanaryApp")
        let built = try FixtureBuilder.buildSPMIndex(packagePath: package, sourceDir: sources, reuseScratch: nil)
        defer { built.cleanup() }
        let file = sources.appendingPathComponent("UserService.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        try ("// one\n// two\n// three\n" + source).write(to: file, atomically: true, encoding: .utf8)

        let text = try await Self.plan(built.storePath, RequestProcessor())
        let shifted = try Self.ranges(text).filter { ($0["path"] as? String)?.hasSuffix("/UserService.swift") == true }
        #expect(!shifted.isEmpty)
        for range in shifted {
            #expect(range["tier"] as? String == "red-stale")
            #expect((range["reasons"] as? [String])?.contains("name_not_at_range") == true)
        }
    }

    @Test("a plan with nothing to warn of has green ranges and no note")
    func plainPlan() async throws {
        let package = try FixtureBuilder.copyCanaryPackage()
        defer { try? FileManager.default.removeItem(at: package) }
        let sources = package.appendingPathComponent("Sources/CanaryApp")
        let built = try FixtureBuilder.buildSPMIndex(packagePath: package, sourceDir: sources, reuseScratch: nil)
        defer { built.cleanup() }

        let text = try await Self.plan(built.storePath, RequestProcessor())
        #expect(!text.contains("⚠️"))
        let tiers = try Set(Self.ranges(text).compactMap { $0["tier"] as? String })
        #expect(tiers == ["green-indexstore"])
    }
}
