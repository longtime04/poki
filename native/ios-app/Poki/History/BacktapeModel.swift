import CoreImage
import Foundation
import Observation
import UIKit
import ZIPFoundation
#if canImport(MLXLLM)
import MLXLLM
import MLXLMCommon
import Tokenizers
#endif
#if canImport(MLXVLM)
import MLXVLM
#endif

/// The models the owner downloads to this iPhone. Each model keeps its own folder, so several can
/// be downloaded side by side and each use (Chat, Decisions, Senses) can pick a different one. The
/// weights come from Hugging Face at one pinned revision (the mirror first, the official host as
/// the fallback), or from a zip the owner imports from Files. They run on the phone with MLX;
/// nothing a local model is given leaves the phone.
@MainActor
@Observable
final class BacktapeModel {
    static let shared = BacktapeModel()

    enum State: Equatable {
        case missing
        case downloading(Double)
        case ready
        case failed
    }

    /// Why a download stopped, for the model's page: each has its own words and the same way on.
    enum Stop: Equatable {
        /// The connection was lost or there was none.
        case connection
        /// Neither download source sent any bytes.
        case stalled
        /// The server did not send the file, or sent another one.
        case server
        /// The phone has no room for the files still to come.
        case space
        case other
    }

    /// A download in flight, in the words the model's page shows.
    struct DownloadProgress: Equatable {
        enum Phase: Equatable {
            case connecting
            case downloading
            case switchingSource
            case checking
            case paused
        }

        var fraction: Double
        var downloadedBytes: Int64
        var totalBytes: Int64
        var bytesPerSecond: Double
        var phase: Phase
        var sourceName: String
        var fileName: String
    }

    /// A model the owner can pick. Each is pinned to one revision so every phone gets the same files.
    struct Choice: Identifiable, Equatable {
        let id: String
        let name: String
        let repo: String
        let revision: String
        let files: [String]
        let sizes: [Int64]
        /// A vision-language model: loaded through MLXVLM, and it can be given pictures.
        let vision: Bool
        /// The least physical memory (bytes) an iPhone needs to run this model beside the app.
        let minMemory: UInt64
        var bytes: Int64 { sizes.reduce(0, +) }

        func fits(memory: UInt64) -> Bool { memory >= minMemory }
        var supportedHere: Bool { fits(memory: ProcessInfo.processInfo.physicalMemory) }
    }

    /// The two Qwen text models are Apache 2.0, 4-bit, from mlx-community on Hugging Face. The
    /// Qwen3-VL 4B is the abliterated Huihui weights converted to MLX 4-bit (EZCon on Hugging
    /// Face): it can also be given pictures, and it chats, so it needs an iPhone with 8 GB of
    /// memory. The text models run on a 4 GB iPhone with a smaller chat budget (see `chat`).
    static let choices: [Choice] = [
        Choice(
            id: "qwen3", name: "Qwen 3 1.7B", repo: "mlx-community/Qwen3-1.7B-4bit",
            revision: "3b1b1768f8f8cf8351c712464f906e86c2b8269e",
            files: ["config.json", "added_tokens.json", "special_tokens_map.json", "tokenizer_config.json",
                    "model.safetensors.index.json", "merges.txt", "vocab.json", "tokenizer.json", "model.safetensors"],
            sizes: [937, 707, 613, 9_706, 49_731, 1_671_853, 2_776_833, 11_422_654, 968_080_210],
            vision: false, minMemory: 3_500_000_000
        ),
        Choice(
            id: "qwen35", name: "Qwen 3.5 2B", repo: "mlx-community/Qwen3.5-2B-4bit",
            revision: "674aaa7240b91e8012fcad5d791b7dfe5ba90207",
            files: ["config.json", "tokenizer_config.json", "chat_template.jinja", "model.safetensors.index.json",
                    "vocab.json", "tokenizer.json", "model.safetensors"],
            sizes: [3_113, 1_139, 7_755, 81_722, 6_722_759, 19_989_343, 1_722_271_785],
            vision: false, minMemory: 3_500_000_000
        ),
        Choice(
            id: "qwen3vl4b", name: "Qwen3-VL 4B 破解版", repo: "EZCon/Huihui-Qwen3-VL-4B-Instruct-abliterated-4bit-mlx",
            revision: "37873a4d08c743a65c21d2071abe79497c00ec1d",
            files: ["config.json", "added_tokens.json", "chat_template.jinja", "generation_config.json",
                    "merges.txt", "model.safetensors", "model.safetensors.index.json", "preprocessor_config.json",
                    "processor_config.json", "special_tokens_map.json", "tokenizer.json", "tokenizer_config.json",
                    "video_preprocessor_config.json", "vocab.json"],
            sizes: [2_457, 707, 5_292, 213, 1_671_853, 3_093_767_521, 99_972, 782, 989, 613,
                    11_422_650, 418, 817, 2_776_833],
            vision: true, minMemory: 7_000_000_000
        ),
    ]

    /// The model the settings page shows first. Picking another one keeps every downloaded model:
    /// each lives in its own folder and is removed only on its own page.
    var choice: Choice {
        didSet {
            guard choice != oldValue else { return }
            UserDefaults.standard.set(choice.id, forKey: "history.summaryModel")
        }
    }

