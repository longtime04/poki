import Foundation
import PiSwiftAI

/// The chat's words from the model on this phone. The agent loop hands over the same transcript it
/// would send a hosted model; this turns it into the local model's messages, declares the current
/// tools to it, and streams its answer back as pi events. A tool call the model makes — structured
/// by the engine, or written in the Harness shorthand (`do {launch: "…"}`) — becomes a pi tool
/// call, so the loop executes it and hands the result back on the next turn. One call per turn:
/// the local models are small, and a second call is better made with the first one's result in
/// hand. Repeated output is cut short instead of filling the chat.
enum LocalChatStream {
    static func stream(model: Model, localModelID: String, context: TranscriptContext,
                       options: SimpleStreamOptions) -> AssistantMessageEventStream {
        let stream = createAssistantMessageEventStream()
        let tools = getCurrentTools(context.messages)
        let toolNames = Set(tools.map(\.name))
        let definitions = tools.map { tool in
            LocalToolDefinition(name: tool.name, description: tool.description,
                                parametersJSON: jsonString(tool.parameters))
        }
        var messages = localMessages(from: context.messages)
        messages.append(LocalChatMessage(role: .system, text: localProtocol(sensesOn: HistoryCapture.isEnabled)))
        let previous = previousCall(in: context.messages)
        let maxTokens = options.maxTokens ?? 1024
        let temperature = Float(options.temperature ?? 0.7)
        let task = Task { @MainActor in
            var partial = AssistantMessage(
                content: [], api: model.api, provider: model.provider, model: model.id,
                usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
                stopReason: .pending)
            stream.push(.start(partial: partial))
            partial.content = [.text(TextContent(text: ""))]
            stream.push(.textStart(contentIndex: 0, partial: partial))
            var filter = ThinkFilter()
            var scanner = LocalToolTextScanner(toolNames: toolNames)
            var text = ""
            var calls: [PiSwiftAI.ToolCall] = []
            var promptTokens = 0
            var outputTokens = 0
            var stopReason: LocalStopReason = .stop

            func emitText(_ visible: String) {
                guard !visible.isEmpty else { return }
                text += visible
                partial.content[0] = .text(TextContent(text: text))
                stream.push(.textDelta(contentIndex: 0, delta: visible, partial: partial))
            }

            /// Makes `call` this turn's one tool call and stops the generation: the loop runs it
            /// and asks again with the result.
            func emitCall(_ call: LocalToolCall) throws {
                guard toolNames.contains(call.name) else { throw LocalChatStreamError.unreadableCall }
                let normalized = LocalToolNormalizer.normalize(
                    name: call.name, argumentsJSON: call.argumentsJSON, precedingText: text)
                // The same call again after it changed nothing (or failed) is a loop, not a plan.
                if let previous, previous.signature == normalized.signature, previous.stalled {
                    emitText(repeatedStepWords)
                    throw LocalChatStreamError.stopGeneration
                }
                let toolCall = PiSwiftAI.ToolCall(
                    id: call.id.isEmpty ? "local-\(calls.count + 1)" : call.id,
                    name: call.name, arguments: normalized.arguments)
                let index = 1 + calls.count
                calls.append(toolCall)
                partial.content.append(.toolCall(toolCall))
                stream.push(.toolCallStart(contentIndex: index, partial: partial))
                stream.push(.toolCallDelta(contentIndex: index, delta: normalized.canonicalJSON, partial: partial))
                stream.push(.toolCallEnd(contentIndex: index, toolCall: toolCall, partial: partial))
                throw LocalChatStreamError.stopGeneration
            }

            func feed(_ piece: String) throws {
                let visible = filter.feed(piece)
                guard !visible.isEmpty else { return }
                let scanned = scanner.feed(visible)
                emitText(scanned.text)
                if let call = scanned.call { try emitCall(call) }
                if let truncated = LocalRepeatGuard.truncated(text) {
                    text = truncated
                    partial.content[0] = .text(TextContent(text: text))
                    throw LocalChatStreamError.stopGeneration
                }
            }

            do {
                for try await event in BacktapeModel.shared.streamChat(
                    modelID: localModelID, messages: messages, tools: definitions,
                    maxTokens: maxTokens, temperature: temperature) {
                    if options.signal?.isCancelled == true { throw CancellationError() }
                    switch event {
                    case .text(let piece):
                        try feed(piece)
                    case .toolCall(let call):
                        // Words still held by the scanner belong before the call.
                        emitText(scanner.flush())
                        try emitCall(call)
                    case .rejectedToolCall:
                        throw LocalChatStreamError.unreadableCall
                    case .finished(let reason, let prompt, let output):
                        stopReason = reason
                        promptTokens = prompt
                        outputTokens = output
                    }
                }
                let tail = filter.finish()
                if !tail.isEmpty { try feed(tail) }
                let scanned = scanner.finish()
                emitText(scanned.text)
                if let call = scanned.call { try emitCall(call) }
            } catch LocalChatStreamError.stopGeneration {
                // The turn ends here on purpose: a tool call is ready, or repeated output was cut.
            } catch is CancellationError {
                partial.stopReason = .aborted
                partial.errorMessage = "Request was aborted"
                stream.push(.error(reason: .aborted, error: partial))
                return
            } catch {
                partial.stopReason = .error
                partial.errorMessage = words(for: error)
                stream.push(.error(reason: .error, error: partial))
                return
            }
            stream.push(.textEnd(contentIndex: 0, content: text, partial: partial))
            partial.stopReason = calls.isEmpty ? (stopReason == .length ? .length : .stop) : .toolUse
            partial.usage = Usage(input: promptTokens, output: max(outputTokens, calls.isEmpty ? max(1, text.count / 2) : outputTokens),
                                  cacheRead: 0, cacheWrite: 0, totalTokens: promptTokens + outputTokens)
            stream.push(.done(reason: partial.stopReason, message: partial))
        }
        _ = options.signal?.onCancel { task.cancel() }
        return stream
    }

