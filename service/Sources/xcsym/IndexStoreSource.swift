import CryptoKit
import Foundation
import IndexStoreDB

/// One index store the querier reads, with its own IndexStoreDB database
/// (opened with explicit output units) and the units registered in it.
final class IndexStoreSource {
    let path: String
    let db: IndexStoreDB
    private let reader: UnitReader
    private let unitsDirectory: String
    private(set) var table = UnitTable(units: [])
    private var unitsDirectoryWrite: Date?
    /// Output file → unit write time, for the units now registered.
    private(set) var registered: [String: Date] = [:]

    /// Xcode's store (`…/Index.noindex/DataStore`, written by the Xcode app
    /// and by xcodebuild), as against a package's own (`swift build`'s, or
    /// sourcekit-lsp's under `.build/index-build`).
    var isXcodeStore: Bool {
        (path as NSString).standardizingPath.hasSuffix("/Index.noindex/DataStore")
    }

    /// Whether this is the kept index, in which a later entry of a file replaces
    /// an earlier one (`UnitTable.withoutSuperseded`). Read anew once that is known.
    var isKept = false {
        didSet { unitsDirectoryWrite = nil }
    }

    init(path: String, reader: UnitReader) throws {
        self.db = try IndexStoreDB(
            storePath: path,
            databasePath: Self.databaseDirectory(for: path),
            library: loadIndexStoreLibrary(),
            useExplicitOutputUnits: true,
            waitUntilDoneInitializing: true,
            listenToUnitEvents: false
        )
        self.path = path
        self.reader = reader
        self.unitsDirectory = (path as NSString).appendingPathComponent("v5/units")
    }

    /// Where IndexStoreDB keeps this store's lookup database. Under it,
    /// each process works in `v13/p<pid>-…`, and a closed database is moved to
    /// `v13/saved` for the next start to take over. Keyed by a hash of the
    /// store's full real path: stores whose paths end alike (one project's
    /// clones and worktrees, whose package stores all end in
    /// `.build/index-build/<triple>/debug/index/store`) must never share a
    /// saved database. The readable tail is only for people looking in $TMPDIR.
    /// Where the database folders go: `XCSYM_DB_DIR` when set (the test
    /// runner points it at a folder it removes after the run), else the per-user
    /// temporary folder. On macOS `NSTemporaryDirectory()` does not follow a
    /// changed `TMPDIR`.
    static var databaseRoot: String {
        ProcessInfo.processInfo.environment["XCSYM_DB_DIR"].flatMap { $0.isEmpty ? nil : $0 }
            ?? NSTemporaryDirectory()
    }

    static func databaseDirectory(for storePath: String) -> String {
        let real = (storePath as NSString).resolvingSymlinksInPath
        let hash = SHA256.hash(data: Data(real.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let tail = String(real.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: " ", with: "_").suffix(40))
        return (databaseRoot as NSString).appendingPathComponent("xcsym-db-\(hash)\(tail)")
    }

    /// Re-read the units when the unit directory changed. The first read must
    /// succeed when `required`; later reads can meet a unit Xcode is still
    /// writing, so a failure keeps the previous units and retries next time.
    /// Says whether the units were read again.
    func reload(required: Bool) throws -> Bool {
        let directoryWrite = UnitTable.fileModified(unitsDirectory)
        guard table.units.isEmpty || directoryWrite != unitsDirectoryWrite else { return false }
        do {
            let units = try reader.read()
            table = isKept ? units.withoutSuperseded : units
            unitsDirectoryWrite = directoryWrite
            return true
        } catch where !(required && table.units.isEmpty) {
            FileHandle.standardError.write(Data(
                "xcsym: re-reading the units of \(path) failed (\(error)); answering from the previous units\n".utf8
            ))
            return false
        }
    }

    /// Register `outputs` as the units that answer: drop the ones no longer
    /// chosen, import the ones that are new or were rewritten since.
    func register(_ outputs: [String]) {
        let written = Dictionary(table.units.map { ($0.outputFile, $0.modified) }, uniquingKeysWith: { max($0, $1) })
        var selected: [String: Date] = [:]
        for output in outputs {
            selected[output] = written[output]
        }
        let dropped = registered.keys.filter { selected[$0] == nil }
        let new = selected.keys.filter { registered[$0] != selected[$0] }
        if !dropped.isEmpty {
            db.removeUnitOutFilePaths(dropped, waitForProcessing: true)
        }
        // Rewritten ones too: `processUnitsForOutputPathsAndWait`, meant for them,
        // takes in only the first of several (indexstore-db 4ee7a49 does not clear
        // the buffer it makes each unit's name in).
        if !new.isEmpty {
            db.addUnitOutFilePaths(new, waitForProcessing: true)
        }
        registered = selected
    }
}
