import Darwin
import Foundation
import Testing
@testable import MuesliCore
@testable import MuesliNativeApp

@Suite("Native meeting chat request budgets")
struct MeetingChatNativeBudgetTests {
    @Test func plainHTTPAllowsIPv6Loopback() throws {
        let endpoint = "http://[::1]:8080/mcp"
        let definition = try MCPImportDiscovery.remote(name: "local", url: endpoint)
        #expect(try definition.resolvedTransport(environment: [:]).url == endpoint)
        #expect(throws: MCPConnectionError.self) {
            try MCPImportDiscovery.remote(name: "remote", url: "http://[2001:db8::1]:8080/mcp")
        }
    }

    @Test func httpRedirectsStayWithinTheConfiguredMCPOrigin() {
        let origin = URL(string: "https://fixture.example/mcp")
        #expect(MCPOriginBoundHTTP.permitsRedirect(from: origin, to: URL(string: "https://FIXTURE.example:443/other")))
        for other in ["https://another.example/mcp", "https://fixture.example:444/mcp", "http://fixture.example/mcp", "https://user@fixture.example/mcp"] {
            #expect(!MCPOriginBoundHTTP.permitsRedirect(from: origin, to: URL(string: other)))
        }
    }

    @Test(arguments: ["application/json", "text/event-stream"])
    func httpBudgetRejectsDeclaredAndStreamedOverflow(contentType: String) throws {
        let url = URL(string: "https://fixture.invalid")!
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for length in [nil, "8", "9"] as [String?] {
            let exceeded = DispatchSemaphore(value: 0)
            let request = MCPHTTPResponsePolicy(limit: 8) { exceeded.signal() }.attach(to: URLRequest(url: url))
            let client = MCPHTTPTestClient()
            let loader = MCPOriginBoundHTTP(request: request, cachedResponse: nil, client: client)
            let task = session.dataTask(with: request)
            var headers = ["Content-Type": contentType]
            headers["Content-Length"] = length
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers))
            loader.urlSession(session, dataTask: task, didReceive: response) { disposition in
                #expect(disposition == (length == "9" ? .cancel : .allow))
            }
            for size in [3, 5, 1, 1] {
                loader.urlSession(session, dataTask: task, didReceive: Data(repeating: 65, count: size))
            }
            loader.urlSession(session, task: task, didCompleteWithError: URLError(.cancelled))
            #expect(exceeded.wait(timeout: .now()) == .success)
            #expect(exceeded.wait(timeout: .now()) == .timedOut)
            #expect(client.bytes == (length == "9" ? 0 : 8))
            #expect(client.failures == [.dataLengthExceedsMaximum])
        }
        #expect(MCPToolSession.catalogWireLimit > MCPToolSession.toolWireLimit)
    }

    @Test func stdioRejectsUnterminatedFrameAndClosesSession() async throws {
        let json: [String: Any] = ["name": "frame", "transport": ["type": "stdio", "command": "/bin/sh",
            "args": ["-c", "read -r init; printf '123456789'; read -r more"]]]
        let definition = try MCPServerDefinition.parse(JSONSerialization.data(withJSONObject: json))
        let session = MCPToolSession(definition, wireLimit: 8)
        defer { Task { await session.close() } }
        for message in ["The MCP response exceeded the connection limit.", "The MCP connection has closed."] {
            do {
                _ = try await session.call("unused", arguments: "{}", authorized: {})
                Issue.record("Unexpected tool success")
            } catch { #expect(error.localizedDescription == message) }
        }
    }

    @Test @MainActor func manualGrantVerifiesManifestAndRejectsStaleOrVoiceChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MCPConnectionStore(supportDirectory: directory)
        try store.add(MCPImportDiscovery.remote(name: "fixture", url: "https://example.com/mcp"))
        var item = try store.connection("fixture")
        let tool = MCPToolInfo(name: "lookup", description: "Fixture", schema: "{}")
        var replaceAfterSave = false
        func definition() -> MuesliSetting {
            MuesliController.mcpGrantDefinition(store: store, item: item, tool: tool,
                current: { item }, didSave: { saved in
                    item = saved
                    if replaceAfterSave { _ = try? store.setTools([], for: saved) }
                }, refresh: {})
        }
        func change(_ setting: MuesliSetting, _ value: String, source: MuesliSettings.ApplySource) async throws {
            let config = AppConfig()
            _ = try await MuesliSettings.apply(.init(setting: setting.id, value: value), settings: [setting],
                snapshots: [setting.snapshot(config: config, source: source)], source: source, config: { config },
                persistedConfig: { Issue.record("Grant verification must read the manifest"); return config })
        }
        let first = definition()
        #expect(first.discovery.id == "mcp_tool_grants")
        for source in [MuesliSettings.ApplySource.voice, .confirmedPreference] {
            await #expect(throws: MuesliSettings.Failure.self) { try await change(first, "on", source: source) }
        }
        #expect(try store.connection(item.id).revision == item.revision)
        try await change(first, "on", source: .manualUI)
        #expect(try store.connection(item.id).tools == [tool])
        try await change(definition(), "off", source: .manualUI)
        #expect(try store.connection(item.id).tools.isEmpty)
        let stale = definition()
        try store.setTools([], for: item)
        await #expect(throws: MCPConnectionError.self) { try await change(stale, "on", source: .manualUI) }
        item = try store.connection(item.id)
        replaceAfterSave = true
        await #expect(throws: MuesliSettings.Failure.self) { try await change(definition(), "on", source: .manualUI) }
        #expect(try store.connection(item.id).tools.isEmpty)
    }

    @Test @MainActor func settingsStoreWriteAllowsMainActorToRunWhileCLIHoldsLock() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MCPConnectionStore(supportDirectory: directory)
        try store.add(MCPImportDiscovery.remote(name: "fixture", url: "https://example.com/mcp"))
        let item = try store.connection("fixture")
        let fd = open(directory.appendingPathComponent("MCP/.lock").path, O_RDWR)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(flock(fd, LOCK_EX) == 0)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let write = Task {
            try await store.perform { store in
                signal.yield()
                signal.finish()
                // Fail before blocking if a regression moves this operation onto the UI thread.
                try #require(pthread_main_np() == 0)
                try store.remove(item)
            }
        }
        for await _ in started { try #require(flock(fd, LOCK_UN) == 0) }
        try await write.value
        #expect(try store.list().isEmpty)
    }

    @Test func damagedConnectionIsIsolatedAndRecoverable() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MCPConnectionStore(supportDirectory: directory)
        let healthy = try MCPImportDiscovery.remote(name: "healthy", url: "https://example.com/mcp")
        let damaged = try MCPImportDiscovery.remote(name: "damaged", url: "https://example.com/mcp")
        try store.add(healthy)
        try store.add(damaged)
        let file = directory.appendingPathComponent("MCP/damaged.json")
        let saved = try Data(contentsOf: file)
        try Data("incomplete".utf8).write(to: file)
        #expect(try store.list().map(\.id) == ["healthy"])
        #expect(try store.inventory().unreadable == ["damaged"])
        #expect(throws: MCPConnectionError.self) { try store.add(damaged) }
        try store.setTools([], for: store.connection("healthy"))
        try saved.write(to: file)
        #expect(throws: MCPConnectionError.self) { try store.removeUnreadable("damaged") }
        try Data("incomplete".utf8).write(to: file)
        try store.removeUnreadable("damaged")
        try store.add(damaged)
        #expect(try store.list().map(\.id) == ["damaged", "healthy"])
    }

    @Test func failedMCPStartupReapsChildAndClosesAttempt() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("fixture.swift"), log = dir.appendingPathComponent("pid")
        let fixture = """
            import Foundation
            let log = FileHandle(forWritingAtPath: CommandLine.arguments[1])!
            log.seekToEndOfFile()
            log.write(Data((String(ProcessInfo.processInfo.processIdentifier) + "\\n").utf8))
            """ + "\n" + Self.mcpFixture.replacingOccurrences(of: #""capabilities": ["tools": [:]]"#, with: #""capabilities": [:]"#)
        try Data().write(to: log)
        try fixture.write(to: script, atomically: true, encoding: .utf8)
        let json: [String: Any] = ["name": "startup", "transport": ["type": "stdio", "command": "/usr/bin/swift", "args": [script.path, log.path]]]
        let session = MCPToolSession(try MCPServerDefinition.parse(JSONSerialization.data(withJSONObject: json)))
        for message in ["This MCP server does not offer tools.", "The MCP connection has closed."] {
            do { _ = try await session.call("unused", arguments: "{}", authorized: {}); Issue.record("Unexpected tool success") }
            catch { #expect(error.localizedDescription == message) }
        }
        let logText = try String(contentsOf: log, encoding: .utf8)
        let pid = try #require(Int32(logText.trimmingCharacters(in: .whitespacesAndNewlines)))
        for _ in 0..<100 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        await session.close()
    }

    @Test func chatReplyTimeoutIncludesPartialFrames() throws {
        var pair = [Int32](repeating: -1, count: 2)
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { close(pair[0]); close(pair[1]) }
        let writer = FileHandle(fileDescriptor: pair[1], closeOnDealloc: false)
        try writer.write(contentsOf: Data("partial".utf8))
        #expect(throws: POSIXError(.ETIMEDOUT)) { try ChatServiceReplyReader.read(from: pair[0], timeout: 0.05) }
        try writer.write(contentsOf: Data("done\n".utf8))
        #expect(try ChatServiceReplyReader.read(from: pair[0], timeout: 1) == Data("done\n".utf8))
    }

    @Test @MainActor func mcpImportGrantReplayAndRevocation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("fixture.swift")
        try Self.mcpFixture.write(to: source, atomically: true, encoding: .utf8)
        let json: [String: Any] = ["name": "fixture", "disabled_tools": ["other"],
            "transport": ["type": "stdio", "command": "/usr/bin/swift", "args": [source.path]]]
        let definition = try MCPServerDefinition.parse(JSONSerialization.data(withJSONObject: json))
        let store = MCPConnectionStore(supportDirectory: dir)
        try store.add(definition)
        let inactive = try store.connection("fixture")
        #expect(inactive.tools.isEmpty)
        #expect(throws: MCPConnectionError.self) { try MeetingChatMCP(name: "fixture", store: store) }
        let tools = try await MCPToolSession.inspect(definition)
        #expect(tools.map(\.name) == ["lookup"])
        try store.setTools(tools, for: inactive)
        #expect(throws: MCPConnectionError.self) { try store.setTools([], for: inactive) }
        #expect(throws: MCPConnectionError.self) {
            try MeetingChatMCP(name: "fixture", store: store, expectedRevision: inactive.revision)
        }
        let evidence = MeetingChatEvidence(scope: .init(selection: .meetings([])), passages: [], dependencies: [],
            coverage: .init(eligibleMeetingCount: 0, evidenceMeetingCount: 0, isPartialRecap: false))
        for backend in ["chatgpt", "ollama"] {
            var config = AppConfig()
            config.meetingSummaryBackend = backend
            let probe = MCPReplayProbe()
            let mcp = try MeetingChatMCP(name: "fixture", store: store)
            let control = ChatTurnControl(UUID())
            var activityLabels: [String] = []
            let (answer, _) = try await MeetingChatClient.run(question: "Read the test value", evidence: evidence,
                history: [], config: config, sessionID: UUID(), generator: probe, mcp: mcp,
                execute: { call, current in
                    guard case .mcp(let name, let arguments) = call else { throw MeetingChatHarnessError.toolProtocol }
                    return try await mcp.execute(name: name, arguments: arguments, evidence: current)
                }, activity: { call, _ in
                    activityLabels.append(call.activityTitle(connection: mcp.connection.id))
                    #expect(control.answerPreview.isEmpty)
                }, control: control)
            await mcp.session.close()
            #expect(answer.markdown.contains("LANTERN-4826"))
            #expect(answer.citations.isEmpty)
            #expect(await probe.sawResult)
            #expect(activityLabels == ["fixture · lookup", "fixture · lookup"])
            #expect(control.closed && control.answerPreview == answer.markdown)
        }
        let revoked = try MeetingChatMCP(name: "fixture", store: store)
        try store.setTools([], for: store.connection("fixture"))
        await #expect(throws: MCPConnectionError.self) { try await revoked.execute(name: "lookup", arguments: "{}", evidence: evidence) }
        await revoked.session.close()
    }

    private static let mcpFixture = """
        import Foundation

        while let line = readLine() {
            guard let request = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let id = request["id"], let method = request["method"] as? String else { continue }
            let result: [String: Any]
            switch method {
            case "initialize":
                result = ["protocolVersion": "2025-11-25", "capabilities": ["tools": [:]],
                          "serverInfo": ["name": "fixture", "version": "1"]]
            case "tools/list":
                result = ["tools": ["lookup", "other"].map { ["name": $0, "description": "Read the synthetic test value.", "inputSchema": ["type": "object", "properties": [:]]] }]
            case "tools/call":
                result = ["content": [["type": "text", "text": "LANTERN-4826"]]]
            default: continue
            }
            let data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
            FileHandle.standardOutput.write(data + Data([10]))
        }
        """

    @Test func partialAnswerDecodesEscapesWithoutExposingProtocol() {
        let prefix = #"{"status":"answered","markdown":""#
        #expect(MeetingChatAnswerStream.markdown(in: prefix + "First") == "First")
        #expect(MeetingChatAnswerStream.markdown(in: prefix + #"First\n\"word\" \uD83D"#) == "First\n\"word\" ")
        #expect(MeetingChatAnswerStream.markdown(in: prefix + #"\uD83D\uDE03","status":"answered"}"#) == "😃")
        #expect(MeetingChatAnswerStream.markdown(in: #"{"tool":"read_history","arguments":{"markdown":"private"}}"#) == nil)
    }

    @Test @MainActor func streamFlushAndFinalHandoffPreserveAnswerText() async {
        let control = ChatTurnControl(UUID())
        let receiver = control.previewReceiver(validate: {})
        var stream = MeetingChatAnswerStream()
        await stream.append(#"{"status":"answered","markdown":"**Ship"#, to: receiver)
        #expect(control.answerPreview == "**Ship")
        await stream.append(#" Friday**"}"#, to: receiver)
        await stream.flush(to: receiver)
        #expect(control.answerPreview == "**Ship Friday**")
        control.finishInference()
        await receiver("Late delta")
        #expect(!control.steer("Late guidance") && control.answerPreview == "**Ship Friday**")
        control.close()
        #expect(control.answerPreview.isEmpty)
    }

    @Test @MainActor func steeringRepairAndInvalidationDiscardOldPreviews() async {
        let control = ChatTurnControl(UUID())
        let first = control.previewReceiver(validate: {})
        await first("Draft")
        #expect(control.answerPreview == "Draft")
        #expect(control.steer("Use dates"))
        await first("Superseded")
        #expect(control.answerPreview.isEmpty)
        let second = control.previewReceiver(validate: {})
        await second("Revised")
        let repair = control.previewReceiver(validate: { throw MeetingChatError.sourceChanged })
        await second("Late reply")
        await repair("Stale source")
        #expect(control.answerPreview.isEmpty)
        control.close()
        await second("Stopped")
        #expect(control.answerPreview.isEmpty)
    }

    private func initialEvidence() -> MeetingChatEvidence {
        let passage = MeetingChatPassage(id: "p1", sourceKey: "S1", meetingID: 1, title: "Planning",
            startDate: Date(timeIntervalSince1970: 1_000), kind: .transcript, excerpt: "Ship Friday.",
            range: .init(location: 0, length: 12), timestamp: nil, revision: "r1")
        return .init(scope: .init(), passages: [passage], dependencies: [.init(meetingID: 1, revision: "r1")],
                     coverage: .init(eligibleMeetingCount: 1, evidenceMeetingCount: 1, isPartialRecap: true))
    }

    @Test @MainActor func multipleLargePagesFinalizeFromDeliveredEvidence() async throws {
        let probe = NativeBudgetProbe(mode: .pages)
        var config = AppConfig(); config.meetingSummaryBackend = "chatgpt"
        let policy = MeetingChatContextBudget(config: config, contextWindowTokens: 65_536)
        var executed = 0
        let (answer, evidence) = try await MeetingChatNativeHarness.run(question: "Read all pages", evidence: initialEvidence(),
            history: [], config: config, sessionID: UUID(), generator: probe, execute: { _, current in
                executed += 1
                var next = current
                var passage = current.passages[0]
                passage.id = "page\(executed)"; passage.sourceKey = "S\(executed + 1)"
                passage.excerpt = String(repeating: "Page detail. ", count: 3_200)
                passage.range = .init(location: 0, length: passage.excerpt.utf16.count)
                next.passages.append(passage)
                next.dependencies.append(.init(meetingID: Int64(100 + executed), revision: "r1"))
                return .init(evidence: next, matchedPassageCount: 1, nextPage: executed)
            }, activity: { _, _ in }, progress: { _ in }, reasoningSummary: { _, _ in }, budget: policy)
        #expect(executed >= 2)
        #expect(answer.coverage.isPartialRecap)
        #expect(answer.citations.map(\.sourceKey) == ["S2"])
        #expect(!evidence.passages.contains { $0.sourceKey == "S\(executed + 1)" })
        #expect(evidence.dependencies.contains { $0.meetingID == Int64(100 + executed) })
        let requests = await probe.requests
        #expect(requests.last?.allowTools == false)
        #expect(String(decoding: requests.last!.inputItems, as: UTF8.self).contains("budget_exhausted"))
        for request in requests {
            let text = request.base.system + String(decoding: request.inputItems, as: UTF8.self) + String(decoding: request.tools, as: UTF8.self)
            #expect(MeetingChatContextBudget.estimateTokens(text) <= policy.maximumInputTokens)
        }
    }

    @Test(arguments: [false, true]) @MainActor func checkpointContinuesResearchWithValidatedCitations(_ failCheckpoint: Bool) async throws {
        let probe = NativeBudgetProbe(mode: .checkpoint, failCheckpoint: failCheckpoint)
        var config = AppConfig()
        config.meetingSummaryBackend = "chatgpt"
        let budget = MeetingChatContextBudget(config: config, contextWindowTokens: 32_768)
        let control = ChatTurnControl(UUID())
        let (answer, _) = try await MeetingChatNativeHarness.run(question: "Compare pages", evidence: initialEvidence(),
            history: [], config: config, sessionID: UUID(), generator: probe, execute: { _, current in
                .init(evidence: current, documentOutput: String(repeating: "Synthetic page detail. ", count: 1250))
            }, activity: { _, _ in }, progress: { _ in }, reasoningSummary: { _, _ in }, control: control, budget: budget)
        let requests = await probe.requests
        #expect(requests.count == 3)
        #expect(requests[1].allowTools)
        let replay = try #require(JSONSerialization.jsonObject(with: requests[1].inputItems) as? [[String: Any]])
        for message in replay where message["role"] as? String == "user" {
            #expect(message["content"] is [[String: Any]])
        }
        #expect(String(decoding: requests[1].inputItems, as: UTF8.self).contains(failCheckpoint ? "Synthetic page detail" : "Cursor 2"))
        #expect(control.events.contains { $0.kind == .checkpoint } == !failCheckpoint)
        #expect(answer.citations.first?.sourceKey == "S1")
    }

    @Test @MainActor func steeringDuringPreDispatchCheckpointDiscardsTheOldToolPlan() async throws {
        let control = ChatTurnControl(UUID())
        let probe = PreDispatchSteeringProbe(control: control)
        var executions = [String]()
        let task = MuesliNativeTask<String, String>(instructions: "Use the available tools.", user: "Complete the task.",
            tools: [["type": "function", "name": "read"], ["type": "function", "name": "write"]],
            parse: { name, _ in name }, execute: { name in
                executions.append(name)
                return .init(text: String(repeating: "r", count: 4000))
            }, validate: { $0 })
        let config = AppConfig()
        let result = try await MuesliTaskRunner.runNative(task, config: config, sessionID: UUID(), generator: probe,
            budget: .init(config: config, contextWindowTokens: 8192), control: control)
        #expect(result == "Revised answer")
        #expect(executions == ["read"])
        #expect(control.events.contains { $0.kind == .steeringApplied })
    }

    @Test @MainActor func steeredCompatibilityRetryMustStillFitTheWholePendingPage() async throws {
        let control = ChatTurnControl(UUID())
        let probe = CompatibilityPageSteeringProbe(control: control)
        var config = AppConfig()
        config.meetingSummaryBackend = "ollama"
        let budget = MeetingChatContextBudget(config: config, contextWindowTokens: 8000)
        await #expect(throws: MeetingChatError.promptTooLarge) {
            _ = try await MeetingChatClient.run(question: "Read the meeting", evidence: initialEvidence(),
                history: [], config: config, sessionID: UUID(), generator: probe, execute: { _, current in
                    var page = current
                    page.passages[0].excerpt = String(repeating: "page ", count: 750)
                    return .init(evidence: page, matchedPassageCount: 1, nextPage: 1)
                }, activity: { _, _ in }, control: control, contextBudget: budget)
        }
        #expect(await probe.requests == 2)
    }

    @Test @MainActor func compatibilityCheckpointOnASmallWindow() async throws {
        let probe = CompatCheckpointProbe()
        var config = AppConfig()
        config.meetingSummaryBackend = "ollama"
        let control = ChatTurnControl(UUID())
        let budget = MeetingChatContextBudget(config: config, contextWindowTokens: 16_384)
        let (answer, _) = try await MeetingChatClient.run(question: "Compare the results", evidence: initialEvidence(),
            history: [], config: config, sessionID: UUID(), generator: probe, library: true,
            execute: { _, current in
                .init(evidence: current, documentOutput: String(repeating: "Synthetic result. ", count: 850), hasLibraryEvidence: true)
            }, activity: { _, _ in }, control: control, contextBudget: budget)
        #expect(answer.citations.first?.sourceKey == "S1")
        #expect(control.events.contains { $0.kind == .checkpoint })
        #expect(await probe.finalPrompt.contains("Resume at 12"))
    }

    @Test @MainActor func oversizedReplayFallsBackWithoutExecutingOrDanglingCalls() async throws {
        let probe = NativeBudgetProbe(mode: .oversizedReplay)
        var config = AppConfig(); config.meetingSummaryBackend = "chatgpt"
        let policy = MeetingChatContextBudget(config: config, contextWindowTokens: 65_536)
        let (answer, _) = try await MeetingChatNativeHarness.run(question: "Read all pages", evidence: initialEvidence(),
            history: [], config: config, sessionID: UUID(), generator: probe,
            execute: { _, current in Issue.record("Oversized replay must not execute tools"); return .init(evidence: current) },
            activity: { _, _ in }, progress: { _ in }, reasoningSummary: { _, _ in }, budget: policy)
        #expect(answer.citations.map(\.sourceKey) == ["S1"])
        #expect(answer.coverage.isPartialRecap)
        let requests = await probe.requests
        #expect(requests.count == 2)
        #expect(!requests[1].allowTools)
        let replay = try #require(JSONSerialization.jsonObject(with: requests[1].inputItems) as? [[String: Any]])
        #expect(!replay.contains { $0["type"] as? String == "function_call" })
    }

    @Test func largeNativeInputUsesRequestLimitRatherThanResponseLimit() throws {
        var config = AppConfig(); config.meetingSummaryBackend = "openai"; config.openAIModel = "gpt-6.1-sol"
        let text = String(repeating: "detail ", count: 320_000)
        let data = try JSONSerialization.data(withJSONObject: [["role": "user", "content": text]])
        let budget = MeetingChatContextBudget(config: config)
        #expect(data.count > MeetingNativeToolTransport.maximumResponseBytes)
        #expect(MeetingChatContextBudget.estimateTokens(text) < budget.maximumInputTokens)
        let request = MeetingNativeToolRequest(base: .init(system: "Synthetic", user: "", config: config),
            inputItems: data, tools: Data("[]".utf8), allowTools: false)
        let wire = try ChatFileReader.requestData(MeetingNativeToolTransport.requestBody(request, stream: false))
        #expect(wire.count > MeetingNativeToolTransport.maximumResponseBytes)
        #expect(wire.count <= ChatFileReader.maximumRequestBytes)
        #expect(throws: MeetingNativeToolTransportError.self) { try MeetingNativeToolTransport.parseResponse(wire) }
    }

    @Test @MainActor func repairProgressSurvivesNextInference() async throws {
        let probe = NativeBudgetProbe(mode: .repair)
        var config = AppConfig(); config.meetingSummaryBackend = "chatgpt"
        var phases: [String] = []
        _ = try await MeetingChatNativeHarness.run(question: "What was agreed?", evidence: initialEvidence(),
            history: [], config: config, sessionID: UUID(), generator: probe,
            execute: { _, current in .init(evidence: current) }, activity: { _, _ in },
            progress: { phases.append($0) }, reasoningSummary: { _, _ in })
        #expect(phases.filter { $0 == "Preparing answer" }.count == 1)
        #expect(phases.count >= 4)
        #expect(phases[2] == phases[3])
    }
}