    private static var repeatedStepWords: String {
        AppLocalization.text(LocalizedStringResource("The local model repeated the previous step, so I stopped. Tell me how to go on."))
    }

    private static func words(for error: Error) -> String {
        if let local = error as? LocalChatError, local == .notReady {
            return AppLocalization.text("The local model is not ready. Download it in Settings, then Models, then Local.")
        }
        if error is LocalChatStreamError {
            return AppLocalization.text(LocalizedStringResource("The local model produced a tool call I could not read, so I stopped. Please try again."))
        }
        return AppLocalization.text(LocalizedStringResource("The local model could not answer. \(error.localizedDescription)"))
    }

    /// The local model's own rules, beside the Harness instructions: how to call tools here, and
    /// what Screen History being off does and does not change.
    static func localProtocol(sensesOn: Bool) -> String {
        var text = """
        Local model rules: use function calls for tools. Never write a tool call as plain text such as do {…} in your reply; if you cannot make a function call, write exactly one such call and stop. Open an app with the launch action and its bundle id (for example {launch: "com.xunmeng.pinduoduo"}); run is only for a saved skill's name. Make one tool call, then wait for its result: do not repeat a call that already ran, and do not repeat the same words. Every do with actions needs an intent, one short sentence in the owner's language.
        """
        if sensesOn {
            text += "\nScreen History is on: screen_history can answer questions about earlier screens."
        } else {
            text += "\nScreen History is off. You can still look at and act on the current screen with look and do. For questions about earlier screens or what happened before, tell the owner to turn on Senses and Screen History in Settings, then ask again; do not guess about the past."
        }
        return text
    }

