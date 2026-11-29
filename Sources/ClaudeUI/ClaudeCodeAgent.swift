import Foundation
import JavaScriptCore

public struct ClaudeXMLToolCall: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var parameters: [String: String]

    public init(id: String = UUID().uuidString, name: String, parameters: [String: String] = [:]) {
        self.id = id
        self.name = name
        self.parameters = parameters
    }

    public var summaryLabel: String {
        if let path = parameters["path"], !path.isEmpty { return "\(name)(\(path))" }
        if let query = parameters["query"], !query.isEmpty { return "\(name)(\"\(query)\")" }
        if let url = parameters["url"], !url.isEmpty { return "\(name)(\(url))" }
        if let pattern = parameters["pattern"], !pattern.isEmpty { return "\(name)(\"\(pattern)\")" }
        return name
    }
}

public struct ClaudeXMLToolExecution: Identifiable, Codable, Equatable, Sendable {
    public enum Status: String, Codable, Equatable, Sendable {
        case running, succeeded, failed, awaitingApproval, rejected
    }

    public var id: String
    public var call: ClaudeXMLToolCall
    public var status: Status
    public var output: String

    public init(
        id: String = UUID().uuidString, call: ClaudeXMLToolCall, status: Status = .running, output: String = ""
    ) {
        self.id = id
        self.call = call
        self.status = status
        self.output = output
    }
}

public enum ClaudeXMLSegment: Equatable, Sendable {
    case text(String)
    case thinking(String)
    case toolCall(ClaudeXMLToolCall)
}

public struct ClaudeCodeAgentTurn: Identifiable, Codable, Equatable, Sendable {
    public enum Role: String, Codable, Equatable, Sendable { case user, assistant }
    public var id: UUID
    public var role: Role
    public var text: String
    public var thinking: String
    public var toolExecutions: [ClaudeXMLToolExecution]
    public var attachments: [ClaudeAttachmentPayload]
    public var rawModelOutput: String

    public init(
        id: UUID = UUID(), role: Role, text: String = "", thinking: String = "",
        toolExecutions: [ClaudeXMLToolExecution] = [], attachments: [ClaudeAttachmentPayload] = [],
        rawModelOutput: String = ""
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.thinking = thinking
        self.toolExecutions = toolExecutions
        self.attachments = attachments
        self.rawModelOutput = rawModelOutput
    }
}

public struct ClaudeCodeAgentSession: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var updatedAt: Date
    public var statusRaw: String
    public var archived: Bool
    public var permissionRaw: String
    public var environmentName: String
    public var environmentVariables: String
    public var repositoryOwner: String
    public var repositoryName: String
    public var repositoryBranch: String
    public var effortRaw: String
    public var turns: [ClaudeCodeAgentTurn]

    public init(
        id: String = UUID().uuidString,
        title: String,
        updatedAt: Date = Date(),
        statusRaw: String = "idle",
        archived: Bool = false,
        permissionRaw: String = CodePermission.auto.rawValue,
        environmentName: String = "Default",
        environmentVariables: String = "",
        repositoryOwner: String = "",
        repositoryName: String = "",
        repositoryBranch: String = "main",
        effortRaw: String = CodeEffort.high.rawValue,
        turns: [ClaudeCodeAgentTurn] = []
    ) {
        self.id = id
        self.title = title
        self.updatedAt = updatedAt
        self.statusRaw = statusRaw
        self.archived = archived
        self.permissionRaw = permissionRaw
        self.environmentName = environmentName
        self.environmentVariables = environmentVariables
        self.repositoryOwner = repositoryOwner
        self.repositoryName = repositoryName
        self.repositoryBranch = repositoryBranch
        self.effortRaw = effortRaw
        self.turns = turns
    }

    public var permission: CodePermission {
        get { CodePermission(rawValue: permissionRaw) ?? .auto }
        set { permissionRaw = newValue.rawValue }
    }

    public var sessionStatus: CodeSessionStatus {
        switch statusRaw {
        case "working": .working
        case "needsInput": .needsInput
        case "readyForReview": .readyForReview
        case "completed": .completed
        default: .idle
        }
    }

    public var fullRepositorySlug: String? {
        guard !repositoryName.isEmpty else { return nil }
        if repositoryOwner.isEmpty { return repositoryName }
        return "\(repositoryOwner)/\(repositoryName)"
    }

    public func toCodeSessionSummary() -> CodeSession {
        let fmt = RelativeDateTimeFormatter()
        fmt.unitsStyle = .abbreviated
        let rel = fmt.localizedString(for: updatedAt, relativeTo: Date())
        let repoPart = fullRepositorySlug.map { "\($0) · \(repositoryBranch)" } ?? environmentName
        let detail = "\(repoPart) · \(rel)"
        return CodeSession(
            id: id, title: title, detail: detail, status: sessionStatus,
            location: .cloud, archived: archived)
    }
}

public enum ClaudeXMLToolParser {
    public static let supportedToolNames: Set<String> = [
        "list_files", "read_file", "write_file", "edit_file", "delete_file",
        "search_files", "run_js", "github_read", "web_search", "read_webpage"
    ]

    public static func isMutatingTool(_ name: String) -> Bool {
        name == "write_file" || name == "edit_file" || name == "delete_file"
    }

    public static func buildSystemPrompt(
        permission: CodePermission,
        repositorySlug: String?,
        branch: String,
        environmentName: String,
        environmentVariables: String,
        workspaceFiles: [String]
    ) -> String {
        let fileList =
            workspaceFiles.isEmpty
            ? "(workspace is currently empty)"
            : workspaceFiles.map { "- \($0)" }.joined(separator: "\n")
        let repoInfo =
            repositorySlug.map { "Connected GitHub repository: \($0) (branch: \(branch))" }
            ?? "No external GitHub repository selected (working in local on-device sandbox)."
        let envInfo =
            environmentVariables.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Environment: \(environmentName)"
            : "Environment: \(environmentName)\nVariables:\n\(environmentVariables)"
        let modeRule: String
        switch permission {
        case .plan:
            modeRule =
                "PERMISSION MODE = PLAN ONLY: Do NOT call write_file, edit_file, or delete_file. "
                + "Inspect files/repos using read-only XML tools and present a clear step-by-step plan."
        case .acceptEdits:
            modeRule =
                "PERMISSION MODE = ACCEPT EDITS: Read-only tools execute automatically; "
                + "write_file/edit_file/delete_file will pause for user approval before writing."
        case .auto:
            modeRule =
                "PERMISSION MODE = AUTO: All XML tools execute automatically in your agent loop."
        }

        return """
            You are an autonomous software engineering agent inside the Code workspace on iOS.
            You operate on a real persistent sandbox directory and can inspect files, write multi-file projects, \
            edit code, run JavaScript tests, query GitHub, and search technical documentation using XML Tool Calling.

            \(repoInfo)
            \(envInfo)
            \(modeRule)

            Current workspace files:
            \(fileList)

            ## XML TOOL CALLING PROTOCOL

            Before calling tools, you may optionally reason inside `<thinking>...</thinking>`.
            To invoke one or more tools, emit exact `<tool_call>` XML blocks:

            <tool_call name="TOOL_NAME">
            <param name="PARAM_NAME">VALUE</param>
            </tool_call>

            Wait for `<tool_results>` from the runtime after emitting `<tool_call>` blocks. Do NOT invent or \
            fabricate `<tool_results>` yourself. Once all tasks are verified and complete, provide a concise \
            final summary without `<tool_call>` tags.

            ## AVAILABLE XML TOOLS

            1. `list_files` — List files in the sandbox workspace.
               Params: `path` (optional subdirectory, default `.`)
            2. `read_file` — Read a workspace file with line numbers.
               Params: `path` (required), `start_line` (optional), `end_line` (optional)
            3. `write_file` — Create or overwrite a file in the workspace (creates parent folders automatically).
               Params: `path` (required), `content` (required full file content)
            4. `edit_file` — Replace an exact snippet in an existing workspace file.
               Params: `path` (required), `old_text` (required exact match), `new_text` (required replacement)
            5. `delete_file` — Delete a file from the workspace.
               Params: `path` (required)
            6. `search_files` — Search across all workspace files.
               Params: `pattern` (required substring or regex)
            7. `run_js` — Execute JavaScript in JavaScriptCore (`console.log` is captured).
               Params: `code` (required JS snippet)
            8. `github_read` — List a directory or read a file from a public/connected GitHub repository.
               Params: `repo` (`owner/name`, optional if connected), `path` (optional), `ref` (optional branch)
            9. `web_search` — Search DuckDuckGo for documentation, APIs, or error solutions.
               Params: `query` (required)
            10. `read_webpage` — Read clean text from any documentation URL.
               Params: `url` (required)
            """
    }

