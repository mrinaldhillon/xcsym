import Foundation

/// Routes decoded requests to the appropriate query function.
///
/// Keeps an open `IndexQuerier` cached by store path so repeated queries
/// against the same project don't re-open the database each time.
actor RequestProcessor {
    private var querierCache: [String: IndexQuerier] = [:]
    /// The session's folder, from the launch-time warm-up: named in the error
    /// when a call passes no project, never used in its place.
    private var sessionDirectory: String?
    /// Where the kept indexes are, and how long an answer waits for one to be
    /// brought up to date. Tests give their own.
    private let keptFolder: String
    private let patience: Duration

    init(keptFolder: String = KeptIndex.folder, patience: Duration = .seconds(3)) {
        self.keptFolder = keptFolder
        self.patience = patience
    }

    func handle(_ request: Request) async -> Response {
        switch request.op {
        case "findRefs":
            return await handleFindRefs(request)
        case "findSymbol":
            return await handleFindSymbol(request)
        case "findDefinition":
            return await handleFindDefinition(request)
        case "findOverrides":
            return await handleFindOverrides(request)
        case "findConformances":
            return await handleFindConformances(request)
        case "blastRadius":
            return await handleBlastRadius(request)
        case "status":
            return await handleStatus(request)
        case "planRename":
            return await handlePlanRename(request)
        default:
            return Response(error: "Unknown op '\(request.op)'")
        }
    }

    // MARK: - findRefs

    private func handleFindRefs(_ request: Request) async -> Response {
        let usr = request.usr.flatMap { $0.isEmpty ? nil : $0 }
        let symbolName = request.symbolName.flatMap { $0.isEmpty ? nil : $0 }
        guard usr != nil || symbolName != nil else {
            return Response(error: "findRefs requires 'symbolName' or 'usr'")
        }
        do {
            let querier = try await makeQuerier(request)
            let asked = usr.map { AskedUSRs(all: [$0], exact: [$0], sdkLeftOut: nil) }
                ?? querier.usrs(asked: symbolName ?? "")
            // The rows of the symbols named exactly as asked come first, so a
            // bare name's functions, matched by their labels, never push a
            // property of that name (or ObjC's `init`) past the rows shown.
            let rows = querier.findRefs(usrs: asked.all, first: asked.exact)
            let occurrences = rows.filter { asked.exact.contains($0.usr) } + rows.filter { !asked.exact.contains($0.usr) }
            var found = Self.naming(stale: querier, Response(occurrences: occurrences))
            found.sdkFunctionsLeftOut = asked.sdkLeftOut
            if let symbolName, occurrences.isEmpty {
                found.staleFiles = Self.changedFiles(mentioning: symbolName, querier: querier, request: request)
            }
            // Name each symbol in the answer, so rows of same-named symbols
            // can be told apart.
            found.symbols = Set(occurrences.map(\.usr)).sorted().compactMap { querier.symbolSummary(usr: $0) }
            if let symbol = found.symbols?.first, found.symbols?.count == 1,
               let root = Coverage.projectRoot(projectPath: request.projectPath, storePath: querier.storePath) {
                // A file with no unit is named by the note on those.
                found.unindexedUses = UnindexedUses.places(of: symbol.usr, named: symbol.name, querier: querier, root: root)
                    .filter { querier.fileState($0.path) != .noUnit }
                    .map { "\(Coverage.relative($0.path, to: root)):\($0.line):\($0.column)" }
            }
            return Self.covering(
                found, querier: querier, request: request, name: symbolName ?? occurrences.first?.symbolName
            )
        } catch {
            return Response(error: error.localizedDescription)
        }
    }

    // MARK: - findSymbol

    private func handleFindSymbol(_ request: Request) async -> Response {
        guard let symbolName = request.symbolName, !symbolName.isEmpty else {
            return Response(error: "findSymbol requires 'symbolName'")
        }
        do {
            let querier = try await makeQuerier(request)
            let answer = querier.findSymbolAnswer(symbolName: symbolName)
            var response = Response(symbols: answer.symbols)
            response.sdkFunctionsLeftOut = answer.sdkLeftOut
            if answer.symbols.isEmpty {
                response.staleFiles = Self.changedFiles(mentioning: symbolName, querier: querier, request: request)
            }
            return response
        } catch {
            return Response(error: error.localizedDescription)
        }
    }

    // MARK: - findDefinition

    private func handleFindDefinition(_ request: Request) async -> Response {
        guard let usr = request.usr, !usr.isEmpty else {
            return Response(error: "findDefinition requires 'usr'")
        }
        do {
            let querier = try await makeQuerier(request)
            let found = querier.findDefinition(usr: usr).map { [$0] } ?? []
            let named = Self.naming(stale: querier, Response(occurrences: found))
            return Self.covering(named, querier: querier, request: request, name: found.first?.symbolName)
        } catch {
            return Response(error: error.localizedDescription)
        }
    }

    // MARK: - findOverrides

    private func handleFindOverrides(_ request: Request) async -> Response {
        guard let usr = request.usr, !usr.isEmpty else {
            return Response(error: "findOverrides requires 'usr'")
        }
        do {
            let querier = try await makeQuerier(request)
            var response = Response(occurrences: querier.findOverrides(usr: usr))
            response.overridden = querier.findOverridden(usr: usr)
            return Self.namingUnread(response, mentioning: usr, querier: querier, request: request)
        } catch {
            return Response(error: error.localizedDescription)
        }
    }

    // MARK: - findConformances

    private func handleFindConformances(_ request: Request) async -> Response {
        guard let usr = request.usr, !usr.isEmpty else {
            return Response(error: "findConformances requires 'usr'")
        }
        do {
            let querier = try await makeQuerier(request)
            let found = querier.findConformances(usr: usr)
            return Self.namingUnread(Response(occurrences: found), mentioning: usr, querier: querier, request: request)
        } catch {
            return Response(error: error.localizedDescription)
        }
    }

    // MARK: - blastRadius

    private func handleBlastRadius(_ request: Request) async -> Response {
        guard let filePath = request.filePath, !filePath.isEmpty else {
            return Response(error: "blastRadius requires 'filePath'")
        }
        do {
            let querier = try await makeQuerier(request)
            let radius = querier.blastRadius(filePath: filePath)
            var response = Response(blastRadius: radius)
            Self.markStale(&response, querier: querier, among: [filePath] + radius.affectedFiles)
            response.askedFileState = "\(querier.fileState(filePath))"
            if let root = Coverage.projectRoot(projectPath: request.projectPath, storePath: querier.storePath) {
                response.uncoveredFiles = querier.uncoveredSources(under: root).map { Coverage.relative($0, to: root) }
                response.askedFileElsewhere = Coverage.elsewhere(filePath, root: root)
            }
            return response
        } catch {
            return Response(error: error.localizedDescription)
        }
    }

    // MARK: - status

    private func handleStatus(_ request: Request) async -> Response {
        do {
            let storePath = try locate(projectPath: request.projectPath, indexStorePath: request.indexStorePath)
            let querier = try await querierForStore(storePath, projectPath: request.projectPath, waits: false)
            var status = querier.status(storePath: storePath)
            status.keptStore = querier.kept?.storePath
            status.isKept = querier.kept?.isKept ?? false
            status.additionalStores = querier.stores.dropFirst().map(\.path)
            status.staleRebuiltByPackage = status.staleFiles.filter(querier.rebuiltByPackageOnly)
            let root = Coverage.projectRoot(projectPath: request.projectPath, storePath: storePath)
            status.otherPlatformFiles = querier.otherPlatformFiles(under: root).map { path in
                root.map { Coverage.relative(path, to: $0) } ?? path
            }
            if let root {
                status.projectRoot = root
                status.uncoveredFiles = querier.uncoveredSources(under: root).map { Coverage.relative($0, to: root) }
            }
            return Response(status: status)
        } catch {
            // Surface the real failure rather than a synthetic "fresh
            // empty index": a broken store, missing libIndexStore, or
            // a permissions error would otherwise render identically
            // to a project with zero edits.
            return Response(error: error.localizedDescription)
        }
    }

    /// `response` with the files its occurrences name that changed after
    /// the index last read them.
    private static func naming(stale querier: IndexQuerier, _ response: Response) -> Response {
        var named = response
        markStale(&named, querier: querier, among: (response.occurrences ?? []).map(\.path))
        return named
    }

    /// Set the stale files among `paths`, and which of them only a package's
    /// own build re-indexes.
    private static func markStale(_ response: inout Response, querier: IndexQuerier, among paths: [String]) {
        let stale = querier.staleFiles(among: paths)
        response.staleFiles = stale
        response.staleRebuiltByPackage = stale.filter(querier.rebuiltByPackageOnly)
    }

    /// `response` with the files that mention the symbol `usr` and that the index has
    /// not read as they are, also where nothing was found: one of them can declare
    /// another override of it, or another type that conforms to it.
    private static func namingUnread(
        _ response: Response, mentioning usr: String, querier: IndexQuerier, request: Request
    ) -> Response {
        let name = querier.name(ofUSR: usr)
        var named = naming(stale: querier, response)
        if let name, case let changed = changedFiles(mentioning: name, querier: querier, request: request), !changed.isEmpty {
            named.changedMentioning = changed
            named.uncoveredName = RenamePlanner.baseName(of: name)
        }
        return covering(named, querier: querier, request: request, name: name)
    }

    /// The project's files that changed after the index last read them and mention
    /// `name`, which the index does not have: it can have been added there.
    private static func changedFiles(mentioning name: String, querier: IndexQuerier, request: Request) -> [String] {
        guard let root = Coverage.projectRoot(projectPath: request.projectPath, storePath: querier.storePath) else { return [] }
        return Coverage.files(querier.staleFiles(among: querier.sources(under: root)), mentioning: RenamePlanner.baseName(of: name))
    }

    /// `response` with the files that mention `name` where its uses may be
    /// missing from the answer: files whose code for another platform the
    /// index has not read since they changed, and, when a project root is
    /// known, files the index has no unit for.
    private static func covering(
        _ response: Response, querier: IndexQuerier, request: Request, name: String?
    ) -> Response {
        guard let name, case let base = RenamePlanner.baseName(of: name), !base.isEmpty else { return response }
        let root = Coverage.projectRoot(projectPath: request.projectPath, storePath: querier.storePath)
        let shown: (String) -> String = { path in root.map { Coverage.relative(path, to: $0) } ?? path }
        var covered = response
        let otherPlatform = querier.otherPlatformFiles(under: root, mentioning: base)
        if !otherPlatform.isEmpty {
            covered.otherPlatformFiles = otherPlatform.map(shown)
            covered.uncoveredName = base
        }
        if let root {
            let mentioning = Coverage.files(querier.uncoveredSources(under: root), mentioning: base)
            if !mentioning.isEmpty {
                covered.uncoveredFiles = mentioning.map(shown)
                covered.uncoveredName = base
            }
        }
        return covered
    }

    // MARK: - planRename

    private func handlePlanRename(_ request: Request) async -> Response {
        guard let usr = request.usr, !usr.isEmpty else {
            return Response(error: "planRename requires 'usr'")
        }
        guard let newName = request.newName, !newName.isEmpty else {
            return Response(error: "planRename requires 'newName'")
        }
        do {
            let querier = try await makeQuerier(request)
            let planner = RenamePlanner(querier: querier, isStale: { querier.fileState($0) == .stale })
            let plan = planner.plan(usr: usr, newName: newName)
            if plan.refusal != nil || plan.ranges.isEmpty {
                return Response(renamePlan: plan)
            }
            let staleInPlan = querier.staleFiles(among: plan.ranges.map(\.path))
            let root = Coverage.projectRoot(projectPath: request.projectPath, storePath: querier.storePath)
            let whole = UnindexedUses.adding(to: plan, querier: querier, root: root, sources: planner.sources)
            var response = Self.covering(
                Response(renamePlan: whole), querier: querier, request: request, name: whole.oldName
            )
            if response.uncoveredFiles != nil || response.otherPlatformFiles != nil {
                response.renamePlan = whole.replacingWarnings(whole.warnings + [.usesOutsideIndex])
            }
            response.staleFiles = staleInPlan
            response.staleRebuiltByPackage = staleInPlan.filter(querier.rebuiltByPackageOnly)
            return response
        } catch {
            return Response(error: error.localizedDescription)
        }
    }

    // MARK: - Warm-up

    /// Opens and caches the querier for a project ahead of the first query.
    /// IndexStoreDB init scans the whole DataStore (seconds on a large app);
    /// paid here, it overlaps the model's thinking instead of the first tool
    /// call, which queues behind this on the actor and reuses the result.
    /// Returns false, silently, when there is no index to open.
    @discardableResult
    func warmUp(projectPath: String?, indexStorePath: String? = nil) async -> Bool {
        sessionDirectory = projectPath
        do {
            let storePath = try locate(projectPath: projectPath, indexStorePath: indexStorePath)
            _ = try await querierForStore(storePath, projectPath: projectPath, waits: false)
            return true
        } catch {
            return false
        }
    }

    func querierCacheCount() -> Int {
        querierCache.count
    }

    /// Close every index database. Called on normal EOF and from the
    /// SIGINT/SIGTERM handlers in main.swift; idempotent.
    ///
    /// Dropping the queriers closes their IndexStoreDB databases, and a closed
    /// database is moved to `v13/saved` under its `$TMPDIR/xcsym-db-<key>`
    /// folder. The next server start takes `saved` over and imports only the
    /// units that changed, instead of building the database again from the
    /// whole store.
    func shutdownAll() {
        querierCache.removeAll()
    }
}

