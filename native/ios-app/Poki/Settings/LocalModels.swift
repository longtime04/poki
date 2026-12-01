import PokiCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Settings › Models › Local: the provider that is always there. It holds the models on this iPhone,
/// Apple Intelligence where the iPhone has it and the models that can be downloaded, and what they
/// are used for. Downloaded models are kept side by side, each in its own folder. Nothing they are
/// asked leaves the phone.
struct LocalProviderDetail: View {
    @State private var version = ModelKeys.saved
    let model = BacktapeModel.shared

    var body: some View {
        Form {
            Section {
                LabeledContent("Type", value: ProviderRef.local.name)
                LabeledContent("Connection", value: AppLocalization.text("On This iPhone"))
            }

            if LocalModels.recommends {
                Section { LocalRecommendation() }
            }

            Section {
                NavigationLink { AppleIntelligenceDetail() } label: {
                    LocalModelRow(symbol: "apple.intelligence", name: LocalModel.apple.name, status: Self.appleStatus)
                }
                .accessibilityIdentifier("models.local.apple")
                // The models that can be downloaded, whether or not the iPhone has Apple Intelligence.
                // Listed on an iPhone that cannot run them too: its page says what they need.
                if BacktapeModel.offered {
                    ForEach(BacktapeModel.choices) { choice in
                        NavigationLink { DownloadedModelDetail(choice: choice) } label: {
                            LocalModelRow(symbol: "arrow.down.circle", name: choice.name, status: status(choice))
                        }
                        .accessibilityIdentifier("models.local.\(choice.id)")
                    }
                }
            } header: {
                Group {
                    Text("Models")
                }
                .settingsHeader()
            } footer: {
                Group {
                    if !BacktapeModel.supported {
                        Text("This iPhone does not have the memory to run a downloaded model.")
                    } else {
                        Text("Downloaded models are kept side by side. What a local model is asked never leaves the phone.")
                    }
                }
                .settingsFooter()
            }

            Section {
                ForEach(ProviderRef.local.uses) { use in
                    NavigationLink { ModelTickList(use: use, provider: .local) } label: {
                        LabeledContent {
                            Text(verbatim: ProviderUseValue.text(use, for: .local))
                        } label: { SettingsLabel(use.title, systemImage: use.symbol) }
                    }
                    .accessibilityIdentifier("models.local.use.\(use.rawValue)")
                }
            } header: {
                Group {
                    Text("Use This Provider For")
                }
                .settingsHeader()
            } footer: {
                Group {
                    Text("Local models can be used for Chat, for decisions and for Senses, which reads the screen and checks privacy on this iPhone.")
                }
                .settingsFooter()
            }
        }
        .background { Color.clear.accessibilityHidden(true).id(version) }
        .settingsPage()
        .navigationTitle(Text(verbatim: ProviderRef.local.name))
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(NotificationCenter.default.publisher(for: ModelKeys.changed)) { _ in version = ModelKeys.saved }
    }

    static var appleStatus: String {
        switch AppleIntelligence.status {
        case .available: AppLocalization.text("On This iPhone")
        case .turnedOff: AppLocalization.text("Turned Off")
        case .notReady: AppLocalization.text("Getting Ready")
        case .unsupported: AppLocalization.text("Not on This iPhone")
        }
    }

    /// Under a downloaded model's name: where its download stands.
    private func status(_ choice: BacktapeModel.Choice) -> String {
        switch model.state(for: choice) {
        case .ready: return AppLocalization.text("Downloaded")
        case .downloading:
            let part = model.progress(for: choice)?.fraction ?? 0
            return DownloadWords.percent(part)
        case .failed: return AppLocalization.text("Download Stopped")
        case .missing: return AppLocalization.text(model.kept(for: choice) > 0 ? "Download Stopped" : "Not Downloaded")
        }
    }
}

/// Local in the providers list: its tile, its name and what it is used for.
struct LocalProviderRow: View {
    var body: some View {
        HStack(spacing: 12) {
            SettingsIcon(symbol: "iphone", neutral: true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: ProviderRef.local.name)
                Text(verbatim: ProviderUseValue.summary(.local)).font(.allo(.footnote)).foregroundStyle(Color(.secondaryLabel))
            }
        }
    }
}