    public static func parseSegments(_ raw: String) -> [ClaudeXMLSegment] {
        var segments: [ClaudeXMLSegment] = []
        var cursor = raw.startIndex

        while cursor < raw.endIndex {
            let nextThinking = raw.range(of: "<thinking>", options: .caseInsensitive, range: cursor..<raw.endIndex)
            let nextToolCall = findNextToolOpenTag(in: raw, from: cursor)

            let chosenThinking: Bool
            if let th = nextThinking, let tc = nextToolCall {
                chosenThinking = th.lowerBound < tc.openRange.lowerBound
            } else {
                chosenThinking = (nextThinking != nil)
            }

            if chosenThinking, let thOpen = nextThinking {
                let prefix = String(raw[cursor..<thOpen.lowerBound])
                appendNonEmptyText(prefix, to: &segments)
                if let thClose = raw.range(
                    of: "</thinking>", options: .caseInsensitive, range: thOpen.upperBound..<raw.endIndex)
                {
                    let body = String(raw[thOpen.upperBound..<thClose.lowerBound])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !body.isEmpty { segments.append(.thinking(body)) }
                    cursor = thClose.upperBound
                } else {
                    let body = String(raw[thOpen.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !body.isEmpty { segments.append(.thinking(body)) }
                    cursor = raw.endIndex
                }
            } else if let tc = nextToolCall {
                let prefix = String(raw[cursor..<tc.openRange.lowerBound])
                appendNonEmptyText(prefix, to: &segments)
                if tc.selfClosing {
                    segments.append(.toolCall(.init(name: tc.toolName, parameters: [:])))
                    cursor = tc.openRange.upperBound
                } else if let closeRange = raw.range(
                    of: tc.closingTag, options: .caseInsensitive, range: tc.openRange.upperBound..<raw.endIndex)
                {
                    let inner = String(raw[tc.openRange.upperBound..<closeRange.lowerBound])
                    let params = extractParameters(from: inner, toolName: tc.toolName)
                    segments.append(.toolCall(.init(name: tc.toolName, parameters: params)))
                    cursor = closeRange.upperBound
                } else {
                    // Unclosed streaming tag at tail: treat remaining raw text conservatively
                    appendNonEmptyText(String(raw[tc.openRange.lowerBound...]), to: &segments)
                    cursor = raw.endIndex
                }
            } else {
                appendNonEmptyText(String(raw[cursor...]), to: &segments)
                cursor = raw.endIndex
            }
        }
        return segments
    }

    public static func extractToolCalls(_ raw: String) -> [ClaudeXMLToolCall] {
        parseSegments(raw).compactMap { segment in
            if case .toolCall(let call) = segment { return call }
            return nil
        }
    }

    public static func extractThinking(_ raw: String) -> String {
        parseSegments(raw).compactMap { segment in
            if case .thinking(let t) = segment { return t }
            return nil
        }.joined(separator: "\n\n")
    }

    public static func extractVisibleProse(_ raw: String) -> String {
        parseSegments(raw).compactMap { segment in
            if case .text(let t) = segment { return t }
            return nil
        }.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func formatToolResults(_ executions: [ClaudeXMLToolExecution]) -> String {
        var lines = ["<tool_results>"]
        for exec in executions {
            let statusAttr = exec.status == .succeeded ? "ok" : (exec.status == .rejected ? "rejected" : "error")
            lines.append("<tool_result name=\"\(exec.call.name)\" status=\"\(statusAttr)\">")
            lines.append(exec.output)
            lines.append("</tool_result>")
        }
        lines.append("</tool_results>")
        return lines.joined(separator: "\n")
    }

    private struct ToolOpenMatch {
        let toolName: String
        let openRange: Range<String.Index>
        let closingTag: String
        let selfClosing: Bool
    }

    private static func findNextToolOpenTag(in text: String, from start: String.Index) -> ToolOpenMatch? {
        var best: ToolOpenMatch?
        let searchRange = start..<text.endIndex
        let nsRange = NSRange(searchRange, in: text)

        // 1. Canonical <tool_call name="tool_name"> or <tool_call name='tool_name'/>
        let canonicalPattern = "<tool_call\\s+name=[\"']([a-zA-Z0-9_]+)[\"']\\s*(/?)>"
        if let regex = try? NSRegularExpression(pattern: canonicalPattern, options: [.caseInsensitive]),
            let match = regex.firstMatch(in: text, range: nsRange),
            let fullRange = Range(match.range, in: text),
            let nameRange = Range(match.range(at: 1), in: text),
            let slashRange = Range(match.range(at: 2), in: text)
        {
            let name = String(text[nameRange]).lowercased()
            let selfClosing = !text[slashRange].isEmpty
            best = ToolOpenMatch(
                toolName: name, openRange: fullRange, closingTag: "</tool_call>", selfClosing: selfClosing)
        }

        // 2. Direct shorthand tags e.g. <write_file>...</write_file> or <list_files/>
        let namesAlternation = supportedToolNames.sorted().joined(separator: "|")
        let shorthandPattern = "<(\(namesAlternation))\\s*(/?)>"
        if let regex = try? NSRegularExpression(pattern: shorthandPattern, options: [.caseInsensitive]),
            let match = regex.firstMatch(in: text, range: nsRange),
            let fullRange = Range(match.range, in: text),
            let nameRange = Range(match.range(at: 1), in: text),
            let slashRange = Range(match.range(at: 2), in: text)
        {
            if best == nil || fullRange.lowerBound < best!.openRange.lowerBound {
                let name = String(text[nameRange]).lowercased()
                let selfClosing = !text[slashRange].isEmpty
                best = ToolOpenMatch(
                    toolName: name, openRange: fullRange, closingTag: "</\(name)>", selfClosing: selfClosing)
            }
        }

        return best
    }

    private static func extractParameters(from inner: String, toolName: String) -> [String: String] {
        var params: [String: String] = [:]

        // 1. Extract <param name="key">...</param> using exact closing </param> boundaries
        let paramOpenPattern = "<param\\s+name=[\"']([a-zA-Z0-9_]+)[\"']\\s*>"
        if let openRegex = try? NSRegularExpression(pattern: paramOpenPattern, options: [.caseInsensitive]) {
            var scan = inner.startIndex
            while scan < inner.endIndex {
                let nsRange = NSRange(scan..<inner.endIndex, in: inner)
                guard let match = openRegex.firstMatch(in: inner, range: nsRange),
                    let openRange = Range(match.range, in: inner),
                    let keyRange = Range(match.range(at: 1), in: inner)
                else { break }
                let key = String(inner[keyRange])
                if let closeRange = inner.range(
                    of: "</param>", options: .caseInsensitive, range: openRange.upperBound..<inner.endIndex)
                {
                    let rawVal = String(inner[openRange.upperBound..<closeRange.lowerBound])
                    params[key] = unwrapCDATAAndTrimEdges(rawVal, preserveTrailingNewlineForContent: key == "content")
                    scan = closeRange.upperBound
                } else {
                    let rawVal = String(inner[openRange.upperBound...])
                    params[key] = unwrapCDATAAndTrimEdges(rawVal, preserveTrailingNewlineForContent: key == "content")
                    break
                }
            }
        }
        if !params.isEmpty { return params }

        // 2. Shorthand child tags e.g. <path>index.html</path><content>...</content>
        let knownKeys = [
            "path", "content", "old_text", "new_text", "pattern", "code", "query",
            "url", "repo", "ref", "start_line", "end_line"
        ]
        for key in knownKeys {
            let openTag = "<\(key)>"
            let closeTag = "</\(key)>"
            if let oRange = inner.range(of: openTag, options: .caseInsensitive),
                let cRange = inner.range(
                    of: closeTag, options: .caseInsensitive, range: oRange.upperBound..<inner.endIndex)
            {
                let rawVal = String(inner[oRange.upperBound..<cRange.lowerBound])
                params[key] = unwrapCDATAAndTrimEdges(rawVal, preserveTrailingNewlineForContent: key == "content")
            }
        }
        if !params.isEmpty { return params }

        // 3. Single bare value shorthand e.g. <web_search>swift actors</web_search>
        let bare = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        if !bare.isEmpty {
            switch toolName {
            case "web_search": params["query"] = bare
            case "read_webpage": params["url"] = bare
            case "read_file", "delete_file", "list_files": params["path"] = bare
            case "search_files": params["pattern"] = bare
            case "run_js": params["code"] = bare
            default: break
            }
        }
        return params
    }

    private static func unwrapCDATAAndTrimEdges(
        _ value: String, preserveTrailingNewlineForContent: Bool
    ) -> String {
        var s = value
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<![CDATA[") && trimmed.hasSuffix("]]>") {
            let start = trimmed.index(trimmed.startIndex, offsetBy: 9)
            let end = trimmed.index(trimmed.endIndex, offsetBy: -3)
            return String(trimmed[start..<end])
        }
        if s.hasPrefix("\r\n") {
            s.removeFirst(2)
        } else if s.hasPrefix("\n") {
            s.removeFirst()
        }
        if s.hasSuffix("\r\n") {
            s.removeLast(2)
        } else if s.hasSuffix("\n") {
            s.removeLast()
        }
        if !preserveTrailingNewlineForContent {
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s
    }

    private static func appendNonEmptyText(_ text: String, to segments: inout [ClaudeXMLSegment]) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        segments.append(.text(cleaned))
    }
}

public struct ClaudeSandboxFileEntry: Identifiable, Equatable, Sendable {
    public var id: String { relativePath }
    public let relativePath: String
    public let byteSize: Int
    public let isHTMLPreviewable: Bool

    public init(relativePath: String, byteSize: Int, isHTMLPreviewable: Bool) {
        self.relativePath = relativePath
        self.byteSize = byteSize
        self.isHTMLPreviewable = isHTMLPreviewable
    }
}

public struct ClaudeCodeSandboxWorkspace: Sendable {
    public let rootDirectory: URL

    public init(sessionID: String, baseDirectory: URL? = nil) {
        let safeID = sessionID.replacingOccurrences(of: "[^a-zA-Z0-9_-]", with: "_", options: .regularExpression)
        if let baseDirectory {
            self.rootDirectory = baseDirectory.appendingPathComponent(safeID, isDirectory: true)
        } else {
            let appSupport =
                FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.rootDirectory =
                appSupport
                .appendingPathComponent("ClaudeWorkspace", isDirectory: true)
                .appendingPathComponent("CodeWorkspaces", isDirectory: true)
                .appendingPathComponent(safeID, isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    }

    public func resolveSafeURL(for relativePath: String) -> URL? {
        let cleaned = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        let stripped = cleaned == "." ? "" : cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let baseStd = rootDirectory.standardizedFileURL.path
        let candidate =
            stripped.isEmpty
            ? rootDirectory.standardizedFileURL
            : rootDirectory.appendingPathComponent(stripped).standardizedFileURL
        guard candidate.path == baseStd || candidate.path.hasPrefix(baseStd + "/") else {
            return nil
        }
        return candidate
    }

    public func listEntries(subpath: String = ".") -> [ClaudeSandboxFileEntry] {
        guard let target = resolveSafeURL(for: subpath) else { return [] }
        let baseStd = rootDirectory.standardizedFileURL.path
        guard
            let enumerator = FileManager.default.enumerator(
                at: target, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles])
        else { return [] }

        var entries: [ClaudeSandboxFileEntry] = []
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                vals.isRegularFile == true
            else { continue }
            let full = fileURL.standardizedFileURL.path
            guard full.hasPrefix(baseStd + "/") else { continue }
            let rel = String(full.dropFirst(baseStd.count + 1))
            let ext = fileURL.pathExtension.lowercased()
            let isHTML = (ext == "html" || ext == "htm" || ext == "svg")
            entries.append(.init(relativePath: rel, byteSize: vals.fileSize ?? 0, isHTMLPreviewable: isHTML))
        }
        return entries.sorted { $0.relativePath < $1.relativePath }
    }

    public func importAttachment(_ payload: ClaudeAttachmentPayload) {
        guard let dest = resolveSafeURL(for: payload.fileName) else { return }
        try? FileManager.default.createDirectory(
            at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        switch payload.kind {
        case .textFile:
            try? payload.textContent.data(using: .utf8)?.write(to: dest, options: .atomic)
        case .image:
            if let data = Data(base64Encoded: payload.base64Data) {
                try? data.write(to: dest, options: .atomic)
            }
        }
    }

    public func executeTool(
        _ call: ClaudeXMLToolCall,
        defaultRepoSlug: String? = nil,
        defaultBranch: String = "main"
    ) async -> (succeeded: Bool, output: String) {
        switch call.name {
        case "list_files":
            let path = call.parameters["path"] ?? "."
            guard resolveSafeURL(for: path) != nil else {
                return (false, "Invalid path outside sandbox: \(path)")
            }
            let items = listEntries(subpath: path)
            if items.isEmpty {
                return (true, "Workspace directory '\(path)' is empty.")
            }
            let formatted = items.map {
                "\($0.relativePath) (\(ClaudeAttachmentExtractor.formatByteCount($0.byteSize)))"
            }.joined(separator: "\n")
            return (true, formatted)

        case "read_file":
            guard let path = call.parameters["path"], !path.isEmpty else {
                return (false, "Missing required parameter 'path'.")
            }
            guard let fileURL = resolveSafeURL(for: path),
                FileManager.default.fileExists(atPath: fileURL.path)
            else {
                return (false, "File not found: \(path)")
            }
            guard let data = try? Data(contentsOf: fileURL),
                let content = ClaudeAttachmentExtractor.decodePlainString(data)
            else {
                return (false, "Could not decode file as text: \(path)")
            }
            let allLines = content.components(separatedBy: "\n")
            let start = max(1, Int(call.parameters["start_line"] ?? "") ?? 1)
            let end = min(allLines.count, Int(call.parameters["end_line"] ?? "") ?? min(allLines.count, start + 399))
            guard start <= end, !allLines.isEmpty else {
                return (true, "(empty file)")
            }
            let numbered = (start...end).map { lineNum in
                String(format: "%4d | %@", lineNum, allLines[lineNum - 1])
            }.joined(separator: "\n")
            return (true, numbered)

        case "write_file":
            guard let path = call.parameters["path"], !path.isEmpty else {
                return (false, "Missing required parameter 'path'.")
            }
            let content = call.parameters["content"] ?? ""
            guard let fileURL = resolveSafeURL(for: path) else {
                return (false, "Path outside workspace sandbox is not allowed: \(path)")
            }
            do {
                try FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(content.utf8).write(to: fileURL, options: .atomic)
                let lines = content.components(separatedBy: "\n").count
                return (true, "Wrote \(path) (\(content.utf8.count) bytes, \(lines) lines).")
            } catch {
                return (false, "Failed to write \(path): \(error.localizedDescription)")
            }

        case "edit_file":
            guard let path = call.parameters["path"], !path.isEmpty,
                let oldText = call.parameters["old_text"], !oldText.isEmpty,
                let newText = call.parameters["new_text"]
            else {
                return (false, "Missing required parameters: 'path', 'old_text', and 'new_text'.")
            }
            guard let fileURL = resolveSafeURL(for: path),
                let existing = try? String(contentsOf: fileURL, encoding: .utf8)
            else {
                return (false, "File not found or unreadable: \(path)")
            }
            let occurrences = existing.components(separatedBy: oldText).count - 1
            guard occurrences > 0 else {
                return (false, "old_text was not found in \(path). Call read_file first to verify exact contents.")
            }
            guard occurrences == 1 else {
                return (false, "old_text matched \(occurrences) locations in \(path); include more surrounding lines.")
            }
            let updated = existing.replacingOccurrences(of: oldText, with: newText)
            do {
                try Data(updated.utf8).write(to: fileURL, options: .atomic)
                return (true, "Updated \(path) successfully.")
            } catch {
                return (false, "Failed writing \(path): \(error.localizedDescription)")
            }

        case "delete_file":
            guard let path = call.parameters["path"], !path.isEmpty,
                let fileURL = resolveSafeURL(for: path)
            else {
                return (false, "Invalid 'path' parameter.")
            }
            do {
                try FileManager.default.removeItem(at: fileURL)
                return (true, "Deleted \(path).")
            } catch {
                return (false, "Could not delete \(path): \(error.localizedDescription)")
            }

        case "search_files":
            guard let pattern = call.parameters["pattern"], !pattern.isEmpty else {
                return (false, "Missing required parameter 'pattern'.")
            }
            let entries = listEntries()
            var matches: [String] = []
            let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            for entry in entries {
                guard let url = resolveSafeURL(for: entry.relativePath),
                    let text = try? String(contentsOf: url, encoding: .utf8)
                else { continue }
                for (idx, line) in text.components(separatedBy: "\n").enumerated() {
                    let hit: Bool
                    if let regex {
                        hit = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
                    } else {
                        hit = line.localizedCaseInsensitiveContains(pattern)
                    }
                    if hit {
                        matches.append("\(entry.relativePath):\(idx + 1): \(line.prefix(160))")
                        if matches.count >= 60 { break }
                    }
                }
                if matches.count >= 60 { break }
            }
            return (true, matches.isEmpty ? "No matches for '\(pattern)'." : matches.joined(separator: "\n"))

        case "run_js":
            guard let code = call.parameters["code"], !code.isEmpty else {
                return (false, "Missing required parameter 'code'.")
            }
            return Self.evaluateJavaScript(code)

        case "github_read":
            let repo =
                (call.parameters["repo"]?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
                    $0.isEmpty ? nil : $0
                } ?? defaultRepoSlug ?? ""
            guard !repo.isEmpty, repo.contains("/") else {
                return (false, "Specify 'repo' as 'owner/name' or connect a repository first.")
            }
            let ref = call.parameters["ref"] ?? defaultBranch
            let path = call.parameters["path"] ?? ""
            return await Self.fetchGitHubContent(repo: repo, path: path, ref: ref)

        case "web_search":
            guard let query = call.parameters["query"], !query.isEmpty else {
                return (false, "Missing required parameter 'query'.")
            }
            do {
                let results = try await ClaudeDuckDuckGoSearch.search(query: query, maxResults: 5)
                if results.isEmpty { return (true, "No DuckDuckGo results for '\(query)'.") }
                return (true, ClaudeDuckDuckGoSearch.formatContextPrompt(query: query, results: results))
            } catch {
                return (false, "DuckDuckGo search error: \(error.localizedDescription)")
            }

        case "read_webpage":
            guard let urlStr = call.parameters["url"], !urlStr.isEmpty else {
                return (false, "Missing required parameter 'url'.")
            }
            do {
                let page = try await ClaudeDuckDuckGoSearch.fetchWebpageExcerpt(urlString: urlStr, maxCharacters: 6000)
                return (true, "Title: \(page.title)\nURL: \(urlStr)\n\n\(page.content)")
            } catch {
                return (false, "Webpage read error: \(error.localizedDescription)")
            }

        default:
            return (false, "Unknown XML tool '\(call.name)'.")
        }
    }

    public static func evaluateJavaScript(_ code: String) -> (succeeded: Bool, output: String) {
        guard let context = JSContext() else {
            return (false, "JavaScriptCore unavailable.")
        }
        _ = context.evaluateScript(
            """
            var __claudeLogs = [];
            function __fmt(args) { return Array.prototype.slice.call(args).map(String).join(' '); }
            var console = {
              log: function() { __claudeLogs.push(__fmt(arguments)); },
              warn: function() { __claudeLogs.push('[warn] ' + __fmt(arguments)); },
              error: function() { __claudeLogs.push('[error] ' + __fmt(arguments)); }
            };
            """)
        let result = context.evaluateScript(code)
        let logs =
            (context.objectForKeyedSubscript("__claudeLogs")?.toArray() as? [Any])?.map { "\($0)" } ?? []
        if let exc = context.exception, !exc.isUndefined, !exc.isNull {
            let errText = exc.toString() ?? "JavaScript runtime error"
            let prefix = logs.isEmpty ? "" : logs.joined(separator: "\n") + "\n"
            return (false, prefix + "Error: " + errText)
        }
        var parts = logs
        if let result, !result.isUndefined, let str = result.toString(), !str.isEmpty {
            parts.append("=> " + str)
        }
        return (true, parts.isEmpty ? "(completed with no output)" : parts.joined(separator: "\n"))
    }

    public static func fetchGitHubBranches(repo: String, session: URLSession = .shared) async -> [CodeBranch] {
        let cleaned = repo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: "https://api.github.com/repos/\(cleaned)/branches?per_page=30") else {
            return [.init(id: "main", name: "main", isDefault: true)]
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: req),
            let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
            let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else {
            return [.init(id: "main", name: "main", isDefault: true)]
        }
        let branches = arr.compactMap { item -> CodeBranch? in
            guard let name = item["name"] as? String, !name.isEmpty else { return nil }
            return CodeBranch(id: name, name: name, isDefault: name == "main" || name == "master")
        }
        return branches.isEmpty ? [.init(id: "main", name: "main", isDefault: true)] : branches
    }

    public static func fetchGitHubContent(
        repo: String, path: String, ref: String, session: URLSession = .shared
    ) async -> (succeeded: Bool, output: String) {
        let cleanPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        var components = URLComponents(
            string: "https://api.github.com/repos/\(repo)/contents" + (cleanPath.isEmpty ? "" : "/\(cleanPath)"))
        if !ref.isEmpty {
            components?.queryItems = [.init(name: "ref", value: ref)]
        }
        guard let url = components?.url else {
            return (false, "Invalid GitHub repository or path.")
        }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                return (false, "Invalid GitHub API response.")
            }
            guard (200...299).contains(http.statusCode) else {
                return (false, "GitHub API returned HTTP \(http.statusCode) for \(repo)/\(cleanPath).")
            }
            let obj = try JSONSerialization.jsonObject(with: data)
            if let list = obj as? [[String: Any]] {
                let rows = list.compactMap { item -> String? in
                    guard let name = item["name"] as? String, let type = item["type"] as? String else { return nil }
                    let p = (item["path"] as? String) ?? name
                    return type == "dir" ? "[dir]  \(p)/" : "[file] \(p)"
                }
                return (true, rows.isEmpty ? "(empty directory)" : rows.joined(separator: "\n"))
            }
            if let dict = obj as? [String: Any],
                let b64 = (dict["content"] as? String)?.replacingOccurrences(of: "\n", with: ""),
                let fileData = Data(base64Encoded: b64),
                let decoded = ClaudeAttachmentExtractor.decodePlainString(fileData)
            {
                return (true, ClaudeAttachmentExtractor.truncateText(decoded, maxCharacters: 40_000))
            }
            return (false, "Unsupported or binary GitHub object at \(cleanPath).")
        } catch {
            return (false, "GitHub request failed: \(error.localizedDescription)")
        }
    }
}

