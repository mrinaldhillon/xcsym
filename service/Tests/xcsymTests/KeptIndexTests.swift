import Foundation
import MCP
import Testing
@testable import xcsym

/// The index another program keeps up to date for an Xcode project: found
/// through its `state.json`, read beside Xcode's, and waited for while files
/// are still to be read.
@Suite("Kept index")
struct KeptIndexTests {
    /// A project folder with one source file, two index stores and a
    /// `state.json`, in a throwaway folder outside git.
    private struct Lab {
        let top: URL
        var project: URL { top.appendingPathComponent("App/App.xcodeproj") }
        var source: URL { top.appendingPathComponent("App/Sources/Old.swift") }
        var xcodeStore: String { top.appendingPathComponent("DerivedData/App-abc/Index.noindex/DataStore").path }
        var keptFolder: URL { top.appendingPathComponent("kept") }
        var keptStore: String { keptFolder.appendingPathComponent("App-1-iphone/index-store").path }

        init() throws {
            // The state file names real paths.
            top = FixtureBuilder.temporaryRoot.resolvingSymlinksInPath().appendingPathComponent("xcsym-kept-\(UUID().uuidString)")
            for folder in [project, source.deletingLastPathComponent(), URL(fileURLWithPath: keptStore)] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
        }

        /// `old()` below `lines` empty lines, and its use one line further down.
        func write(_ lines: Int, more: String = "") throws {
            try (String(repeating: "\n", count: lines) + "func old() {}\nfunc use() { old() }\n" + more)
                .write(to: source, atomically: true, encoding: .utf8)
        }

        /// Compile the source into `store`, as the object file `output`.
        func index(into store: String, output: String = "Old.o") throws {
            let objects = top.appendingPathComponent("objects")
            try FileManager.default.createDirectory(at: objects, withIntermediateDirectories: true)
            let compiled = runCommand("/usr/bin/xcrun", args: [
                "swiftc", "-c", source.path, "-module-name", "App", "-o", objects.appendingPathComponent("\(UUID().uuidString).o").path,
                "-index-store-path", store, "-index-unit-output-path", objects.appendingPathComponent(output).path
            ])
            try #require(compiled != nil)
        }

