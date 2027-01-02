import Foundation
import MCP

// MARK: - Server builder

enum XcsymServer {
    static let name = "xcsym"

    /// What a session reads before it has seen any tool's description: Claude
    /// Code loads only these and the tools' names at the start.
    static let instructions = """
    To find where a Swift or Objective-C symbol is declared, who uses it, what overrides it or conforms to it, or \
    what a change to a file affects, use these tools first, before a text search. They answer from Xcode's index \
    of the project.

    Start with find_symbol: the other tools take the usr it returns, and blast_radius a file. An answer says \
    which files the index misses or has an old version of.

    Before a rename, a deletion or a signature change, load the skill xcsym:swift-symbols: the name also needs \
    a word search then.
    """

    static func makeServer() -> Server {
        Server(
            name: name,
            version: pluginVersion,
            instructions: instructions,
            capabilities: .init(tools: .init(listChanged: false))
        )
    }

    static func register(on server: Server, processor: RequestProcessor) async {
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: ToolDefinitions.all)
        }

        await server.setHandler(for: CallTool.self) { params, _ in
            await Dispatcher.handle(name: params.name, arguments: params.arguments, processor: processor)
        }
    }
}

// MARK: - JSON Schema helpers

private enum Schema {
    static func object(properties: [String: Value], required: [String] = []) -> Value {
        var obj: [String: Value] = [
            "type": .string("object"),
            "properties": .object(properties)
        ]
        if !required.isEmpty {
            obj["required"] = .array(required.map { .string($0) })
        }
        return .object(obj)
    }

    static func string(_ description: String) -> Value {
        .object([
            "type": .string("string"),
            "description": .string(description)
        ])
    }

    static func integer(_ description: String, min: Int? = nil, max: Int? = nil, default: Int? = nil) -> Value {
        var obj: [String: Value] = [
            "type": .string("integer"),
            "description": .string(description)
        ]
        if let min {
            obj["minimum"] = .int(min)
        }
        if let max {
            obj["maximum"] = .int(max)
        }
        if let def = `default` {
            obj["default"] = .int(def)
        }
        return .object(obj)
    }

    /// Shared project/index-store params every tool accepts.
    static var projectParams: [String: Value] {
        [
            "projectPath": string(
                "Absolute path of the .xcodeproj, the .xcworkspace or the folder that holds it, in the " +
                    "checkout you work in. Not needed with indexStorePath."
            ),
            "indexStorePath": string(
                "Absolute path of the index's DataStore folder, as status gives it. Overrides projectPath."
            )
        ]
    }
}

// MARK: - Tool definitions

private enum ToolDefinitions {
    static let all: [Tool] = [
        findReferences,
        findSymbol,
        findDefinition,
        findOverrides,
        findConformances,
        blastRadius,
        status,
        planRename
    ]

    /// No tool edits a source file or a project. What is written is cache: the
    /// server's own database. A tool that edits must not carry this mark.
    private static let readOnly = Tool.Annotations(readOnlyHint: true)

    static let findReferences = Tool(
        name: "find_references",
        description: "List where a Swift or Objective-C symbol is used: file, line, column and role. Pass usr, from " +
            "find_symbol, for exactly one symbol. A symbolName matches every symbol of that name, in any type or " +
            "module, and the answer groups the rows by symbol. It also names files that mention the name and that " +
            "the index has nothing for and, for one symbol, places where the source has the name and the index no symbol. " +
            "Enough for reading who uses a symbol; a rename, a deletion or a signature change also needs a word " +
            "search of the name.",
        inputSchema: Schema.object(
            properties: [
                "usr": Schema.string(
                    "The symbol's USR, from find_symbol. Overrides symbolName."
                ),
                "symbolName": Schema.string(
                    "Case-sensitive name without its type: 'UserService', 'fetchUser', 'fetchUser(id:)'. A bare name " +
                        "also matches the project's functions with any labels; one of the SDK's needs its labels."
                ),
                "projectPath": Schema.projectParams["projectPath"]!,
                "indexStorePath": Schema.projectParams["indexStorePath"]!,
                "maxResults": Schema.integer(
                    "Most occurrences to return.",
                    min: 1, max: 500, default: 100
                )
            ]
        ),
        annotations: readOnly
    )

    static let findSymbol = Tool(
        name: "find_symbol",
        description: "Find the project's symbols of a name: kind, language, USR and where each is declared. Call it first: " +
            "the other tools take the USR, and several symbols can share a name. For a symbol of the SDK, pass its " +
            "name to find_references.",
        inputSchema: Schema.object(
            properties: [
                "symbolName": Schema.string(
                    "Whole name, case-sensitive, a function with or without its labels: 'UserService', 'fetchUser', " +
                        "'fetchUser(id:)'."
                ),
                "projectPath": Schema.projectParams["projectPath"]!,
                "indexStorePath": Schema.projectParams["indexStorePath"]!
            ],
            required: ["symbolName"]
        ),
        annotations: readOnly
    )

