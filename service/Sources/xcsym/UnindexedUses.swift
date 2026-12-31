import Foundation
import IndexStoreDB
import Synchronization

/// Uses of a symbol that its plan misses because the index does: the compiler
/// leaves some out (a typed error in a function type), and holds none under an
/// `#if` that was not compiled or in a file of no target. Found by reading the
/// project's Swift sources for the name, without the places where the index has
/// a symbol of that name.
///
/// In code the index has read it holds every use of a function, a variable or a
/// member, and any other such word is a label or a local name. In code it has not
/// read, each word that can be a use counts, told from labels, parameters and
/// local names by the syntax: a file of no target, an `#if` branch the index has no
/// symbol in, a file read before the index knew the symbol, and one that changed
/// since and has no use in the index.
enum UnindexedUses {
    private static let types: Set<IndexSymbolKind> = [.class, .struct, .enum, .protocol, .typealias]
    private static let values: Set<IndexSymbolKind> = [
        .instanceProperty, .staticProperty, .classProperty, .instanceMethod, .staticMethod, .classMethod, .enumConstant,
        .function, .variable
    ]

    struct Place: Equatable {
        let path: String
        let line: Int
        let column: Int
        let endColumn: Int
    }

    /// Such uses of the symbol `usr`, named `fullName`, under `root`.
    static func places(
        of usr: String, named fullName: String, querier: IndexQuerier, root: String, sources: SourceLines = SourceLines()
    ) -> [Place] {
        guard let symbol = querier.definition(of: usr) else { return [] }
        let isType = types.contains(symbol.symbol.kind)
        guard isType || values.contains(symbol.symbol.kind) else { return [] }
        let owner = querier.parent(of: symbol)?.name
        let name = RenamePlanner.baseName(of: fullName)
        var own: [String: Set<String>] = [:]
        for (path, rows) in Dictionary(grouping: querier.occurrences(ofUSR: usr, roles: .all), by: \.location.path) {
            own[IndexQuerier.canonical(path), default: []]
                .formUnion(rows.map { "\($0.location.line):\($0.location.utf8Column)" })
        }
        // A file read later than one that has the symbol was read with the symbol
        // known, and so was every file if the declaring one has not changed.
        let knownSince = own.keys.compactMap(querier.lastRead).min()
        let changed = UnitTable.fileModified(symbol.location.path)
        let files = Coverage.files(querier.sources(under: root), mentioning: name).compactMap { path -> (path: String, isUnread: Bool)? in
            let isUnread = switch querier.fileState(path) {
            case .noUnit: true
            case .stale: own[IndexQuerier.canonical(path)] == nil
            case .current: querier.lastRead(path).map { read in
                    [knownSince, changed].allSatisfy { $0.map { read < $0 } ?? false }
                } ?? false
            case .missing: false
            }
            guard isType || isUnread || sources.hasConditions(path: path) else { return nil }
            let ownHere = own[IndexQuerier.canonical(path)] ?? []
            return sources.mentions(name, path: path).allSatisfy(ownHere.contains) ? nil : (path, isUnread)
        }
        return zip(files, words(name, in: files.map(\.path))).flatMap { file, words -> [Place] in
            let ownHere = own[IndexQuerier.canonical(file.path)] ?? []
            let possible = words.filter { word in
                guard !ownHere.contains("\(word.line):\(word.column)") else { return false }
                return isType ? !word.isLocalType : (file.isUnread || word.branch != nil) && canBeUse(word, owner: owner)
            }
            // Reading all the index has of a file is the slow part: most files
            // are told apart before it.
            guard !possible.isEmpty else { return [] }
            let rows = querier.occurrences(inFile: file.path)
            let known = querier.places(of: name, among: rows, sources: sources)
            let readLines = Set(rows.map(\.location.line))
            return possible.filter { word in
                guard !known.contains("\(word.line):\(word.column)") else { return false }
                return isType || file.isUnread || word.branch.map { branch in !readLines.contains { branch.contains($0) } } ?? false
            }.map { word in
                let length = sources.writtenLength(of: name, path: file.path, line: word.line, column: word.column)
                return Place(path: file.path, line: word.line, column: word.column, endColumn: word.column + length)
            }
        }
    }

    /// The places of the word `name` in the code of each file, the files read
    /// side by side: a common name is in hundreds of them.
    private static func words(_ name: String, in paths: [String]) -> [[SourceLines.Word]] {
        let found = Mutex([Int: [SourceLines.Word]]())
        DispatchQueue.concurrentPerform(iterations: paths.count) { index in
            let words = SourceLines().words(name, path: paths[index])
            found.withLock { $0[index] = words }
        }
        return found.withLock { found in paths.indices.map { found[$0] ?? [] } }
    }

    private static func canBeUse(_ word: SourceLines.Word, owner: String?) -> Bool {
        switch word.role {
        case .member, .initializerLabel: true
        case .bare: !word.isLocalValue
        // The same declaration, for another platform.
        case .declaration(let type): type == owner
        case .other: false
        }
    }

    /// `plan` with such uses, each yellow with the reason `not_in_index`.
    static func adding(
        to plan: RenamePlan, querier: IndexQuerier, root: String?, sources: SourceLines = SourceLines()
    ) -> RenamePlan {
        guard let root else { return plan }
        let found = places(of: plan.usr, named: plan.oldName, querier: querier, root: root, sources: sources).map { place in
            RenameRange(
                path: place.path, line: place.line, column: place.column, endColumn: place.endColumn,
                tier: .yellowDisagreement, reasons: [.notInIndex], module: nil, source: .text
            )
        }
        return plan.replacingRanges(RenamePlanner.merged(plan.ranges, found), warnings: plan.warnings)
    }
}

extension IndexQuerier {
    /// Every occurrence in the file, which the index may have under its real path.
    func occurrences(inFile path: String) -> [SymbolOccurrence] {
        let real = (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath
        return Set([path, Self.canonical(path)] + (real.map { [$0] } ?? []))
            .flatMap { path in stores.flatMap { $0.db.symbolOccurrences(inFilePath: path) } }
    }

    /// `line:column` of the name at each of a file's `rows` that is of a symbol
    /// named `name`, labels aside.
    func places(of name: String, among rows: [SymbolOccurrence], sources: SourceLines) -> Set<String> {
        Set(rows.filter { RenamePlanner.baseName(of: $0.symbol.name) == name }.map { row in
            let (path, line, column) = (row.location.path, row.location.line, row.location.utf8Column)
            return "\(line):\(sources.column(of: name, path: path, line: line, column: column))"
        })
    }
}