/// Where the iPhone has no Apple Intelligence: the recommendation to download a model for decisions,
/// and the download as it goes.
struct LocalRecommendation: View {
    let model = BacktapeModel.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(message).font(.allo(.subheadline))
            } icon: {
                Image(systemName: "apple.intelligence")
            }
            .labelStyle(SettingsLabelStyle())
            if case .downloading = model.state(for: LocalModels.recommended) {
                let progress = model.progress(for: LocalModels.recommended)
                ProgressView(value: progress?.fraction ?? 0) {
                    Text(verbatim: DownloadWords.line(progress)).font(.allo(.footnote)).monospacedDigit()
                }
                Button("Cancel Download") { model.cancel(LocalModels.recommended) }
            } else {
                Button {
                    LocalModels.downloadRecommended()
                } label: {
                    Text("Download \(LocalModels.recommended.name)")
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("models.local.recommended")
                Text(verbatim: ByteCountFormatter.string(fromByteCount: LocalModels.recommended.bytes, countStyle: .file))
                    .font(.allo(.footnote)).foregroundStyle(Color(.secondaryLabel))
            }
        }
        .padding(.vertical, 4)
    }

    private var message: LocalizedStringKey {
        switch AppleIntelligence.status {
        case .turnedOff:
            "Apple Intelligence is turned off on this iPhone. Turn it on in Settings, or download a model to make decisions and write Senses’ notes on the phone."
        case .notReady:
            "Apple Intelligence is still getting ready on this iPhone. Until then, a downloaded model can make decisions and write Senses’ notes on the phone."
        case .available, .unsupported:
            "This iPhone has no Apple Intelligence. Download a model to make decisions and write Senses’ notes on the phone. It is used for decisions once it is downloaded."
        }
    }
}

/// Local › a downloaded model: its download or import, and what it is used for once it is here.
/// Models are kept side by side: downloading this one leaves the others where they are.
struct DownloadedModelDetail: View {
    var choice: BacktapeModel.Choice
    let model = BacktapeModel.shared
    @State private var pickerPresented = false
    @State private var importing = false
    @State private var importProblem: String?
    @State private var version = ModelKeys.saved

    private var ready: Bool { model.isReady(choice) }
    private var downloading: Bool { if case .downloading = model.state(for: choice) { return true }; return false }

    var body: some View {
        Form {
            Section {
                LabeledContent("Type", value: choice.name)
                LabeledContent("Connection", value: AppLocalization.text("On This iPhone"))
                LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: choice.bytes, countStyle: .file))
                LabeledContent("Requires", value: AppLocalization.text(choice.minMemory >= 7_000_000_000
                    ? "iPhone with 8 GB of Memory" : "iPhone with 4 GB of Memory"))
                // A download that stopped: how much of it is already here.
                if stoppedPart {
                    LabeledContent("Downloaded So Far", value: ByteCountFormatter.string(fromByteCount: model.kept(for: choice), countStyle: .file))
                }
                if downloading {
                    let progress = model.progress(for: choice)
                    LabeledContent {
                        Text(verbatim: DownloadWords.percent(progress?.fraction ?? 0)).monospacedDigit()
                    } label: {
                        ProgressView(value: progress?.fraction ?? 0)
                    }
                    Text(verbatim: DownloadWords.line(progress))
                        .font(.allo(.footnote)).foregroundStyle(Color(.secondaryLabel)).monospacedDigit()
                    Button("Cancel Download") { model.cancel(choice) }
                } else if !ready {
                    Button(downloadTitle) { model.download(choice) }
                        .disabled(!choice.supportedHere || importing)
                        .accessibilityIdentifier("models.local.download")
                    Button {
                        importProblem = nil
                        pickerPresented = true
                    } label: {
                        if importing {
                            HStack { ProgressView(); Text("Importing…") }
                        } else {
                            Text("Import Model from Files")
                        }
                    }
                    .disabled(!choice.supportedHere || importing)
                    .accessibilityIdentifier("models.local.import")
                    Text("Import a zip that contains this model’s files, at the top level or in one folder. Poki checks every file’s size before using it.")
                        .font(.allo(.footnote)).foregroundStyle(Color(.secondaryLabel))
                }
            } footer: {
                Group {
                    Text(footer)
                }
                .settingsFooter()
            }

