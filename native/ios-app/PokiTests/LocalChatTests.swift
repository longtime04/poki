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
    }

    override func tearDown() {
        for provider in CustomProviders.all { CustomProviders.remove(provider.id) }
        UserDefaults.standard.removeObject(forKey: "chat.localModel")
        UserDefaults.standard.removeObject(forKey: "local.offered.chat")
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
        XCTAssertFalse(choice.fits(memory: 6_000_000_000))
        XCTAssertTrue(choice.fits(memory: 8_000_000_000))
        for text in BacktapeModel.choices where !text.vision {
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
        XCTAssertTrue(local[2].text.contains("A keyboard."))
        XCTAssertTrue(local[2].text.contains("look"))
        XCTAssertEqual(local[3].role, .tool)
        XCTAssertEqual(local[3].text, "Settings is open.")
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
}
