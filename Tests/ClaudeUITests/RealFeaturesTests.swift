import Foundation
import Testing
@testable import ClaudeUI

@Test func htmlPreviewSupportDetectsHTMLAndSVGAndNormalizesDocuments() {
    #expect(ClaudeHTMLPreviewSupport.isPreviewableCode(language: "html", content: "<h1>Hello</h1>"))
    #expect(ClaudeHTMLPreviewSupport.isPreviewableCode(language: "SVG", content: "<svg><circle r='5'/></svg>"))
    let fullDoc = "<!DOCTYPE html><html><body>Hi</body></html>"
    #expect(ClaudeHTMLPreviewSupport.isPreviewableCode(language: nil, content: fullDoc))
    #expect(!ClaudeHTMLPreviewSupport.isPreviewableCode(language: "swift", content: "let x = 1 < 2 && 3 > 1"))
    #expect(!ClaudeHTMLPreviewSupport.isPreviewableCode(language: nil, content: "print('hello')"))

    #expect(ClaudeHTMLPreviewSupport.isSubstantialRawHTML("<div class=\"card\"><h2>Dashboard</h2><p>Live</p></div>"))
    #expect(!ClaudeHTMLPreviewSupport.isSubstantialRawHTML("<br>"))

    let rawFragment = "<title>Solar Tracker</title><div id='app'>Ready</div>"
    #expect(ClaudeHTMLPreviewSupport.extractTitle(from: rawFragment) == "Solar Tracker")

    let normalized = ClaudeHTMLPreviewSupport.normalizedHTMLDocument(source: "<h1>Widget</h1>", language: "html")
    #expect(normalized.contains("<!DOCTYPE html>"))
    #expect(normalized.contains("viewport"))
    #expect(normalized.contains("claudePreviewError"))

    let markdown = """
        Here is your interactive app:

        ```html
        <!doctype html>
        <html><head><title>Pomodoro Timer</title></head><body><button>Start</button></body></html>
        ```
        """
    let extracted = ClaudeHTMLPreviewSupport.extractArtifacts(from: markdown)
    #expect(extracted.count == 1)
    #expect(extracted.first?.title == "Pomodoro Timer")
}

@Test func duckDuckGoParserUnwrapsRedirectsAndExtractsHTMLAndInstantAnswers() throws {
    let wrapped = "//duckduckgo.com/l/?uddg=https%3A%2F%2Fdeveloper.apple.com%2Fswift%2F&rut=abcdef"
    #expect(ClaudeDuckDuckGoSearch.unwrapDuckDuckGoURL(wrapped) == "https://developer.apple.com/swift/")

    let sampleDDGHTML = """
        <div class="result results_links results_links_deep web-result">
          <h2 class="result__title">
            <a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fswift.org%2Fblog%2F&amp;rut=123">Swift.org &amp; Blog</a>
          </h2>
          <a class="result__snippet" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fswift.org%2Fblog%2F">Official announcements for <b>Swift</b>6.</a>
        </div>
        """
    let htmlResults = ClaudeDuckDuckGoSearch.parseHTMLResults(sampleDDGHTML, limit: 5)
    #expect(htmlResults.count == 1)
    #expect(htmlResults[0].title == "Swift.org & Blog")
    #expect(htmlResults[0].url == "https://swift.org/blog/")
    #expect(htmlResults[0].domain == "swift.org")
    #expect(htmlResults[0].snippet == "Official announcements for Swift 6.")

    let instantJSON: [String: Any] = [
        "Heading": "DuckDuckGo",
        "AbstractText": "DuckDuckGo is an internet privacy company.",
        "AbstractURL": "https://en.wikipedia.org/wiki/DuckDuckGo",
        "RelatedTopics": [
            [
                "Text": "DuckDuckGo - Official site",
                "FirstURL": "https://duckduckgo.com/"
            ]
        ]
    ]
    let jsonData = try JSONSerialization.data(withJSONObject: instantJSON)
    let iaResults = ClaudeDuckDuckGoSearch.parseInstantAnswerJSON(jsonData)
    #expect(iaResults.count == 2)
    #expect(iaResults[0].url == "https://en.wikipedia.org/wiki/DuckDuckGo")

    let sampleWebpage = """
        <html><head><title>Article Title</title><script>var bad = 1;</script></head>
        <body><nav>Menu</nav><main><h1>Headline</h1><p>Clean body paragraph.</p></main></body></html>
        """
    let readable = ClaudeDuckDuckGoSearch.extractReadableWebpage(from: sampleWebpage, limit: 500)
    #expect(readable.title == "Article Title")
    #expect(readable.excerpt.contains("Headline"))
    #expect(readable.excerpt.contains("Clean body paragraph."))
    #expect(!readable.excerpt.contains("var bad"))

    #expect(ClaudeDuckDuckGoSearch.shouldAutoSearch(prompt: "Quais são as últimas notícias de hoje sobre IA?"))
    #expect(!ClaudeDuckDuckGoSearch.shouldAutoSearch(prompt: "Write a Swift function to reverse an array"))
}