    private static func jsonString(_ parameters: [String: AnyCodable]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(parameters)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// The last tool call in the transcript and whether it stalled: its result was an error, or
    /// the screen did not change under it.
    private static func previousCall(in messages: [PiSwiftAI.Message]) -> (signature: String, stalled: Bool)? {
        var lastCall: PiSwiftAI.ToolCall?
        var stalled = false
        for message in messages {
            switch message {
            case .assistant(let reply):
                if let call = reply.content.compactMap({ block -> PiSwiftAI.ToolCall? in
                    if case .toolCall(let call) = block { return call }
                    return nil
                }).last {
                    lastCall = call
                    stalled = false
                }
            case .toolResult(let result):
                guard let lastCall, result.toolCallId == lastCall.id else { continue }
                let words = result.content.compactMap { block -> String? in
                    if case .text(let content) = block { return content.text }
                    return nil
                }.joined(separator: "\n")
                stalled = result.isError || words.contains("screen_changed: false") || words.contains("screen_changed:false")
            default:
                break
            }
        }
        guard let lastCall else { return nil }
        let normalized = LocalToolNormalizer.normalize(
            name: lastCall.name,
            argumentsJSON: jsonString(lastCall.arguments),
            precedingText: "")
        return (normalized.signature, stalled)
    }

    /// The transcript in the local model's words: system words first, pictures with the message
    /// that carried them, tool calls kept structured, and tool results with the call they answer
    /// (clipped, so one long screen read cannot crowd out the conversation).
    static func localMessages(from messages: [PiSwiftAI.Message]) -> [LocalChatMessage] {
        messages.compactMap { message in
            switch message {
            case .system(let system):
                let text: String
                switch system.content {
                case .text(let words): text = words
                case .blocks(let blocks): text = blocks.map(\.text).joined(separator: "\n")
                }
                return text.isEmpty ? nil : LocalChatMessage(role: .system, text: text)
            case .user(let user):
                switch user.content {
                case .text(let words):
                    return LocalChatMessage(role: .user, text: words)
                case .blocks(let blocks):
                    let text = blocks.compactMap { block -> String? in
                        if case .text(let content) = block { return content.text }
                        return nil
                    }.joined(separator: "\n")
                    let images = blocks.compactMap { block -> Data? in
                        if case .image(let content) = block { return Data(base64Encoded: content.data) }
                        return nil
                    }
                    return LocalChatMessage(role: .user, text: text, images: images)
                }
            case .assistant(let reply):
                let text = reply.content.compactMap { block -> String? in
                    if case .text(let content) = block { return content.text }
                    return nil
                }.joined(separator: "\n")
                let calls = reply.content.compactMap { block -> LocalChatToolCall? in
                    guard case .toolCall(let call) = block else { return nil }
                    return LocalChatToolCall(id: call.id, name: call.name, argumentsJSON: jsonString(call.arguments))
                }
                if text.isEmpty, calls.isEmpty { return nil }
                return LocalChatMessage(role: .assistant, text: text, toolCalls: calls)
            case .toolResult(let result):
                let text = result.content.compactMap { block -> String? in
                    if case .text(let content) = block { return content.text }
                    return nil
                }.joined(separator: "\n")
                let images = result.content.compactMap { block -> Data? in
                    if case .image(let content) = block { return Data(base64Encoded: content.data) }
                    return nil
                }
                let clipped = String(text.prefix(2_000))
                let body = clipped.isEmpty ? "(无文字结果)" : clipped
                return LocalChatMessage(
                    role: .tool, text: result.isError ? "Tool error: \(body)" : body,
                    images: images, toolCallID: result.toolCallId, toolName: result.toolName)
            }
        }
    }
}

enum LocalChatStreamError: Error {
    /// The turn ends here on purpose (a call is ready, or repeated output was cut).
    case stopGeneration
    /// A tool call arrived that cannot be read or names no current tool.
    case unreadableCall
}

/// Finds a tool call written as text: `do {launch: "…"}`, `look {}`, or a
/// `<tool_call>{…}</tool_call>` block. Text before the call is the reply's words; everything from
/// the call on is held back, so a call repeated a dozen times reaches the loop once.
struct LocalToolTextScanner {
    let toolNames: Set<String>
    private var pending = ""

    init(toolNames: Set<String>) {
        self.toolNames = toolNames
    }

    mutating func feed(_ piece: String) -> (text: String, call: LocalToolCall?) {
        pending += piece
        return scan(final: false)
    }

    /// Words held back while a possible call was incomplete, for when a structured call arrives.
    mutating func flush() -> String {
        let held = pending
        pending = ""
        return held
    }

    mutating func finish() -> (text: String, call: LocalToolCall?) {
        scan(final: true)
    }

