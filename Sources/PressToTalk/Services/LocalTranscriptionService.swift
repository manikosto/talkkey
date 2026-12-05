import Foundation
import WhisperKit
import FluidAudio

enum LocalTranscriptionError: LocalizedError {
    case modelNotLoaded
    case noModelInstalled
    case transcriptionFailed(String)
    case modelDownloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .modelNotLoaded:
            return "Speech model is not loaded"
        case .noModelInstalled:
            return "No speech recognition model installed. Please select and download a model in Settings."
        case .transcriptionFailed(let message):
            return "Transcription failed: \(message)"
        case .modelDownloadFailed(let message):
            return "Model download failed: \(message)"
        }
    }
}

/// What the model list says about a model: one word for how well it hears,
/// a line on what it is good at, and its measured word error rates.
struct SpeechModelInfo {
    let name: String
    let quality: String?
    let note: String
    let size: String
    /// Word error rate in percent (FLEURS for Russian, LibriSpeech for English).
    let werRU: Double?
    let werEN: Double?
}

/// On-device speech recognition with two engines: Parakeet TDT v3 (FluidAudio,
/// Core ML, Apple silicon only) and Whisper (WhisperKit). A model is named by a
/// string id — `parakeet-tdt-v3`, or a WhisperKit variant such as `tiny`.
@MainActor
class LocalTranscriptionService: ObservableObject {
    static let shared = LocalTranscriptionService()

    @Published var isModelLoaded = false
    @Published var isModelLoading = false
    @Published var isDownloading = false
    /// 0…1 over the whole download (Parakeet: then compiling for this Mac).
    @Published var downloadProgress: Double = 0
    /// The download is done and Core ML is compiling the model for this Mac.
    @Published var isPreparing = false
    /// The model a download or load is in flight for.
    @Published var busyModel: String?
    @Published var selectedModel: String

    static let parakeetModel = "parakeet-tdt-v3"
    static let turboModel = "large-v3-v20240930_626MB"
    static let tinyModel = "tiny"

    /// Parakeet's Core ML build needs Apple silicon.
    static let parakeetSupported = SystemInfo.isAppleSilicon

    /// What a fresh install downloads and uses.
    static var recommendedModel: String { parakeetSupported ? parakeetModel : turboModel }

    private var whisperKit: WhisperKit?
    private var parakeet: AsrManager?
    private var loadTask: Task<Void, Error>?

    /// Recently used Whisper models kept in memory so switching between per-mode
    /// models doesn't pay a multi-second reload on every recording.
    private var modelCache: [String: WhisperKit] = [:]
    private var cacheOrder: [String] = []
    /// large-v3 alone is well over a gigabyte resident; two is the most worth
    /// holding on a typical machine.
    private let maxCachedModels = 2

    private static let whisperModels = [
        "tiny",                          // ~39 MB
        "base",                          // ~74 MB
        "small",                         // ~244 MB
        "large-v3-v20240930_626MB",      // ~626 MB — large-v3-turbo, quantized
        "medium",                        // ~769 MB
        "large-v3-v20240930",            // ~1.6 GB — large-v3-turbo, full
        "large-v3"                       // ~1.5 GB — best quality, slowest
    ]

    /// Every model the app can run, best first.
    let availableModels: [String] =
        (LocalTranscriptionService.parakeetSupported ? [LocalTranscriptionService.parakeetModel] : [])
        + LocalTranscriptionService.whisperModels

    /// The short list the model library offers: the best model, the best
    /// Whisper, and a small one to try with.
    let featuredModels: [String] =
        (LocalTranscriptionService.parakeetSupported ? [LocalTranscriptionService.parakeetModel] : [])
        + [LocalTranscriptionService.turboModel, LocalTranscriptionService.tinyModel]

    /// The featured models plus any older model still installed on this Mac.
    var libraryModels: [String] {
        featuredModels + availableModels.filter { !featuredModels.contains($0) && isModelDownloaded($0) }
    }

    /// Parakeet and Turbo were never trained to translate speech; a translating
    /// mode transcribes with them and the text is translated afterwards.
    static let transcribeOnlyModels: Set<String> = [
        parakeetModel,
        "large-v3-v20240930_626MB",
        "large-v3-v20240930"
    ]

    func supportsTranslation(_ model: String) -> Bool {
        !Self.transcribeOnlyModels.contains(model)
    }