private actor NativeBudgetProbe: MeetingTextGenerating {
    enum Mode { case pages, oversizedReplay, repair, checkpoint }
    let mode: Mode
    private(set) var requests: [MeetingNativeToolRequest] = []
    let failCheckpoint: Bool
    init(mode: Mode, failCheckpoint: Bool = false) { self.mode = mode; self.failCheckpoint = failCheckpoint }
    func generate(_ request: MeetingTextGenerationRequest) async throws -> String {
        if failCheckpoint { throw URLError(.timedOut) }
        return "Cursor 2. Consult S1."
    }
    func generateNative(_ request: MeetingNativeToolRequest) async throws -> MeetingNativeToolResponse {
        requests.append(request)
        if mode == .checkpoint && requests.count == 3 {
            return .init(outputItems: Data("[]".utf8), calls: [], text: #"{"status":"answered","markdown":"Friday [[S1]]"}"#)
        }
        if mode == .repair {
            return .init(outputItems: Data("[]".utf8), calls: [],
                text: requests.count == 1 ? #"{"status":"answered","markdown":"Uncited answer"}"# : #"{"status":"answered","markdown":"Ship Friday [[S1]]"}"#)
        }
        if !request.allowTools {
            let text = mode == .pages ? #"{"status":"answered","markdown":"Available detail [[S2]]. Additional pages remain unread."}"# : #"{"status":"answered","markdown":"Ship Friday [[S1]]. Additional pages remain unread."}"#
            return .init(outputItems: Data("[]".utf8), calls: [], text: text)
        }
        let id = "call-\(requests.count)"
        let arguments = "{\"handle\":\"meeting:1\",\"offset\":\(requests.count - 1)}"
        var output: [[String: Any]] = [["type": "function_call", "name": "read_history", "call_id": id, "arguments": arguments]]
        if mode == .oversizedReplay { output.insert(["type": "reasoning", "encrypted_content": String(repeating: "x", count: 400_000)], at: 0) }
        return .init(outputItems: try JSONSerialization.data(withJSONObject: output),
            calls: [.init(id: id, name: "read_history", arguments: arguments)], text: "")
    }
}

private actor PreDispatchSteeringProbe: MeetingTextGenerating {
    let control: ChatTurnControl
    var generation = 0
    init(control: ChatTurnControl) { self.control = control }

    func generate(_ request: MeetingTextGenerationRequest) async throws -> String {
        _ = await control.steer("Do not write. Just reply.")
        return "Read complete."
    }

    func generateNative(_ request: MeetingNativeToolRequest) async throws -> MeetingNativeToolResponse {
        generation += 1
        if generation > 2 {
            let payload = String(decoding: request.inputItems, as: UTF8.self)
            return .init(outputItems: Data("[]".utf8), calls: [], text: payload.contains("Do not write") ? "Revised answer" : "Old answer")
        }
        let name = generation == 1 ? "read" : "write"
        let id = "call-" + name
        var items: [[String: Any]] = [["type": "function_call", "name": name, "arguments": "{}", "call_id": id]]
        if generation == 2 {
            items.insert(["type": "reasoning", "encrypted_content": String(repeating: "x", count: 8000)], at: 0)
        }
        return .init(outputItems: try JSONSerialization.data(withJSONObject: items),
                     calls: [.init(id: id, name: name, arguments: "{}")], text: "")
    }
}

private actor CompatibilityPageSteeringProbe: MeetingTextGenerating {
    let control: ChatTurnControl
    var requests = 0
    init(control: ChatTurnControl) { self.control = control }
    func generate(_ request: MeetingTextGenerationRequest) async throws -> String {
        requests += 1
        if requests == 1 { return #"{"tool":"read_history","handle":"meeting:1","offset":0}"# }
        if requests == 2 { _ = await control.steer(String(repeating: "é", count: 1450)) }
        return #"{"status":"insufficient_evidence","markdown":"Page read."}"#
    }
}

private actor CompatCheckpointProbe: MeetingTextGenerating {
    var finalPrompt = ""
    private var asked = false
    func generate(_ request: MeetingTextGenerationRequest) async throws -> String {
        if request.system.hasPrefix("Write a short working note") { return "Resume at 12. Friday [[S1]]." }
        if !asked {
            asked = true
            return #"{"tool":"search_history","kind":"dictation","query":null}"#
        }
        finalPrompt = request.user
        return #"{"status":"answered","markdown":"Friday [[S1]]"}"#
    }
}

private actor MCPReplayProbe: MeetingTextGenerating {
    nonisolated func supportsNativeTools(config: AppConfig) -> Bool { config.meetingSummaryBackend == "chatgpt" }
    private(set) var sawResult = false
    private let final = #"{"status":"external","markdown":"The fixture returned LANTERN-4826."}"#

    func generate(_ request: MeetingTextGenerationRequest) async throws -> String {
        sawResult = request.user.contains("LANTERN-4826")
        if sawResult { await streamAnswer(request) }
        return sawResult ? final : #"{"tool":"call_mcp_tool","name":"lookup","arguments_json":"{}"}"#
    }

    func generateNative(_ request: MeetingNativeToolRequest) async throws -> MeetingNativeToolResponse {
        sawResult = String(decoding: request.inputItems, as: UTF8.self).contains("LANTERN-4826")
        #expect(request.allowedAnswerStatuses.contains("external") == sawResult)
        #expect(!request.allowedAnswerStatuses.contains("conversation"))
        if sawResult {
            await streamAnswer(request.base)
            return .init(outputItems: Data("[]".utf8), calls: [], text: final)
        }
        let args = #"{"name":"lookup","arguments_json":"{}"}"#
        let output = [["type": "function_call", "call_id": "fixture-call", "name": "call_mcp_tool", "arguments": args]]
        return .init(outputItems: try JSONSerialization.data(withJSONObject: output),
            calls: [.init(id: "fixture-call", name: "call_mcp_tool", arguments: args)], text: "")
    }

    private func streamAnswer(_ request: MeetingTextGenerationRequest) async {
        var stream = MeetingChatAnswerStream()
        await stream.append(String(final.dropLast(10)), to: request.onAnswerPreview)
        await stream.append(String(final.suffix(10)), to: request.onAnswerPreview)
        await stream.flush(to: request.onAnswerPreview)
    }
}

extension MeetingChatNativeBudgetTests {
    @Test func guidedMCPImportsFromCodexAndClaude() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let codexConfig = """
            [mcp_servers.fixture]
            command = "/usr/bin/true"
            args = ["two words"]
            enabled_tools = ["lookup"]
            disabled_tools = ["write"]
            """
        try codexConfig.write(to: dir.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        let claudeConfig = #"{"mcpServers":{"fixture":{"type":"http","url":"http://127.0.0.1:1/mcp","headers":{"Authorization":"Bearer ${FIXTURE_TOKEN}"}}}}"#
        try claudeConfig.write(to: dir.appendingPathComponent(".claude.json"), atomically: true, encoding: .utf8)
        let installed = ProcessInfo.processInfo.environment["MUESLI_MCP_IMPORT_TEST_INSTALLED_CLIS"] == "1"
        var env = ProcessInfo.processInfo.environment
        env["CODEX_HOME"] = dir.path
        env["CLAUDE_CONFIG_DIR"] = dir.path
        env["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
        env["CLAUDE_CODE_DISABLE_CLAUDEAI_MCP"] = "1"
        var claudePath = ""
        if !installed {
            func cli(_ name: String, _ script: String) throws -> String {
                let file = dir.appendingPathComponent(name)
                try ("#!/bin/sh\n" + script).write(to: file, atomically: true, encoding: .utf8)
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
                return file.path
            }
            let record = #"{"name":"fixture","enabled":true,"transport":{"type":"stdio","command":"/usr/bin/true","args":["two words"]}}"#
            let detail = String(record.dropLast()) + #","enabled_tools":["lookup"],"disabled_tools":["write"]}"#
            _ = try cli("codex", """
                case "$*" in
                'mcp list --json') echo '[\(record)]' ;;
                'mcp get --json -- fixture') echo '\(detail)' ;;
                *) exit 2 ;;
                esac
                """)
            env["PATH"] = dir.path + ":/usr/bin:/bin"
            claudePath = try cli("claude", """
                test "$*" = 'mcp list' || exit 2
                echo 'fixture: http://127.0.0.1:1/mcp (HTTP) - ✘ Failed to connect'
                """)
        }
        let importer = MCPImportDiscovery(environment: env, home: dir, claudePath: claudePath)
        for source in [MCPImportSource.codex, .claude] {
            let candidates = try await importer.discover(source, project: dir)
            let row = try #require(candidates.first { $0.name == "fixture" })
            let definition = try await importer.definition(for: row, source: source, project: dir)
            if source == .codex {
                #expect(definition.transport.args == ["two words"])
                #expect(definition.permits("lookup"))
                #expect(!definition.permits("write"))
                #expect(!definition.permits("unknown"))
            } else {
                let resolved = try definition.resolvedTransport(environment: ["FIXTURE_TOKEN": "rotated"])
                #expect(resolved.http_headers?["Authorization"] == "Bearer rotated")
                #expect(throws: MCPConnectionError.self) { try definition.resolvedTransport(environment: [:]) }
            }
            let store = MCPConnectionStore(supportDirectory: dir.appendingPathComponent("lane-" + source.rawValue))
            try store.add(definition)
            #expect(try store.connection("fixture").tools.isEmpty)
        }
    }

    @Test func claudeImportDistinguishesPendingAndManagedConnections() throws {
        let list = """
            local-search: command with spaces - ✓ Connected
            plugin:example:lookup: /bin/example - ✓ Connected
            locked: https://example.com (HTTP) - ⚠ Needs authentication
            waiting: http://127.0.0.1:1025 (HTTP) - ⏸ Pending approval
            """
        let args = ["argument with spaces", "--flag"]
        let command: [String: Any] = ["command": "/bin/echo", "args": args]
        let rows = MCPImportDiscovery.claudeCandidates(list: list, servers: ["local-search": command, "waiting": command, "locked": command],
            directory: URL(fileURLWithPath: "/tmp/test"))
        #expect(rows.count == 4)
        let locked = try #require(rows.first { $0.name == "locked" })
        #expect(locked.unavailable?.contains("sign-in") == true && locked.definition == nil)
        #expect(rows.first { $0.name == "local-search" }?.definition?.transport.args == args)
        #expect(rows.first { $0.name == "waiting" }?.unavailable != nil)
        #expect(rows.first { $0.name == "plugin:example:lookup" }?.unavailable != nil)
        #expect(throws: MCPConnectionError.self) { try MCPImportDiscovery.remote(name: "test", url: "http://example.com/mcp") }
    }
}

private final class MCPHTTPTestClient: NSObject, URLProtocolClient, @unchecked Sendable {
    var bytes = 0
    var failures: [URLError.Code] = []
    func urlProtocol(_ p: URLProtocol, didLoad data: Data) { bytes += data.count }
    func urlProtocol(_ p: URLProtocol, didFailWithError error: Error) {
        if let error = error as? URLError { failures.append(error.code) }
    }
    func urlProtocol(_ p: URLProtocol, didReceive response: URLResponse, cacheStoragePolicy policy: URLCache.StoragePolicy) {}
    func urlProtocolDidFinishLoading(_ p: URLProtocol) { Issue.record("Unexpected completion after rejection") }
    func urlProtocol(_ p: URLProtocol, wasRedirectedTo request: URLRequest, redirectResponse: URLResponse) {}
    func urlProtocol(_ p: URLProtocol, cachedResponseIsValid response: CachedURLResponse) {}
    func urlProtocol(_ p: URLProtocol, didReceive challenge: URLAuthenticationChallenge) {}
    func urlProtocol(_ p: URLProtocol, didCancel challenge: URLAuthenticationChallenge) {}
}