    private mutating func scan(final: Bool) -> (text: String, call: LocalToolCall?) {
        guard let candidate = findCandidate() else {
            if final {
                let text = pending
                pending = ""
                return (text, nil)
            }
            // Hold back a tail that could still grow into a call (a tool name's prefix, or
            // "<tool_cal"), so its words are never shown as reply text.
            let hold = holdbackLength()
            let emit = String(pending.dropLast(hold))
            pending = String(pending.suffix(hold))
            return (emit, nil)
        }
        switch candidate.state {
        case .complete(let call):
            let text = String(pending[..<candidate.start])
            pending = ""
            return (text, call)
        case .incomplete:
            if final {
                // A call cut off by the end of the generation: its words are not a reply.
                let text = String(pending[..<candidate.start])
                pending = ""
                return (text, LocalToolCall(id: "", name: candidate.name, argumentsJSON: "{}"))
            }
            let text = String(pending[..<candidate.start])
            pending = String(pending[candidate.start...])
            return (text, nil)
        case .notACall:
            // Text that only looked like a call (it did not parse): let it through as words and
            // look for a later candidate.
            let through = pending.index(after: candidate.start)
            let text = String(pending[..<through])
            pending = String(pending[through...])
            let rest = scan(final: final)
            return (text + rest.text, rest.call)
        }
    }

    private struct Candidate {
        enum State {
            case complete(LocalToolCall)
            case incomplete
            case notACall
        }

        var start: String.Index
        var name: String
        var state: State
    }

    private func findCandidate() -> Candidate? {
        var best: Candidate?
        // <tool_call>…</tool_call>
        if let open = pending.range(of: "<tool_call>") {
            let afterOpen = open.upperBound
            if let close = pending.range(of: "</tool_call>", range: afterOpen..<pending.endIndex) {
                let body = String(pending[afterOpen..<close.lowerBound])
                if let call = Self.parseToolCallTag(body, toolNames: toolNames) {
                    best = Candidate(start: open.lowerBound, name: call.name, state: .complete(call))
                } else {
                    best = Candidate(start: open.lowerBound, name: "", state: .notACall)
                }
            } else {
                best = Candidate(start: open.lowerBound, name: "", state: .incomplete)
            }
        }
        // name {…} / name {} / a bare name on its own line
        for name in toolNames {
            var search = pending.startIndex
            while let found = pending.range(of: name, range: search..<pending.endIndex) {
                search = found.upperBound
                guard isBoundary(before: found.lowerBound), isBoundary(after: found.upperBound) else { continue }
                if let best, found.lowerBound >= best.start { continue }
                var index = found.upperBound
                while index < pending.endIndex, pending[index] == " " || pending[index] == "\t" {
                    index = pending.index(after: index)
                }
                if index < pending.endIndex, pending[index] == "{" {
                    if let end = Self.balancedObjectEnd(in: pending, from: index) {
                        let body = String(pending[index..<end])
                        if let object = PseudoJSON.parseObject(body) {
                            let call = LocalToolCall(id: "", name: name, argumentsJSON: Self.jsonString(object))
                            best = Candidate(start: found.lowerBound, name: name, state: .complete(call))
                        } else {
                            best = Candidate(start: found.lowerBound, name: name, state: .notACall)
                        }
                    } else {
                        best = Candidate(start: found.lowerBound, name: name, state: .incomplete)
                    }
                } else if isBareCall(nameRange: found, after: index) {
                    let call = LocalToolCall(id: "", name: name, argumentsJSON: "{}")
                    best = Candidate(start: found.lowerBound, name: name, state: .complete(call))
                }
            }
        }
        return best
    }

    private func isBoundary(before index: String.Index) -> Bool {
        guard index > pending.startIndex else { return true }
        let before = pending[pending.index(before: index)]
        return !(before.isLetter || before.isNumber || before == "_")
    }

    private func isBoundary(after index: String.Index) -> Bool {
        guard index < pending.endIndex else { return true }
        let after = pending[index]
        return !(after.isLetter || after.isNumber || after == "_")
    }

    /// The name stands alone: its line holds nothing else (or `()`), and the line has ended.
    private func isBareCall(nameRange: Range<String.Index>, after: String.Index) -> Bool {
        var lineStart = nameRange.lowerBound
        while lineStart > pending.startIndex, pending[pending.index(before: lineStart)] != "\n" {
            lineStart = pending.index(before: lineStart)
        }
        guard pending[lineStart..<nameRange.lowerBound].allSatisfy({ $0 == " " || $0 == "\t" }) else { return false }
        var index = after
        if index < pending.endIndex, pending[index] == "(" {
            index = pending.index(after: index)
            if index < pending.endIndex, pending[index] == ")" { index = pending.index(after: index) } else { return false }
        }
        while index < pending.endIndex, pending[index] == " " || pending[index] == "\t" || pending[index] == "\r" {
            index = pending.index(after: index)
        }
        return index < pending.endIndex && pending[index] == "\n"
    }