    /// Built with MLX, on a real iPhone, and at least one model fits this iPhone's memory.
    nonisolated static var supported: Bool {
        #if canImport(MLXLLM) && !targetEnvironment(simulator)
        return choices.contains { $0.supportedHere }
        #else
        return false
        #endif
    }

    /// Built with MLX and on a real iPhone: the models are listed, and one this iPhone cannot run
    /// says why on its page.
    nonisolated static var offered: Bool {
        #if canImport(MLXLLM) && !targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }

    private var states: [String: State] = [:]
    private var stoppedByChoice: [String: Stop] = [:]
    private var keptByChoice: [String: Int64] = [:]
    private var progressByChoice: [String: DownloadProgress] = [:]
    private var jobs: [String: Task<Void, Never>] = [:]
    private var downloadTokens: [String: Int] = [:]
    private var progressSamples: [String: (at: Date, bytes: Int64, speed: Double)] = [:]
    /// The run queued last: every run waits for the one before it, so the phone holds one run.
    private var gate: Task<Void, Never>?
    /// Counts removals per model. An answer asked under an earlier count is stale and is dropped.
    private var epochs: [String: Int] = [:]
    #if canImport(MLXLLM)
    /// The loaded weights and the model they are of: never used for another model.
    private var loaded: (id: String, revision: String, container: ModelContainer)?
    #endif

    private init() {
        let keptID = UserDefaults.standard.string(forKey: "history.summaryModel")
        choice = Self.choices.first { $0.id == keptID } ?? Self.choices[0]
        Self.migrateLegacyFolders(base: Self.base, choices: Self.choices)
        for choice in Self.choices {
            let folder = Self.folder(base: Self.base, choice: choice)
            let complete = Self.isComplete(folder: folder, choice: choice)
            states[choice.id] = complete ? .ready : .missing
            keptByChoice[choice.id] = complete ? choice.bytes : Self.presentBytes(folder: folder, choice: choice)
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.release() }
        }
    }

    // MARK: Per-model state

    func state(for choice: Choice) -> State { states[choice.id] ?? .missing }
    func stopped(for choice: Choice) -> Stop? { stoppedByChoice[choice.id] }
    func kept(for choice: Choice) -> Int64 { keptByChoice[choice.id] ?? 0 }
    func progress(for choice: Choice) -> DownloadProgress? { progressByChoice[choice.id] }

    func isReady(_ choice: Choice) -> Bool { choice.supportedHere && state(for: choice) == .ready }
    func isReady(id: String) -> Bool { Self.choices.first { $0.id == id }.map { isReady($0) } ?? false }

    /// Callers pass either the choice id or the model id ("downloaded.<choice>").
    func pickedChoice(for modelID: String) -> Choice {
        let id = modelID.hasPrefix("downloaded.") ? String(modelID.dropFirst("downloaded.".count)) : modelID
        return Self.choices.first { $0.id == id } ?? choice
    }
    var readyChoices: [Choice] { Self.choices.filter { isReady($0) } }

    /// The picked model's state, for the pages that follow the pick.
    var state: State { state(for: choice) }
    var stopped: Stop? { stopped(for: choice) }
    var kept: Int64 { kept(for: choice) }
    var ready: Bool { isReady(choice) }

    private func epoch(for id: String) -> Int { epochs[id] ?? 0 }

    // MARK: Folders

