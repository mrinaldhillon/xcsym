import Foundation
import MCP
import Testing
@testable import xcsym

/// The index relates a protocol to each type declared to conform to it, whether
/// or not the type implements a requirement of it.
@Suite("conformances")
struct ConformancesTests {
    private static let sources = [
        "Package.swift": """
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(name: "Lib", platforms: [.macOS(.v15)], targets: [
            .target(name: "ObjC"), .target(name: "Lib", dependencies: ["ObjC"]), .testTarget(name: "LibTests", dependencies: ["Lib"])
        ])
        """,
        "Sources/Lib/Protocols.swift": """
        public protocol Marker {}
        public protocol Fetching { func fetch(id: Int) -> String }
        public protocol Refined: Fetching {}
        public protocol Defaulted { func go() }
        extension Defaulted { public func go() {} }
        public protocol Unused {}
        public typealias Both = Marker & Fetching
        public protocol ByClause where Self: Fetching { func other() }
        public protocol ByLongClause
            where Self: AnyObject,
            Self: ByClause {}
        public protocol ByAlias where Self: Chained {}
        public typealias Chained = Both
        open class Box<Content> { public init() {} }
        public typealias Boxed = Box<any Fetching>
        public protocol Holding { associatedtype Item where Item: Fetching }
        extension Unused where Self: Fetching { func extended() {} }
        open class Solo { public init() {}; open func alone() {} }
        public protocol InBox where Self: Box<any Defaulted> {}
        """,
        "Sources/Lib/Types.swift": """
        import Observation
        public class Base: Marker, Fetching { public func fetch(id: Int) -> String { "" } }
        public class Has { public func fetch(id: Int) -> String { "" } }
        public class Inherits: Has, Fetching {}
        public struct Aliased: Both { public func fetch(id: Int) -> String { "a" } }
        public struct Refines: Refined { public func fetch(id: Int) -> String { "r" } }
        public struct Clause: ByClause { public func fetch(id: Int) -> String { "c" }; public func other() {} }
        public final class LongClause: ByLongClause { public func fetch(id: Int) -> String { "l" }; public func other() {} }
        public struct ClauseAlias: ByAlias { public func fetch(id: Int) -> String { "a" } }
        public final class NotOne: Boxed {}
        public struct Holder: Holding { public typealias Item = Base }
        public struct UsesDefault: Defaulted {}
        public enum Case: Marker { case one }
        public struct Outer { public struct Late {} }
        @Observable public final class Watched { public var value = 1 }
        public final class Boxing: Box<any Defaulted>, InBox {}
        """,
        "Sources/Lib/Extensions.swift": """
        extension Outer.Late: Marker {}
        extension Array: Marker where Element: Marker {}
        """,
        "Sources/ObjC/include/Thing.h": """
        @import Foundation;
        @protocol Tagged <NSObject>
        @end
        @interface Thing : NSObject
        @end
        @interface Thing (Extra) <Tagged>
        @end
        """,
        "Sources/ObjC/Thing.m": "#import \"Thing.h\"\n@implementation Thing\n@end\n",
        "Tests/LibTests/LibTests.swift": "import Testing\n@testable import Lib\n@Test func base() { #expect(Base().fetch(id: 1).isEmpty) }\n"
    ]

    /// The package above, built once for the suite.
    private static let fixture = Result { try build() }

    private static func build() throws -> BuiltIndex {
        let root = FixtureBuilder.temporaryRoot.appendingPathComponent("xcsym-conformances-\(UUID().uuidString)")
        for (path, text) in sources { try write(text, to: root.appendingPathComponent(path)) }
        return try FixtureBuilder.buildSPMIndex(
            packagePath: root, sourceDir: root.appendingPathComponent("Sources/Lib"), reuseScratch: nil, buildTests: true
        )
    }