    /// How much of the tail could still become a call: a tool name's prefix at a word boundary,
    /// or a partial `<tool_call>` tag.
    private func holdbackLength() -> Int {
        var hold = 0
        for name in toolNames {
            for length in 1..<name.count {
                let prefix = String(name.prefix(length))
                if pending.hasSuffix(prefix) {
                    let start = pending.index(pending.endIndex, offsetBy: -length)
                    if isBoundary(before: start) { hold = max(hold, length) }
                }
            }
            if pending.hasSuffix(name) {
                let start = pending.index(pending.endIndex, offsetBy: -name.count)
                if isBoundary(before: start) { hold = max(hold, name.count) }
            }
        }
        let tag = "<tool_call>"
        for length in 1..<tag.count where pending.hasSuffix(String(tag.prefix(length))) {
            hold = max(hold, length)
        }
        return hold
    }

    /// The end of the `{…}` starting at `start`, respecting strings; nil while it is incomplete.
    static func balancedObjectEnd(in text: String, from start: String.Index) -> String.Index? {
        var depth = 0
        var quote: Character?
        var escaped = false
        var index = start
        while index < text.endIndex {
            let character = text[index]
            if let open = quote {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == open {
                    quote = nil
                }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "{" || character == "[" {
                depth += 1
            } else if character == "}" || character == "]" {
                depth -= 1
                if depth == 0 { return text.index(after: index) }
                if depth < 0 { return nil }
            }
            index = text.index(after: index)
        }
        return nil
    }

    static func parseToolCallTag(_ body: String, toolNames: Set<String>) -> LocalToolCall? {
        guard let data = body.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let function = object["function"] as? [String: Any]
        guard let name = (object["name"] as? String) ?? (function?["name"] as? String),
              toolNames.contains(name) else { return nil }
        var arguments: Any = object["arguments"] ?? function?["arguments"] ?? [String: Any]()
        if let words = arguments as? String {
            arguments = (words.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) }) ?? [String: Any]()
        }
        guard let dict = arguments as? [String: Any] else { return nil }
        return LocalToolCall(id: object["id"] as? String ?? "", name: name, argumentsJSON: jsonString(dict))
    }

    static func jsonString(_ object: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}

/// The loose JSON small models write in shorthand calls: unquoted keys, single quotes, bare
/// words, trailing commas. Strict JSON parses too.
enum PseudoJSON {
    static func parseObject(_ text: String) -> [String: Any]? {
        var parser = Parser(text)
        guard let value = parser.value() as? [String: Any] else { return nil }
        parser.skipSpace()
        return parser.atEnd ? value : nil
    }

    private struct Parser {
        let chars: [Character]
        var index = 0

        init(_ text: String) { chars = Array(text) }
        var atEnd: Bool { index >= chars.count }

        mutating func skipSpace() {
            while index < chars.count, chars[index].isWhitespace { index += 1 }
        }

        mutating func value() -> Any? {
            skipSpace()
            guard index < chars.count else { return nil }
            switch chars[index] {
            case "{": return object()
            case "[": return array()
            case "\"", "'": return string()
            default: return literal()
            }
        }

        mutating func object() -> [String: Any]? {
            index += 1
            var out: [String: Any] = [:]
            skipSpace()
            if index < chars.count, chars[index] == "}" {
                index += 1
                return out
            }
            while index < chars.count {
                skipSpace()
                let key: String?
                if chars[index] == "\"" || chars[index] == "'" {
                    key = string()
                } else {
                    key = bareWord()
                }
                guard let key else { return nil }
                skipSpace()
                guard index < chars.count, chars[index] == ":" else { return nil }
                index += 1
                guard let value = value() else { return nil }
                out[key] = value
                skipSpace()
                if index < chars.count, chars[index] == "," {
                    index += 1
                    skipSpace()
                    if index < chars.count, chars[index] == "}" {
                        index += 1
                        return out
                    }
                    continue
                }
                if index < chars.count, chars[index] == "}" {
                    index += 1
                    return out
                }
                return nil
            }
            return nil
        }