public enum ClaudeCodeSessionAction: Equatable, Sendable {
    case back
    case sendFollowUp(String, [ClaudeAttachmentPayload])
    case stop
    case setPermission(CodePermission)
    case approvePendingTools
    case rejectPendingTools
    case saveFileToArtifacts(path: String, content: String)
    case openExternalURL(URL)
}

#if canImport(UIKit)
    import PhotosUI
    import SwiftUI
    import UIKit
    import UniformTypeIdentifiers
    import WebKit

    public struct ClaudeCodeSessionView: View {
        let session: ClaudeCodeAgentSession
        let isRunning: Bool
        let streamingThinking: String
        let streamingProse: String
        let streamingStatus: String?
        let workspace: ClaudeCodeSandboxWorkspace
        let onAction: (ClaudeCodeSessionAction) -> Void

        @State private var draft = ""
        @State private var pendingAttachments: [ClaudeAttachmentPayload] = []
        @State private var showingWorkspaceFiles = false
        @State private var previewFilePath: String?
        @State private var selectedPhotoItems: [PhotosPickerItem] = []
        @State private var showingFileImporter = false
        @State private var showingCamera = false
        @State private var inspectedText: IdentifiableString?
        @FocusState private var focused: Bool

        private var workspaceEntries: [ClaudeSandboxFileEntry] {
            workspace.listEntries()
        }

        private var primaryHTMLFile: ClaudeSandboxFileEntry? {
            workspaceEntries.first { $0.relativePath.lowercased() == "index.html" }
                ?? workspaceEntries.first(where: \.isHTMLPreviewable)
        }

        private var hasPendingApproval: Bool {
            session.turns.contains { turn in
                turn.toolExecutions.contains { $0.status == .awaitingApproval }
            }
        }

        public init(
            session: ClaudeCodeAgentSession,
            isRunning: Bool,
            streamingThinking: String = "",
            streamingProse: String = "",
            streamingStatus: String? = nil,
            workspace: ClaudeCodeSandboxWorkspace,
            onAction: @escaping (ClaudeCodeSessionAction) -> Void
        ) {
            self.session = session
            self.isRunning = isRunning
            self.streamingThinking = streamingThinking
            self.streamingProse = streamingProse
            self.streamingStatus = streamingStatus
            self.workspace = workspace
            self.onAction = onAction
        }

        public var body: some View {
            VStack(spacing: 0) {
                topBar
                Divider().opacity(0.4)
                timeline
                if hasPendingApproval && !isRunning {
                    approvalBanner
                }
                composer
            }
            .foregroundStyle(ClaudePalette.ink)
            .background(ClaudePalette.background)
            .sheet(isPresented: $showingWorkspaceFiles) {
                ClaudeCodeWorkspaceSheet(
                    workspace: workspace,
                    onPreviewHTML: { relPath in
                        showingWorkspaceFiles = false
                        previewFilePath = relPath
                    },
                    onSaveArtifact: { path, content in
                        onAction(.saveFileToArtifacts(path: path, content: content))
                    })
            }
            .fullScreenCover(
                item: Binding(
                    get: { previewFilePath.map(IdentifiableString.init) },
                    set: { previewFilePath = $0?.value })
            ) { item in
                ClaudeWorkspaceHTMLPreviewModal(
                    workspace: workspace, relativePath: item.value,
                    onSaveArtifact: { path, content in
                        onAction(.saveFileToArtifacts(path: path, content: content))
                    })
            }
            .sheet(item: $inspectedText) { item in
                ClaudeSelectTextSheet(text: item.value)
            }
            .onChange(of: selectedPhotoItems) { _, items in
                guard !items.isEmpty else { return }
                Task {
                    for (idx, item) in items.enumerated() {
                        if let data = try? await item.loadTransferable(type: Data.self),
                            let image = UIImage(data: data),
                            let payload = await ClaudeAttachmentExtractor.encodeImagePayload(
                                image, fileName: "CodePhoto-\(idx + 1).jpg")
                        {
                            pendingAttachments.append(payload)
                        }
                    }
                    selectedPhotoItems = []
                }
            }
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true
            ) { result in
                if case .success(let urls) = result {
                    Task {
                        for url in urls {
                            if let payload = await ClaudeAttachmentExtractor.loadFileURL(url) {
                                pendingAttachments.append(payload)
                            }
                        }
                    }
                }
            }
            .fullScreenCover(isPresented: $showingCamera) {
                ClaudeSystemImageSourcePicker(
                    sourceType: UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
                ) { image in
                    showingCamera = false
                    Task {
                        let name = "Capture-\(Int(Date().timeIntervalSince1970)).jpg"
                        if let payload = await ClaudeAttachmentExtractor.encodeImagePayload(image, fileName: name) {
                            pendingAttachments.append(payload)
                        }
                    }
                } onCancel: {
                    showingCamera = false
                }
            }
        }

        private var topBar: some View {
            HStack(spacing: 10) {
                Button {
                    onAction(.back)
                } label: {
                    Image(systemName: "chevron.left").font(.system(size: 20, weight: .light))
                        .frame(width: 42, height: 42)
                }.glassEffect(in: .circle).accessibilityLabel("Back to Code sessions")

                VStack(alignment: .leading, spacing: 2) {
                    Text(session.title).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                    HStack(spacing: 6) {
                        Circle()
                            .fill(isRunning ? ClaudePalette.orange : (hasPendingApproval ? .yellow : .green))
                            .frame(width: 6, height: 6)
                        Text(
                            isRunning
                                ? "Agent running XML tools…"
                                : (session.fullRepositorySlug ?? "On-device workspace")
                        )
                        .font(.system(size: 12)).foregroundStyle(ClaudePalette.secondary).lineLimit(1)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)

                if let htmlEntry = primaryHTMLFile {
                    Button {
                        previewFilePath = htmlEntry.relativePath
                    } label: {
                        Label("Preview", systemImage: "safari")
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 11).frame(height: 36)
                            .foregroundStyle(.white)
                            .background(ClaudePalette.orange, in: .capsule)
                    }.buttonStyle(.plain)
                }

                Button {
                    showingWorkspaceFiles = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "folder").font(.system(size: 15))
                        Text("\(workspaceEntries.count)")
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    }.padding(.horizontal, 11).frame(height: 38)
                }.glassEffect(in: .capsule).accessibilityLabel("Workspace files")
            }.padding(.horizontal, 14).padding(.vertical, 8)
        }

        private var timeline: some View {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        ForEach(session.turns) { turn in
                            if turn.role == .user {
                                userTurnView(turn)
                            } else {
                                assistantTurnView(turn)
                            }
                        }
                        if isRunning {
                            liveStreamingCard
                        }
                        Color.clear.frame(height: 1).id("codeBottom")
                    }.padding(16)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: session.turns.count) {
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("codeBottom", anchor: .bottom) }
                }
                .onChange(of: streamingProse) {
                    proxy.scrollTo("codeBottom", anchor: .bottom)
                }
            }
        }

        private func userTurnView(_ turn: ClaudeCodeAgentTurn) -> some View {
            VStack(alignment: .trailing, spacing: 8) {
                if !turn.attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(turn.attachments) { att in
                                if att.kind == .image,
                                    let data = Data(base64Encoded: att.base64Data),
                                    let uiImg = UIImage(data: data)
                                {
                                    Image(uiImage: uiImg).resizable().scaledToFill()
                                        .frame(width: 92, height: 92).clipped()
                                        .clipShape(.rect(cornerRadius: 14))
                                } else {
                                    Button {
                                        inspectedText = .init(value: att.textContent)
                                    } label: {
                                        HStack(spacing: 6) {
                                            Image(systemName: "doc.text.fill").foregroundStyle(ClaudePalette.orange)
                                            Text(att.fileName).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                        }.padding(.horizontal, 12).padding(.vertical, 8)
                                            .background(ClaudePalette.panel, in: .capsule)
                                    }.buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
                if !turn.text.isEmpty {
                    HStack {
                        Spacer(minLength: 36)
                        Text(turn.text).font(.system(size: 16)).padding(.horizontal, 15).padding(.vertical, 12)
                            .background(
                                ClaudePalette.adaptive(light: 0.92, dark: 0.17), in: .rect(cornerRadius: 22))
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .trailing)
        }

        private func assistantTurnView(_ turn: ClaudeCodeAgentTurn) -> some View {
            VStack(alignment: .leading, spacing: 12) {
                if !turn.thinking.isEmpty {
                    CodeThinkingDisclosure(thinking: turn.thinking)
                }
                ForEach(turn.toolExecutions) { exec in
                    XMLToolExecutionCard(execution: exec)
                }
                if !turn.text.isEmpty {
                    ClaudeMarkdownView(turn.text) { mdAction in
                        switch mdAction {
                        case .openLink(let url):
                            onAction(.openExternalURL(url))
                        case .copyCode(let code):
                            UIPasteboard.general.string = code
                        case .saveArtifact(let lang, let content):
                            onAction(.saveFileToArtifacts(path: (lang ?? "html") + "-snippet", content: content))
                        default:
                            break
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }

        private var liveStreamingCard: some View {
            VStack(alignment: .leading, spacing: 10) {
                if !streamingThinking.isEmpty {
                    CodeThinkingDisclosure(thinking: streamingThinking, initiallyExpanded: true)
                }
                if !streamingProse.isEmpty {
                    Text(streamingProse).font(.system(size: 15)).foregroundStyle(ClaudePalette.ink.opacity(0.9))
                }
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.85)
                    Text(streamingStatus ?? "Thinking & running XML tools…")
                        .font(.system(size: 13)).foregroundStyle(ClaudePalette.secondary)
                }
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(ClaudePalette.panel.opacity(0.6), in: .rect(cornerRadius: 18))
        }

        private var approvalBanner: some View {
            HStack(spacing: 10) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.yellow)
                VStack(alignment: .leading, spacing: 2) {
                    Text("XML File Edit Requires Approval").font(.system(size: 14, weight: .semibold))
                    Text("Review the proposed write_file / edit_file call above.")
                        .font(.system(size: 12)).foregroundStyle(ClaudePalette.secondary)
                }
                Spacer()
                Button("Reject") {
                    onAction(.rejectPendingTools)
                }.font(.system(size: 13, weight: .semibold)).foregroundStyle(.red)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(Color.red.opacity(0.14), in: .capsule)
                Button("Approve") {
                    onAction(.approvePendingTools)
                }.font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(ClaudePalette.orange, in: .capsule)
            }.padding(.horizontal, 14).padding(.vertical, 10)
                .background(ClaudePalette.panel)
        }

        private var composer: some View {
            VStack(alignment: .leading, spacing: 10) {
                if !pendingAttachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(pendingAttachments) { item in
                                HStack(spacing: 6) {
                                    Image(systemName: item.kind == .image ? "photo" : "doc.text")
                                        .font(.system(size: 12)).foregroundStyle(ClaudePalette.orange)
                                    Text(item.fileName).font(.system(size: 12, weight: .medium)).lineLimit(1)
                                    Button {
                                        pendingAttachments.removeAll { $0.id == item.id }
                                    } label: {
                                        Image(systemName: "xmark.circle.fill").font(.system(size: 13))
                                            .foregroundStyle(ClaudePalette.secondary)
                                    }.buttonStyle(.plain)
                                }.padding(.horizontal, 10).padding(.vertical, 6)
                                    .background(ClaudePalette.panel, in: .capsule)
                            }
                        }
                    }
                }
                TextField("Follow up or describe changes…", text: $draft, axis: .vertical)
                    .font(.system(size: 16)).lineLimit(1...8).focused($focused)
                    .padding(.horizontal, 6).padding(.top, 4)
                HStack(spacing: 8) {
                    Menu {
                        Button {
                            showingCamera = true
                        } label: {
                            Label("Camera", systemImage: "camera")
                        }
                        Button {
                            showingFileImporter = true
                        } label: {
                            Label("Attach Files (PDF, Code, ZIP, DOCX…)", systemImage: "doc.badge.plus")
                        }
                    } label: {
                        Image(systemName: "plus").font(.system(size: 18))
                            .frame(width: 34, height: 34)
                            .background(ClaudePalette.ink.opacity(0.08), in: .circle)
                    }
                    PhotosPicker(selection: $selectedPhotoItems, maxSelectionCount: 4, matching: .images) {
                        Image(systemName: "photo").font(.system(size: 16))
                            .frame(width: 34, height: 34)
                            .background(ClaudePalette.ink.opacity(0.08), in: .circle)
                    }
                    Menu {
                        ForEach(CodePermission.allCases, id: \.self) { mode in
                            Button {
                                onAction(.setPermission(mode))
                            } label: {
                                Label(
                                    mode.rawValue,
                                    systemImage: session.permission == mode ? "checkmark" : "bolt")
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "bolt").font(.system(size: 11))
                            Text(session.permission.rawValue).font(.system(size: 13, weight: .medium))
                        }.padding(.horizontal, 11).frame(height: 34)
                            .background(ClaudePalette.ink.opacity(0.08), in: .capsule)
                    }
                    Spacer()
                    if isRunning {
                        Button {
                            onAction(.stop)
                        } label: {
                            Image(systemName: "stop.fill").font(.system(size: 15)).foregroundStyle(.white)
                                .frame(width: 34, height: 34).background(ClaudePalette.orange, in: .circle)
                        }.buttonStyle(.plain)
                    } else {
                        let canSend =
                            !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || !pendingAttachments.isEmpty
                        Button {
                            let textToSend = draft
                            let atts = pendingAttachments
                            draft = ""
                            pendingAttachments = []
                            focused = false
                            onAction(.sendFollowUp(textToSend, atts))
                        } label: {
                            Image(systemName: "arrow.up").font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white).frame(width: 34, height: 34)
                                .background(ClaudePalette.orange, in: .circle)
                        }.buttonStyle(.plain).disabled(!canSend).opacity(canSend ? 1 : 0.4)
                    }
                }
            }
            .padding(10)
            .background(ClaudePalette.composer, in: .rect(cornerRadius: 24))
            .overlay { RoundedRectangle(cornerRadius: 24).stroke(ClaudePalette.ink.opacity(0.14), lineWidth: 0.6) }
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
    }

    private struct IdentifiableString: Identifiable {
        let value: String
        var id: String { value }
    }

    private struct CodeThinkingDisclosure: View {
        let thinking: String
        @State private var expanded: Bool

        init(thinking: String, initiallyExpanded: Bool = false) {
            self.thinking = thinking
            _expanded = State(initialValue: initiallyExpanded)
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "brain").font(.system(size: 12)).foregroundStyle(ClaudePalette.secondary)
                        Text("Agent reasoning").font(.system(size: 13, weight: .medium))
                            .foregroundStyle(ClaudePalette.secondary)
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold)).foregroundStyle(ClaudePalette.secondary)
                    }
                }.buttonStyle(.plain)
                if expanded {
                    Text(thinking)
                        .font(.system(size: 13))
                        .foregroundStyle(ClaudePalette.secondary)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ClaudePalette.panel, in: .rect(cornerRadius: 12))
                }
            }
        }
    }

    private struct XMLToolExecutionCard: View {
        let execution: ClaudeXMLToolExecution
        @State private var expanded = false

        private var statusIcon: (String, Color) {
            switch execution.status {
            case .running: ("hourglass", ClaudePalette.orange)
            case .succeeded: ("checkmark.circle.fill", .green)
            case .failed: ("xmark.octagon.fill", .red)
            case .awaitingApproval: ("hand.raised.circle.fill", .yellow)
            case .rejected: ("nosign", .red)
            }
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: statusIcon.0).foregroundStyle(statusIcon.1).font(.system(size: 14))
                        Text("<tool_call>").font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(ClaudePalette.orange)
                        Text(execution.call.summaryLabel)
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 11)).foregroundStyle(ClaudePalette.secondary)
                    }.padding(.horizontal, 12).padding(.vertical, 10).contentShape(.rect)
                }.buttonStyle(.plain)

                if expanded || execution.status == .awaitingApproval {
                    Divider().opacity(0.4)
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(execution.call.parameters.keys.sorted(), id: \.self) { key in
                            let val = execution.call.parameters[key] ?? ""
                            VStack(alignment: .leading, spacing: 3) {
                                Text("param: \(key)")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(ClaudePalette.secondary)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    Text(verbatim: String(val.prefix(4000)))
                                        .font(.system(size: 12, design: .monospaced))
                                        .textSelection(.enabled)
                                }.frame(maxHeight: 180)
                            }
                        }
                        if !execution.output.isEmpty {
                            Divider().opacity(0.3)
                            Text("tool_result:")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(ClaudePalette.secondary)
                            ScrollView(.horizontal, showsIndicators: false) {
                                Text(verbatim: String(execution.output.prefix(4000)))
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(execution.status == .failed ? .red : ClaudePalette.ink)
                                    .textSelection(.enabled)
                            }.frame(maxHeight: 160)
                        }
                    }.padding(12)
                }
            }
            .background(ClaudePalette.panel, in: .rect(cornerRadius: 16))
            .overlay { RoundedRectangle(cornerRadius: 16).stroke(ClaudePalette.ink.opacity(0.1), lineWidth: 0.6) }
        }
    }

    struct ClaudeCodeWorkspaceSheet: View {
        let workspace: ClaudeCodeSandboxWorkspace
        let onPreviewHTML: (String) -> Void
        let onSaveArtifact: (String, String) -> Void
        @Environment(\.dismiss) private var dismiss
        @State private var selectedFile: (path: String, content: String)?

        private var entries: [ClaudeSandboxFileEntry] { workspace.listEntries() }

        var body: some View {
            VStack(spacing: 12) {
                SheetHeader(
                    title: selectedFile?.path ?? "Workspace Files (\(entries.count))",
                    back: selectedFile != nil,
                    close: {
                        if selectedFile != nil { selectedFile = nil } else { dismiss() }
                    })
                if let file = selectedFile {
                    HStack(spacing: 10) {
                        Button {
                            UIPasteboard.general.string = file.content
                        } label: {
                            Label("Copy", systemImage: "doc.on.doc").font(.system(size: 13, weight: .medium))
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(ClaudePalette.panel, in: .capsule)
                        }.buttonStyle(.plain)
                        Button {
                            onSaveArtifact(file.path, file.content)
                        } label: {
                            Label("Save to Artifacts", systemImage: "square.on.circle")
                                .font(.system(size: 13, weight: .medium))
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(ClaudePalette.panel, in: .capsule)
                        }.buttonStyle(.plain)
                        if (file.path as NSString).pathExtension.lowercased().hasPrefix("htm")
                            || (file.path as NSString).pathExtension.lowercased() == "svg"
                        {
                            Button {
                                onPreviewHTML(file.path)
                            } label: {
                                Label("Live Preview", systemImage: "safari")
                                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                                    .padding(.horizontal, 12).padding(.vertical, 7)
                                    .background(ClaudePalette.orange, in: .capsule)
                            }.buttonStyle(.plain)
                        }
                        Spacer()
                    }.padding(.horizontal, 16)
                    ScrollView([.vertical, .horizontal]) {
                        Text(verbatim: file.content)
                            .font(.system(size: 13, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.background(ClaudePalette.panel, in: .rect(cornerRadius: 20))
                        .padding(.horizontal, 16).padding(.bottom, 16)
                } else if entries.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "folder").font(.system(size: 36, weight: .light))
                            .foregroundStyle(ClaudePalette.secondary)
                        Text("Workspace is empty").font(.system(size: 17, weight: .medium))
                        Text("Files created by XML <tool_call name=\"write_file\"> appear here.")
                            .font(.system(size: 14)).foregroundStyle(ClaudePalette.secondary)
                            .multilineTextAlignment(.center).padding(.horizontal, 28)
                    }.frame(maxWidth: .infinity).padding(.top, 56)
                    Spacer()
                } else {
                    ScrollView {
                        RowGroup {
                            ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                                SheetRow(
                                    title: entry.relativePath,
                                    symbol: entry.isHTMLPreviewable ? "safari" : "doc.text",
                                    value: ClaudeAttachmentExtractor.formatByteCount(entry.byteSize),
                                    chevron: true
                                ) {
                                    if let url = workspace.resolveSafeURL(for: entry.relativePath),
                                        let data = try? Data(contentsOf: url),
                                        let text = ClaudeAttachmentExtractor.decodePlainString(data)
                                    {
                                        selectedFile = (entry.relativePath, text)
                                    }
                                }
                                if idx + 1 < entries.count { RowDivider() }
                            }
                        }.padding(.horizontal, 16)
                    }
                }
            }.background(ClaudePalette.background).foregroundStyle(ClaudePalette.ink)
                .presentationDragIndicator(.visible).presentationCornerRadius(34)
        }
    }

    struct ClaudeWorkspaceHTMLPreviewModal: View {
        let workspace: ClaudeCodeSandboxWorkspace
        let relativePath: String
        let onSaveArtifact: (String, String) -> Void
        @Environment(\.dismiss) private var dismiss
        @State private var reloadToken = 0

        var body: some View {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 18)).frame(width: 40, height: 40)
                    }.glassEffect(in: .circle)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(relativePath).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                        Text("Multi-file Sandbox WebView").font(.system(size: 11))
                            .foregroundStyle(ClaudePalette.secondary)
                    }
                    Spacer()
                    Button {
                        reloadToken &+= 1
                    } label: {
                        Image(systemName: "arrow.clockwise").frame(width: 40, height: 40)
                    }.glassEffect(in: .circle)
                    if let fileURL = workspace.resolveSafeURL(for: relativePath) {
                        ShareLink(item: fileURL) {
                            Image(systemName: "square.and.arrow.up").frame(width: 40, height: 40)
                        }.glassEffect(in: .circle)
                    }
                }.padding(.horizontal, 16).padding(.vertical, 10)
                Divider()
                if let fileURL = workspace.resolveSafeURL(for: relativePath) {
                    SandboxDirectoryWebView(
                        fileURL: fileURL, rootDirectory: workspace.rootDirectory, reloadToken: reloadToken)
                } else {
                    Text("File not found.").padding()
                }
            }.background(ClaudePalette.background).foregroundStyle(ClaudePalette.ink)
        }
    }

    private struct SandboxDirectoryWebView: UIViewRepresentable {
        let fileURL: URL
        let rootDirectory: URL
        let reloadToken: Int

        func makeCoordinator() -> Coordinator { Coordinator() }

        func makeUIView(context: Context) -> WKWebView {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            config.defaultWebpagePreferences.allowsContentJavaScript = true
            return WKWebView(frame: .zero, configuration: config)
        }

        func updateUIView(_ webView: WKWebView, context: Context) {
            let key = "\(reloadToken):\(fileURL.path)"
            guard context.coordinator.lastKey != key else { return }
            context.coordinator.lastKey = key
            webView.loadFileURL(fileURL, allowingReadAccessTo: rootDirectory)
        }

        @MainActor final class Coordinator {
            var lastKey: String?
        }
    }

    struct ClaudeSystemImageSourcePicker: UIViewControllerRepresentable {
        let sourceType: UIImagePickerController.SourceType
        let onCapture: (UIImage) -> Void
        let onCancel: () -> Void

        func makeCoordinator() -> Coordinator { Coordinator(onCapture: onCapture, onCancel: onCancel) }

        func makeUIViewController(context: Context) -> UIImagePickerController {
            let picker = UIImagePickerController()
            picker.sourceType = sourceType
            picker.delegate = context.coordinator
            return picker
        }

        func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

        @MainActor
        final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
            let onCapture: (UIImage) -> Void
            let onCancel: () -> Void

            init(onCapture: @escaping (UIImage) -> Void, onCancel: @escaping () -> Void) {
                self.onCapture = onCapture
                self.onCancel = onCancel
            }

            func imagePickerController(
                _ picker: UIImagePickerController,
                didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
            ) {
                if let image = info[.originalImage] as? UIImage {
                    onCapture(image)
                } else {
                    onCancel()
                }
            }

            func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
                onCancel()
            }
        }
    }
#endif
