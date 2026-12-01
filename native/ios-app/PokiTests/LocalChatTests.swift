@testable import Poki
import PiSwiftAI
import XCTest

/// The local model in Chat: the Qwen3-VL choice, the transcript it is given, and the pick that
/// puts it in charge of Chat.
@MainActor
final class LocalChatTests: XCTestCase {
    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: "chat.localModel")
        UserDefaults.standard.removeObject(forKey: "local.offered.chat")
        UserDefaults.standard.removeObject(forKey: "quickFixes.choice")
        UserDefaults.standard.removeObject(forKey: "quickFixes.downloadedModel")
        UserDefaults.standard.removeObject(forKey: "senses.model")
    }

    override func tearDown() {
        for provider in CustomProviders.all { CustomProviders.remove(provider.id) }
        UserDefaults.standard.removeObject(forKey: "chat.localModel")
        UserDefaults.standard.removeObject(forKey: "local.offered.chat")
        UserDefaults.standard.removeObject(forKey: "quickFixes.choice")
        UserDefaults.standard.removeObject(forKey: "quickFixes.downloadedModel")
        UserDefaults.standard.removeObject(forKey: "senses.model")
        super.tearDown()
    }

    func testVisionChoiceIsPinnedAndNeeds8GB() throws {
        let choice = try XCTUnwrap(BacktapeModel.choices.first { $0.id == "qwen3vl4b" })
        XCTAssertTrue(choice.vision)
        XCTAssertEqual(choice.repo, "EZCon/Huihui-Qwen3-VL-4B-Instruct-abliterated-4bit-mlx")
        XCTAssertEqual(choice.revision, "37873a4d08c743a65c21d2071abe79497c00ec1d")
        XCTAssertEqual(choice.files.count, choice.sizes.count)
        XCTAssertTrue(choice.files.contains("preprocessor_config.json"))
        XCTAssertTrue(choice.files.contains("model.safetensors"))
        XCTAssertGreaterThan(choice.bytes, 3_000_000_000)
        XCTAssertFalse(choice.fits(memory: 4_000_000_000))
        XCTAssertFalse(choice.fits(memory: 6_000_000_000))
        XCTAssertTrue(choice.fits(memory: 8_000_000_000))
        for text in BacktapeModel.choices where !text.vision {
            XCTAssertTrue(text.fits(memory: 4_000_000_000), "\(text.id) should run on a 4 GB iPhone")
            XCTAssertTrue(text.fits(memory: 6_000_000_000))
        }
    }

    func testLocalChatPickRoundTripsAndYieldsToAccounts() {
        XCTAssertNil(LocalChatPick.stored)
        ModelPicks.pick(.local(.downloaded("qwen3vl4b")), for: .chat)
        XCTAssertEqual(LocalChatPick.stored, .downloaded("qwen3vl4b"))
        // Not downloaded on the test phone, so Chat does not claim to run on it yet.
        XCTAssertNotEqual(ModelPicks.current(.chat), .local(.downloaded("qwen3vl4b")))

        ModelPicks.pick(.account(.custom, "some-model"), for: .chat)
        XCTAssertNil(LocalChatPick.stored)
    }

    func testChatOffersDownloadedModelsOnly() {
        XCTAssertTrue(ModelUse.chat.local)
        let local = ModelPicks.groups(.chat).first { $0.id == "local" }
        XCTAssertFalse(local?.items.contains { $0.pick == .local(.apple) } ?? false)
    }

    func testTranscriptBecomesLocalMessages() {
        let jpeg = Data([0xFF, 0xD8, 0xFF])
        let messages: [PiSwiftAI.Message] = [
            .system(SystemMessage(content: .text("Be brief."))),
            .user(UserMessage(content: .blocks([
                .text(TextContent(text: "What is this?")),
                .image(ImageContent(data: jpeg.base64EncodedString(), mimeType: "image/jpeg")),
            ]))),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "A keyboard.")), .toolCall(ToolCall(id: "1", name: "look", arguments: [:]))],
                api: .piVirtual, provider: "local", model: "downloaded.qwen3vl4b",
                usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0), stopReason: .stop)),
            .toolResult(ToolResultMessage(
                toolCallId: "1", toolName: "look",
                content: [.text(TextContent(text: "Settings is open."))], isError: false)),
        ]
        let local = LocalChatStream.localMessages(from: messages)
        XCTAssertEqual(local.count, 4)
        XCTAssertEqual(local[0].role, .system)
        XCTAssertEqual(local[1].role, .user)
        XCTAssertEqual(local[1].images, [jpeg])
        XCTAssertEqual(local[2].role, .assistant)
        XCTAssertEqual(local[2].text, "A keyboard.")
        XCTAssertEqual(local[2].toolCalls.count, 1)
        XCTAssertEqual(local[2].toolCalls.first?.id, "1")
        XCTAssertEqual(local[2].toolCalls.first?.name, "look")
        XCTAssertEqual(local[3].role, .tool)
        XCTAssertEqual(local[3].text, "Settings is open.")
        XCTAssertEqual(local[3].toolCallID, "1")
        XCTAssertEqual(local[3].toolName, "look")
    }

    func testHistoryIsTrimmedToTheBudget() {
        let long = String(repeating: "字", count: 4_000)
        let messages = (0..<6).map { LocalChatMessage(role: .user, text: long + "\($0)") }
        let kept = BacktapeModel.trimmed(messages)
        XCTAssertLessThan(kept.count, messages.count)
        XCTAssertEqual(kept.last?.text, messages.last?.text)
    }

    func testThinkBlockIsDroppedFromTheStream() {
        var filter = ThinkFilter()
        XCTAssertEqual(filter.feed("<th"), "")
        XCTAssertEqual(filter.feed("ink>secret"), "")
        XCTAssertEqual(filter.feed(" thoughts</think>你好"), "你好")
        XCTAssertEqual(filter.feed("，世界"), "，世界")
        XCTAssertEqual(filter.finish(), "")

        var plain = ThinkFilter()
        XCTAssertEqual(plain.feed("你"), "你")
        XCTAssertEqual(plain.feed("好"), "好")

        var held = ThinkFilter()
        XCTAssertEqual(held.feed("<"), "")
        XCTAssertEqual(held.finish(), "<")
    }

    // MARK: Tool calls from the local model

    /// The device failure of 2026-12-02: the model wrote `do {run: "com.xunmeng.pinduoduo"}`
    /// as text a dozen times and nothing ran. The shorthand must become one real `do` call,
    /// with the bundle id handed to launch, not run.
    func testShorthandCallBecomesOneToolCall() {
        var scanner = LocalToolTextScanner(toolNames: ["do", "look"])
        let repeated = String(repeating: "do {run: \"com.xunmeng.pinduoduo\"}\n", count: 12)
        let scanned = scanner.feed("好的，我来打开拼多多看待收货。\n" + repeated)
        XCTAssertEqual(scanned.text, "好的，我来打开拼多多看待收货。\n")
        let call = scanned.call
        XCTAssertEqual(call?.name, "do")
        let normalized = LocalToolNormalizer.normalize(
            name: "do", argumentsJSON: call?.argumentsJSON ?? "{}", precedingText: scanned.text)
        let object = (try? JSONSerialization.jsonObject(with: Data(normalized.canonicalJSON.utf8))) as? [String: Any]
        let actions = object?["actions"] as? [[String: Any]]
        XCTAssertEqual(actions?.count, 1)
        XCTAssertEqual(actions?.first?["launch"] as? String, "com.xunmeng.pinduoduo")
        XCTAssertNil(actions?.first?["run"])
        XCTAssertFalse((object?["intent"] as? String ?? "").isEmpty)
    }

    func testShorthandCallArrivingInPieces() {
        var scanner = LocalToolTextScanner(toolNames: ["do", "look"])
        XCTAssertNil(scanner.feed("打开拼多多。\ndo {run: \"com.xun").call)
        let scanned = scanner.feed("meng.pinduoduo\"}")
        XCTAssertEqual(scanned.call?.name, "do")
    }

    func testPlainTextAndUnknownToolsAreNotCalls() {
        var scanner = LocalToolTextScanner(toolNames: ["do", "look"])
        let plain = scanner.feed("I will do {my best} today, and fly {to: \"the moon\"}.")
        XCTAssertNil(plain.call)
        let finished = scanner.finish()
        XCTAssertNil(finished.call)
        XCTAssertEqual(plain.text + finished.text, "I will do {my best} today, and fly {to: \"the moon\"}.")
    }

    func testToolCallTagIsParsed() {
        var scanner = LocalToolTextScanner(toolNames: ["do", "look"])
        let scanned = scanner.feed("<tool_call>{\"name\": \"do\", \"arguments\": {\"actions\": [{\"launch\": \"com.xunmeng.pinduoduo\"}], \"intent\": \"打开拼多多\"}}</tool_call>")
        XCTAssertEqual(scanned.call?.name, "do")
        XCTAssertTrue(scanned.call?.argumentsJSON.contains("com.xunmeng.pinduoduo") ?? false)
    }

    func testSameCallHasTheSameSignatureWhateverTheWords() {
        let first = LocalToolNormalizer.normalize(
            name: "do", argumentsJSON: "{\"run\": \"com.xunmeng.pinduoduo\"}", precedingText: "我来打开拼多多。")
        let second = LocalToolNormalizer.normalize(
            name: "do", argumentsJSON: "{\"actions\": [{\"launch\": \"com.xunmeng.pinduoduo\"}], \"intent\": \"换个说法打开它\"}",
            precedingText: "")
        XCTAssertEqual(first.signature, second.signature)
    }

    func testRepeatGuardCutsRepeatedLines() {
        let text = String(repeating: "打开拼多多看待收货\n", count: 6)
        let truncated = LocalRepeatGuard.truncated(text)
        XCTAssertNotNil(truncated)
        XCTAssertEqual(truncated?.components(separatedBy: "打开拼多多看待收货").count, 2)
        XCTAssertNil(LocalRepeatGuard.truncated("打开拼多多\n然后看待收货\n好的"))
    }

    func testToolResultKeepsItsCallAndPicture() {
        let jpeg = Data([0xFF, 0xD8, 0xFF])
        let messages: [PiSwiftAI.Message] = [
            .toolResult(ToolResultMessage(
                toolCallId: "7", toolName: "do",
                content: [.text(TextContent(text: "screen_changed: false")),
                          .image(ImageContent(data: jpeg.base64EncodedString(), mimeType: "image/jpeg"))],
                isError: true)),
        ]
        let local = LocalChatStream.localMessages(from: messages)
        XCTAssertEqual(local.first?.toolCallID, "7")
        XCTAssertEqual(local.first?.toolName, "do")
        XCTAssertEqual(local.first?.images, [jpeg])
        XCTAssertTrue(local.first?.text.hasPrefix("Tool error: ") ?? false)
    }

    // MARK: Chat availability

    func testChatAvailabilityResolve() {
        let local = LocalModel.downloaded("qwen3")
        XCTAssertEqual(ChatAvailability.resolve(local: local, localOnPhone: true, hasCloud: false), .localReady(local))
        XCTAssertEqual(ChatAvailability.resolve(local: local, localOnPhone: true, hasCloud: true), .localReady(local))
        XCTAssertEqual(ChatAvailability.resolve(local: local, localOnPhone: false, hasCloud: true), .localNotReady(local))
        XCTAssertEqual(ChatAvailability.resolve(local: nil, localOnPhone: false, hasCloud: true), .cloudReady)
        XCTAssertEqual(ChatAvailability.resolve(local: nil, localOnPhone: false, hasCloud: false), .unavailable)
        XCTAssertTrue(ChatAvailability.localReady(local).canReply)
        XCTAssertTrue(ChatAvailability.cloudReady.canReply)
        XCTAssertFalse(ChatAvailability.localNotReady(local).canReply)
        XCTAssertFalse(ChatAvailability.unavailable.canReply)
    }

    func testDictationNeedsAReplyingChat() throws {
        let isolated = try IsolatedTestStorage(prefix: "local-voice")
        defer { try? isolated.tearDown() }
        XCTAssertFalse(VoiceDirect.canDictate(in: isolated.storage))
        XCTAssertFalse(ChatAvailability.current(in: isolated.storage).canReply)
    }

    // MARK: Several downloaded models

    func testLegacyModelFolderMovesIntoItsOwnFolder() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("poki-models-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let choice = BacktapeModel.Choice(
            id: "fake", name: "Fake", repo: "fake/fake", revision: "0123456789abcdef",
            files: ["config.json", "model.safetensors"], sizes: [3, 5], vision: false, minMemory: 1)
        let legacy = BacktapeModel.legacyFolder(base: base, choice: choice)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 3).write(to: legacy.appendingPathComponent("config.json"))
        try Data(repeating: 2, count: 5).write(to: legacy.appendingPathComponent("model.safetensors"))
        FileManager.default.createFile(atPath: legacy.appendingPathComponent(".complete").path, contents: Data())

        BacktapeModel.migrateLegacyFolders(base: base, choices: [choice])
        let folder = BacktapeModel.folder(base: base, choice: choice)
        XCTAssertTrue(BacktapeModel.isComplete(folder: folder, choice: choice))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertEqual(BacktapeModel.presentBytes(folder: folder, choice: choice), 8)

        try FileManager.default.removeItem(at: folder.appendingPathComponent(".complete"))
        XCTAssertFalse(BacktapeModel.isComplete(folder: folder, choice: choice))
        // A part-downloaded file counts toward the bytes already here.
        try Data(repeating: 3, count: 4).write(to: folder.appendingPathComponent("model.safetensors.part"))
        try FileManager.default.removeItem(at: folder.appendingPathComponent("model.safetensors"))
        XCTAssertEqual(BacktapeModel.presentBytes(folder: folder, choice: choice), 7)
    }

    func testDecisionAndSensesKeepTheDownloadedModelID() {
        QuickFixes.setDownloaded("qwen35")
        XCTAssertEqual(QuickFixes.choice, .downloaded)
        XCTAssertEqual(QuickFixes.downloadedModelID, "qwen35")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "quickFixes.downloadedModel"), "qwen35")

        SensesLocalModel.set(.downloaded("qwen3"))
        XCTAssertEqual(UserDefaults.standard.string(forKey: "senses.model"), "downloaded.qwen3")
        SensesLocalModel.clearIfRemoved("qwen3")
        XCTAssertNil(UserDefaults.standard.string(forKey: "senses.model"))
    }

    func testSpokenWordsDropMarkdown() {
        XCTAssertEqual(Dictation.spokenWords("**拼多多**已打开，见[待收货](https://example.com)。"), "拼多多已打开，见待收货。")
        XCTAssertEqual(Dictation.spokenWords("# 标题\n- 第一项"), "标题\n第一项")
    }
}
