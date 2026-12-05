import Foundation

/// Muse 龙版's three brains. The owner picks who drives; the operation layer (look/do/skills,
/// approvals, handoff) is the same whichever brain is on.
///
/// - `longMainChat`: 龙 in the main chat drives this phone over the relay (Connect page, MCP
///   look/do). The in-app chat keeps its own model for talking; tasks the owner hands to 龙 in
///   the main chat arrive through the connector.
/// - `cloudFast` (default): the in-app brain calls a cloud model API directly and runs tools
///   in-process on this phone, so a step never leaves the phone except the model request itself.
///   Prefilled with the owner's free gateway; the key stays empty until the owner fills it in.
/// - `localFallback`: a downloaded on-phone model (MLX) answers and drives. Off by default:
///   it heats the phone and runs slower, so it is only a fallback when there is no network.
enum BrainMode: String, CaseIterable, Identifiable, Sendable {
    case longMainChat, cloudFast, localFallback
    var id: String { rawValue }

    var title: String {
        switch self {
        case .longMainChat: "龙（主聊天）"
        case .cloudFast: "云端快手（API）"
        case .localFallback: "本地兜底"
        }
    }

    var detail: String {
        switch self {
        case .longMainChat: "主聊天里的龙经中继操作这台设备，在 Connect 页管理连接。"
        case .cloudFast: "App 内大脑直连云端接口，截图与点按都在本机闭环，速度最快。"
        case .localFallback: "用下载到本机的模型操作，没网时兜底；会发热、较慢，默认关闭。"
        }
    }

    private static let key = "longban.brainMode"

    static var current: BrainMode {
        get { UserDefaults.standard.string(forKey: key).flatMap(BrainMode.init(rawValue:)) ?? .cloudFast }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    /// The prefilled free gateway the cloud brain talks to. The key is never bundled: the owner
    /// pastes it into the provider's settings (配置卡 in the delivery notes).
    static let gatewayProviderID = UUID(uuidString: "10A6B001-2026-1206-A000-000000000001")!
    static let gatewayAddress = "https://relay.hezhilong.ccwu.cc/v1"
    static let gatewayModel = "combo:poki-free"

    /// Seeds the gateway provider on first launch (live app only) and applies the default brain.
    @MainActor
    static func seedIfNeeded(storage: PokiStorage) {
        if CustomProviders.provider(gatewayProviderID, storage: storage) == nil {
            var provider = CustomProvider()
            provider.id = gatewayProviderID
            provider.name = "龙的免费网关"
            provider.endpoints = [CustomEndpoint(url: gatewayAddress, api: .chatCompletions)]
            provider.model = gatewayModel
            CustomProviders.upsert(provider, storage: storage)
        }
        if UserDefaults.standard.string(forKey: key) == nil {
            apply(.cloudFast, storage: storage)
        }
    }

    /// Points the chat (and with it the in-app driving loop) at the chosen brain.
    @MainActor
    static func apply(_ mode: BrainMode, storage: PokiStorage = .live) {
        current = mode
        switch mode {
        case .cloudFast, .longMainChat:
            LocalChatPick.set(nil)
            if CustomProviders.provider(gatewayProviderID, storage: storage) != nil {
                ModelKeys.choose(.custom, model: CustomProviders.choiceID(gatewayProviderID, gatewayModel), in: storage)
            }
        case .localFallback:
            if let local = LocalModels.available(for: .chat).first(where: { model in
                if case .downloaded = model { return model.onPhone }
                return false
            }) {
                LocalChatPick.set(local)
                ModelKeys.saved += 1
            } else {
                // Nothing downloaded yet: stay on the cloud brain until a local model is ready.
                apply(.cloudFast, storage: storage)
                current = .localFallback
            }
        }
    }
}