@Test func workspacePersistenceSlashCommandsCalculatorAndCleanSessionDefaults() throws {
    let clean = SessionState()
    #expect(clean.messages.isEmpty)
    #expect(clean.conversations.isEmpty)
    #expect(clean.projects.projects.isEmpty)
    #expect(clean.projects.suggestedRepository.isEmpty)
    #expect(clean.artifacts.items.isEmpty)
    #expect(clean.devices.rows.isEmpty)

    #expect(ClaudeSlashCommand.parse("/search swift 6 concurrency") == .search("swift 6 concurrency"))
    #expect(ClaudeSlashCommand.parse("/ddg Clima São Paulo") == .search("Clima São Paulo"))
    let expectedRead = ClaudeSlashCommand.readURL("https://example.com", question: "Resuma")
    #expect(ClaudeSlashCommand.parse("/read https://example.com Resuma") == expectedRead)
    #expect(ClaudeSlashCommand.parse("/html Jogo da velha neon") == .htmlApp("Jogo da velha neon"))
    #expect(ClaudeSlashCommand.parse("/calc 2^10 + sqrt(144)") == .calculate("2^10 + sqrt(144)"))
    #expect(ClaudeSlashCommand.parse("/limpar") == .clear)

    #expect(ClaudeAgentTools.evaluateMath("sqrt(144) + 2^10") == .success(1036))
    #expect(ClaudeAgentTools.evaluateMath("(15 * 4) / 2 - 5") == .success(25))
    #expect(ClaudeAgentTools.evaluateMath("10 / 0") == .failure(.divisionByZero))
    #expect(ClaudeAgentTools.evaluateMath("invalid(((") == .failure(.invalidSyntax))

    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = ClaudeWorkspaceStore(directory: tempDir)
    let source = ClaudeWebSearchResult(title: "Swift.org", url: "https://swift.org", snippet: "Swift language")
    let conv = ClaudeConversationSummary(
        title: "Pesquisa Swift",
        pinned: true,
        messages: [
            .init(isUser: true, text: "O que há de novo no Swift?"),
            .init(isUser: false, text: "Confira [1].", searchSources: [source])
        ])
    let snap = ClaudeWorkspaceSnapshot(
        fullName: "Maria Silva",
        nickname: "Maria",
        initials: "MS",
        instructions: "Responda em português.",
        conversations: [conv],
        projects: [.init(name: "App iOS", goal: "Shipping")],
        artifacts: [.init(title: "Preview", content: "<h1>Oi</h1>")],
        memoryNotes: [.init(title: "Preferência", markdown: "Tema escuro")])
    store.save(snap)

    let loaded = store.load()
    #expect(loaded.fullName == "Maria Silva")
    #expect(loaded.conversations.count == 1)
    #expect(loaded.conversations[0].messages[1].searchSources == [source])
    #expect(loaded.projects.count == 1)
    #expect(loaded.artifacts.count == 1)
    #expect(loaded.memoryNotes.count == 1)

    var session = SessionState()
    session.openConversation(loaded.conversations[0])
    #expect(session.messages.count == 2)
    #expect(session.messages[1].searchSources == [source])

    store.clearAll()
    #expect(store.load().conversations.isEmpty)
}

