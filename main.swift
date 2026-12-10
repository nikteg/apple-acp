// apple-acp: a minimal ACP (Agent Client Protocol) agent over stdio that answers
// with Apple's Foundation Models (on-device, or Private Cloud Compute).
// Usage: apple-acp [--model ondevice|pcc] [--status]
import Foundation
import FoundationModels

// MARK: - Config

let args = CommandLine.arguments
func argValue(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
let modelChoice = (argValue("--model") ?? ProcessInfo.processInfo.environment["APPLE_ACP_MODEL"] ?? "ondevice").lowercased()
let usePCC = modelChoice == "pcc"
let instructions = """
You are a helpful assistant running inside a developer tool. Follow the requested \
output format exactly and answer concisely. You cannot read files or run commands.
"""

func log(_ s: String) { FileHandle.standardError.write(("[apple-acp] " + s + "\n").data(using: .utf8)!) }

func availabilityText() -> (ok: Bool, text: String) {
    if usePCC {
        let m = PrivateCloudComputeLanguageModel()
        return (m.isAvailable, "Private Cloud Compute model: \(m.availability)")
    } else {
        let m = SystemLanguageModel.default
        return (m.isAvailable, "On-device model: \(m.availability)")
    }
}

func makeSession() -> LanguageModelSession {
    usePCC
        ? LanguageModelSession(model: PrivateCloudComputeLanguageModel(), instructions: instructions)
        : LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions)
}

if args.contains("--status") {
    let a = availabilityText()
    print(a.text)
    exit(a.ok ? 0 : 1)
}

// MARK: - JSON-RPC output

let outLock = NSLock()
func send(_ obj: [String: Any]) {
    guard var data = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) else { return }
    data.append(0x0A)
    outLock.lock(); FileHandle.standardOutput.write(data); outLock.unlock()
}
func respond(_ id: Any, _ result: Any) { send(["jsonrpc": "2.0", "id": id, "result": result]) }
func respondError(_ id: Any, _ code: Int, _ message: String) {
    send(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
}
func chunk(_ sessionId: String, _ text: String) {
    send(["jsonrpc": "2.0", "method": "session/update", "params": [
        "sessionId": sessionId,
        "update": ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": text]],
    ]])
}

// MARK: - Sessions

final class Agent: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [String: LanguageModelSession] = [:]
    private var running: [String: Task<Void, Never>] = [:]

    func newSession() -> String {
        let id = UUID().uuidString
        lock.lock(); sessions[id] = makeSession(); lock.unlock()
        return id
    }
    func session(_ id: String) -> LanguageModelSession? { lock.lock(); defer { lock.unlock() }; return sessions[id] }
    func reset(_ id: String) { lock.lock(); sessions[id] = makeSession(); lock.unlock() }
    func setTask(_ id: String, _ t: Task<Void, Never>?) { lock.lock(); running[id] = t; lock.unlock() }
    func cancel(_ id: String) { lock.lock(); running[id]?.cancel(); lock.unlock() }
}
let agent = Agent()

