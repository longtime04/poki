import Foundation
import PiSwiftAI

/// The chat's words from the model on this phone. The agent loop hands over the same transcript it
/// would send a hosted model; this turns it into the local model's messages, streams its answer
/// back as pi events, and never lets a tool call out: the local model chats, and the decision
/// model (which may be this same model) still makes the calls that drive the phone.
enum LocalChatStream {
    static func stream(model: Model, context: TranscriptContext, options: SimpleStreamOptions) -> AssistantMessageEventStream {
        let stream = createAssistantMessageEventStream()
        let messages = localMessages(from: context.messages)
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
            var text = ""
            func emit(_ visible: String) {
                guard !visible.isEmpty else { return }
                text += visible
                partial.content[0] = .text(TextContent(text: text))
                stream.push(.textDelta(contentIndex: 0, delta: visible, partial: partial))
            }
            do {
                for try await piece in BacktapeModel.shared.streamChat(messages: messages, maxTokens: maxTokens, temperature: temperature) {
                    if options.signal?.isCancelled == true { throw CancellationError() }
                    emit(filter.feed(piece))
                }
                emit(filter.finish())
                stream.push(.textEnd(contentIndex: 0, content: text, partial: partial))
                partial.stopReason = .stop
                partial.usage = Usage(input: 0, output: max(1, text.count / 2), cacheRead: 0, cacheWrite: 0,
                                      totalTokens: max(1, text.count / 2))
                stream.push(.done(reason: .stop, message: partial))
            } catch is CancellationError {
                partial.stopReason = .aborted
                partial.errorMessage = "Request was aborted"
                stream.push(.error(reason: .aborted, error: partial))
            } catch {
                partial.stopReason = .error
                partial.errorMessage = words(for: error)
                stream.push(.error(reason: .error, error: partial))
            }
        }
        _ = options.signal?.onCancel { task.cancel() }
        return stream
    }

    private static func words(for error: Error) -> String {
        if let local = error as? LocalChatError, local == .notReady {
            return AppLocalization.text("The local model is not ready. Download it in Settings, then Models, then Local.")
        }
        return AppLocalization.text(LocalizedStringResource("The local model could not answer. \(error.localizedDescription)"))
    }

    /// The transcript in the local model's words: system words first, pictures with the message
    /// that carried them, tool results as the tool's words (clipped, so one long screen read
    /// cannot crowd out the conversation).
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
                let texts = reply.content.compactMap { block -> String? in
                    if case .text(let content) = block { return content.text }
                    return nil
                }
                let calls = reply.content.compactMap { block -> String? in
                    if case .toolCall(let call) = block { return call.name }
                    return nil
                }
                var text = texts.joined(separator: "\n")
                if !calls.isEmpty {
                    text += (text.isEmpty ? "" : "\n") + "(工具调用：\(calls.joined(separator: "、")))"
                }
                return text.isEmpty ? nil : LocalChatMessage(role: .assistant, text: text)
            case .toolResult(let result):
                let text = result.content.compactMap { block -> String? in
                    if case .text(let content) = block { return content.text }
                    return nil
                }.joined(separator: "\n")
                let clipped = String(text.prefix(2_000))
                return LocalChatMessage(role: .tool, text: clipped.isEmpty ? "(无文字结果)" : clipped)
            }
        }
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