@Test func xmlToolParserExtractsThinkingAndUnescapedCodeCallsAndFormatsResults() {
    let rawResponse = """
        <thinking>
        I should create an interactive HTML page and verify the math helper in JavaScript.
        </thinking>
        Creating the requested workspace files now.
        <tool_call name="write_file">
        <param name="path">src/index.html</param>
        <param name="content">
        <!doctype html>
        <html><body><div class="card">1 < 2 && 3 > 1</div></body></html>
        </param>
        </tool_call>
        <run_js>
        <code >const items = [2, 4, 6]; console.log(items.reduce((a, b) => a + b, 0));</code>
        </run_js>
        """
    // Verify canonical <tool_call> with unescaped < and > inside HTML
    let calls = ClaudeXMLToolParser.extractToolCalls(rawResponse)
    #expect(!calls.isEmpty)
    #expect(calls[0].name == "write_file")
    #expect(calls[0].parameters["path"] == "src/index.html")
    #expect(calls[0].parameters["content"]?.contains("<div class=\"card\">1 < 2 && 3 > 1</div>") == true)

    let thinking = ClaudeXMLToolParser.extractThinking(rawResponse)
    #expect(thinking.contains("interactive HTML page"))
    let prose = ClaudeXMLToolParser.extractVisibleProse(rawResponse)
    #expect(prose.contains("Creating the requested workspace files now."))

    let shorthand = "<list_files/><web_search>Swift 6 Sendable</web_search>"
    let shorthandCalls = ClaudeXMLToolParser.extractToolCalls(shorthand)
    #expect(shorthandCalls.count == 2)
    #expect(shorthandCalls[0].name == "list_files")
    #expect(shorthandCalls[1].name == "web_search")
    #expect(shorthandCalls[1].parameters["query"] == "Swift 6 Sendable")

    let formatted = ClaudeXMLToolParser.formatToolResults([
        .init(call: calls[0], status: .succeeded, output: "Wrote src/index.html")
    ])
    #expect(formatted.contains("<tool_result name=\"write_file\" status=\"ok\">"))
    #expect(formatted.contains("Wrote src/index.html"))
}

@Test func codeSandboxWorkspaceExecutesFileToolsJavaScriptAndBlocksTraversal() async {
    let tempBase = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempBase) }

    let ws = ClaudeCodeSandboxWorkspace(sessionID: "test-session", baseDirectory: tempBase)

    // Block ../ path traversal
    #expect(ws.resolveSafeURL(for: "../escape.txt") == nil)
    let escapeRes = await ws.executeTool(
        .init(name: "write_file", parameters: ["path": "../escape.txt", "content": "nope"]))
    #expect(!escapeRes.succeeded)

    // write_file + list_files + read_file + edit_file + search_files + delete_file
    let writeRes = await ws.executeTool(
        .init(
            name: "write_file",
            parameters: ["path": "app/main.js", "content": "const greeting = 'Hello';\nconsole.log(greeting);"]))
    #expect(writeRes.succeeded)

    let listRes = await ws.executeTool(.init(name: "list_files"))
    #expect(listRes.succeeded)
    #expect(listRes.output.contains("app/main.js"))

    let editRes = await ws.executeTool(
        .init(
            name: "edit_file",
            parameters: [
                "path": "app/main.js",
                "old_text": "const greeting = 'Hello';",
                "new_text": "const greeting = 'Olá Mundo';"
            ]))
    #expect(editRes.succeeded)

    let readRes = await ws.executeTool(.init(name: "read_file", parameters: ["path": "app/main.js"]))
    #expect(readRes.succeeded)
    #expect(readRes.output.contains("Olá Mundo"))

    let searchRes = await ws.executeTool(.init(name: "search_files", parameters: ["pattern": "Olá"]))
    #expect(searchRes.succeeded)
    #expect(searchRes.output.contains("app/main.js:1:"))

    // JavaScriptCore execution via run_js
    let jsRes = await ws.executeTool(
        .init(name: "run_js", parameters: ["code": "console.log('sum:', 19 + 23); 6 * 7"]))
    #expect(jsRes.succeeded)
    #expect(jsRes.output.contains("sum: 42"))
    #expect(jsRes.output.contains("=> 42"))

    let delRes = await ws.executeTool(.init(name: "delete_file", parameters: ["path": "app/main.js"]))
    #expect(delRes.succeeded)
    #expect(ws.listEntries().isEmpty)
}