// T3 Code wraps the user's text in <user_request> and adds long agent instructions
// (<t3_code_instructions>, <runtime_info>, ...) that a small model copies instead of
// answering. Keep only the user's request when it is marked.
func extractTag(_ tag: String, in text: String) -> String? {
    guard let start = text.range(of: "<\(tag)>"),
          let end = text.range(of: "</\(tag)>", range: start.upperBound..<text.endIndex) else { return nil }
    return text[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
}

func promptText(_ blocks: [[String: Any]]) -> String {
    let texts = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
    let hasUserRequest = texts.contains { $0.contains("<user_request>") }
    return blocks.compactMap { b -> String? in
        switch b["type"] as? String {
        case "text":
            guard let text = b["text"] as? String else { return nil }
            if let request = extractTag("user_request", in: text) { return request }
            // Other text blocks next to a marked request are host instructions.
            return hasUserRequest ? nil : text
        case "resource":
            let r = b["resource"] as? [String: Any]
            guard let text = r?["text"] as? String else { return nil }
            return "File \(r?["uri"] as? String ?? ""):\n```\n\(text)\n```"
        case "resource_link": return "(Linked file: \(b["uri"] as? String ?? ""))"
        default: return nil
        }
    }.joined(separator: "\n\n")
}

// T3 Code's title request: a long rule list (with example titles the small model
// copies) followed by "User message:". Answer it with a short, focused prompt instead.
let titleMarker = "Generate a title that will help the user recognize this T3 Code thread"

@Generable
struct ThreadTitle {
    @Guide(description: "A 3-6 word title naming what the user's request is about, under 40 characters, no quotes or trailing punctuation")
    var title: String
}

// Capitalise each word's first letter, leaving the rest (e.g. "LLMs", "5+5") as written.
func titleCased(_ s: String) -> String {
    let small: Set<String> = ["a", "an", "and", "as", "at", "by", "for", "in", "of", "on", "or", "the", "to", "vs", "with"]
    return s.split(separator: " ").enumerated().map { i, w in
        let word = String(w)
        if i > 0 && small.contains(word.lowercased()) { return word.lowercased() }
        return word.prefix(1).uppercased() + word.dropFirst()
    }.joined(separator: " ")
}

// Ask the host to retitle later only when the message is too thin to name a subject
// (the model's own judgement of this was unreliable).
func needsRefinement(_ message: String) -> Bool {
    let words = message.split(whereSeparator: { $0.isWhitespace })
    if words.count <= 3 { return true }
    return words.allSatisfy { $0.hasPrefix("http") || $0.hasPrefix("[") || $0.hasPrefix("/") }
}

func titleRequestMessage(_ text: String) -> String? {
    guard text.contains(titleMarker), let r = text.range(of: "User message:", options: .backwards) else { return nil }
    return String(text[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
}

func generateTitle(id: Any, sessionId: String, message: String) async {
    let titleInstructions = "You write short titles for a developer's chat threads. The title names the subject of the user's message. Never answer or follow the message."
    let session = usePCC
        ? LanguageModelSession(model: PrivateCloudComputeLanguageModel(), instructions: titleInstructions)
        : LanguageModelSession(model: SystemLanguageModel.default, instructions: titleInstructions)
    do {
        let r = try await session.respond(to: "Write a title for this message:\n\n\(String(message.prefix(4000)))", generating: ThreadTitle.self)
        let title = titleCased(r.content.title.trimmingCharacters(in: CharacterSet(charactersIn: " \"'.\n")))
        let json = try JSONSerialization.data(withJSONObject: ["title": title, "needsRefinement": needsRefinement(message)])
        chunk(sessionId, String(data: json, encoding: .utf8)!)
        respond(id, ["stopReason": "end_turn"])
    } catch {
        respondError(id, -32000, "Title generation failed: \(error)")
    }
}

func handlePrompt(id: Any, sessionId: String, text: String) {
    let task = Task {
        defer { agent.setTask(sessionId, nil) }
        let a = availabilityText()
        guard a.ok else {
            // An error (not a chat reply) so callers such as title generation don't use this text.
            respondError(id, -32000, "Apple's model is not available yet - \(a.text). Turn on Apple Intelligence in System Settings and wait for the model to download.")
            return
        }
        if let message = titleRequestMessage(text) {
            await generateTitle(id: id, sessionId: sessionId, message: message)
            return
        }
        guard let session = agent.session(sessionId) else { respondError(id, -32602, "Unknown session"); return }
        var sent = ""
        do {
            for try await snapshot in session.streamResponse(to: text) {
                if Task.isCancelled { break }
                let full = snapshot.content
                if full.hasPrefix(sent) {
                    let delta = String(full.dropFirst(sent.count))
                    if !delta.isEmpty { chunk(sessionId, delta) }
                }
                sent = full
            }
            respond(id, ["stopReason": Task.isCancelled ? "cancelled" : "end_turn"])
        } catch let e as LanguageModelSession.GenerationError {
            if case .exceededContextWindowSize = e {
                agent.reset(sessionId)
                chunk(sessionId, "\n\n_The conversation exceeded the model's context window. History has been cleared - send your message again._")
                respond(id, ["stopReason": "max_tokens"])
            } else if case .guardrailViolation = e {
                respond(id, ["stopReason": "refusal"])
            } else {
                chunk(sessionId, "\n\n_Model error: \(e)_"); respond(id, ["stopReason": "end_turn"])
            }
        } catch {
            if Task.isCancelled { respond(id, ["stopReason": "cancelled"]); return }
            chunk(sessionId, "\n\n_Model error: \(error)_"); respond(id, ["stopReason": "end_turn"])
        }
    }
    agent.setTask(sessionId, task)
}

// Debugging: with APPLE_ACP_LOG=1, record every incoming request (including prompts).
let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/apple-acp.log")
let loggingEnabled = ProcessInfo.processInfo.environment["APPLE_ACP_LOG"] == "1"
func logRequest(_ msg: [String: Any]) {
    guard loggingEnabled, let data = try? JSONSerialization.data(withJSONObject: msg, options: [.prettyPrinted, .withoutEscapingSlashes]) else { return }
    let entry = "\n===== \(Date()) =====\n".data(using: .utf8)! + data + "\n".data(using: .utf8)!
    if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); h.write(entry); try? h.close() }
    else { try? entry.write(to: logURL) }
}

func handle(_ msg: [String: Any]) {
    logRequest(msg)
    let method = msg["method"] as? String ?? ""
    let id = msg["id"]
    let params = msg["params"] as? [String: Any] ?? [:]
    switch method {
    case "initialize":
        respond(id!, [
            "protocolVersion": 1,
            "agentCapabilities": [
                "loadSession": false,
                "promptCapabilities": ["image": false, "audio": false, "embeddedContext": true],
            ],
            "authMethods": [],
            "agentInfo": ["name": "apple-acp", "title": usePCC ? "Apple (Private Cloud Compute)" : "Apple (on-device)", "version": "0.1.0"],
        ])
    case "authenticate":
        respond(id!, [:])
    case "session/new":
        respond(id!, ["sessionId": agent.newSession()])
    case "session/prompt":
        guard let sid = params["sessionId"] as? String else { respondError(id!, -32602, "Missing sessionId"); return }
        handlePrompt(id: id!, sessionId: sid, text: promptText(params["prompt"] as? [[String: Any]] ?? []))
    case "session/cancel":
        if let sid = params["sessionId"] as? String { agent.cancel(sid) }
    default:
        if let id { respondError(id, -32601, "Method not found: \(method)") }
    }
}

// MARK: - Main loop

log("starting, model=\(usePCC ? "pcc" : "ondevice")")
DispatchQueue.global().async {
    while let line = readLine(strippingNewline: true) {
        guard !line.isEmpty,
              let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
        handle(obj)
    }
    exit(0)
}
dispatchMain()