        mutating func array() -> [Any]? {
            index += 1
            var out: [Any] = []
            skipSpace()
            if index < chars.count, chars[index] == "]" {
                index += 1
                return out
            }
            while index < chars.count {
                guard let value = value() else { return nil }
                out.append(value)
                skipSpace()
                if index < chars.count, chars[index] == "," {
                    index += 1
                    skipSpace()
                    if index < chars.count, chars[index] == "]" {
                        index += 1
                        return out
                    }
                    continue
                }
                if index < chars.count, chars[index] == "]" {
                    index += 1
                    return out
                }
                return nil
            }
            return nil
        }

        mutating func string() -> String? {
            let quote = chars[index]
            index += 1
            var out = ""
            while index < chars.count {
                let character = chars[index]
                index += 1
                if character == "\\", index < chars.count {
                    let escaped = chars[index]
                    index += 1
                    switch escaped {
                    case "n": out.append("\n")
                    case "t": out.append("\t")
                    case "r": out.append("\r")
                    case "u":
                        let hex = String(chars[index..<min(index + 4, chars.count)])
                        if hex.count == 4, let scalar = UInt32(hex, radix: 16).flatMap(UnicodeScalar.init) {
                            out.append(Character(scalar))
                            index += 4
                        } else {
                            out.append("u")
                        }
                    default: out.append(escaped)
                    }
                } else if character == quote {
                    return out
                } else {
                    out.append(character)
                }
            }
            return nil
        }

        mutating func bareWord() -> String? {
            let start = index
            while index < chars.count, chars[index].isLetter || chars[index].isNumber || chars[index] == "_" || chars[index] == "." || chars[index] == "-" {
                index += 1
            }
            guard index > start else { return nil }
            return String(chars[start..<index])
        }

        mutating func literal() -> Any? {
            let start = index
            while index < chars.count, !chars[index].isWhitespace, chars[index] != ",", chars[index] != "}", chars[index] != "]" {
                index += 1
            }
            guard index > start else { return nil }
            let word = String(chars[start..<index])
            switch word.lowercased() {
            case "true": return true
            case "false": return false
            case "null", "none", "nil": return NSNull()
            default: break
            }
            if let int = Int(word) { return int }
            if let double = Double(word) { return double }
            return word
        }
    }
}

/// Turns a local model's call into the shape PokiCore accepts. The shorthand writes one action
/// (`do {launch: "…"}`); the tool wants an `actions` array and an `intent` on every do with
/// actions. A bundle id handed to `run` (which replays saved skills) becomes a `launch`.
enum LocalToolNormalizer {
    struct Normalized {
        var arguments: [String: AnyCodable]
        var canonicalJSON: String
        var signature: String
    }

    static func normalize(name: String, argumentsJSON: String, precedingText: String) -> Normalized {
        var object = (argumentsJSON.data(using: .utf8).flatMap {
            try? JSONSerialization.jsonObject(with: $0)
        }) as? [String: Any] ?? [:]
        if name == "do" { object = normalizeDo(object, precedingText: precedingText) }
        let canonical = LocalToolTextScanner.jsonString(object)
        // The loop guard compares what a call does, not the words around it: the intent is
        // reworded every turn, so it stays out of the signature.
        var signatureObject = object
        if name == "do" {
            signatureObject["intent"] = nil
            signatureObject["note"] = nil
        }
        return Normalized(
            arguments: object.mapValues { AnyCodable($0) },
            canonicalJSON: canonical,
            signature: name + "\n" + LocalToolTextScanner.jsonString(signatureObject))
    }

    private static let actionKeys: Set<String> = [
        "run", "path", "tap", "type", "key", "scroll_to", "swipe", "drag", "long_press",
        "adjust", "pinch", "button", "launch", "wait_until", "wait", "back", "handoff",
    ]