    private static var base: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Poki/BacktapeModel", isDirectory: true)
    }

    nonisolated static func folder(base: URL, choice: Choice) -> URL {
        base.appendingPathComponent(choice.id, isDirectory: true)
            .appendingPathComponent(String(choice.revision.prefix(12)), isDirectory: true)
    }

    nonisolated static func legacyFolder(base: URL, choice: Choice) -> URL {
        base.appendingPathComponent(String(choice.revision.prefix(12)), isDirectory: true)
    }

    private func folder(for choice: Choice) -> URL { Self.folder(base: Self.base, choice: choice) }
    private var folder: URL { folder(for: choice) }

    /// Earlier builds kept one model in `BacktapeModel/<revision>`. Move each such folder into
    /// its model's own folder so a downloaded model survives the update.
    nonisolated static func migrateLegacyFolders(base: URL, choices: [Choice]) {
        let manager = FileManager.default
        for choice in choices {
            let legacy = legacyFolder(base: base, choice: choice)
            let folder = folder(base: base, choice: choice)
            guard manager.fileExists(atPath: legacy.path), !isComplete(folder: folder, choice: choice) else { continue }
            try? manager.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? manager.removeItem(at: folder)
            if (try? manager.moveItem(at: legacy, to: folder)) == nil {
                try? manager.copyItem(at: legacy, to: folder)
                try? manager.removeItem(at: legacy)
            }
        }
    }

    nonisolated static func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    /// Every file whole and the completion mark present.
    nonisolated static func isComplete(folder: URL, choice: Choice) -> Bool {
        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent(".complete").path) else { return false }
        return zip(choice.files, choice.sizes).allSatisfy { fileSize(folder.appendingPathComponent($0)) == $1 }
    }

    /// Bytes already on the phone for this model: whole files, plus a part-downloaded file's
    /// `.part` bytes (capped at that file's size).
    nonisolated static func presentBytes(folder: URL, choice: Choice, excluding excluded: String? = nil) -> Int64 {
        var sum: Int64 = 0
        for (name, bytes) in zip(choice.files, choice.sizes) where name != excluded {
            if fileSize(folder.appendingPathComponent(name)) == bytes {
                sum += bytes
            } else if let part = fileSize(folder.appendingPathComponent(name + ".part")) {
                sum += min(part, bytes)
            }
        }
        return sum
    }

    // MARK: Download

    /// One download source. The mirror is tried first (it answers where the official host is
    /// slow); a source that sends no bytes for 15 seconds gives way to the next.
    private struct Source {
        var name: String
        var host: String
        func url(_ choice: Choice, _ file: String) -> URL {
            URL(string: "https://\(host)/\(choice.repo)/resolve/\(choice.revision)/\(file)")!
        }
    }

    private static let sources = [Source(name: "hf-mirror.com", host: "hf-mirror.com"),
                                  Source(name: "huggingface.co", host: "huggingface.co")]

    /// Starts the picked model's download, or goes on with one that stopped.
    func download() { download(choice) }

    /// Starts `picked`'s download, or goes on with one that stopped: whole files and the part of
    /// the file in flight are kept, so a stopped download resumes instead of starting over.
    func download(_ picked: Choice) {
        guard Self.offered, picked.supportedHere, jobs[picked.id] == nil, !isReady(picked) else { return }
        let folder = folder(for: picked)
        stoppedByChoice[picked.id] = nil
        // No room for what is still to come: said at once, before anything is fetched.
        let present = Self.presentBytes(folder: folder, choice: picked)
        let needed = picked.bytes - present + 200_000_000
        if let free = Self.freeBytes, free < needed {
            keptByChoice[picked.id] = present
            stoppedByChoice[picked.id] = .space
            states[picked.id] = .failed
            return
        }
        let token = (downloadTokens[picked.id] ?? 0) + 1
        downloadTokens[picked.id] = token
        setProgress(picked, phase: .connecting, source: Self.sources[0].name, fileName: "", downloaded: present)
        jobs[picked.id] = Task { [weak self] in
            guard let self else { return }
            var stop: Stop?
            var cancelled = false
            do {
                try await self.fetch(picked, token: token)
            } catch {
                cancelled = Task.isCancelled || error is CancellationError
                stop = Self.stop(for: error)
                if !cancelled {
                    AppLog.shared.add("history", "summary model download failed: \(error.localizedDescription)")
                }
            }
            guard self.downloadTokens[picked.id] == token else { return }
            self.jobs[picked.id] = nil
            let present = Self.presentBytes(folder: folder, choice: picked)
            self.keptByChoice[picked.id] = stop == nil ? picked.bytes : present
            if stop == nil {
                self.progressByChoice[picked.id] = nil
                self.states[picked.id] = .ready
                LocalModels.downloadFinished(picked)
            } else if cancelled {
                // Stopped by the owner: not a failure, and the bytes so far wait for Resume.
                self.setProgress(picked, phase: .paused, source: "", fileName: "", downloaded: present)
                self.states[picked.id] = .missing
            } else {
                self.progressByChoice[picked.id] = nil
                self.stoppedByChoice[picked.id] = stop
                self.states[picked.id] = .failed
            }
        }
    }

    private static var freeBytes: Int64? {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        return (try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }

    private static func stop(for error: Error) -> Stop {
        if error is DownloadStalledError { return .stalled }
        let cocoa = error as NSError
        if cocoa.domain == NSCocoaErrorDomain, cocoa.code == NSFileWriteOutOfSpaceError { return .space }
        if cocoa.domain == NSPOSIXErrorDomain, cocoa.code == Int(ENOSPC) { return .space }
        guard let url = error as? URLError else { return .other }
        switch url.code {
        case .badServerResponse, .cannotParseResponse, .fileDoesNotExist, .resourceUnavailable: return .server
        case .cannotWriteToFile, .cannotCreateFile, .cannotMoveFile: return .other
        default: return .connection
        }
    }

    func cancel() { cancel(choice) }

    func cancel(_ choice: Choice) {
        downloadTokens[choice.id] = (downloadTokens[choice.id] ?? 0) + 1
        jobs[choice.id]?.cancel()
        jobs[choice.id] = nil
    }

    /// Removes this model only: its files, and any use that pointed at it.
    func remove() { remove(choice) }

    func remove(_ picked: Choice) {
        cancel(picked)
        epochs[picked.id] = epoch(for: picked.id) + 1
        #if canImport(MLXLLM)
        if loaded?.id == picked.id { release() }
        #endif
        try? FileManager.default.removeItem(at: folder(for: picked))
        states[picked.id] = .missing
        stoppedByChoice[picked.id] = nil
        keptByChoice[picked.id] = 0
        progressByChoice[picked.id] = nil
        if LocalChatPick.stored == .downloaded(picked.id) { LocalChatPick.set(nil) }
        if QuickFixes.downloadedModelID == picked.id {
            QuickFixes.downloadedModelID = nil
            if QuickFixes.choice == .downloaded { QuickFixes.choice = .none }
        }
        SensesLocalModel.clearIfRemoved(picked.id)
        ModelKeys.saved += 1
    }

    private func setProgress(_ picked: Choice, phase: DownloadProgress.Phase, source: String, fileName: String, downloaded: Int64) {
        let now = Date()
        var speed = progressSamples[picked.id]?.speed ?? 0
        if let sample = progressSamples[picked.id], downloaded > sample.bytes {
            let elapsed = now.timeIntervalSince(sample.at)
            if elapsed >= 0.4 {
                let instant = Double(downloaded - sample.bytes) / elapsed
                speed = speed == 0 ? instant : speed * 0.6 + instant * 0.4
                progressSamples[picked.id] = (now, downloaded, speed)
            }
        } else {
            progressSamples[picked.id] = (now, downloaded, speed)
        }
        let fraction = min(0.999, Double(downloaded) / Double(max(1, picked.bytes)))
        progressByChoice[picked.id] = DownloadProgress(
            fraction: fraction, downloadedBytes: downloaded, totalBytes: picked.bytes,
            bytesPerSecond: speed, phase: phase, sourceName: source, fileName: fileName)
        if phase != .paused { states[picked.id] = .downloading(fraction) }
    }

    private func reportProgress(_ picked: Choice, presentBefore: Int64, current: Int64, source: String, fileName: String, token: Int) {
        guard downloadTokens[picked.id] == token, case .downloading = state(for: picked) else { return }
        setProgress(picked, phase: .downloading, source: source, fileName: fileName, downloaded: presentBefore + current)
    }

    /// Fetches every file that is not whole yet, then marks the folder complete.
    private func fetch(_ picked: Choice, token: Int) async throws {
        let manager = FileManager.default
        let folder = folder(for: picked)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var base = Self.base
        try? base.setResourceValues(values)

        for (name, bytes) in zip(picked.files, picked.sizes) {
            try Task.checkCancellation()
            guard downloadTokens[picked.id] == token else { throw CancellationError() }
            if Self.fileSize(folder.appendingPathComponent(name)) == bytes { continue }
            try await downloadFile(picked, name: name, bytes: bytes, folder: folder, token: token)
            setProgress(picked, phase: .downloading, source: "", fileName: name,
                        downloaded: Self.presentBytes(folder: folder, choice: picked))
        }
        setProgress(picked, phase: .checking, source: "", fileName: "",
                    downloaded: Self.presentBytes(folder: folder, choice: picked))
        guard zip(picked.files, picked.sizes).allSatisfy({ Self.fileSize(folder.appendingPathComponent($0)) == $1 }) else {
            throw URLError(.cannotParseResponse)
        }
        manager.createFile(atPath: folder.appendingPathComponent(".complete").path, contents: Data())
    }

    /// One file, resumable: bytes land in `<name>.part` and a retry asks for the rest with a
    /// Range request. A source that sends nothing for 15 seconds is cancelled and the next
    /// source resumes from the same byte.
    private func downloadFile(_ picked: Choice, name: String, bytes: Int64, folder: URL, token: Int) async throws {
        let manager = FileManager.default
        let target = folder.appendingPathComponent(name)
        let part = folder.appendingPathComponent(name + ".part")
        // A part file left at the target by an older build becomes the resume point.
        if let size = Self.fileSize(target), size != bytes {
            if size < bytes, (Self.fileSize(part) ?? 0) < size {
                try? manager.removeItem(at: part)
                try? manager.moveItem(at: target, to: part)
            } else {
                try? manager.removeItem(at: target)
            }
        }
        if let partSize = Self.fileSize(part), partSize > bytes { try? manager.removeItem(at: part) }
        if Self.fileSize(part) == bytes {
            try? manager.removeItem(at: target)
            try manager.moveItem(at: part, to: target)
            return
        }

        let presentBefore = Self.presentBytes(folder: folder, choice: picked, excluding: name)
        var lastError: Error = DownloadStalledError()
        for (index, source) in Self.sources.enumerated() {
            try Task.checkCancellation()
            guard downloadTokens[picked.id] == token else { throw CancellationError() }
            let offset = Self.fileSize(part) ?? 0
            if offset == bytes { break }
            setProgress(picked, phase: index == 0 ? .connecting : .switchingSource,
                        source: source.name, fileName: name, downloaded: presentBefore + offset)
            var request = URLRequest(url: source.url(picked, name), timeoutInterval: 30)
            if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
            let watch = BacktapeDownloadWatch(partURL: part, offset: offset, expected: bytes) { [weak self] partSize in
                Task { @MainActor in
                    self?.reportProgress(picked, presentBefore: presentBefore, current: partSize,
                                         source: source.name, fileName: name, token: token)
                }
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = 3600
            configuration.waitsForConnectivity = false
            let session = URLSession(configuration: configuration, delegate: watch, delegateQueue: nil)
            let run = Task { try await watch.start(session: session, request: request) }
            let watchdog = Task {
                while true {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    if Date().timeIntervalSince(watch.lastProgress) > 15 {
                        watch.cancel(stalled: true)
                        return
                    }
                }
            }
            do {
                try await withTaskCancellationHandler {
                    try await run.value
                } onCancel: {
                    watch.cancel(stalled: false)
                    run.cancel()
                }
                watchdog.cancel()
                session.finishTasksAndInvalidate()
                if Self.fileSize(part) == bytes { break }
                lastError = URLError(.networkConnectionLost)
            } catch {
                watchdog.cancel()
                session.finishTasksAndInvalidate()
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                lastError = watch.stalled ? DownloadStalledError() : error
                if let partSize = Self.fileSize(part), partSize > bytes { try? manager.removeItem(at: part) }
            }
        }
        guard Self.fileSize(part) == bytes else { throw lastError }
        try? manager.removeItem(at: target)
        try manager.moveItem(at: part, to: target)
    }

    // MARK: Import

    /// Imports a model zip from Files: the zip holds this model's files at the top level or in
    /// one folder. Every file's size is checked against the pinned sizes before the model is
    /// marked ready, and a failed import leaves any model already here untouched.
    func importModel(_ picked: Choice, from zipURL: URL) async throws {
        guard picked.supportedHere else { throw ModelImportError.unsupportedMemory }
        cancel(picked)
        epochs[picked.id] = epoch(for: picked.id) + 1
        #if canImport(MLXLLM)
        if loaded?.id == picked.id { release() }
        #endif
        let folder = folder(for: picked)
        let temporary = Self.base.appendingPathComponent("\(picked.id).importing-\(UUID().uuidString)", isDirectory: true)
        let scoped = zipURL.startAccessingSecurityScopedResource()
        defer { if scoped { zipURL.stopAccessingSecurityScopedResource() } }
        do {
            try await Task.detached(priority: .utility) {
                try Self.extractModelZip(choice: picked, from: zipURL, to: temporary)
            }.value
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        FileManager.default.createFile(atPath: temporary.appendingPathComponent(".complete").path, contents: Data())
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: temporary, to: folder)
        states[picked.id] = .ready
        stoppedByChoice[picked.id] = nil
        keptByChoice[picked.id] = picked.bytes
        progressByChoice[picked.id] = nil
        LocalModels.downloadFinished(picked)
    }

    nonisolated static func extractModelZip(choice: Choice, from zipURL: URL, to folder: URL) throws {
        let manager = FileManager.default
        let archive: Archive
        do {
            archive = try Archive(url: zipURL, accessMode: .read)
        } catch {
            throw ModelImportError.unreadable
        }
        let expected = Dictionary(uniqueKeysWithValues: zip(choice.files, choice.sizes))
        var found: [String: Entry] = [:]
        for entry in archive where entry.type == .file {
            let parts = entry.path.split(separator: "/").map(String.init)
            guard parts.count == 1 || parts.count == 2, let name = parts.last,
                  expected[name] != nil, !entry.path.contains("__MACOSX") else { continue }
            if let existing = found[name], existing.path.split(separator: "/").count <= parts.count { continue }
            found[name] = entry
        }
        let missing = choice.files.filter { found[$0] == nil }
        guard missing.isEmpty else { throw ModelImportError.missingFiles(missing) }
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in choice.files {
            guard let entry = found[name] else { continue }
            do {
                _ = try archive.extract(entry, to: folder.appendingPathComponent(name))
            } catch {
                throw ModelImportError.unreadable
            }
        }
        let wrong = choice.files.filter { fileSize(folder.appendingPathComponent($0)) != expected[$0] }
        guard wrong.isEmpty else { throw ModelImportError.wrongSizes(wrong) }
    }

    // MARK: Writing

    /// Frees the weights. They load again with the next answer.
    func release() {
        #if canImport(MLXLLM)
        loaded = nil
        #endif
    }

    /// One answer at a time: the phone has room for one run of a model. The answer belongs to
    /// the model asked for; removing that model drops it. When the caller stops waiting (a
    /// decision's deadline cancels its task), the run stops too.
    func respond(to text: String, instructions: String, modelID: String? = nil,
                 maxTokens: Int = 240, temperature: Float = 0.3) async -> String? {
        let picked = pickedChoice(for: modelID ?? choice.id)
        let asked = epoch(for: picked.id)
        var result: String?
        let task = enqueue { [weak self] in
            guard let self, self.epoch(for: picked.id) == asked, !Task.isCancelled else { return }
            result = await self.run(text, instructions: instructions, choice: picked, maxTokens: maxTokens, temperature: temperature)
            if self.epoch(for: picked.id) != asked { result = nil }
        }
        return await withTaskCancellationHandler {
            await task.value
            return result
        } onCancel: { task.cancel() }
    }

    /// Runs `work` after every run queued before it, so a model never runs twice at once.
    private func enqueue(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = gate
        let task = Task { @MainActor in
            _ = await previous?.value
            await work()
        }
        gate = task
        return task
    }

    #if canImport(MLXLLM)
    /// The loaded weights for `picked`, loading them when they are not here. A vision model loads
    /// through MLXVLM; the text models through MLXLLM. Only one model's weights are held: asking
    /// for another releases the first (its files stay).
    private func container(for picked: Choice) async throws -> ModelContainer? {
        guard isReady(picked) else { return nil }
        let asked = epoch(for: picked.id)
        if let loaded, loaded.id == picked.id, loaded.revision == picked.revision { return loaded.container }
        loaded = nil
        let model: ModelContainer
        if picked.vision {
            #if canImport(MLXVLM)
            model = try await VLMModelFactory.shared.loadContainer(from: folder(for: picked), using: BacktapeTokenizerLoader())
            #else
            return nil
            #endif
        } else {
            model = try await LLMModelFactory.shared.loadContainer(from: folder(for: picked), using: BacktapeTokenizerLoader())
        }
        // Removed while it loaded: these weights are no longer wanted.
        guard epoch(for: picked.id) == asked, isReady(picked) else { return nil }
        loaded = (picked.id, picked.revision, model)
        return model
    }
    #endif

    private func run(_ text: String, instructions: String, choice picked: Choice, maxTokens: Int, temperature: Float) async -> String? {
        #if canImport(MLXLLM)
        do {
            guard let model = try await container(for: picked) else { return nil }
            let generation = Task.detached(priority: .utility) { () throws -> String in
                let session = ChatSession(
                    model,
                    instructions: instructions,
                    generateParameters: GenerateParameters(maxTokens: maxTokens, temperature: temperature),
                    additionalContext: ["enable_thinking": false]
                )
                var words = ""
                for try await item in session.streamDetails(to: text) {
                    try Task.checkCancellation()
                    if case .chunk(let piece) = item { words += piece }
                }
                try Task.checkCancellation()
                return words
            }
            let answer = try await withTaskCancellationHandler { try await generation.value } onCancel: { generation.cancel() }
            // Qwen3 can still open with its thinking block.
            if let end = answer.range(of: "</think>") { return String(answer[end.upperBound...]) }
            return answer
        } catch is CancellationError {
            return nil
        } catch {
            AppLog.shared.add("history", "summary model failed: \(error.localizedDescription)")
            return nil
        }
        #else
        return nil
        #endif
    }

    /// A streamed chat answer on this phone: the conversation so far (the system words first,
    /// then the turns, the latest message last) is replayed to the model and its answer comes
    /// back as text and tool-call events. The tools are declared to the model, so a call it makes
    /// arrives structured; Poki's loop executes it and hands the result back on the next turn.
    /// Pictures ride with the message that carried them when the model can see. Older turns are
    /// dropped past a fixed budget so a long chat stays within what the phone can hold.
    func streamChat(modelID: String, messages: [LocalChatMessage], tools: [LocalToolDefinition] = [],
                    maxTokens: Int = 1024, temperature: Float = 0.7) -> AsyncThrowingStream<LocalChatEvent, Error> {
        let picked = pickedChoice(for: modelID)
        let asked = epoch(for: picked.id)
        return AsyncThrowingStream { continuation in
            let task = enqueue { [weak self] in
                guard let self, self.epoch(for: picked.id) == asked else { continuation.finish(); return }
                do {
                    try await self.chat(choice: picked, messages: messages, tools: tools,
                                        maxTokens: maxTokens, temperature: temperature) { event in
                        if case .terminated = continuation.yield(event) { throw CancellationError() }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    AppLog.shared.add("chat", "local chat failed: \(error.localizedDescription)")
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func chat(choice picked: Choice, messages: [LocalChatMessage], tools: [LocalToolDefinition],
                      maxTokens: Int, temperature: Float,
                      yield: @escaping @Sendable (LocalChatEvent) throws -> Void) async throws {
        #if canImport(MLXLLM)
        guard let model = try await container(for: picked) else { throw LocalChatError.notReady }
        let vision = picked.vision
        // A 4 GB iPhone holds the text models with less room to spare: a smaller history and a
        // shorter answer keep the KV cache beside the weights.
        let roomy = ProcessInfo.processInfo.physicalMemory >= 5_500_000_000
        let budget = roomy ? 9_000 : 4_500
        let tokenCap = roomy ? maxTokens : min(maxTokens, 512)
        let specs = tools.map { Self.toolSpec($0) }
        let generation = Task.detached(priority: .utility) {
            let system = messages.filter { $0.role == .system }.map(\.text).joined(separator: "\n\n")
            var turns = messages.filter { $0.role != .system }
            guard let last = turns.last else { throw LocalChatError.notReady }
            turns.removeLast()
            let session = ChatSession(
                model,
                instructions: system.isEmpty ? nil : system,
                history: Self.trimmed(turns, budget: budget).map { Self.chatMessage($0, vision: vision) },
                generateParameters: GenerateParameters(maxTokens: tokenCap, temperature: temperature),
                additionalContext: ["enable_thinking": false],
                tools: specs.isEmpty ? nil : specs
            )
            for try await item in session.streamDetails(to: [Self.chatMessage(last, vision: vision)]) {
                try Task.checkCancellation()
                switch item {
                case .chunk(let piece):
                    try yield(.text(piece))
                case .toolCall(let call):
                    try yield(.toolCall(LocalToolCall(
                        id: call.id ?? UUID().uuidString,
                        name: call.function.name,
                        argumentsJSON: Self.argumentsJSON(call.function.arguments))))
                case .rejectedToolCall:
                    try yield(.rejectedToolCall)
                case .info(let info):
                    let reason: LocalStopReason = switch info.stopReason {
                    case .stop: .stop
                    case .length: .length
                    case .cancelled: .cancelled
                    }
                    try yield(.finished(stopReason: reason, promptTokens: info.totalPromptTokenCount,
                                        outputTokens: info.generationTokenCount))
                }
            }
            try Task.checkCancellation()
        }
        try await withTaskCancellationHandler { try await generation.value } onCancel: { generation.cancel() }
        #else
        throw LocalChatError.notReady
        #endif
    }

    /// The newest turns that fit the chat budget, oldest first. The budget counts characters
    /// (a picture counts as a thousand), which keeps the replayed history near four thousand
    /// tokens on a phone that also holds the weights.
    nonisolated static func trimmed(_ messages: [LocalChatMessage], budget: Int = 9_000) -> [LocalChatMessage] {
        var room = budget
        var kept: [LocalChatMessage] = []
        for message in messages.reversed() {
            room -= message.text.count + message.images.count * 1_000
            if room < 0, kept.count >= 2 { break }
            kept.append(message)
        }
        return kept.reversed()
    }

    #if canImport(MLXLLM)
    private nonisolated static func chatMessage(_ message: LocalChatMessage, vision: Bool) -> Chat.Message {
        let images: [UserInput.Image] = vision
            ? message.images.compactMap { CIImage(data: $0).map { UserInput.Image.ciImage($0) } }
            : []
        switch message.role {
        case .system: return .system(message.text)
        case .user: return .user(message.text, images: images)
        case .assistant:
            let calls = message.toolCalls.map { call in
                MLXLMCommon.ToolCall(
                    function: MLXLMCommon.ToolCall.Function(
                        name: call.name,
                        arguments: (try? JSONDecoder().decode([String: JSONValue].self, from: Data(call.argumentsJSON.utf8))) ?? [:]),
                    id: call.id)
            }
            return .assistant(message.text, images: images, toolCalls: calls.isEmpty ? nil : calls)
        case .tool:
            var result = Chat.Message.tool(message.text, id: message.toolCallID, name: message.toolName)
            result.images = images
            return result
        }
    }

    private nonisolated static func argumentsJSON(_ arguments: [String: JSONValue]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(arguments)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    private nonisolated static func toolSpec(_ tool: LocalToolDefinition) -> MLXLMCommon.ToolSpec {
        let parameters = (try? JSONDecoder().decode(JSONValue.self, from: Data(tool.parametersJSON.utf8))) ?? .object([:])
        return [
            "type": "function",
            "function": [
                "name": tool.name,
                "description": tool.description,
                "parameters": sendable(parameters),
            ] as [String: any Sendable],
        ] as MLXLMCommon.ToolSpec
    }

    private nonisolated static func sendable(_ value: JSONValue) -> any Sendable {
        switch value {
        case .null: return NSNull()
        case .bool(let value): return value
        case .int(let value): return value
        case .double(let value): return value
        case .string(let value): return value
        case .array(let value): return value.map { sendable($0) } as [any Sendable]
        case .object(let value): return value.mapValues { sendable($0) } as [String: any Sendable]
        }
    }
    #endif
}

/// One message of a chat with the local model, in the words the chat already holds: no MLX types,
/// so the chat side can build these without importing the engine.
struct LocalChatMessage: Sendable, Equatable {
    enum Role: Sendable { case system, user, assistant, tool }
    var role: Role
    var text: String
    /// The pictures that came with the message, as JPEG data. A text model never sees them.
    var images: [Data] = []
    /// The calls an assistant message made, kept structured so the next turn can answer them.
    var toolCalls: [LocalChatToolCall] = []
    /// For a tool result: the call it answers.
    var toolCallID: String? = nil
    var toolName: String? = nil
}

/// A tool call in a local chat message, as JSON text.
struct LocalChatToolCall: Sendable, Equatable {
    var id: String
    var name: String
    var argumentsJSON: String
}

/// A tool the local model may call, as JSON text.
struct LocalToolDefinition: Sendable {
    var name: String
    var description: String
    var parametersJSON: String
}

/// A tool call the local model made, as JSON text.
struct LocalToolCall: Sendable, Equatable {
    var id: String
    var name: String
    var argumentsJSON: String
}

enum LocalStopReason: Sendable {
    case stop, length, cancelled
}

/// What a local chat generation yields: words, a structured call, a call the engine refused, or
/// the end of the generation with its token counts.
enum LocalChatEvent: Sendable {
    case text(String)
    case toolCall(LocalToolCall)
    case rejectedToolCall
    case finished(stopReason: LocalStopReason, promptTokens: Int, outputTokens: Int)
}

/// Why a local chat answer could not start.
enum LocalChatError: Error {
    /// The picked model is not downloaded, or this iPhone cannot run it.
    case notReady
}

/// A download source sent no bytes in time.
struct DownloadStalledError: Error {}

/// Why a model zip could not be imported.
enum ModelImportError: LocalizedError {
    case unsupportedMemory
    case unreadable
    case missingFiles([String])
    case wrongSizes([String])

    var errorDescription: String? {
        switch self {
        case .unsupportedMemory:
            AppLocalization.text(LocalizedStringResource("This iPhone does not have enough memory to run this model."))
        case .unreadable:
            AppLocalization.text(LocalizedStringResource("Poki could not read that zip file."))
        case .missingFiles(let names):
            AppLocalization.text(LocalizedStringResource("The zip is missing model files: \(names.prefix(5).joined(separator: ", "))."))
        case .wrongSizes(let names):
            AppLocalization.text(LocalizedStringResource("These model files have the wrong size: \(names.prefix(5).joined(separator: ", "))."))
        }
    }
}

/// Streams one file into its `.part`, reporting the part's size as bytes arrive. The watchdog in
/// `BacktapeModel` reads `lastProgress` and cancels a source that goes quiet.
final class BacktapeDownloadWatch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let partURL: URL
    private let expected: Int64
    private let onProgress: @Sendable (Int64) -> Void
    private var offset: Int64
    private var received: Int64 = 0
    private var handle: FileHandle?
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<Void, Error>?
    private var finished = false
    private var satisfied = false
    private var cancelRequested = false
    private var lastReport = Date.distantPast
    private(set) var stalled = false
    private(set) var lastProgress = Date()

    init(partURL: URL, offset: Int64, expected: Int64, onProgress: @escaping @Sendable (Int64) -> Void) {
        self.partURL = partURL
        self.offset = offset
        self.expected = expected
        self.onProgress = onProgress
        super.init()
    }

    func start(session: URLSession, request: URLRequest) async throws {
        if !FileManager.default.fileExists(atPath: partURL.path) {
            FileManager.default.createFile(atPath: partURL.path, contents: nil)
        }
        handle = try FileHandle(forWritingTo: partURL)
        try handle?.seekToEnd()
        lastProgress = Date()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            self.continuation = continuation
            let task = session.dataTask(with: request)
            self.task = task
            let cancel = cancelRequested
            lock.unlock()
            task.resume()
            if cancel { task.cancel() }
        }
    }

    func cancel(stalled: Bool) {
        lock.lock()
        self.stalled = stalled
        cancelRequested = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        try? handle?.close()
        continuation?.resume(with: result)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(.failure(URLError(.badServerResponse)))
            return
        }
        switch http.statusCode {
        case 200:
            // The source ignored the Range request: start the part over.
            if offset > 0 {
                try? handle?.truncateFile(atOffset: 0)
                try? handle?.seek(toOffset: 0)
                lock.lock()
                offset = 0
                received = 0
                lock.unlock()
            }
            lastProgress = Date()
            completionHandler(.allow)
        case 206:
            if let range = http.value(forHTTPHeaderField: "Content-Range"),
               let start = Self.rangeStart(range), start != offset {
                completionHandler(.cancel)
                finish(.failure(URLError(.badServerResponse)))
                return
            }
            lastProgress = Date()
            completionHandler(.allow)
        case 416 where offset == expected:
            lock.lock()
            satisfied = true
            lock.unlock()
            completionHandler(.cancel)
        default:
            completionHandler(.cancel)
            finish(.failure(URLError(.badServerResponse)))
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            try handle?.write(contentsOf: data)
        } catch {
            finish(.failure(error))
            dataTask.cancel()
            return
        }
        lock.lock()
        received += Int64(data.count)
        let partSize = offset + received
        lastProgress = Date()
        let report = Date().timeIntervalSince(lastReport) >= 0.4
        if report { lastReport = Date() }
        lock.unlock()
        if report { onProgress(partSize) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let satisfied = self.satisfied
        let stalled = self.stalled
        lock.unlock()
        if satisfied {
            finish(.success(()))
        } else if let error {
            finish(.failure(stalled ? DownloadStalledError() : error))
        } else {
            finish(.success(()))
        }
    }

    private static func rangeStart(_ header: String) -> Int64? {
        // "bytes 123-456/789"
        let parts = header.split(separator: " ").last?.split(separator: "-").first
        return parts.flatMap { Int64($0) }
    }
}

#if canImport(MLXLLM)
/// swift-transformers' tokenizer behind MLX's protocol, written out by hand so the build needs no
/// macro plugin (it is what MLXHuggingFace's #huggingFaceTokenizerLoader expands to).
struct BacktapeTokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        BacktapeTokenizer(try await Tokenizers.AutoTokenizer.from(modelFolder: directory))
    }
}

struct BacktapeTokenizer: MLXLMCommon.Tokenizer, @unchecked Sendable {
    private let upstream: any Tokenizers.Tokenizer

    init(_ upstream: any Tokenizers.Tokenizer) {
        self.upstream = upstream
    }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? {
        upstream.convertTokenToId(token)
    }

    func convertIdToToken(_ id: Int) -> String? {
        upstream.convertIdToToken(id)
    }

    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}
#endif