            if ready {
                Section {
                    useRow(.chat, title: "Use for Chat", picked: ModelPicks.current(.chat) == .local(.downloaded(choice.id)))
                    useRow(.decision, title: "Use for Decisions", picked: ModelPicks.current(.decision) == .local(.downloaded(choice.id)))
                    useRow(.senses, title: "Use for Senses", picked: ModelPicks.current(.senses) == .local(.downloaded(choice.id)))
                } header: {
                    Group {
                        Text("Use For")
                    }
                    .settingsHeader()
                }
                Section {
                    Button("Remove Model", role: .destructive) {
                        model.remove(choice)
                    }
                    .accessibilityIdentifier("models.local.remove")
                }
            }
        }
        .background { Color.clear.accessibilityHidden(true).id(version) }
        .settingsPage()
        .navigationTitle(Text(verbatim: choice.name))
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(NotificationCenter.default.publisher(for: ModelKeys.changed)) { _ in version = ModelKeys.saved }
        .fileImporter(isPresented: $pickerPresented, allowedContentTypes: [.zip]) { result in
            switch result {
            case .success(let url):
                importing = true
                Task {
                    do { try await model.importModel(choice, from: url) }
                    catch { importProblem = error.localizedDescription }
                    importing = false
                }
            case .failure(let error):
                importProblem = error.localizedDescription
            }
        }
        .alert("Could Not Import Model", isPresented: Binding(get: { importProblem != nil }, set: { if !$0 { importProblem = nil } })) {
            Button("OK", role: .cancel) { importProblem = nil }
        } message: {
            Text(verbatim: importProblem ?? "")
        }
    }

    /// One tap puts this model on a use; the tick shows the use it already has.
    private func useRow(_ use: ModelUse, title: LocalizedStringKey, picked: Bool) -> some View {
        Button {
            ModelPicks.pick(.local(.downloaded(choice.id)), for: use)
        } label: {
            HStack {
                Text(title).foregroundStyle(Color(.label))
                Spacer()
                if picked { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint) }
            }
            .contentShape(.rect)
        }
        .accessibilityAddTraits(picked ? .isSelected : [])
        .accessibilityIdentifier("models.local.use.\(use.rawValue)")
    }

    /// The model's download stopped partway (it failed, was cancelled, or the app was closed).
    private var stoppedPart: Bool {
        guard model.kept(for: choice) > 0 else { return false }
        switch model.state(for: choice) {
        case .failed, .missing: return true
        case .downloading, .ready: return false
        }
    }

    private var downloadTitle: LocalizedStringKey {
        if model.state(for: choice) == .failed { return "Try Again" }
        return stoppedPart ? "Resume Download" : "Download Model"
    }

    private var footer: LocalizedStringKey {
        if !choice.supportedHere { return "This iPhone does not have enough memory to run this model." }
        if model.state(for: choice) == .failed {
            switch model.stopped(for: choice) {
            case .connection: return "The download stopped because the connection was lost. The files already downloaded are kept. Try again, on Wi-Fi if you can."
            case .stalled: return "The download stopped because neither download source sent any data. The part already downloaded is kept. Try again, or import the model from Files."
            case .server: return "The download stopped because the server did not send the file. The files already downloaded are kept. Try again later."
            case .space: return "There is not enough free space on this iPhone for this model. Free up some space and try again."
            case .other, nil: return "The download did not finish. The files already downloaded are kept. Try again."
            }
        }
        if stoppedPart { return "The download was stopped before it finished. The files already downloaded are kept." }
        if ready { return "This model is on this iPhone and runs here. Choose it under Chat, Decisions or Senses on the Models page, or put it on a use above." }
        return "Models are kept side by side: downloading this one keeps the others. You can also import a model zip from Files."
    }
}

/// A download in words: one decimal of percent, how much is here, and how fast it is coming.
enum DownloadWords {
    static func percent(_ fraction: Double) -> String {
        String(format: "%.1f %%", locale: Locale(identifier: "en_US_POSIX"), fraction * 100)
    }