    private static func write(_ text: String, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    @Test("every type declared to conform is found, by any route, and nothing else", arguments: [
        ("Marker", ["Aliased Types.swift:5", "Array Extensions.swift:2", "Base Types.swift:2", "Case Types.swift:13", "ClauseAlias Types.swift:9", "Late Types.swift:14"]),
        ("Fetching", ["Aliased Types.swift:5", "Base Types.swift:2", "Clause Types.swift:7", "ClauseAlias Types.swift:9", "Inherits Types.swift:4", "LongClause Types.swift:8",
                      "Refines Types.swift:6"]),
        ("Refined", ["Refines Types.swift:6"]),
        ("Defaulted", ["UsesDefault Types.swift:12"]),
        ("Tagged", ["Thing Thing.m:2"]),
        ("Unused", [])
    ])
    func conformers(of name: String, expected: [String]) async throws {
        let querier = try await IndexQuerier.open(storePath: Self.fixture.get().storePath)
        let usr = try #require(querier.findSymbol(symbolName: name).first { $0.kind == "protocol" }?.usr)
        let found = querier.findConformances(usr: usr).map { "\($0.symbolName) \(($0.path as NSString).lastPathComponent):\($0.line)" }
        #expect(found.sorted() == expected)
    }

    @Test("a protocol of the SDK is answered with the project's types alone, also one a macro makes conform")
    func conformersOfAnSDKProtocol() async throws {
        let querier = try await IndexQuerier.open(storePath: Self.fixture.get().storePath)
        #expect(querier.findConformances(usr: "s:11Observation10ObservableP").map(\.symbolName) == ["Watched"])
    }

    @Test("an answer has at most maxResults rows, and says how many there are")
    func rowsAreCapped() async throws {
        let built = try Self.fixture.get()
        let querier = try await IndexQuerier.open(storePath: built.storePath)
        let usr = try #require(querier.findSymbol(symbolName: "Marker").first { $0.kind == "protocol" }?.usr)
        let answer = await Dispatcher.handle(name: "find_conformances", arguments: [
            "usr": .string(usr), "indexStorePath": .string(built.storePath), "maxResults": .int(2)
        ], processor: RequestProcessor())
        guard case let .text(text, _, _) = answer.content.first else { return #expect(Bool(false), "no text") }
        #expect(text.contains("Found 6 conformance(s)"))
        #expect(text.components(separatedBy: "\n").filter { $0.hasPrefix("  ") }.count == 2)
        #expect(text.contains("Increase maxResults to see all 6"))
    }

    @Test("an empty answer names the files that mention the symbol and that the index has not read", arguments: [
        ("find_conformances", "Unused", "No conformances found"), ("find_overrides", "alone()", "No overrides found")
    ])
    func unreadFiles(tool: String, symbol: String, answered: String) async throws {
        let built = try Self.build()
        let sources = URL(fileURLWithPath: built.sourceDir)
        let root = sources.deletingLastPathComponent().deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.write("struct Loose: Unused { func alone() {} }\n", to: root.appendingPathComponent("Extra/Loose.swift"))
        try Self.write("extension Outer: Unused { func alone() {} }\n", to: sources.appendingPathComponent("Extensions.swift"))
        let querier = try await IndexQuerier.open(storePath: built.storePath)
        let usr = try #require(querier.findSymbol(symbolName: symbol).first?.usr)
        let answer = await Dispatcher.handle(name: tool, arguments: [
            "usr": .string(usr), "projectPath": .string(root.path), "indexStorePath": .string(built.storePath)
        ], processor: RequestProcessor())
        guard case let .text(text, _, _) = answer.content.first else { return #expect(Bool(false), "no text") }
        #expect(text.contains(answered))
        #expect(text.contains("and mentioning '\(RenamePlanner.baseName(of: symbol))': Extensions.swift. The index lacks what was added there."))
        #expect(!text.contains("Their lines in this answer"))
        #expect(text.contains("Extra/Loose.swift"))
    }
}