@Test func attachmentExtractorReadsArchivesCodeAndPersistsPayloadsInMessages() throws {
    let csvData = Data("name,score\nAna,98\nBruno,95\n".utf8)
    let csvExtracted = ClaudeAttachmentExtractor.extractTextFromArchiveOrData(csvData, fileName: "scores.csv")
    #expect(csvExtracted?.mimeType == "text/csv")
    #expect(csvExtracted?.text.contains("Ana,98") == true)

    // Construct an uncompressed (STORED method=0) minimal ZIP container holding word/document.xml (.docx)
    let docXML = "<w:document><w:body><w:p><w:t>Contrato Assinado 2026</w:t></w:p></w:body></w:document>"
    let xmlBytes = [UInt8](docXML.utf8)
    let entryName = [UInt8]("word/document.xml".utf8)
    var zipBytes: [UInt8] = [
        0x50, 0x4B, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    ]
    let sizeLE: [UInt8] = [
        UInt8(xmlBytes.count & 0xFF), UInt8((xmlBytes.count >> 8) & 0xFF),
        UInt8((xmlBytes.count >> 16) & 0xFF), UInt8((xmlBytes.count >> 24) & 0xFF)
    ]
    zipBytes.append(contentsOf: sizeLE)
    zipBytes.append(contentsOf: sizeLE)
    zipBytes.append(contentsOf: [UInt8(entryName.count & 0xFF), UInt8((entryName.count >> 8) & 0xFF), 0x00, 0x00])
    zipBytes.append(contentsOf: entryName)
    zipBytes.append(contentsOf: xmlBytes)

    let docxExtracted = ClaudeAttachmentExtractor.extractTextFromArchiveOrData(
        Data(zipBytes), fileName: "contrato.docx")
    #expect(docxExtracted?.text == "Contrato Assinado 2026")

    // Verify SessionState + ClaudePersistedMessage retain rich image & document payloads
    var state = SessionState()
    let pdfPayload = ClaudeAttachmentPayload(
        id: "pdf-1", fileName: "relatorio.pdf", kind: .textFile, mimeType: "application/pdf",
        textContent: "--- Page 1 of 1 ---\nReceita anual: R$ 1.2M", byteCount: 4096)
    let imgPayload = ClaudeAttachmentPayload(
        id: "img-1", fileName: "nota.jpg", kind: .image, mimeType: "image/jpeg",
        base64Data: Data([0xFF, 0xD8, 0xFF, 0xD9]).base64EncodedString(),
        ocrText: "TOTAL R$ 89,90", aspectRatio: 1.33, byteCount: 2048)

    state.reduce(.attachPayload(pdfPayload))
    state.reduce(.attachPayload(imgPayload))
    state.reduce(.send("Analise o relatório e a foto da nota"))

    #expect(state.messages.count == 1)
    #expect(state.messages[0].text == "Analise o relatório e a foto da nota")
    #expect(state.messages[0].attachmentPayloads.count == 2)
    #expect(state.messages[0].media.count == 1)

    let persisted = ClaudePersistedMessage(from: state.messages[0])
    let encoded = try JSONEncoder().encode(persisted)
    let decoded = try JSONDecoder().decode(ClaudePersistedMessage.self, from: encoded)
    let roundTripped = decoded.toChatMessage()
    #expect(roundTripped.attachmentPayloads == [pdfPayload, imgPayload])
    #expect(roundTripped.media.count == 1)
    #expect(roundTripped.attachmentPayloads[1].ocrText == "TOTAL R$ 89,90")
}