    static func line(_ progress: BacktapeModel.DownloadProgress?) -> String {
        guard let progress else { return AppLocalization.text(LocalizedStringResource("Connecting…")) }
        let phase: String
        switch progress.phase {
        case .connecting: phase = AppLocalization.text(LocalizedStringResource("Connecting…"))
        case .downloading: phase = AppLocalization.text(LocalizedStringResource("Downloading from \(progress.sourceName)"))
        case .switchingSource: phase = AppLocalization.text(LocalizedStringResource("Switching download source…"))
        case .checking: phase = AppLocalization.text(LocalizedStringResource("Checking files…"))
        case .paused: phase = AppLocalization.text(LocalizedStringResource("Paused"))
        }
        let size = ByteCountFormatter.string(fromByteCount: progress.downloadedBytes, countStyle: .file)
            + " / " + ByteCountFormatter.string(fromByteCount: progress.totalBytes, countStyle: .file)
        guard progress.bytesPerSecond > 0 else { return phase + " · " + size }
        let speed = ByteCountFormatter.string(fromByteCount: Int64(progress.bytesPerSecond), countStyle: .file) + "/s"
        return phase + " · " + size + " · " + speed
    }
}

/// A local model's row: its tile, its name and where it stands.
struct LocalModelRow: View {
    var symbol: String
    var name: String
    var status: String
    var body: some View {
        HStack(spacing: 12) {
            SettingsIcon(symbol: symbol, neutral: true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: name)
                Text(verbatim: status).font(.allo(.footnote)).foregroundStyle(Color(.secondaryLabel))
            }
        }
    }
}

/// Local › Apple Intelligence: Apple's own model, and whether this iPhone has it.
struct AppleIntelligenceDetail: View {
    var body: some View {
        Form {
            Section {
                LabeledContent("Type", value: LocalModel.apple.name)
                LabeledContent("Connection", value: AppLocalization.text("On This iPhone"))
                LabeledContent("Status", value: LocalProviderDetail.appleStatus)
            } footer: {
                Group {
                    switch AppleIntelligence.status {
                    case .available: Text("Choose it under Decisions or Senses on the Models page.")
                    case .turnedOff: Text("Turn on Apple Intelligence in the Settings app to use it here.")
                    case .notReady: Text("Apple Intelligence is downloading its model. It can be chosen once it is ready.")
                    case .unsupported: Text("This iPhone has no Apple Intelligence. A downloaded model can make decisions and write Senses’ notes instead.")
                    }
                }
                .settingsFooter()
            }
            if AppleIntelligence.status == .turnedOff {
                Section {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                }
            }
        }
        .settingsPage()
        .navigationTitle(Text(verbatim: LocalModel.apple.name))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// What a provider's rows say about a use: the model it runs on now when this provider has it, else
/// how many models are ticked.
enum ProviderUseValue {
    @MainActor static func text(_ use: ModelUse, for provider: ProviderRef) -> String {
        let pick = ModelPicks.current(use)
        if let item = ModelPicks.groups(use).first(where: { $0.id == provider.id })?.items.first(where: { $0.pick == pick }) {
            return item.name
        }
        let count = ModelPicks.groups(use).first { $0.id == provider.id }?.items.count ?? 0
        return count == 0 ? AppLocalization.text("Off") : AppLocalization.text(LocalizedStringResource("\(count) Models"))
    }

    /// "Chat, Decisions", "Not in use": the uses a provider runs now.
    @MainActor static func summary(_ provider: ProviderRef) -> String {
        let uses = ModelUse.allCases.filter { use in
            if use == .voice, provider == .account(.chatgpt) {
                return ModelAccounts.chatGPTVoiceStatus() == .active
            }
            let pick = ModelPicks.current(use)
            return ModelPicks.groups(use).first { $0.id == provider.id }?.items.contains { $0.pick == pick } ?? false
        }
        return uses.isEmpty ? AppLocalization.text(LocalizedStringResource("Not in use")) : uses.map(\.name).joined(separator: ", ")
    }
}