        /// Mark the source changed `seconds` ago.
        func date(secondsAgo seconds: TimeInterval) throws {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-seconds)], ofItemAtPath: source.path)
        }

        func state(
            format: Int = 1, project: URL? = nil, folder: String = "App-1-iphone", store: String? = nil,
            keeper: (pid: Int32, since: Double)? = nil, owes: Bool = false
        ) throws {
            var state: [String: Any] = [
                "format": format, "project": (project ?? self.project).path, "indexStorePath": store ?? keptStore, "stale": ["x": 1]
            ]
            if let keeper { state["keeper"] = ["pid": Int(keeper.pid), "since": keeper.since] }
            if owes { state["owed"] = [source.path: Date().timeIntervalSince1970] }
            try FileManager.default.createDirectory(atPath: (store ?? keptStore) + "/v5/units", withIntermediateDirectories: true)
            let file = keptFolder.appendingPathComponent("\(folder)/state.json")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: state).write(to: file, options: .atomic)
        }

        func processor(patience: Duration = .seconds(3)) -> RequestProcessor {
            RequestProcessor(keptFolder: keptFolder.path, patience: patience)
        }

        /// What find_references says of `name`, and the lines it gives.
        func ask(_ processor: RequestProcessor, name: String = "old()", store: Bool = true) async -> (text: String, lines: [Int]) {
            var arguments: [String: Value] = ["symbolName": .string(name), "projectPath": .string(project.path)]
            if store { arguments["indexStorePath"] = .string(xcodeStore) }
            let text = await StalenessTests.text(Dispatcher.handle(name: "find_references", arguments: arguments, processor: processor))
            let lines = text.matches(of: /Old\.swift:(\d+):/).compactMap { Int($0.output.1) }
            return (text, Set(lines).sorted())
        }

        func remove() { try? FileManager.default.removeItem(at: top) }
    }

    /// This process, which lives, as the keeper.
    private static func thisProcess() throws -> (pid: Int32, since: Double) {
        try (getpid(), #require(KeptIndex.start(of: getpid())))
    }

    @Test("a file that Xcode's index is behind on is answered from the kept index, without a note")
    func answersForXcode() async throws {
        let lab = try Lab()
        defer { lab.remove() }
        try lab.write(0)
        try lab.index(into: lab.xcodeStore)
        try lab.write(5)
        try lab.index(into: lab.keptStore)
        try lab.state()

        let answer = await lab.ask(lab.processor())
        #expect(answer.lines == [6, 7])
        #expect(!answer.text.contains(Dispatcher.staleHeader))
    }

    @Test("without an index of Xcode's, the kept one answers alone")
    func answersAlone() async throws {
        let lab = try Lab()
        defer { lab.remove() }
        try lab.write(0)
        try lab.index(into: lab.keptStore)
        try lab.state()

        #expect(await lab.ask(lab.processor(), store: false).lines == [1, 2])
    }

    @Test("of a file's numbered entries only the latest answers, though all are newer than the file")
    func latestEntryAnswers() async throws {
        let lab = try Lab()
        defer { lab.remove() }
        try lab.write(9)
        try lab.index(into: lab.xcodeStore)
        try lab.index(into: lab.keptStore, output: "Old~2.o")
        try lab.write(3)
        try lab.index(into: lab.keptStore, output: "Old~1.o")
        try lab.date(secondsAgo: 3600)
        // Xcode's entry is of the old text too, and is behind the file.
        try FileManager.default.removeItem(atPath: lab.xcodeStore + "/v5/units")
        try FileManager.default.createDirectory(atPath: lab.xcodeStore + "/v5/units", withIntermediateDirectories: true)
        try lab.state()

        #expect(await lab.ask(lab.processor()).lines == [4, 5])
    }

    @Test("an answer waits for a file that is being read")
    func waitsForReading() async throws {
        let lab = try Lab()
        defer { lab.remove() }
        try lab.write(0)
        try lab.index(into: lab.xcodeStore)
        try lab.index(into: lab.keptStore)
        try lab.write(5)
        let keeper = try Self.thisProcess()
        try lab.state(keeper: keeper, owes: true)

        async let answer = lab.ask(lab.processor(patience: .seconds(600)))
        try await Task.sleep(for: .milliseconds(300))
        try lab.index(into: lab.keptStore)
        try lab.state(keeper: keeper)
        let (text, lines) = await answer
        #expect(lines == [6, 7])
        #expect(!text.contains(Dispatcher.staleHeader))
    }

    @Test("a file that is not read in time is named, though its entry looks current")
    func namesWhatIsOwed() async throws {
        let lab = try Lab()
        defer { lab.remove() }
        try lab.write(0)
        try lab.index(into: lab.xcodeStore)
        try lab.index(into: lab.keptStore)
        try lab.state(keeper: Self.thisProcess(), owes: true)
        #expect(await lab.ask(lab.processor(patience: .milliseconds(200))).text.contains(Dispatcher.staleHeader))
    }

    @Test("a file waited for in vain is not waited for again until it changes")
    func waitsOnce() async throws {
        let lab = try Lab()
        defer { lab.remove() }
        try lab.write(0)
        try lab.index(into: lab.keptStore)
        try lab.state(keeper: Self.thisProcess(), owes: true)
        let querier = try await IndexQuerier.open(storePath: lab.keptStore)
        let look = {
            let kept = KeptIndex.find(projectPath: nil, root: lab.project.deletingLastPathComponent().path, in: lab.keptFolder.path)
            try querier.refresh(kept: kept)
            return querier.awaited()
        }
        let owed = try look()
        #expect(owed.count == 1)
        querier.giveUp(owed)
        #expect(try look().isEmpty)

        // Newer than its entry now, and not owed yet.
        try lab.state(keeper: Self.thisProcess())
        #expect(try look().isEmpty)
        try StoreKindTests.touch(lab.source)
        #expect(try look().count == 1)
        try lab.state()
        #expect(try look().isEmpty, "no keeper, nothing to wait for")
    }

    /// An answer that did wait would take ten minutes.
    @Test("nothing is waited for, and nothing owed, once the keeper is gone", .timeLimit(.minutes(5)))
    func deadKeeper() async throws {
        let lab = try Lab()
        defer { lab.remove() }
        try lab.write(0)
        try lab.index(into: lab.xcodeStore)
        try lab.index(into: lab.keptStore)
        let keeper = try Self.thisProcess()
        // The number is in use again, by a process that started at another time.
        try lab.state(keeper: (keeper.pid, keeper.since - 60), owes: true)

        let answer = await lab.ask(lab.processor(patience: .seconds(600)))
        #expect(answer.lines == [1, 2])
        #expect(!answer.text.contains(Dispatcher.staleHeader))
    }

    @Test("a name that is new in a changed file is not said to be missing without naming the file")
    func newNameInChangedFile() async throws {
        let lab = try Lab()
        defer { lab.remove() }
        try lab.write(0)
        try lab.index(into: lab.xcodeStore)
        try lab.write(0, more: "func added() {}\n")

        let references = await lab.ask(lab.processor(), name: "added()").text
        #expect(references.contains("No references found") && references.contains("Old.swift"))
        let symbols = await StalenessTests.text(Dispatcher.handle(
            name: "find_symbol",
            arguments: [
                "symbolName": .string("added"), "projectPath": .string(lab.project.path), "indexStorePath": .string(lab.xcodeStore)
            ],
            processor: lab.processor()
        ))
        #expect(symbols.contains("Old.swift"))
    }

    @Test("status names the kept index and whether it is being kept")
    func statusNamesIt() async throws {
        let lab = try Lab()
        defer { lab.remove() }
        try lab.write(0)
        try lab.index(into: lab.xcodeStore)
        try lab.index(into: lab.keptStore)
        let arguments: [String: Value] = [
            "projectPath": .string(lab.project.path), "indexStorePath": .string(lab.xcodeStore)
        ]
        try lab.state(keeper: Self.thisProcess())
        let kept = await StalenessTests.text(Dispatcher.handle(name: "status", arguments: arguments, processor: lab.processor()))
        #expect(kept.contains("Also read: \(lab.keptStore)") && kept.contains("kept up to date by a language server"))
        try lab.state()
        let left = await StalenessTests.text(Dispatcher.handle(name: "status", arguments: arguments, processor: lab.processor()))
        #expect(left.contains("no language server keeps it now"))
    }

    // MARK: - Finding it

    @Test("it is found by the project's folder; with several projects there, only for the one asked")
    func matching() throws {
        let lab = try Lab()
        defer { lab.remove() }
        try lab.state()
        let root = lab.project.deletingLastPathComponent()
        let find = { (path: String?) in KeptIndex.find(projectPath: path, root: root.path, in: lab.keptFolder.path)?.storePath }
        let workspace = root.appendingPathComponent("App.xcworkspace").path
        #expect(find(lab.project.path) == lab.keptStore)
        #expect(find(workspace) == lab.keptStore)
        #expect(find(nil) == lab.keptStore)
        #expect(KeptIndex.find(projectPath: nil, root: lab.top.path, in: lab.keptFolder.path) == nil)

        try FileManager.default.createDirectory(at: root.appendingPathComponent("Other.xcodeproj"), withIntermediateDirectories: true)
        #expect(find(lab.project.path) == lab.keptStore)
        #expect(find(workspace) == nil)
        #expect(find(root.appendingPathComponent("Other.xcodeproj").path) == nil)
    }

    @Test("a state file of another format is not used, and of two folders the one with a living keeper is")
    func choosing() throws {
        let lab = try Lab()
        defer { lab.remove() }
        let root = lab.project.deletingLastPathComponent().path
        let find = { KeptIndex.find(projectPath: nil, root: root, in: lab.keptFolder.path) }
        try lab.state(format: 2)
        #expect(find() == nil)

        let mac = lab.keptFolder.appendingPathComponent("App-1-mac/index-store").path
        try lab.state(folder: "App-1-mac", store: mac, keeper: Self.thisProcess())
        try lab.state()
        #expect(find()?.storePath == mac)
        #expect(find()?.isKept == true)
        try lab.state(folder: "App-1-mac", store: mac)
        try lab.state()
        #expect(find()?.storePath == lab.keptStore)
        #expect(find()?.isKept == false)
    }

    // MARK: - Numbered entries

    @Test("numbered entries are one family only for one source file and one folder")
    func families() {
        let unit = { (output: String, main: String, at: TimeInterval) in
            UnitInfo(
                name: output, outputFile: output, mainFile: main, moduleName: "App",
                isSystem: false, modified: Date(timeIntervalSince1970: at)
            )
        }
        let table = UnitTable(units: [
            unit("/App/Old.o", "/Old.swift", 10), unit("/App/Old~1.o", "/Old.swift", 30), unit("/App/Old~54.o", "/Old.swift", 20),
            unit("/Tests/Old.o", "/Old.swift", 5), unit("/App/Old~3.o", "/Old~3.swift", 40),
            unit("/x.pcm", "", 1), unit("/x~1.pcm", "", 2)
        ])
        #expect(Set(table.withoutSuperseded.units.map(\.outputFile)) == [
            "/App/Old~1.o", "/Tests/Old.o", "/App/Old~3.o", "/x.pcm", "/x~1.pcm"
        ])
    }
}