    static let findDefinition = Tool(
        name: "find_definition",
        description: "Return where the symbol of a USR is declared: file, line and column.",
        inputSchema: Schema.object(
            properties: [
                "usr": Schema.string(usrDescription),
                "projectPath": Schema.projectParams["projectPath"]!,
                "indexStorePath": Schema.projectParams["indexStorePath"]!
            ],
            required: ["usr"]
        ),
        annotations: readOnly
    )

    static let findOverrides = Tool(
        name: "find_overrides",
        description: "Find every override of a method or property, or every implementation of a protocol's requirement, at " +
            "every level, each with its USR, and what the symbol itself overrides or implements. All of them change " +
            "together in a rename or a signature change. Each is a symbol of its own: find_references for one leaves " +
            "out the callers of the others.",
        inputSchema: Schema.object(
            properties: [
                "usr": Schema.string(usrDescription),
                "projectPath": Schema.projectParams["projectPath"]!,
                "indexStorePath": Schema.projectParams["indexStorePath"]!
            ],
            required: ["usr"]
        ),
        annotations: readOnly
    )

    static let findConformances = Tool(
        name: "find_conformances",
        description: "Find the types declared to conform to a protocol, or to one that refines it, also through a type " +
            "alias or in an extension in another file. Leaves out subclasses that only inherit the conformance.",
        inputSchema: Schema.object(
            properties: [
                "usr": Schema.string(usrDescription),
                "projectPath": Schema.projectParams["projectPath"]!,
                "indexStorePath": Schema.projectParams["indexStorePath"]!,
                "maxResults": Schema.integer("Most types to return.", min: 1, max: 500, default: 100)
            ],
            required: ["usr"]
        ),
        annotations: readOnly
    )

    static let blastRadius = Tool(
        name: "blast_radius",
        description: "List the files that depend on a source file: those that use its symbols, their callers one step " +
            "further, and the tests that cover it. Use it for 'what does this file affect?' and before changing " +
            "shared code.",
        inputSchema: Schema.object(
            properties: [
                "filePath": Schema.string(
                    "Absolute path of the Swift or Objective-C source file."
                ),
                "projectPath": Schema.projectParams["projectPath"]!,
                "indexStorePath": Schema.projectParams["indexStorePath"]!
            ],
            required: ["filePath"]
        ),
        annotations: readOnly
    )

    static let status = Tool(
        name: "status",
        description: "Check how fresh the whole index is: where it is, when it was last written, how many source files " +
            "changed after the index last read them, with the first 20, and, with projectPath, how many Swift files in " +
            "each folder the index has nothing for. " +
            "The other tools already name such files where an answer depends on them.",
        inputSchema: Schema.object(
            properties: [
                "projectPath": Schema.projectParams["projectPath"]!,
                "indexStorePath": Schema.projectParams["indexStorePath"]!
            ]
        ),
        annotations: readOnly
    )

    static let usrDescription =
        "The symbol's USR, from find_symbol or find_references."

    static let planRename = Tool(
        name: "plan_rename",
        description: "Plan a rename of a Swift or Objective-C symbol: every place to edit, as JSON, with those of its " +
            "overrides, of what it implements, and of its coding key, memberwise labels and $name. Edits nothing. " +
            "Each place has a tier. green: the old name was read there. yellow-disagreement: read it first, its " +
            "reasons say why. red-stale: the old name is no longer there, or the file changed after the index last " +
            "read it. Refuses, and says why, for a symbol of the SDK or an override of one, a parameter, an " +
            "operator, init or subscript. Leaves out comments and strings, also a selector in a string: word-search " +
            "the old name, and build.",
        inputSchema: Schema.object(
            properties: [
                "usr": Schema.string(usrDescription),
                "newName": Schema.string(
                    "The new name: a valid Swift identifier, not a keyword."
                ),
                "projectPath": Schema.projectParams["projectPath"]!,
                "indexStorePath": Schema.projectParams["indexStorePath"]!,
                "maxRanges": Schema.integer(
                    "Most places to return. `summary` counts all of them, also when `truncated` is true.",
                    min: 1, max: 5000, default: 500
                )
            ],
            required: ["usr", "newName"]
        ),
        annotations: readOnly
    )
}

// MARK: - Tool dispatch

enum Dispatcher {
    static func handle(
        name: String,
        arguments: [String: Value]?,
        processor: RequestProcessor
    ) async -> CallTool.Result {
        let args = arguments ?? [:]

        switch name {
        case "find_references":
            return await findReferences(args, processor)
        case "find_symbol":
            return await findSymbol(args, processor)
        case "find_definition":
            return await findDefinition(args, processor)
        case "find_overrides":
            return await findOverrides(args, processor)
        case "find_conformances":
            return await findConformances(args, processor)
        case "blast_radius":
            return await blastRadius(args, processor)
        case "status":
            return await status(args, processor)
        case "plan_rename":
            return await planRename(args, processor)
        default:
            return .init(content: [text("Unknown tool: \(name)")], isError: true)
        }
    }