    private static func normalizeDo(_ object: [String: Any], precedingText: String) -> [String: Any] {
        var out = object
        var actions: [[String: Any]]
        if let list = object["actions"] as? [Any] {
            actions = list.compactMap { $0 as? [String: Any] }
        } else if !actionKeys.isDisjoint(with: object.keys) {
            var action = object
            for key in ["intent", "note", "finish", "app", "full", "picture"] { action[key] = nil }
            actions = [action]
        } else {
            actions = []
        }
        actions = Array(actions.prefix(20)).map(normalizeAction)
        out["actions"] = actions
        let intent = (object["intent"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if !actions.isEmpty, intent?.isEmpty != false {
            out["intent"] = defaultIntent(actions: actions, precedingText: precedingText)
        }
        return out
    }

    private static func normalizeAction(_ action: [String: Any]) -> [String: Any] {
        var out = action
        if let run = action["run"] as? String, isBundleID(run) {
            out["run"] = nil
            out["launch"] = run
        } else if let run = action["run"] as? [String: Any],
                  let name = run["name"] as? String, isBundleID(name), run["with"] == nil {
            out["run"] = nil
            out["launch"] = name
        }
        return out
    }

    /// A reverse-domain bundle id, not a skill's name: at least three dotted parts, no spaces.
    static func isBundleID(_ text: String) -> Bool {
        let parts = text.split(separator: ".")
        guard parts.count >= 3, !text.contains(" ") else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy { $0.isLowercase || $0.isNumber || $0 == "_" || $0 == "-" }
        } && (parts.first?.first?.isLowercase ?? false)
    }

    private static func defaultIntent(actions: [[String: Any]], precedingText: String) -> String {
        let sentences = precedingText
            .split(whereSeparator: { "。！？.!?\n".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let last = sentences.last, last.count >= 2 {
            return String(last.prefix(80))
        }
        let first = actions.first ?? [:]
        if first["launch"] != nil { return "打开应用" }
        if first["run"] != nil { return "运行已保存的技能" }
        if first["tap"] != nil { return "点按屏幕上的目标" }
        if first["type"] != nil { return "输入文字" }
        if first["scroll_to"] != nil || first["swipe"] != nil { return "滚动查找目标" }
        return "执行这一步操作"
    }
}

/// Cuts a reply that has started repeating itself: the same line three times, or the same long
/// passage twice in a row. The kept text ends with a plain note instead of the repeats.
enum LocalRepeatGuard {
    static func truncated(_ text: String) -> String? {
        let lines = text.components(separatedBy: "\n")
        let meaningful = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if meaningful.count >= 3 {
            let last = meaningful[meaningful.count - 1]
            if last.count >= 4, meaningful[meaningful.count - 2] == last, meaningful[meaningful.count - 3] == last {
                var kept: [String] = []
                var seenLast = false
                for line in lines {
                    if line.trimmingCharacters(in: .whitespaces) == last {
                        if seenLast { break }
                        seenLast = true
                    }
                    kept.append(line)
                }
                return note(after: kept.joined(separator: "\n"))
            }
        }
        // The same long passage twice back to back at the end.
        let characters = Array(text)
        if characters.count >= 80 {
            for length in stride(from: min(200, characters.count / 2), through: 40, by: -1) {
                let tail = Array(characters.suffix(length))
                let before = Array(characters.dropLast(length).suffix(length))
                if tail == before {
                    return note(after: String(characters.dropLast(length)))
                }
            }
        }
        return nil
    }

    private static func note(after text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = AppLocalization.text(LocalizedStringResource("The local model repeated the same output, so I stopped. Tell me how to go on."))
        return trimmed.isEmpty ? words : trimmed + "\n\n" + words
    }
}

/// Drops a leading `<think>…</think>` block from a streamed answer, piece by piece: Qwen models
/// can open with one even when thinking is turned off, and the chat should not show it.
struct ThinkFilter {
    private var decided = false
    private var buffer = ""

    mutating func feed(_ piece: String) -> String {
        if decided { return piece }
        buffer += piece
        let lead = buffer.drop(while: { $0 == " " || $0 == "\n" || $0 == "\t" })
        if lead.hasPrefix("<think>") {
            guard let end = buffer.range(of: "</think>") else { return "" }
            decided = true
            let rest = String(buffer[end.upperBound...])
            buffer = ""
            return rest
        }
        // Still a possible "<think>" prefix: hold the piece until it decides.
        if lead.count < 7, "<think>".hasPrefix(String(lead)) { return "" }
        decided = true
        let held = buffer
        buffer = ""
        return held
    }

    mutating func finish() -> String {
        if decided { return "" }
        decided = true
        let held = buffer
        buffer = ""
        if let end = held.range(of: "</think>"), held.drop(while: { $0 == " " || $0 == "\n" || $0 == "\t" }).hasPrefix("<think>") {
            return String(held[end.upperBound...])
        }
        return held
    }
}