// MARK: - Opening the stores

extension RequestProcessor {
    private func makeQuerier(_ request: Request) async throws -> IndexQuerier {
        let storePath = try locate(projectPath: request.projectPath, indexStorePath: request.indexStorePath)
        return try await querierForStore(storePath, projectPath: request.projectPath)
    }

    /// The store to open: the one given, else Xcode's for the project, else, where
    /// Xcode has none (a new worktree), the kept index.
    private func locate(projectPath: String?, indexStorePath: String?) throws -> String {
        do {
            return try DerivedDataLocator.indexStorePath(
                projectPath: projectPath, indexStorePath: indexStorePath, sessionDirectory: sessionDirectory
            )
        } catch {
            guard let projectPath, let root = Coverage.projectRoot(projectPath: projectPath, storePath: ""),
                  let kept = KeptIndex.find(projectPath: projectPath, root: root, in: keptFolder)
            else { throw error }
            return kept.storePath
        }
    }

    /// The cached querier for a store, or a new one, with the project's local
    /// package stores and its kept index attached, and every store refreshed
    /// against the sources. While the kept index is being brought up to date, an
    /// answer that `waits` does so for at most `patience`.
    /// Opening awaits the unit reader, and the actor takes other requests
    /// meanwhile, so the cache is checked again before a second querier is
    /// built for the same store.
    private func querierForStore(_ storePath: String, projectPath: String? = nil, waits: Bool = true) async throws -> IndexQuerier {
        let querier: IndexQuerier
        if let cached = querierCache[storePath] {
            querier = cached
        } else {
            let reader = try await UnitReader.open(storePath: storePath, libraryPath: indexStoreLibraryPath())
            if let cached = querierCache[storePath] {
                querier = cached
            } else {
                querier = try IndexQuerier(storePath: storePath, reader: reader)
                querierCache[storePath] = querier
            }
        }
        guard let root = Coverage.projectRoot(projectPath: projectPath, storePath: storePath) else {
            try querier.refresh()
            return querier
        }
        await attachPackageStores(to: querier, under: root)
        let kept = KeptIndex.find(projectPath: projectPath, root: root, in: keptFolder)
        if let kept { await attach([kept.storePath], to: querier) }
        try querier.refresh(kept: kept)

        let end = ContinuousClock.now + patience
        while waits, !Task.isCancelled, case let awaited = querier.awaited(), !awaited.isEmpty {
            if ContinuousClock.now >= end {
                querier.giveUp(awaited)
                break
            }
            try? await Task.sleep(for: .milliseconds(50))
            try querier.refresh(kept: KeptIndex.find(projectPath: projectPath, root: root, in: keptFolder))
        }
        return querier
    }

    /// Attach the local package stores under `root`.
    private func attachPackageStores(to querier: IndexQuerier, under root: String) async {
        await attach(Coverage.packageStores(of: querier.listFiles(under: root).packages), to: querier)
    }

    /// Attach those of the stores at `paths` that the querier does not read yet. A
    /// store that cannot be opened is skipped and said on stderr; the answer then
    /// comes from the stores that could.
    private func attach(_ paths: [String], to querier: IndexQuerier) async {
        let attached = Set(querier.stores.map { IndexQuerier.canonical($0.path) })
        for path in paths where !attached.contains(IndexQuerier.canonical(path)) {
            do {
                let reader = try await UnitReader.open(storePath: path, libraryPath: indexStoreLibraryPath())
                try querier.addStore(path: path, reader: reader)
            } catch {
                FileHandle.standardError.write(Data("xcsym: skipping the store \(path): \(error)\n".utf8))
            }
        }
    }
}