    // MARK: find_references

    private static func findReferences(_ args: [String: Value], _ processor: RequestProcessor) async -> CallTool.Result {
        let usr = args["usr"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let symbolName = args["symbolName"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        guard usr != nil || symbolName != nil else {
            return error("find_references requires 'symbolName' or 'usr'")
        }
        let maxResults = max(1, args["maxResults"]?.intValue ?? 100)
        let req = Request(
            op: "findRefs",
            projectPath: args["projectPath"]?.stringValue,
            indexStorePath: args["indexStorePath"]?.stringValue,
            symbolName: symbolName,
            usr: usr
        )
        let resp = await processor.handle(req)
        if let err = resp.error {
            return error(err)
        }

        let occurrences = resp.occurrences ?? []
        let name = symbolName ?? occurrences.first?.symbolName ?? usr ?? ""
        var lines: [String] = []
        if occurrences.isEmpty {
            lines.append("No references found for '\(name)'. \(notFoundHint)")
            for note in [sdkNote(resp.sdkFunctionsLeftOut, name: name), changedNote(resp, name: name), uncoveredNote(resp)].compactMap({ $0 }) {
                lines.append("\n⚠️  \(note)")
            }
        } else {
            lines = referenceLines(occurrences, limit: maxResults, name: name, symbols: resp.symbols ?? [])
            let notes = [
                sdkNote(resp.sdkFunctionsLeftOut, name: name), staleNote(resp), unindexedNote(resp, name: name),
                uncoveredNote(resp), otherPlatformNote(resp)
            ]
            for note in notes.compactMap({ $0 }) {
                lines.append("\n⚠️  \(note)")
            }
            if occurrences.count > maxResults {
                lines.append("\nResults truncated. Increase maxResults to see all \(occurrences.count) occurrences.")
            }
        }
        return .init(content: [text(lines.joined(separator: "\n"))])
    }

    /// The first `limit` rows of a find_references answer. When the
    /// occurrences belong to more than one symbol (a name several symbols
    /// share), the answer says so first and groups the rows under each symbol:
    /// kind, name, definition file:line, then the USR. Symbols, references and
    /// implicit references are counted before the rows are cut; the rows come
    /// in the order given (exact matches first, `RequestProcessor.handleFindRefs`).
    /// The count says what an implicit row is (generated by the compiler: a macro
    /// expansion, an implied call); the row itself has only the role.
    static func referenceLines(
        _ occurrences: [OccurrenceResult], limit: Int, name: String, symbols: [SymbolResult]
    ) -> [String] {
        let total = occurrences.count
        let rows = Array(occurrences.prefix(limit))
        let cut = rows.count < total
        func row(_ occ: OccurrenceResult) -> String {
            "  \(occ.path):\(occ.line):\(occ.column)  [\(occ.roles.joined(separator: ", "))]"
        }
        func count(_ rows: [OccurrenceResult]) -> String {
            let implicit = rows.filter { $0.roles.contains("implicit") }.count
            return implicit == 0 ? "" : " (\(implicit) implicit: generated by the compiler, not a separate use)"
        }
        let rowsOf = Dictionary(grouping: occurrences, by: \.usr)
        guard rowsOf.count > 1 else {
            let shown = cut ? " (showing first \(rows.count))" : ""
            return ["Found \(total) reference(s) for '\(rows.first?.symbolName ?? name)'\(count(occurrences))\(shown):\n"] + rows.map(row)
        }
        let byUSR = Dictionary(symbols.map { ($0.usr, $0) }, uniquingKeysWith: { first, _ in first })
        let groups = Dictionary(grouping: rows, by: \.usr)
        let shown = cut ? " (showing first \(rows.count) of \(total) references)" : ""
        var lines = ["\(rowsOf.count) symbols named '\(name)'; pass usr for one.\(shown)"]
        let ordered = groups.keys.sorted { lhs, rhs in
            let left = byUSR[lhs].map { "\($0.definitionPath ?? ""):\($0.definitionLine ?? 0)" } ?? lhs
            let right = byUSR[rhs].map { "\($0.definitionPath ?? ""):\($0.definitionLine ?? 0)" } ?? rhs
            return left < right
        }
        for usr in ordered {
            let members = groups[usr] ?? []
            let symbol = byUSR[usr]
            let site = symbol.flatMap { sym in sym.definitionPath.map { "\($0):\(sym.definitionLine ?? 0)" } }
                ?? "definition not in the index"
            let all = rowsOf[usr] ?? members
            let of = members.count < all.count ? "\(members.count) of \(all.count) " : "\(all.count) "
            lines.append("")
            lines.append("\(symbol?.kind ?? "symbol") \(members.first?.symbolName ?? "")  \(site)  \(usr)  — " +
                "\(of)reference(s)\(count(all)):")
            lines.append(contentsOf: members.map(row))
        }
        let hidden = rowsOf.count - groups.count
        if hidden > 0 {
            lines.append("")
            lines.append("\(hidden) symbol\(hidden == 1 ? " has" : "s have") no row shown. " +
                "Raise maxResults, or pass the usr of one from find_symbol.")
        }
        return lines
    }

    // MARK: find_symbol

    private static func findSymbol(_ args: [String: Value], _ processor: RequestProcessor) async -> CallTool.Result {
        guard let symbolName = args["symbolName"]?.stringValue, !symbolName.isEmpty else {
            return error("find_symbol requires 'symbolName'")
        }
        let req = Request(
            op: "findSymbol",
            projectPath: args["projectPath"]?.stringValue,
            indexStorePath: args["indexStorePath"]?.stringValue,
            symbolName: symbolName,
            usr: nil,
            filePath: nil
        )
        let resp = await processor.handle(req)
        if let err = resp.error {
            return error(err)
        }

        let symbols = resp.symbols ?? []
        var lines = symbols.isEmpty
            ? ["No symbols found for '\(symbolName)'. \(notFoundHint)"]
            : symbolLines(symbols, name: symbolName)
        for note in [sdkNote(resp.sdkFunctionsLeftOut, name: symbolName, inFindSymbol: true), changedNote(resp, name: symbolName)].compactMap({ $0 }) {
            lines.append("\n⚠️  \(note)")
        }
        return .init(content: [text(lines.joined(separator: "\n"))])
    }

    private static let symbolLimit = 100

    /// What an empty answer to a name can mean.
    private static let notFoundHint = "Check the spelling and the case, and that the project has been built. The index " +
        "leaves out what is declared inside a function (a nested function, a local variable): a word search finds those. " +
        "An Objective-C method is named by its selector ('save:completion:')."

    /// The answer of find_symbol: every symbol named exactly `name`, as 2.2.6
    /// gave them, then at most `symbolLimit` of those a bare name matched by
    /// their labels: a bare `init` can match more than a session can read.
    static func symbolLines(_ symbols: [SymbolResult], name: String) -> [String] {
        let exact = symbols.filter { $0.name == name }
        let byLabels = symbols.filter { $0.name != name }
        let shownByLabels = byLabels.prefix(symbolLimit)
        let cut = shownByLabels.count < byLabels.count
            ? " (showing the \(exact.count) named exactly so and the first \(shownByLabels.count) of " +
            "\(byLabels.count) with labels; a name with its labels, such as " +
            "'\(shownByLabels.first?.name ?? name)', narrows them)"
            : ""
        var lines = ["Found \(symbols.count) symbol(s) named '\(name)'\(cut):\n"]
        for symbol in exact + shownByLabels {
            lines.append("  Name: \(symbol.name)")
            lines.append("  USR:  \(symbol.usr)")
            lines.append("  Kind: \(symbol.kind)  Language: \(symbol.language)")
            if let path = symbol.definitionPath, let line = symbol.definitionLine {
                lines.append("  Defined at: \(path):\(line)")
            }
            lines.append("")
        }
        return lines
    }

    // MARK: find_definition

    private static func findDefinition(_ args: [String: Value], _ processor: RequestProcessor) async -> CallTool.Result {
        guard let usr = args["usr"]?.stringValue, !usr.isEmpty else {
            return error("find_definition requires 'usr'")
        }
        let req = Request(
            op: "findDefinition",
            projectPath: args["projectPath"]?.stringValue,
            indexStorePath: args["indexStorePath"]?.stringValue,
            symbolName: nil,
            usr: usr,
            filePath: nil
        )
        let resp = await processor.handle(req)
        if let err = resp.error {
            return error(err)
        }
        let occurrences = resp.occurrences ?? []
        guard let occ = occurrences.first else {
            return .init(content: [text("No definition found for USR '\(usr)'.")])
        }
        let noteSuffix = [staleNote(resp), uncoveredNote(resp), otherPlatformNote(resp)]
            .compactMap { $0 }.map { "\n\n⚠️  \($0)" }.joined()
        return .init(content: [text("\(occ.symbolName) defined at:\n  \(occ.path):\(occ.line):\(occ.column)\(noteSuffix)")])
    }

    // MARK: find_conformances

    private static func findConformances(_ args: [String: Value], _ processor: RequestProcessor) async -> CallTool.Result {
        guard let usr = args["usr"]?.stringValue, !usr.isEmpty else {
            return error("find_conformances requires 'usr'")
        }
        let req = Request(
            op: "findConformances",
            projectPath: args["projectPath"]?.stringValue,
            indexStorePath: args["indexStorePath"]?.stringValue,
            symbolName: nil,
            usr: usr,
            filePath: nil
        )
        let resp = await processor.handle(req)
        if let err = resp.error {
            return error(err)
        }
        let occurrences = resp.occurrences ?? []
        let maxResults = max(1, args["maxResults"]?.intValue ?? 100)
        var lines = [occurrences.isEmpty
            ? "No conformances found for USR '\(usr)'."
            : "Found \(occurrences.count) conformance(s):\n"]
        for occ in occurrences.prefix(maxResults) {
            lines.append("  \(occ.symbolName)  at \(occ.path):\(occ.line)")
        }
        for note in [staleNote(resp), addedNote(resp), uncoveredNote(resp), otherPlatformNote(resp)].compactMap({ $0 }) {
            lines.append("\n⚠️  \(note)")
        }
        if occurrences.count > maxResults {
            lines.append("\nResults truncated. Increase maxResults to see all \(occurrences.count) conformances.")
        }
        return .init(content: [text(lines.joined(separator: "\n"))])
    }
}

// MARK: - find_overrides

extension Dispatcher {
    private static func findOverrides(_ args: [String: Value], _ processor: RequestProcessor) async -> CallTool.Result {
        guard let usr = args["usr"]?.stringValue, !usr.isEmpty else {
            return error("find_overrides requires 'usr'")
        }
        let req = Request(
            op: "findOverrides",
            projectPath: args["projectPath"]?.stringValue,
            indexStorePath: args["indexStorePath"]?.stringValue,
            symbolName: nil,
            usr: usr,
            filePath: nil
        )
        let resp = await processor.handle(req)
        if let err = resp.error {
            return error(err)
        }
        let occurrences = resp.occurrences ?? []
        let overridden = resp.overridden ?? []
        var lines = [occurrences.isEmpty
            ? "No overrides found for USR '\(usr)'."
            : "Found \(occurrences.count) override(s) or implementation(s), at every level:\n"]
        for occ in occurrences {
            lines.append("  \(occ.path):\(occ.line)  (\(occ.symbolName))  \(occ.usr)")
        }
        if !overridden.isEmpty {
            lines.append("\nThe symbol itself overrides or implements \(overridden.count):\n")
            for symbol in overridden {
                let site = symbol.definitionPath.map { "\($0):\(symbol.definitionLine ?? 0)" }
                    ?? "not declared in the project (the SDK's, or a dependency's)"
                lines.append("  \(site)  (\(symbol.name))  \(symbol.usr)")
            }
        }
        for note in [staleNote(resp), addedNote(resp), uncoveredNote(resp), otherPlatformNote(resp)].compactMap({ $0 }) {
            lines.append("\n⚠️  \(note)")
        }
        return .init(content: [text(lines.joined(separator: "\n"))])
    }
}

// MARK: - Notes on a name's answer

extension Dispatcher {
    /// The note for a name the index does not have, naming the files changed since
    /// the index last read them that mention it, or nil.
    static func changedNote(_ resp: Response, name: String) -> String? {
        mentionNote(resp.staleFiles, name: RenamePlanner.baseName(of: name))
    }

    /// The same note for find_overrides and find_conformances: such a file can
    /// declare an override or a conforming type that the answer lacks.
    static func addedNote(_ resp: Response) -> String? {
        resp.uncoveredName.flatMap { mentionNote(resp.changedMentioning, name: $0) }
    }

    private static func mentionNote(_ files: [String]?, name: String) -> String? {
        guard let files, !files.isEmpty else { return nil }
        return "\(staleHeader), and mentioning '\(name)': "
            + files.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ") + ". The index lacks what was added there."
    }

    /// The SDK's functions a bare name matched by their labels and left out,
    /// and how to ask for one. find_symbol lists no symbol of the SDK, even by
    /// its full name, so its note sends the caller to find_references.
    static func sdkNote(_ leftOut: SDKFunctionsLeftOut?, name: String, inFindSymbol: Bool = false) -> String? {
        guard let leftOut else { return nil }
        let count = leftOut.count
        let subject = count == 1 ? "function of the SDK named '\(name)' is" : "functions of the SDK named '\(name)' are"
        guard !inFindSymbol else {
            return "\(count) \(subject) left out: find_symbol lists the project's symbols only. " +
                "find_references answers their uses by a full name, such as '\(leftOut.example)'."
        }
        return "\(count) \(subject) left out. Ask for \(count == 1 ? "it" : "one") with its labels, " +
            "such as '\(leftOut.example)'."
    }

    /// The places where the source has the name and the index no symbol of it:
    /// uses the compiler left out, or another symbol's.
    static func unindexedNote(_ resp: Response, name: String) -> String? {
        guard let places = resp.unindexedUses, !places.isEmpty else { return nil }
        let shown = places.prefix(20).joined(separator: ", ") + (places.count > 20 ? ", …" : "")
        return "The source has '\(RenamePlanner.baseName(of: name))' where the index has no symbol at " +
            "\(places.count) more place\(places.count == 1 ? "" : "s"): \(shown). Read them: the index lacks some " +
            "uses, such as code under an #if that was not compiled."
    }
}

// MARK: - Dispatch (file-level + status tools)

extension Dispatcher {
    // MARK: blast_radius

    private static func blastRadius(_ args: [String: Value], _ processor: RequestProcessor) async -> CallTool.Result {
        guard let filePath = args["filePath"]?.stringValue, !filePath.isEmpty else {
            return error("blast_radius requires 'filePath'")
        }
        let req = Request(
            op: "blastRadius",
            projectPath: args["projectPath"]?.stringValue,
            indexStorePath: args["indexStorePath"]?.stringValue,
            symbolName: nil,
            usr: nil,
            filePath: filePath
        )
        let resp = await processor.handle(req)
        if let err = resp.error {
            return error(err)
        }
        guard let br = resp.blastRadius else {
            return .init(content: [text("No blast radius data returned.")])
        }

        let fileName = (filePath as NSString).lastPathComponent
        var lines = blastRadiusLines(br, fileName: fileName, state: resp.askedFileState)
        if let elsewhere = resp.askedFileElsewhere {
            lines.insert(
                "⚠️  '\(fileName)' is not in the project this index belongs to: it is in \(elsewhere). "
                    + "These answers describe the indexed project's files, not that checkout's; pass its "
                    + "projectPath for its own index.\n",
                at: 0
            )
        }

        if let note = staleNote(resp) {
            lines.append("\n⚠️  \(note)")
        }
        if let uncovered = resp.uncoveredFiles, !uncovered.isEmpty {
            let places = Coverage.byDirectory(uncovered, under: "").prefix(3)
                .map { "\($0.directory) (\($0.count))" }.joined(separator: ", ")
            lines.append(
                "\n⚠️  Dependents and covering tests may be missing: \(uncovered.count) Swift "
                    + "file\(uncovered.count == 1 ? "" : "s") under the project have no index unit (\(places)); "
                    + "uses there are not counted. status lists them."
            )
        }

        return .init(content: [text(lines.joined(separator: "\n"))])
    }

    /// Format the blast-radius result into output lines (without the
    /// freshness note, which the caller appends). "Safe to edit in
    /// isolation" is said only for a file the index has read as it is now:
    /// for a path with no file, a file with no unit, or one changed after its
    /// unit, the dependents are unknown, and that is said first, in place of
    /// a result.
    private static func blastRadiusLines(_ br: BlastRadiusResult, fileName: String, state: String?) -> [String] {
        if state == "missing" {
            return [
                "'\(fileName)' does not exist at that path: no dependents can be judged. Check the path; "
                    + "for a file about to be created, its dependents are unknown, not absent."
            ]
        }
        if state == "noUnit" {
            return [
                "'\(fileName)' has no index unit yet (new, or outside every built target): its dependents "
                    + "are unknown, not absent. A word search finds uses of its symbols."
            ]
        }
        guard !br.affectedFiles.isEmpty else {
            if state == "stale" {
                return [
                    "'\(fileName)' changed after the index last read it: the index finds no dependents, "
                        + "but dependents of its new code are unknown. A word search finds uses of its symbols."
                ]
            }
            return ["No dependents found for '\(fileName)' — safe to edit in isolation."]
        }

        var lines = [
            "Blast radius for '\(fileName)': \(br.affectedFiles.count) affected file(s)\n",
            "Direct dependents:"
        ]
        for file in br.directDependents { lines.append("  \(file)") }
        if !br.coveringTests.isEmpty {
            lines.append("\nCovering tests:")
            for file in br.coveringTests { lines.append("  \(file)") }
        }

        let directSet = Set(br.directDependents)
        let testsSet = Set(br.coveringTests)
        let others = br.affectedFiles.filter { !directSet.contains($0) && !testsSet.contains($0) }
        if !others.isEmpty {
            lines.append("\nTransitive dependents (\(others.count)):")
            for file in others.prefix(20) { lines.append("  \(file)") }
            if others.count > 20 {
                lines.append("  … and \(others.count - 20) more")
            }
        }
        return lines
    }

    // MARK: status

    private static func status(_ args: [String: Value], _ processor: RequestProcessor) async -> CallTool.Result {
        let req = Request(
            op: "status",
            projectPath: args["projectPath"]?.stringValue,
            indexStorePath: args["indexStorePath"]?.stringValue,
            symbolName: nil,
            usr: nil,
            filePath: nil
        )
        let resp = await processor.handle(req)
        if let err = resp.error {
            return error(err)
        }
        guard let status = resp.status else {
            return .init(content: [text("No status data returned.")])
        }

        var lines: [String] = [
            "Index store: \(status.indexStorePath)",
            "Last updated: \(status.indexMtime ?? "unknown")\(keeping(status.indexStorePath, status))"
        ]
        for store in status.additionalStores {
            let written = IndexQuerier.newestDirectoryWrite(inTreeAt: store)
                .map { ISO8601DateFormatter().string(from: $0) } ?? "unknown"
            lines.append("Also read: \(store) (last updated \(written)\(keeping(store, status)))")
        }

        // Decided per file from the index's own unit dates: a file is listed
        // when it changed after the newest unit that answers for it.
        lines.append(contentsOf: staleLines(status))
        lines.append(contentsOf: otherPlatformLines(status))
        lines.append(contentsOf: coverageLines(status))

        return .init(content: [text(lines.joined(separator: "\n"))])
    }

    /// For the kept index, whether its keeper runs.
    private static func keeping(_ store: String, _ status: StatusResult) -> String {
        guard store == status.keptStore else { return "" }
        return status.isKept ? ", kept up to date by a language server" : ", no language server keeps it now"
    }

    /// The status lines on the stale files, by what re-indexes them.
    private static func staleLines(_ status: StatusResult) -> [String] {
        guard !status.staleFiles.isEmpty else {
            return ["\nNo indexed source file has changed since the index last read it."]
        }
        let package = Set(status.staleRebuiltByPackage)
        let packageMark = "(package's own index)"
        var lines = ["\n\(staleHeader) (\(status.staleFileCount)):"]
        for file in status.staleFiles.prefix(20) {
            lines.append("  \(file)" + (package.contains(file) ? "  \(packageMark)" : ""))
        }
        if status.staleFileCount > 20 {
            lines.append("  … and \(status.staleFileCount - 20) more")
        }
        if status.staleFiles.count > package.count {
            lines.append("\nAnswers may show these files' old lines \(xcodeReindexes).")
        }
        if !package.isEmpty {
            lines.append(
                (status.staleFiles.count > package.count ? "" : "\n")
                    + "Files marked \(packageMark) show their old lines \(packageReindexes)."
            )
        }
        return lines
    }

    /// The status lines on files whose code for another platform the index
    /// has not read since they changed.
    private static func otherPlatformLines(_ status: StatusResult) -> [String] {
        let files = status.otherPlatformFiles
        guard !files.isEmpty else { return [] }
        return ["\nFiles whose code for another platform the index has not read since they changed (\(files.count)):"]
            + files.prefix(20).map { "  \($0)" } + (files.count > 20 ? ["  … and \(files.count - 20) more"] : [])
            + ["Their code under #if for that platform is missing from answers until its index is rebuilt; "
                + "a word search finds uses there."]
    }

    /// The status lines on the Swift files the index has no unit for.
    private static func coverageLines(_ status: StatusResult) -> [String] {
        guard status.projectRoot != nil else {
            return ["\nCoverage not checked: pass projectPath to list the Swift files the index has no unit for."]
        }
        guard !status.uncoveredFiles.isEmpty else {
            return ["\nEvery Swift file under the project has an index unit."]
        }
        return [
            "\nSwift files with no index unit (\(status.uncoveredFiles.count)); answers cannot include uses in them:"
        ] + Coverage.byDirectory(status.uncoveredFiles, under: "").map { "  \($0.directory) (\($0.count))" } + [
            "They are outside every target Xcode builds, or not indexed yet (new files); "
                + "a word search finds uses there."
        ]
    }

    // MARK: plan_rename

    /// Emits a pretty-printed JSON plan inside a ```json fence, with a
    /// note naming the files among its ranges that changed after the index
    /// last read them.
    private static func planRename(_ args: [String: Value], _ processor: RequestProcessor) async -> CallTool.Result {
        guard let usr = args["usr"]?.stringValue, !usr.isEmpty else {
            return error("plan_rename requires 'usr'")
        }
        guard let newName = args["newName"]?.stringValue, !newName.isEmpty else {
            return error("plan_rename requires 'newName'")
        }
        let maxRanges = max(1, args["maxRanges"]?.intValue ?? 500)
        let req = Request(
            op: "planRename",
            projectPath: args["projectPath"]?.stringValue,
            indexStorePath: args["indexStorePath"]?.stringValue,
            usr: usr,
            newName: newName
        )
        let resp = await processor.handle(req)
        if let err = resp.error {
            return error(err)
        }
        guard let fullPlan = resp.renamePlan else {
            return .init(content: [text("No plan returned.")])
        }

        let plan = fullPlan.capped(at: maxRanges)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let jsonString: String
        do {
            let data = try encoder.encode(plan)
            jsonString = String(data: data, encoding: .utf8) ?? "{}"
        } catch {
            return self.error("Failed to encode rename plan: \(error.localizedDescription)")
        }

        var lines = ["```json", jsonString, "```"]
        if plan.truncated {
            lines.append("")
            lines.append("⚠️  Plan truncated to \(plan.ranges.count) of \(fullPlan.ranges.count) ranges. Re-invoke with a larger `maxRanges` to see the rest.")
        }
        let notes = [staleNote(resp), uncoveredNote(resp), otherPlatformNote(resp)].map { $0.map { "⚠️  \($0)" } }
        for note in ([storedNameNote(fullPlan), nameInUseNote(plan)] + notes).compactMap({ $0 }) {
            lines += ["", note]
        }
        return .init(content: [text(lines.joined(separator: "\n"))])
    }

    // MARK: helpers

    static let staleHeader = "Changed since the index last read them"

    /// What re-indexes a stale file Xcode's store holds.
    static let xcodeReindexes = "until Xcode re-indexes them (on its own while the project is open, "
        + "or on a build in Xcode or with xcodebuild)"
    /// What re-indexes a stale file only a package's own store holds. No
    /// platform is named: which one the language server indexes for is its
    /// own setting.
    static let packageReindexes = "until a language server or `swift build --build-tests` in that package "
        + "updates its index"

    /// The note for files an answer names that changed after the index last
    /// read them, by what re-indexes them, or nil when there are none.
    private static func staleNote(_ resp: Response) -> String? {
        guard let files = resp.staleFiles, !files.isEmpty else { return nil }
        let package = Set(resp.staleRebuiltByPackage ?? [])
        let names = { (files: [String]) in files.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ") }
        var parts: [String] = []
        if case let byXcode = files.filter({ !package.contains($0) }), !byXcode.isEmpty {
            parts.append("\(staleHeader): \(names(byXcode)). Their lines in this answer may be off \(xcodeReindexes).")
        }
        if case let byPackage = files.filter(package.contains), !byPackage.isEmpty {
            parts.append(
                "\(staleHeader), in a package's own index: \(names(byPackage)). Their lines in this answer may be "
                    + "off \(packageReindexes)."
            )
        }
        return parts.joined(separator: " ")
    }

    /// The note for a plan that renames what is also data, or nil.
    private static func storedNameNote(_ plan: RenamePlan) -> String? {
        guard plan.ranges.contains(where: { $0.reasons.contains(.nameIsStored) }) else { return nil }
        return "⚠️  The name is also stored data where a range says name_is_stored: a Codable key, a raw value, "
            + "or a saved model's name. Renamed alone, the code builds, new data is written under the new name and older "
            + "data no longer reads. Keep the old name for the data: a raw value on the case (`= \"old\"`), "
            + "`CodingKeys` for the type, or for SwiftData `@Attribute(originalName:)` or a migration."
    }

    /// The note for a new name that a file of the plan already uses, or nil.
    private static func nameInUseNote(_ plan: RenamePlan) -> String? {
        guard plan.warnings.contains(.newNameInUse) else { return nil }
        return "⚠️  '\(plan.newName)' already stands in a file this plan edits. If it is another symbol, a local variable or a "
            + "parameter there, the renamed name can be taken for it, and the code may still build: check those files first."
    }

    /// The note for an answer whose name also appears in Swift files the
    /// index has no unit for, or nil.
    private static func uncoveredNote(_ resp: Response) -> String? {
        guard let name = resp.uncoveredName, let files = resp.uncoveredFiles, !files.isEmpty else { return nil }
        let shown = files.prefix(5).joined(separator: ", ") + (files.count > 5 ? ", …" : "")
        let count = files.count == 1 ? "1 Swift file" : "\(files.count) Swift files"
        return "Uses may be missing: '\(name)' also appears in \(count) the index has no unit for: "
            + "\(shown). A word search finds the uses there."
    }

    /// The note for an answer whose name also appears in files whose code for
    /// another platform the index has not read since they changed, or nil.
    private static func otherPlatformNote(_ resp: Response) -> String? {
        guard let name = resp.uncoveredName, let files = resp.otherPlatformFiles, !files.isEmpty else { return nil }
        let shown = files.prefix(5).joined(separator: ", ") + (files.count > 5 ? ", …" : "")
        let count = files.count == 1 ? "1 Swift file whose" : "\(files.count) Swift files whose"
        return "Uses may be missing: '\(name)' also appears in \(count) code for another platform (under #if) "
            + "the index has not read since \(files.count == 1 ? "it" : "they") changed: \(shown). "
            + "A word search finds the uses there."
    }

    private static func text(_ string: String) -> Tool.Content {
        .text(string)
    }

    private static func error(_ message: String) -> CallTool.Result {
        .init(content: [text("Error: \(message)")], isError: true)
    }
}
