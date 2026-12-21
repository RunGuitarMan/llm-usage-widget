import Foundation
import SQLite3

private struct TranscriptCheckFailure: Error, CustomStringConvertible { var description: String }

@MainActor enum TranscriptChecks {
    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw TranscriptCheckFailure(description: message) }
    }
    private static func decode(_ source: String, _ lines: String) throws -> [TranscriptEvent] {
        var decoder = TranscriptDecoder(source: source)
        for line in lines.split(separator: "\n") {
            decoder.append(try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any])
        }
        return decoder.finish()
    }
    private static func session(_ source: String, _ id: String = "session-a") -> UsageSession {
        .init(id: "test", models: [], usage: .zero, lastActivity: nil, agent: source, originalID: id)
    }
    static func run(check: (String, () async throws -> Void) async -> Void) async {
        await check("Chat: Codex dual streams retain repeated messages and tool results") {
            let events = try decode("codex", #"""
            {"type":"event_msg","payload":{"type":"user_message","message":"again","local_images":[]}}
            {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"again"}]}}
            {"type":"response_item","payload":{"type":"custom_tool_call","name":"exec","call_id":"c1","input":"pwd"}}
            {"type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"c1","output":"/example"}}
            {"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Done"}]}}
            {"type":"event_msg","payload":{"type":"agent_message","message":"Done"}}
            {"type":"event_msg","payload":{"type":"user_message","message":"again"}}
            {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"again"}]}}
            """#)
            try require(events.count == 4, "Duplicate streams were shown twice or repeated prompts were lost")
            try require(events.map(\.kind) == [.user, .tool, .assistant, .user], "Timeline order changed")
            try require(events[1].input == "pwd" && events[1].output == "/example" && events[1].hasResult, "Call/result not linked")
            try require(events[0].raw.contains("local_images"), "Secondary stream metadata lost")
        }
        await check("Chat: Claude mixed content, parallel tools, errors, and attachments") {
            let events = try decode("claude", #"""
            {"type":"user","message":{"role":"user","content":[{"type":"text","text":"Read both files"},{"type":"image","source":{"type":"base64","data":"example"}}]}}
            {"type":"assistant","message":{"role":"assistant","model":"test-model","content":[{"type":"text","text":"Reading"},{"type":"tool_use","id":"a","name":"Read","input":{"file_path":"a"}},{"type":"tool_use","id":"b","name":"Read","input":{"file_path":"b"}}]}}
            {"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"b","content":"missing","is_error":true},{"type":"tool_result","tool_use_id":"a","content":""}]}}
            """#)
            try require(events.count == 4 && events[0].text.contains("Изображение"), "Attachments or message roles missing")
            try require(events[1].model == "test-model", "Model lost")
            try require(events[2].hasResult && events[2].output.isEmpty, "Empty result confused with pending tool")
            try require(events[3].isError && events[3].output == "missing", "Parallel result assigned to wrong call")
            try require(Set(events.map(\.id)).count == events.count, "Duplicate UI IDs")
        }
        await check("Chat: Gemini calls, Amp, Droid, pi, Qwen, Codebuff, OpenClaw formats") {
            let gemini = try decode("gemini", #"""
            {"type":"user","content":"Check"}
            {"type":"gemini","content":"Looking","toolCalls":[{"id":"g1","name":"read_file","args":{"path":"a"},"result":"ok"}]}
            """#)
            try require(gemini.map(\.kind) == [.user,.assistant,.tool] && gemini[2].output == "ok", "Gemini call lost")
            for source in ["amp", "codebuff", "qwen"] {
                let events = try decode(source, #"{"role":"assistant","content":[{"type":"text","text":"Response"}]}"#)
                try require(events.first?.text == "Response", "Direct message missing: \(source)")
            }
            for source in ["droid", "pi", "openclaw"] {
                let events = try decode(source, #"{"type":"message","message":{"role":"assistant","content":[{"type":"text","text":"Nested"}]}}"#)
                try require(events.first?.text == "Nested", "Nested message missing: \(source)")
            }
        }
        await check("Chat: Copilot and Kimi tool events are readable") {
            let copilot = try decode("copilot", #"""
            {"type":"user.message","data":{"content":"hello"}}
            {"type":"tool.execution_start","data":{"toolCallId":"t1","toolName":"shell","arguments":{"command":"pwd"}}}
            {"type":"tool.execution_complete","data":{"toolCallId":"t1","success":true,"result":{"content":"/example"}}}
            {"type":"assistant.message","data":{"content":"done"}}
            """#)
            try require(copilot.map(\.kind) == [.user,.tool,.assistant] && copilot[1].output == "/example", "Copilot events not linked")
            let kimi = try decode("kimi", #"""
            {"message":{"type":"TurnBegin","payload":{"user_input":"hello"}}}
            {"message":{"type":"ContentPart","payload":{"type":"text","text":"hel"}}}
            {"message":{"type":"ContentPart","payload":{"type":"text","text":"lo"}}}
            """#)
            try require(kimi.count == 2 && kimi[1].text == "hello", "Kimi chunks not assembled")
            let grok = try decode("grok", #"""
            {"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"hello"}}
            {"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hel"}}
            {"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"lo"}}
            {"sessionUpdate":"tool_call","toolCallId":"t1","title":"shell","rawInput":{"command":"pwd"}}
            {"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"completed","rawOutput":"/example"}
            """#)
            try require(grok.count == 3 && grok[1].text == "hello" && grok[2].output == "/example", "Grok chunks or tool result lost")
        }
        await check("Chat: unknown and encrypted records remain accessible") {
            let events = try decode("codex", #"""
            {"type":"response_item","payload":{"type":"reasoning","encrypted_content":"opaque-data"}}
            {"type":"future-event","payload":{"extra":"preserved"}}
            """#)
            let transcript = SessionTranscript(events: events)
            try require(events.allSatisfy { $0.kind == .context }, "Technical data shown as a reply")
            try require(transcript.exportText.contains("opaque-data") && transcript.exportText.contains("preserved"), "Raw record lost")
            let context = try decode("codex", #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>environment details</environment_context>"}]}}"#)
            try require(context.first?.kind == .context && context.first?.raw.contains("environment details") == true, "Environment pollutes chat or is lost")
        }
        await check("Chat: discovery uses exact identity, project and configured roots") {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let dir = root.appendingPathComponent("projects/project-a")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try #"{"type":"user","message":{"role":"user","content":"correct session"}}"#.write(to: dir.appendingPathComponent("session-a.jsonl"), atomically: true, encoding: .utf8)
            try #"{"type":"user","message":{"role":"user","content":"session-a appears in unrelated content"}}"#.write(to: dir.appendingPathComponent("session-other.jsonl"), atomically: true, encoding: .utf8)
            let service = TranscriptService(home: root, environment: ["CLAUDE_CONFIG_DIR": root.path])
            let result = try await service.load(session: session("claude"))
            try require(result.messageCount == 1 && result.events[0].text == "correct session", "Wrong session read")
            try require(!TranscriptService.matches(url: URL(fileURLWithPath: "/tmp/session-a-other.jsonl"), sessionID: "session-a"), "Partial ID match")
            try require(TranscriptService.matches(url: URL(fileURLWithPath: "/tmp/manicode/projects/project/chats/chat/chat-messages.json"), sessionID: "manicode/project/chat"), "Codebuff identity missing")
            try require(!TranscriptService.matches(url: URL(fileURLWithPath: "/tmp/manicode/projects/other/chats/chat/chat-messages.json"), sessionID: "manicode/project/chat"), "Codebuff crossed project boundary")
        }
        await check("Chat: Gemini large JSON discovery and full content are preserved") {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let dir = root.appendingPathComponent(".gemini/tmp/project/chats")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let long = String(repeating: "Long message. ", count: 12_000) + "END-MARKER"
            let json: [String: Any] = ["sessionId":"session-a", "messages":[["type":"user","content":long]], "customMetadata":"kept"]
            try JSONSerialization.data(withJSONObject: json).write(to: dir.appendingPathComponent("session-date-short.json"))
            let result = try await TranscriptService(home: root, environment: [:]).load(session: session("gemini"))
            try require(result.events.contains { $0.text == long }, "Long content truncated")
            try require(result.exportText.contains("END-MARKER") && result.exportText.contains("customMetadata"), "Export is incomplete")
            let custom = try await TranscriptService(home: root, environment: ["GEMINI_DATA_DIR": "  " + dir.path + "  "]).load(session: session("gemini"))
            try require(custom.messageCount == 1, "Gemini custom directory ignored")
        }
        await check("Chat: interrupted JSONL retains valid records and reports damage") {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let url = root.appendingPathComponent("chat.jsonl")
            try "{\"role\":\"user\",\"content\":\"hello\"}\n{incomplete".write(to: url, atomically: true, encoding: .utf8)
            let result = try await TranscriptService().load(session: session("claude"), file: url)
            try require(result.messageCount == 1 && result.events.count == 2, "Good record discarded")
            try require(result.notices.contains { $0.contains("разобрать") } && result.exportText.contains("{incomplete"), "Damage silently ignored")
        }
        await check("Chat: SQLite filters sessions, loads parts and leaves source unchanged") {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let url = root.appendingPathComponent("opencode.db")
            var db: OpaquePointer?
            sqlite3_open(url.path, &db)
            let sql = #"""
            CREATE TABLE message (id TEXT, session_id TEXT, time_created INTEGER, data TEXT);
            CREATE TABLE part (id TEXT, session_id TEXT, message_id TEXT, data TEXT);
            INSERT INTO message VALUES ('m1','session-a',1,'{"role":"user"}'), ('m2','session-a',2,'{"role":"assistant"}'), ('m3','other',3,'{"role":"user","content":"must not leak"}');
            INSERT INTO part VALUES ('p1','session-a','m1','{"type":"text","text":"Question"}'), ('p2','session-a','m2','{"type":"text","text":"Answer"}');
            """#
            try require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "Fixture DB failed")
            sqlite3_close(db)
            let before = try Data(contentsOf: url)
            let result = try await TranscriptService(home: root, environment: ["OPENCODE_DATA_DIR":root.path]).load(session: session("opencode"))
            try require(result.events.map(\.text) == ["Question", "Answer"], "SQLite parts/order/session scope broken")
            let after = try Data(contentsOf: url)
            try require(before == after, "Source DB was mutated")
            let wrong = try TranscriptDatabase.read(url, sessionID: "' OR 1=1 --")
            try require(wrong.isEmpty, "Session ID was not parameterized")
        }
        await check("Chat: OpenClaw SQLite and Hermes/Goose message columns") {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for source in ["openclaw", "hermes", "goose"] {
                let url = root.appendingPathComponent(source + ".db")
                var db: OpaquePointer?
                sqlite3_open(url.path, &db)
                let sql = source == "openclaw" ? #"CREATE TABLE transcript_events (session_id TEXT,seq INTEGER,event_json TEXT); INSERT INTO transcript_events VALUES ('session-a',1,'{"type":"message","message":{"role":"assistant","content":[{"type":"text","text":"hello"}]}}');"# : #"CREATE TABLE messages (id INTEGER,session_id TEXT,role TEXT,content TEXT); INSERT INTO messages VALUES (1,'session-a','assistant','[{"type":"text","text":"hello"}]');"#
                try require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "DB setup")
                sqlite3_close(db)
                var decoder = TranscriptDecoder(source: source)
                for row in try TranscriptDatabase.read(url, sessionID: "session-a") { decoder.append(row) }
                try require(decoder.finish().first?.text == "hello", "SQLite content not decoded for \(source)")
            }
        }
        await check("Chat: missing and unsupported sources never fabricate a conversation") {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let service = TranscriptService(home: root, environment: [:])
            for source in ["claude", "nessy", "antigravity", "future-source"] {
                do { _ = try await service.load(session: session(source)); throw TranscriptCheckFailure(description: "Missing source reported success") }
                catch is TranscriptError { }
            }
        }
        await check("Chat: Nessy thinking parts, tool calls/results, NESSY_HOME discovery and .runtime.json/history exclusion") {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let sessionID = "02fd6142-32d6-4ced-a5fb-2e0e9ce6f39b"
            let chats = root.appendingPathComponent(".nessy/projects/-Users-dev-App/chats")
            let history = root.appendingPathComponent(".nessy/history/-Users-dev-App")
            try FileManager.default.createDirectory(at: chats, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)

            let log = [
                #"{"uuid":"u1","sessionId":"02fd6142-32d6-4ced-a5fb-2e0e9ce6f39b","timestamp":"2026-10-08T10:00:00Z","type":"user","cwd":"/Users/dev/App","message":{"role":"user","parts":[{"text":"Check service"}]}}"#,
                #"{"uuid":"a1","parentUuid":"u1","sessionId":"02fd6142-32d6-4ced-a5fb-2e0e9ce6f39b","timestamp":"2026-10-08T10:00:02Z","type":"assistant","model":"tgpt/qwen35-397b-a17b-fp8","message":{"role":"model","parts":[{"text":"Inspecting status first.","thought":true},{"text":"Running CLI check."},{"functionCall":{"id":"c1","name":"run_shell_command","args":{"command":"nessy status"}}}]},"usageMetadata":{"promptTokenCount":1200,"candidatesTokenCount":60,"thoughtsTokenCount":140,"totalTokenCount":1400}}"#,
                #"{"uuid":"tr1","parentUuid":"a1","sessionId":"02fd6142-32d6-4ced-a5fb-2e0e9ce6f39b","timestamp":"2026-10-08T10:00:03Z","type":"tool_result","message":{"role":"user","parts":[{"functionResponse":{"id":"c1","name":"run_shell_command","response":{"output":"healthy"}}}]}}"#
            ].joined(separator: "\n") + "\n"
            try log.write(to: chats.appendingPathComponent("\(sessionID).jsonl"), atomically: true, encoding: .utf8)
            try #"{"pid":4242,"status":"running"}"#.write(to: chats.appendingPathComponent("\(sessionID).runtime.json"), atomically: true, encoding: .utf8)
            try #"{"type":"user","message":{"role":"user","parts":[{"text":"history checkpoint must be ignored"}]}}"#
                .write(to: history.appendingPathComponent("\(sessionID).jsonl"), atomically: true, encoding: .utf8)

            let target = UsageSession(id: "nessy:" + sessionID, models: ["tgpt/qwen35-397b-a17b-fp8"], usage: .zero, agent: "nessy", originalID: sessionID)
            let result = try await TranscriptService(home: root, environment: [:]).load(session: target)
            try require(result.files.map(\.lastPathComponent) == ["\(sessionID).jsonl"], "Runtime metadata or history checkpoint leaked into Nessy chat files: \(result.files)")
            try require(result.events.map(\.kind) == [.user, .assistant, .tool], "Unexpected Nessy timeline kinds: \(result.events.map(\.kind))")
            try require(result.events[1].thinking?.text == "Inspecting status first."
                && result.events[1].thinking?.tokens == 140
                && result.events[1].thinking?.tokenSource == .recorded, "Nessy inline thought block or usageMetadata thoughtsTokenCount lost")
            try require(result.events[2].title == "run_shell_command" && result.events[2].hasResult && result.events[2].output.contains("healthy"),
                        "Nessy functionCall / functionResponse tool pair was not linked")

            let customHome = try await TranscriptService(
                home: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                environment: ["NESSY_HOME": " /nonexistent , " + root.appendingPathComponent(".nessy").path + " "]
            ).load(session: target)
            try require(customHome.events.count == 3, "Comma-separated NESSY_HOME failed to discover Nessy chat")
        }
        await check("Chat: Antigravity brain transcript_full.jsonl is discovered and decoded") {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let id = "c8403261-721c-4da9-baef-3133a7f0be62"
            let logs = root.appendingPathComponent(".gemini/antigravity/brain/\(id)/.system_generated/logs")
            let conversations = root.appendingPathComponent(".gemini/antigravity/conversations")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: conversations, withIntermediateDirectories: true)
            let compact = #"{"type":"USER_INPUT","created_at":"2026-12-19T20:00:00Z","content":"short"}"# + "\n"
            let full = [
                #"{"type":"USER_INPUT","created_at":"2026-12-19T20:00:00Z","content":"Check Antigravity"}"#,
                #"{"type":"PLANNER_RESPONSE","step_index":1,"created_at":"2026-12-19T20:00:02Z","model":"gemini-4-carbon-high","thinking":"Inspecting","content":"Found it","tool_calls":[{"name":"run_command","args":{"CommandLine":"ls"}}]}"#,
                #"{"type":"GENERIC","created_at":"2026-12-19T20:00:03Z","status":"DONE","exit_code":0,"content":"file.txt"}"#,
                #"{"type":"PLANNER_RESPONSE","step_index":2,"created_at":"2026-12-19T20:00:04Z","model":"gemini-4-neon-low","thinking":"Checking status","tool_calls":[{"name":"run_command","args":{"CommandLine":"pwd"}}]}"#,
                #"{"type":"GENERIC","created_at":"2026-12-19T20:00:05Z","status":"DONE","exit_code":0,"content":"/workspace"}"#
            ].joined(separator: "\n") + "\n"
            try compact.write(to: logs.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)
            try full.write(to: logs.appendingPathComponent("transcript_full.jsonl"), atomically: true, encoding: .utf8)

            // Build a read-only steps table with protobuf ModelUsage (top field 9 -> field 3=439, field 9=395).
            let dbURL = conversations.appendingPathComponent("\(id).db")
            var db: OpaquePointer?
            try require(sqlite3_open(dbURL.path, &db) == SQLITE_OK, "Antigravity fixture DB open failed")
            try require(sqlite3_exec(db, "CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB);", nil, nil, nil) == SQLITE_OK, "Antigravity steps table failed")
            // ModelUsage: field 3 (tag 0x18) = 439 (0xB7, 0x03), field 9 (tag 0x48) = 395 (0x8B, 0x03) -> 6 bytes
            // Outer: field 9 length-delimited (tag 0x4A, len 0x06) + ModelUsage bytes
            let protoBytes: [UInt8] = [0x4A, 0x06, 0x18, 0xB7, 0x03, 0x48, 0x8B, 0x03]
            var stmt: OpaquePointer?
            try require(sqlite3_prepare_v2(db, "INSERT INTO steps (idx, metadata) VALUES (1, ?);", -1, &stmt, nil) == SQLITE_OK, "Prepare step insert failed")
            _ = protoBytes.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(protoBytes.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            try require(sqlite3_step(stmt) == SQLITE_DONE, "Step insert failed")
            sqlite3_finalize(stmt)
            sqlite3_close(db)
            let dbBefore = try Data(contentsOf: dbURL)

            let target = UsageSession(id: "antigravity:" + id, models: ["gemini-4-carbon"], usage: .zero, agent: "antigravity", originalID: id)
            let result = try await TranscriptService(home: root, environment: [:]).load(session: target)
            let dbAfter = try Data(contentsOf: dbURL)
            try require(dbBefore == dbAfter, "Antigravity conversation DB was mutated")
            try require(result.files.first?.lastPathComponent == "transcript_full.jsonl", "Compact transcript selected over full")
            try require(result.events.map(\.kind) == [.user, .assistant, .tool, .thinking, .tool], "Unexpected Antigravity event kinds: \(result.events.map(\.kind))")
            try require(result.events[0].text == "Check Antigravity" && result.events[1].text == "Found it"
                && result.events[1].model == "gemini-4-carbon-high" && result.events[1].effort == "high"
                && result.events[1].thinking?.text == "Inspecting"
                && result.events[1].thinking?.tokens == 395 && result.events[1].thinking?.tokenSource == .recorded
                && result.events[1].thinking?.outputTokens == 439
                && result.events[2].output == "file.txt" && result.events[2].effort == "high",
                "Antigravity step 1 thinking, effort or SQLite token metrics lost")
            try require(result.events[3].kind == .thinking && result.events[3].thinking?.text == "Checking status"
                && result.events[3].effort == "low" && result.events[3].thinking?.tokenSource == .estimated
                && result.events[4].effort == "low" && result.events[4].output == "/workspace",
                "Antigravity tool-only step 2 thinking or effort lost")
        }
        await check("Chat: Claude streaming thinking, tool-only turns, encrypted metrics, effort and subagents") {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let sessionID = "22222222-2222-4222-8222-222222222222"
            let project = root.appendingPathComponent("projects/demo")
            let subagents = project.appendingPathComponent("\(sessionID)/subagents")
            try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
            let mainLog = [
                #"{"type":"user","timestamp":"2026-12-19T10:00:00Z","message":{"role":"user","content":"Analyze performance"}}"#,
                // Streaming thinking + text response sharing requestId & message.id -> merges into 1 .assistant event
                #"{"type":"assistant","timestamp":"2026-12-19T10:00:02Z","requestId":"req_1","perTurnEffort":"high","thinkingDurationMs":4500,"message":{"id":"msg_1","role":"assistant","model":"claude-opus-5-5","content":[{"type":"thinking","thinking":"Inspecting flamegraph first."}],"usage":{"input_tokens":500,"output_tokens":10,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}"#,
                #"{"type":"assistant","timestamp":"2026-12-19T10:00:04Z","requestId":"req_1","perTurnEffort":"high","message":{"id":"msg_1","role":"assistant","model":"claude-opus-5-5","content":[{"type":"text","text":"Starting profile review."}],"usage":{"input_tokens":500,"output_tokens":200,"output_tokens_details":{"thinking_tokens":140},"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}"#,
                // Encrypted empty-text thinking with recorded metrics + tool_use -> standalone .thinking before .tool
                #"{"type":"assistant","timestamp":"2026-12-19T10:00:06Z","requestId":"req_2","thinkingDurationMs":3200,"message":{"id":"msg_2","role":"assistant","model":"claude-opus-5-5","output_config":{"effort":"max"},"content":[{"type":"thinking","thinking":"","signature":"enc_sig"}],"usage":{"input_tokens":600,"output_tokens":320,"output_tokens_details":{"thinking_tokens":260},"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}"#,
                #"{"type":"assistant","timestamp":"2026-12-19T10:00:07Z","requestId":"req_2","message":{"id":"msg_2","role":"assistant","model":"claude-opus-5-5","output_config":{"effort":"max"},"content":[{"type":"tool_use","id":"toolu_main","name":"Read","input":{"file_path":"App.swift"}}],"usage":{"input_tokens":600,"output_tokens":320,"output_tokens_details":{"thinking_tokens":260},"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}"#,
                // Zero-token empty thinking -> folded as hidden context, not timeline noise
                #"{"type":"assistant","timestamp":"2026-12-19T10:00:08Z","requestId":"req_3","message":{"id":"msg_3","role":"assistant","model":"claude-opus-5-5","content":[{"type":"thinking","thinking":""}]}}"#
            ].joined(separator: "\n") + "\n"
            let subLog = [
                #"{"type":"assistant","timestamp":"2026-12-19T10:00:09Z","requestId":"req_sub","perTurnEffort":"medium","thinkingDurationMs":1100,"message":{"id":"msg_sub","role":"assistant","model":"claude-haiku-5-5","content":[{"type":"thinking","thinking":"Subagent checking helpers."},{"type":"tool_use","id":"toolu_sub","name":"Grep","input":{"pattern":"Store"}}],"usage":{"input_tokens":300,"output_tokens":100,"output_tokens_details":{"thinking_tokens":65},"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}"#
            ].joined(separator: "\n") + "\n"
            try mainLog.write(to: project.appendingPathComponent("\(sessionID).jsonl"), atomically: true, encoding: .utf8)
            try subLog.write(to: subagents.appendingPathComponent("agent-helper.jsonl"), atomically: true, encoding: .utf8)

            let service = TranscriptService(home: root, environment: ["CLAUDE_CONFIG_DIR": root.path])
            let loaded = try await service.load(session: session("claude", sessionID))
            let visible = try TranscriptSearchResult.evaluate(.init(transcript: loaded))
            let visibleEvents = visible.rows.filter { !$0.isContext }.flatMap(\.events)
            try require(visibleEvents.map(\.kind) == [.user, .assistant, .thinking, .tool, .thinking, .tool],
                        "Unexpected visible Claude events: \(visibleEvents.map(\.kind))")
            try require(visibleEvents[1].thinking?.text == "Inspecting flamegraph first."
                && visibleEvents[1].thinking?.tokens == 140 && visibleEvents[1].thinking?.tokenSource == .recorded
                && visibleEvents[1].thinking?.outputTokens == 200 && visibleEvents[1].thinking?.durationSeconds == 4.5
                && visibleEvents[1].effort == "high" && visibleEvents[1].model == "claude-opus-5-5",
                "Merged Claude assistant thinking/effort metrics mismatch")
            try require(visibleEvents[2].thinking?.isEncrypted == true && visibleEvents[2].thinking?.tokens == 260
                && visibleEvents[2].effort == "max" && visibleEvents[3].effort == "max",
                "Encrypted Claude thinking or output_config effort lost")
            try require(visibleEvents[4].origin == "agent-helper.jsonl" && visibleEvents[4].model == "claude-haiku-5-5"
                && visibleEvents[4].effort == "medium" && visibleEvents[4].thinking?.tokens == 65
                && visibleEvents[5].model == "claude-haiku-5-5" && visibleEvents[5].effort == "medium",
                "Subagent distinct model/effort/thinking lost")
        }
        await check("Chat: Codex reasoning summaries, dual-stream deduplication, turn effort and thinking filter") {
            let lines = #"""
            {"type":"turn_context","payload":{"turn_id":"t1","model":"gpt-5.4","effort":"xhigh"}}
            {"type":"response_item","payload":{"type":"reasoning","summary":[{"type":"summary_text","text":"Checking call graph"}],"encrypted_content":"enc"}}
            {"type":"event_msg","payload":{"type":"agent_reasoning","text":"Checking call graph"}}
            {"type":"response_item","payload":{"type":"custom_tool_call","name":"exec","call_id":"c1","input":"ls"}}
            {"type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"c1","output":"ok"}}
            {"type":"response_item","payload":{"type":"reasoning","summary":[{"type":"summary_text","text":"Synthesizing final answer"}]}}
            {"type":"event_msg","payload":{"type":"agent_reasoning","text":"Synthesizing final answer"}}
            {"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"All clear"}]}}
            {"type":"event_msg","payload":{"type":"agent_message","message":"All clear"}}
            """#
            let events = try decode("codex", lines)
            let transcript = SessionTranscript(events: events)
            let visible = events.filter { !$0.isHiddenContext }
            try require(visible.map(\.kind) == [.thinking, .tool, .assistant], "Codex dual reasoning streams duplicated or misordered: \(visible.map(\.kind))")
            try require(visible[0].thinking?.text == "Checking call graph" && visible[0].effort == "xhigh" && visible[0].model == "gpt-5.4"
                && visible[1].effort == "xhigh" && visible[2].thinking?.text == "Synthesizing final answer" && visible[2].effort == "xhigh",
                "Codex turn effort, model or merged assistant thinking lost")
            let onlyThinking = try TranscriptSearchResult.evaluate(.init(transcript: transcript, filter: .thinking))
            try require(onlyThinking.eventCount == 2, "Thinking filter missed standalone or embedded thinking events")
            let byThought = try TranscriptSearchResult.evaluate(.init(transcript: transcript, query: "call graph"))
            try require(byThought.eventCount == 1 && byThought.rows.first?.events.first?.kind == .thinking, "Search did not index thinking text")
            let byEffort = try TranscriptSearchResult.evaluate(.init(transcript: transcript, query: "xhigh"))
            try require(byEffort.eventCount >= 3, "Search did not index effort level")
        }
        await check("Chat: static tool waste diagnostics detect all 6 categories without false positives") {
            let lines = [
                // 1. Clean Read of source code containing error keywords literally -> MUST NOT trigger false positive
                #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t_read_ok","name":"Read","input":{"file_path":"Sources/Parser.swift"}}]}}"#,
                #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t_read_ok","content":"// zsh:1: command not found: rg\n// ModuleNotFoundError: No module named 'PIL'\n// HTTP 404 Not Found\n// No such file or directory"}]}}"#,
                // 2. Clean Read of PNG image with empty text -> MUST NOT trigger emptyProbe
                #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t_img","name":"Read","input":{"file_path":"design/mockup.png"}}]}}"#,
                #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t_img","content":""}]}}"#,
                // 3. Clean silent mutating Bash (mkdir/rm) -> MUST NOT trigger emptyProbe
                #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t_mkdir","name":"Bash","input":{"command":"mkdir -p /tmp/demo && rm -f /tmp/demo/old"}}]}}"#,
                #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t_mkdir","content":""}]}}"#,
                // 4. Clean grep searching for error strings -> MUST NOT trigger environmentMismatch
                #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t_grep_code","name":"Bash","input":{"command":"grep -rn 'command not found' Sources/"}}]}}"#,
                #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t_grep_code","content":"Sources/Parser.swift:1: command not found: rg"}]}}"#,
                // 5. Volatile screenshot MCP called twice -> MUST NOT trigger redundantDuplicate
                #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t_shot1","name":"mcp__figwright__get_screenshot","input":{"nodeId":"1:2"}}]}}"#,
                #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t_shot1","content":"ok"}]}}"#,
                #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t_shot2","name":"mcp__figwright__get_screenshot","input":{"nodeId":"1:2"}}]}}"#,
                #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t_shot2","content":"ok"}]}}"#,
                // 6. Read -> Edit -> Read on Target.swift -> post-edit Read MUST NOT trigger redundantDuplicate
                #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t_target1","name":"Read","input":{"file_path":"Sources/Target.swift"}}]}}"#,
                #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t_target1","content":"let a = 1"}]}}"#,
                #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t_edit","name":"Edit","input":{"file_path":"Sources/Target.swift","old_string":"1","new_string":"2"}}]}}"#,
                #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t_edit","content":"Updated"}]}}"#,
                #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t_target2","name":"Read","input":{"file_path":"Sources/Target.swift"}}]}}"#,
                #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t_target2","content":"let a = 2"}]}}"#,
                // 7. Redundant duplicate Read on Target.swift WITHOUT intervening Edit -> MUST trigger .redundantDuplicate
                #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t_target_dup","name":"Read","input":{"file_path":"Sources/Target.swift"}}]}}"#,
                #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t_target_dup","content":"let a = 2"}]}}"#,
                // 8. Context bloat (exceeds maximum allowed tokens with is_error=false) -> .contextBloat
                #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t_bloat","name":"mcp__figwright__scan_text_nodes","input":{}}]}}"#,
                #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t_bloat","content":"Error: result (702,835 characters across 1 line) exceeds maximum allowed tokens. Output has been saved to /tmp/out.txt"}]}}"#,
                // 9. Environment mismatch (missing utility masked by pipe/true, is_error=false) -> .environmentMismatch
                #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t_env","name":"Bash","input":{"command":"which magick || true"}}]}}"#,
                #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t_env","content":"magick not found"}]}}"#,
                // 10. Missing target (HTTP 404 in WebFetch, is_error=false) -> .missingTarget
                #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t_404","name":"WebFetch","input":{"url":"https://example.com/missing"}}]}}"#,
                #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t_404","content":"The server returned HTTP 404 Not Found.\nThe response body was not retrieved."}]}}"#,
                // 11. Empty probe (Glob returning No files found, is_error=false) -> .emptyProbe
                #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t_glob","name":"Glob","input":{"pattern":"**/NonExistentWidget.swift"}}]}}"#,
                #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t_glob","content":"No files found"}]}}"#,
                // 12. Explicit failure (is_error=true) -> .explicitError
                #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t_fail","name":"Bash","input":{"command":"false"}}]}}"#,
                #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t_fail","is_error":true,"content":"Exit code 1"}]}}"#
            ].joined(separator: "\n")

            let events = try decode("claude", lines)
            let byCall = Dictionary(uniqueKeysWithValues: events.compactMap { e in e.callID.map { ($0, e) } })

            for cleanID in ["t_read_ok", "t_img", "t_mkdir", "t_grep_code", "t_shot1", "t_shot2", "t_target1", "t_edit", "t_target2"] {
                try require(byCall[cleanID]?.toolIssue == nil && byCall[cleanID]?.isError == false,
                            "False positive tool issue on \(cleanID): \(String(describing: byCall[cleanID]?.toolIssue))")
            }

            try require(byCall["t_target_dup"]?.toolIssue?.kind == .redundantDuplicate
                && byCall["t_target_dup"]?.toolIssue?.duplicateEventID == byCall["t_target2"]?.id
                && byCall["t_target_dup"]?.isError == false,
                "Redundant duplicate Read not linked to prior post-edit Read")
            try require(byCall["t_bloat"]?.toolIssue?.kind == .contextBloat && byCall["t_bloat"]?.isError == false,
                        "MCP token overflow not flagged as contextBloat")
            try require(byCall["t_env"]?.toolIssue?.kind == .environmentMismatch && byCall["t_env"]?.toolIssue?.detail == "magick",
                        "Missing CLI utility not flagged as environmentMismatch")
            try require(byCall["t_404"]?.toolIssue?.kind == .missingTarget && byCall["t_404"]?.toolIssue?.detail == "HTTP 404",
                        "WebFetch 404 not flagged as missingTarget")
            try require(byCall["t_glob"]?.toolIssue?.kind == .emptyProbe,
                        "Zero-match Glob not flagged as emptyProbe")
            try require(byCall["t_fail"]?.toolIssue?.kind == .explicitError && byCall["t_fail"]?.isError == true,
                        "Explicit tool error lost")

            let transcript = SessionTranscript(events: events)
            let problematic = try TranscriptSearchResult.evaluate(.init(transcript: transcript, filter: .problematicTools))
            let hardErrors = try TranscriptSearchResult.evaluate(.init(transcript: transcript, filter: .errors))
            try require(problematic.eventCount == 6 && hardErrors.eventCount == 1,
                        "Filter mismatch: problematic=\(problematic.eventCount), errors=\(hardErrors.eventCount)")

            // Verify live English relocalization without re-decoding
            let savedLang = L10n.preference
            defer { L10n.preference = savedLang }
            L10n.preference = .english
            for callID in ["t_target_dup", "t_bloat", "t_env", "t_404", "t_glob", "t_fail"] {
                let issue = byCall[callID]!.toolIssue!
                let combined = issue.kind.title + " " + issue.kind.shortBadgeTitle + " " + issue.reason
                try require(combined.range(of: #"[А-Яа-яЁё]"#, options: .regularExpression) == nil,
                            "Russian text leaked into English tool issue for \(callID): \(combined)")
            }
        }
    }
}
