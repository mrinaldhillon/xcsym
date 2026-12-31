import Foundation

/// An index of an Xcode project that `ios-lsp` keeps up to date with a language
/// server of its own, whether or not Xcode is open. xcsym only reads it: it starts
/// no program for it and writes nothing below its folder.
///
/// Found through `state.json`, one for each checkout and platform. What may be
/// relied on there, and the rules for a reader, stand in `ios-dev-tools`,
/// docs/swift-language-server.md, "other programs may read it" (format 1).
struct KeptIndex {
    let storePath: String
    /// Whether its keeper lives: a file that changed is then read within seconds.
    let isKept: Bool
    /// The files (canonical paths) the keeper still has to read. An entry of one
    /// can hold old text and be newer than the file. Empty without a keeper.
    let owed: Set<String>

    /// The folder that holds a folder for each checkout: `IOS_LSP_HOME`, when that
    /// is an absolute path, else the keeper's own.
    static let folder: String = {
        if let home = ProcessInfo.processInfo.environment["IOS_LSP_HOME"], home.hasPrefix("/") { return home }
        return NSHomeDirectory() + "/Library/Application Support/ios-dev-tools/lsp"
    }()

    /// The index kept for the project in the folder `root`: of several (one a
    /// platform) the one with a living keeper, else the one written last.
    ///
    /// The state names the `.xcodeproj`, and a caller can ask for the workspace
    /// beside it or for the folder. So the folder decides, and only where it holds
    /// several projects must the asked path be the kept one.
    static func find(projectPath: String?, root: String, in folder: String) -> KeptIndex? {
        let files = FileManager.default
        let root = IndexQuerier.canonical(root)
        let found = ((try? files.contentsOfDirectory(atPath: folder)) ?? []).compactMap { name -> (index: KeptIndex, written: Date)? in
            let file = "\(folder)/\(name)/state.json"
            guard let written = UnitTable.fileModified(file), let data = files.contents(atPath: file),
                  let state = try? JSONDecoder().decode(KeptState.self, from: data), state.format == 1,
                  access(state.indexStorePath + "/v5/units", F_OK) == 0
            else { return nil }
            let project = IndexQuerier.canonical(state.project)
            guard (project as NSString).deletingLastPathComponent == root else { return nil }
            let projects = ((try? files.contentsOfDirectory(atPath: root)) ?? []).filter { $0.hasSuffix(".xcodeproj") }
            guard projects.count < 2 || projectPath.map(IndexQuerier.canonical) == project else { return nil }
            let isKept = state.keeper.map { keeper in start(of: keeper.pid).map { abs($0 - keeper.since) < 0.001 } ?? false } ?? false
            let owed = isKept ? Set((state.owed ?? [:]).keys.map(IndexQuerier.canonical)) : []
            return (KeptIndex(storePath: state.indexStorePath, isKept: isKept, owed: owed), written)
        }
        return found.max { lhs, rhs in
            lhs.index.isKept == rhs.index.isKept ? lhs.written < rhs.written : rhs.index.isKept
        }?.index
    }

    /// When the process `pid` started, in seconds since 1970, or nil when none
    /// has that number. A number is used again; with its start it is one process.
    static func start(of pid: pid_t) -> Double? {
        var process = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, UInt32(name.count), &process, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = process.kp_proc.p_un.__p_starttime
        return Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
    }
}

/// The keys of `state.json` that a reader may rely on.
private struct KeptState: Decodable {
    struct Keeper: Decodable {
        let pid: Int32
        let since: Double
    }

    let format: Int
    let project: String
    let indexStorePath: String
    let keeper: Keeper?
    let owed: [String: Double]?
}

extension UnitTable {
    /// The table of a kept index without the entries that a later one replaced. A
    /// file that had to be read again gets a new entry beside the old one:
    /// `Old.o`, `Old~1.o`, `Old~2.o`. The old one can hold old text and still be
    /// newer than the file, and the highest number need not be the latest.
    var withoutSuperseded: UnitTable {
        var latest: [String: UnitInfo] = [:]
        for unit in units where !unit.mainFile.isEmpty {
            let output = unit.outputFile.replacing(/~\d+(?=\.[^.\/]*$)/, with: "")
            let family = "\(unit.mainFile)\u{0}\(output)"
            if latest[family].map({ $0.modified < unit.modified }) ?? true { latest[family] = unit }
        }
        return UnitTable(units: units.filter(\.mainFile.isEmpty) + latest.values)
    }
}