    var modelDisplayName: [String: String] {
        [
            Self.parakeetModel: "Parakeet TDT v3",
            "tiny": "Whisper Tiny",
            "base": "Whisper Base",
            "small": "Whisper Small",
            "large-v3-v20240930_626MB": "Whisper Large v3 Turbo",
            "medium": "Whisper Medium",
            "large-v3-v20240930": "Whisper Turbo HQ",
            "large-v3": "Whisper Large v3"
        ]
    }

    private init() {
        let saved = UserDefaults.standard.string(forKey: "selectedWhisperModel")
        selectedModel = Self.recommendedModel
        if let saved, isModelDownloaded(saved) {
            selectedModel = saved
        } else if let firstAvailable = availableModels.first(where: { isModelDownloaded($0) }) {
            selectedModel = firstAvailable
        }
        // Otherwise the recommended model — first launch downloads it.
    }

    // MARK: - Paths

    // Path for downloaded models (Application Support)
    var modelDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let modelDir = appSupport.appendingPathComponent("TalkKey/Models", isDirectory: true)
        try? FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        return modelDir
    }

    // WhisperKit stores models in a nested path under downloadBase
    private var whisperKitModelBase: URL {
        modelDirectory.appendingPathComponent("models/argmaxinc/whisperkit-coreml")
    }

    /// Everything Parakeet keeps on disk lives under this folder.
    private var parakeetRoot: URL {
        modelDirectory.appendingPathComponent("parakeet", isDirectory: true)
    }

    /// The directory FluidAudio is given; it keeps the model in a sibling
    /// folder named after the repository, so both stay inside `parakeetRoot`.
    private var parakeetModelsDir: URL {
        parakeetRoot.appendingPathComponent("v3", isDirectory: true)
    }

    private func modelPath(_ model: String) -> URL {
        model == Self.parakeetModel
            ? parakeetRoot
            : whisperKitModelBase.appendingPathComponent("openai_whisper-\(model)")
    }

    // MARK: - State

    // Check if ANY model is available (downloaded)
    var hasAnyModel: Bool {
        availableModels.contains { isModelDownloaded($0) }
    }

    func isModelDownloaded(_ model: String) -> Bool {
        if model == Self.parakeetModel {
            // Load-ready, not bare existence: an interrupted download leaves partial files.
            return Self.parakeetSupported && AsrModels.modelsExist(at: parakeetModelsDir, version: .v3)
        }
        return FileManager.default.fileExists(atPath: modelPath(model).path)
    }

    var installedModels: [String] {
        availableModels.filter { isModelDownloaded($0) }
    }

    // MARK: - Loading

    /// Downloads (if needed) and loads `model` in the background, so the
    /// download can be cancelled. Errors land in `lastError`.
    @Published var lastError: String?

    func startLoading(_ model: String) {
        guard busyModel == nil else { return }
        lastError = nil
        loadTask = Task {
            do {
                try await loadModel(model)
            } catch is CancellationError {
                // Cancelled by the person; nothing to report.
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    /// Stops an in-flight download and removes what it left behind.
    func cancelLoading() {
        guard let model = busyModel, let task = loadTask else { return }
        let wasInstalled = isModelDownloaded(model)
        task.cancel()
        loadTask = nil
        if !wasInstalled, model != Self.parakeetModel {
            // WhisperKit has no notion of a partial model; a half-downloaded
            // folder would pass as installed.
            try? FileManager.default.removeItem(at: modelPath(model))
        }
        busyModel = nil
        isDownloading = false
        isModelLoading = false
        isPreparing = false
        downloadProgress = 0
    }

    /// On first launch: nothing installed → download the recommended model.
    func ensureDefaultModel() {
        guard !hasAnyModel, busyModel == nil else { return }
        startLoading(Self.recommendedModel)
    }

    func loadModel(_ model: String? = nil) async throws {
        let modelToLoad = model ?? selectedModel

        if isModelLoaded && selectedModel == modelToLoad && loadedEngine(modelToLoad) {
            return
        }

        let isAlreadyDownloaded = isModelDownloaded(modelToLoad)
        busyModel = modelToLoad
        if isAlreadyDownloaded { isModelLoading = true } else { isDownloading = true }
        downloadProgress = 0
        isPreparing = false

        defer {
            if busyModel == modelToLoad {
                busyModel = nil
                isModelLoading = false
                isDownloading = false
                isPreparing = false
            }
        }

        do {
            if modelToLoad == Self.parakeetModel {
                _ = try await parakeetEngine()
            } else {
                if !isAlreadyDownloaded {
                    try await downloadWhisper(modelToLoad)
                }
                try Task.checkCancellation()
                isPreparing = true
                whisperKit = try await engine(for: modelToLoad)
            }
            try Task.checkCancellation()

            isModelLoaded = true
            selectedModel = modelToLoad
            UserDefaults.standard.set(modelToLoad, forKey: "selectedWhisperModel")
            downloadProgress = 1.0
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            throw LocalTranscriptionError.modelDownloadFailed(error.localizedDescription)
        }
    }

    private func loadedEngine(_ model: String) -> Bool {
        model == Self.parakeetModel ? parakeet != nil : whisperKit != nil
    }

    func downloadModel(_ model: String) async throws {
        try await loadModel(model)
    }

    private func downloadWhisper(_ model: String) async throws {
        _ = try await WhisperKit.download(
            variant: model,
            downloadBase: modelDirectory,
            progressCallback: { progress in
                let fraction = progress.fractionCompleted
                Task { @MainActor in
                    let shared = LocalTranscriptionService.shared
                    if shared.busyModel == model { shared.downloadProgress = fraction }
                }
            }
        )
    }

    /// Parakeet, downloaded and compiled on first use, then kept in memory.
    private func parakeetEngine() async throws -> AsrManager {
        if let parakeet { return parakeet }

        let progress: ProgressHandler = { update in
            let fraction = update.fractionCompleted
            let compiling: Bool
            if case .compiling = update.phase { compiling = true } else { compiling = false }
            Task { @MainActor in
                let shared = LocalTranscriptionService.shared
                guard shared.busyModel == LocalTranscriptionService.parakeetModel else { return }
                shared.downloadProgress = max(shared.downloadProgress, fraction)
                shared.isPreparing = compiling
            }
        }

        let models: AsrModels
        if AsrModels.modelsExist(at: parakeetModelsDir, version: .v3) {
            isPreparing = true
            models = try await AsrModels.load(from: parakeetModelsDir, version: .v3)
        } else {
            models = try await AsrModels.downloadAndLoad(
                to: parakeetModelsDir,
                version: .v3,
                progressHandler: progress
            )
        }
        try Task.checkCancellation()

        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        parakeet = manager
        return manager
    }

    /// Returns a ready Whisper engine for `model`, reusing a cached one when possible.
    private func engine(for model: String) async throws -> WhisperKit {
        if let cached = modelCache[model] {
            touchCache(model)
            return cached
        }

        let config = WhisperKitConfig(
            model: model,
            downloadBase: modelDirectory,
            verbose: false,
            prewarm: true
        )
        let engine = try await WhisperKit(config)

        modelCache[model] = engine
        touchCache(model)
        evictIfNeeded()
        return engine
    }

    private func touchCache(_ model: String) {
        cacheOrder.removeAll { $0 == model }
        cacheOrder.append(model)
    }

    private func evictIfNeeded() {
        while cacheOrder.count > maxCachedModels {
            let victim = cacheOrder.removeFirst()
            // Never evict the engine that is currently in use.
            if victim == selectedModel { cacheOrder.append(victim); break }
            modelCache[victim] = nil
        }
    }

    private enum Engine {
        case whisper(WhisperKit, model: String)
        case parakeet(AsrManager)
    }

    /// The engine of the selected model, if it is loaded.
    private func selectedEngine() throws -> Engine {
        if selectedModel == Self.parakeetModel, let parakeet { return .parakeet(parakeet) }
        if selectedModel != Self.parakeetModel, let whisperKit { return .whisper(whisperKit, model: selectedModel) }
        throw LocalTranscriptionError.modelNotLoaded
    }

    /// Resolves and loads the model a given mode should use, falling back to
    /// the main model when the mode has no override or its model isn't
    /// installed. Returns the engine to transcribe with.
    private func engineForCurrentMode(translating: Bool) async throws -> Engine {
        let settings = SettingsManager.shared
        var wanted = settings.modelOverride(for: settings.activeHotkey) ?? selectedModel

        // Prefer a model that can translate speech; without one, the text is
        // translated after transcription.
        if translating && !supportsTranslation(wanted) {
            wanted = availableModels.first { isModelDownloaded($0) && supportsTranslation($0) } ?? wanted
        }

        guard isModelDownloaded(wanted) else {
            // Override points at something not installed — use what we have.
            return try selectedEngine()
        }

        if wanted == Self.parakeetModel { return .parakeet(try await parakeetEngine()) }
        if wanted == selectedModel, let whisperKit { return .whisper(whisperKit, model: wanted) }
        return .whisper(try await engine(for: wanted), model: wanted)
    }

    // MARK: - Transcription

    struct TranscribeResult {
        let text: String
        let detectedLanguage: String?
        /// The model itself translated the speech into English.
        var translatedToEnglish = false
    }

    func transcribe(audioURL: URL, translateToEnglish: Bool = false) async throws -> TranscribeResult {
        guard hasAnyModel else { throw LocalTranscriptionError.noModelInstalled }

        if !isModelLoaded || !loadedEngine(selectedModel) {
            try await loadModel()
        }

        // Each mode may pin its own model; this resolves and loads it, reusing
        // a cached engine when the mode was used recently.
        switch try await engineForCurrentMode(translating: translateToEnglish) {
        case .parakeet(let manager):
            return try await transcribeWithParakeet(manager, audioURL: audioURL)
        case .whisper(let engine, let model):
            return try await transcribeWith(engine, model: model, audioURL: audioURL, translateToEnglish: translateToEnglish)
        }
    }

    /// Parakeet finds the language itself; a named language only steers it
    /// away from tokens in the wrong script.
    private func transcribeWithParakeet(_ manager: AsrManager, audioURL: URL) async throws -> TranscribeResult {
        let language = SettingsManager.shared.effectiveLanguage
        let hint = language == .auto ? nil : Language(rawValue: language.rawValue)
        var state = try TdtDecoderState(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(audioURL, decoderState: &state, language: hint)
        return TranscribeResult(
            text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
            detectedLanguage: hint?.rawValue
        )
    }

    private func transcribeWith(_ whisperKit: WhisperKit, model: String, audioURL: URL, translateToEnglish: Bool = false) async throws -> TranscribeResult {
        let settings = SettingsManager.shared

        if !translateToEnglish && settings.effectiveLanguage == .auto {
            return try await transcribeAutoDetect(whisperKit, audioURL: audioURL)
        }

        // A transcribe-only model asked to translate would emit garbage;
        // transcribe instead and let the text be translated afterwards.
        let canTranslate = translateToEnglish && supportsTranslation(model)
        let task: DecodingTask = canTranslate ? .translate : .transcribe
        let languageCode: String? = translateToEnglish ? nil : settings.effectiveLanguage.rawValue

        let options = DecodingOptions(
            task: task,
            language: languageCode,
            usePrefillPrompt: true,
            detectLanguage: languageCode == nil && !canTranslate,
            promptTokens: primingTokens(whisperKit)
        )

        let results = try await whisperKit.transcribe(audioPath: audioURL.path, decodeOptions: options)

        guard let result = results.first else {
            throw LocalTranscriptionError.transcriptionFailed("No results returned")
        }

        return TranscribeResult(
            text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
            detectedLanguage: result.language,
            translatedToEnglish: canTranslate
        )
    }

    /// Auto-detect with disambiguation.
    ///
    /// Whisper has a nasty failure mode: when the detected language token is
    /// wrong (e.g. accented English detected as Russian), `.transcribe` silently
    /// *translates* the speech into the detected language instead of writing
    /// down what was said. So when detection is not confident, we decode with
    /// both top candidates and keep the output the model itself was more sure
    /// about (higher average token log-probability).
    private func transcribeAutoDetect(_ whisperKit: WhisperKit, audioURL: URL) async throws -> TranscribeResult {
        let supported = Set(WhisperLanguage.allCases.map(\.rawValue)).subtracting(["auto"])
        let detection = try await whisperKit.detectLanguage(audioPath: audioURL.path)

        // Rank candidates within the languages the app actually offers —
        // this alone removes most of the long-tail misdetections.
        let ranked = detection.langProbs
            .filter { supported.contains($0.key) }
            .sorted { $0.value > $1.value }

        let best = ranked.first?.key ?? detection.language
        let bestProb = ranked.first?.value ?? 0
        let runnerUp = ranked.dropFirst().first

        let bestResult = try await decode(whisperKit, audioURL: audioURL, language: best)

        if let runnerUp, bestProb < 0.8, runnerUp.value > 0.1 {
            let altResult = try await decode(whisperKit, audioURL: audioURL, language: runnerUp.key)
            if decodeConfidence(altResult) > decodeConfidence(bestResult) {
                return TranscribeResult(
                    text: altResult.text.trimmingCharacters(in: .whitespacesAndNewlines),
                    detectedLanguage: runnerUp.key
                )
            }
        }

        return TranscribeResult(
            text: bestResult.text.trimmingCharacters(in: .whitespacesAndNewlines),
            detectedLanguage: best
        )
    }

    /// Custom-vocabulary terms encoded for `DecodingOptions.promptTokens`,
    /// which biases the decoder toward spellings it would otherwise mangle.
    private func primingTokens(_ whisperKit: WhisperKit) -> [Int]? {
        guard let prompt = DictionaryManager.shared.primingPrompt(),
              let tokenizer = whisperKit.tokenizer else { return nil }
        let tokens = tokenizer.encode(text: " " + prompt)
            .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        return tokens.isEmpty ? nil : tokens
    }

    private func decode(_ whisperKit: WhisperKit, audioURL: URL, language: String) async throws -> TranscriptionResult {
        let options = DecodingOptions(
            task: .transcribe,
            language: language,
            usePrefillPrompt: true,
            detectLanguage: false,
            promptTokens: primingTokens(whisperKit)
        )
        let results = try await whisperKit.transcribe(audioPath: audioURL.path, decodeOptions: options)
        guard let result = results.first else {
            throw LocalTranscriptionError.transcriptionFailed("No results returned")
        }
        return result
    }

    private func decodeConfidence(_ result: TranscriptionResult) -> Float {
        let segments = result.segments
        guard !segments.isEmpty,
              !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return -.greatestFiniteMagnitude
        }
        return segments.map(\.avgLogprob).reduce(0, +) / Float(segments.count)
    }

    // MARK: - Unloading and disk

    func unloadModel() {
        whisperKit = nil
        parakeet = nil
        isModelLoaded = false
    }

    func deleteModel(_ model: String) throws {
        // Unload first: deleting the files under a loaded model leaves the
        // engine holding references to weights that no longer exist.
        if model == Self.parakeetModel {
            parakeet = nil
        } else {
            modelCache[model] = nil
            cacheOrder.removeAll { $0 == model }
        }
        if model == selectedModel && isModelLoaded {
            unloadModel()
        }

        let path = modelPath(model)
        if FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.removeItem(at: path)
        }

        // Fall back to another installed model so offline mode keeps working.
        if model == selectedModel, let next = availableModels.first(where: { isModelDownloaded($0) }) {
            selectedModel = next
            UserDefaults.standard.set(next, forKey: "selectedWhisperModel")
        }

        objectWillChange.send()
    }

    /// Bytes a downloaded model occupies, or nil when it isn't installed.
    func diskSize(of model: String) -> Int64? {
        guard isModelDownloaded(model) else { return nil }
        let path = modelPath(model)

        guard let files = FileManager.default.enumerator(
            at: path,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        ) else { return nil }

        var total: Int64 = 0
        for case let url as URL in files {
            let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
            total += Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? 0)
        }
        return total
    }

    var totalDiskUsage: Int64 {
        availableModels.compactMap { diskSize(of: $0) }.reduce(0, +)
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    var modelSizeDescription: [String: String] {
        [
            Self.parakeetModel: "470 MB",
            "tiny": "39 MB",
            "base": "74 MB",
            "small": "244 MB",
            "large-v3-v20240930_626MB": "626 MB",
            "medium": "769 MB",
            "large-v3-v20240930": "1.6 GB",
            "large-v3": "1.5 GB"
        ]
    }

    var modelQualityDescription: [String: String] {
        [
            Self.parakeetModel: "Fastest and most accurate · finds the language itself",
            "tiny": "Small, to try it out · weak on Russian",
            "base": "Fast, basic quality",
            "small": "Weak on Russian and other inflected languages",
            "large-v3-v20240930_626MB": "99 languages · slower",
            "medium": "Good accuracy, slower",
            "large-v3-v20240930": "Near-best accuracy — transcription only",
            "large-v3": "Best accuracy, handles translation, slowest"
        ]
    }

    /// Error rates measured by Orca (FLEURS for Russian, LibriSpeech for English).
    func info(_ model: String) -> SpeechModelInfo {
        let wer: [String: (ru: Double, en: Double)] = [
            Self.parakeetModel: (3.4, 3.7),
            Self.turboModel: (3.4, 4.5),
            Self.tinyModel: (38.2, 13)
        ]
        let quality: [String: String] = [
            Self.parakeetModel: "Best",
            Self.turboModel: "Best",
            Self.tinyModel: "Basic"
        ]
        return SpeechModelInfo(
            name: modelDisplayName[model] ?? model,
            quality: quality[model],
            note: modelQualityDescription[model] ?? "",
            size: modelSizeDescription[model] ?? "",
            werRU: wer[model]?.ru,
            werEN: wer[model]?.en
        )
    }
}
