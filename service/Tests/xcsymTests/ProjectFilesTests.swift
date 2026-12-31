import Foundation
import Testing
@testable import xcsym

/// The project's files where git does not list them.
@Suite("Project files without git")
struct ProjectFilesTests {
    /// The sources listed for `project`, a folder below a new one in which
    /// `prepare` has run.
    private static func sources(_ project: String, prepare: (URL) throws -> Void) throws -> [String] {
        let root = FixtureBuilder.temporaryRoot.appendingPathComponent("xcsym-files-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent(project)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("App"), withIntermediateDirectories: true)
        try "let one = 1\n".write(to: folder.appendingPathComponent("App/One.swift"), atomically: true, encoding: .utf8)
        try prepare(root)
        return ProjectFiles(under: folder.path).sources.map { Coverage.relative($0, to: folder.path) }
    }

    @Test("a link to a folder is not followed, a link to a file is listed")
    func links() throws {
        let sources = try Self.sources("Project") { root in
            let app = root.appendingPathComponent("Project/App").path
            try FileManager.default.createSymbolicLink(atPath: app + "/back", withDestinationPath: "..")
            try FileManager.default.createSymbolicLink(atPath: app + "/Two.swift", withDestinationPath: "One.swift")
        }
        #expect(sources == ["App/One.swift", "App/Two.swift"])
    }

    @Test("a project in a folder that the repository around it ignores has its files listed")
    func ignoredFolder() throws {
        let sources = try Self.sources("build/Project") { root in
            try NestedWorktreeTests.git(["init", "-q"], in: root)
            try "build/\n".write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        }
        #expect(sources == ["App/One.swift"])
    }

    @Test("ignored files in a repository without other Swift files stay left out")
    func ignoredFiles() throws {
        let sources = try Self.sources("Project") { root in
            let project = root.appendingPathComponent("Project")
            try NestedWorktreeTests.git(["init", "-q"], in: project)
            try "App/\n".write(to: project.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        }
        #expect(sources.isEmpty)
    }
}
