import Foundation
import MCP
import Testing
@testable import xcsym

/// A file can hold a use that the index read too early to know: it was read
/// before the symbol was declared, or it gained its first use since. The answer
/// names the place, and a rename plan holds it.
@Suite("Uses the index read too early", .serialized)
struct MissedUsesTests {
    private static let use = "func early() -> Int { late() }\nfunc other(late: Int) -> Int { late }\n"

    /// A package of `Late.swift` and `Use.swift`, indexed; then `change` runs on
    /// its sources and its index store, and both tools are asked about `late()`.
    private static func answers(
        late: String, change: (_ sources: URL, _ store: String) throws -> Void
    ) async throws -> (references: String, plan: RenamePlan) {
        let root = FixtureBuilder.temporaryRoot.appendingPathComponent("xcsym-missed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let sources = root.appendingPathComponent("Sources/Lib")
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        let files = [
            root.appendingPathComponent("Package.swift"): """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name: "Lib", targets: [.target(name: "Lib")])

            """,
            sources.appendingPathComponent("Late.swift"): late,
            sources.appendingPathComponent("Use.swift"): "func early() -> Int { 1 }\n"
        ]
        for (file, text) in files { try text.write(to: file, atomically: true, encoding: .utf8) }
        let built = try FixtureBuilder.buildSPMIndex(packagePath: root, sourceDir: sources, reuseScratch: nil)
        defer { built.cleanup() }
        try change(sources, built.storePath)

        let processor = RequestProcessor()
        let symbols = await processor.handle(Request(op: "findSymbol", indexStorePath: built.storePath, symbolName: "late()"))
        let usr = try #require(symbols.symbols?.first?.usr)
        let references = await StalenessTests.text(Dispatcher.handle(
            name: "find_references",
            arguments: [
                "usr": .string(usr), "projectPath": .string(root.path), "indexStorePath": .string(built.storePath)
            ],
            processor: processor
        ))
        let plan = await processor.handle(Request(
            op: "planRename", projectPath: root.path, indexStorePath: built.storePath, usr: usr, newName: "later"
        ))
        return try (references, #require(plan.renamePlan))
    }

    private static func expectUse(_ answers: (references: String, plan: RenamePlan)) {
        #expect(answers.references.contains("where the index has no symbol at 1 more place: Sources/Lib/Use.swift:1:23."))
        let uses = answers.plan.ranges.filter { $0.path.hasSuffix("/Use.swift") }
        #expect(uses.map { "\($0.line):\($0.column)" } == ["1:23"])
        #expect(uses.map(\.tier) == [.yellowDisagreement])
        #expect(uses.map(\.reasons) == [[.notInIndex]])
    }

    @Test("a use in a file the index read before the function was declared is named, with no file changed since")
    func readBeforeDeclaration() async throws {
        let answers = try await Self.answers(late: "func soon() -> Int { 1 }\n") { sources, store in
            // The index has read `Use.swift`, by the dates. Then `late()` is
            // declared, and a build without `Use.swift` reads that file alone. It is
            // for the simulator, so that its unit has a name of its own.
            let file = sources.appendingPathComponent("Use.swift")
            try "func late() -> Int { 1 }\n"
                .write(to: sources.appendingPathComponent("Late.swift"), atomically: true, encoding: .utf8)
            try FileManager.default.removeItem(at: file)
            let package = sources.deletingLastPathComponent().deletingLastPathComponent()
            let later = try FixtureBuilder.buildSPMIndex(
                packagePath: package, sourceDir: sources, reuseScratch: nil,
                triple: "arm64-apple-ios27.3-simulator", sdk: "iphonesimulator"
            )
            defer { later.cleanup() }
            try FixtureBuilder.mergeStore(later.storePath, into: store)
            try Self.use.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: file.path)
        }
        #expect(!answers.references.contains(Dispatcher.staleHeader), "guard: no other note names a file")
        Self.expectUse(answers)
    }

    @Test("the first use in a file that changed since the index read it is named")
    func firstUseInChangedFile() async throws {
        try await Self.expectUse(Self.answers(late: "func late() -> Int { 1 }\n") { sources, _ in
            try Self.use.write(to: sources.appendingPathComponent("Use.swift"), atomically: true, encoding: .utf8)
        })
    }
}
