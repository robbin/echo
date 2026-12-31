import Foundation

private extension KeyedDecodingContainer {
    func integer(_ key: Key, default fallback: Int, in range: ClosedRange<Int>) throws -> Int {
        try number(key, default: fallback, requirement: "\(range) 范围内的整数", valid: range.contains)
    }

    func number<T: Decodable>(_ key: Key, default fallback: T, requirement: String,
                              valid: (T) -> Bool) throws -> T {
        guard let value = try? (decodeIfPresent(T.self, forKey: key) ?? fallback), valid(value) else {
            throw DecodingError.dataCorruptedError(
                forKey: key, in: self, debugDescription: "\(key.stringValue) 必须是\(requirement)"
            )
        }
        return value
    }
}

public enum OutputMode: String, Codable, Equatable, Sendable {
    case polish = "polish"
    case translateToEnglish = "translate_to_english"
}

public enum ASRProvider: String, CaseIterable, Equatable, Sendable {
    case dashscopeInference = "dashscope-inference"
    case dashscopeRealtime = "dashscope-realtime"

    public var defaultEndpoint: String {
        switch self {
        case .dashscopeInference: return "wss://dashscope.aliyuncs.com/api-ws/v1/inference"
        case .dashscopeRealtime: return "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=\(defaultModel)"
        }
    }

    public var defaultModel: String {
        switch self {
        case .dashscopeInference: return "qwen-audio-4-asr-streaming"
        case .dashscopeRealtime: return "qwen3-asr-flash-realtime"
        }
    }

    fileprivate init?(name: String) {
        self.init(rawValue: name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    public static func inferredFromEndpoint(_ endpoint: String) -> ASRProvider? {
        guard var path = URLComponents(string: endpoint)?.percentEncodedPath.lowercased() else { return nil }
        while path.last == "/" { path.removeLast() }
        switch path {
        case "/api-ws/v1/inference": return .dashscopeInference
        case "/api-ws/v1/realtime": return .dashscopeRealtime
        default: return nil
        }
    }
}

public struct ASRConfig: Codable, Equatable, Sendable {
    public var provider: String
    public var endpoint: String
    public var model: String
    public var apiKey: String
    public var apiKeyEnv: String
    public var vadThreshold: Double
    public var vadSilenceMs: Int

    public var resolvedProvider: ASRProvider? { ASRProvider(name: provider) }

    // Existing files must not follow future changes to new-install defaults.
    fileprivate static let legacyDefaults = ASRConfig(provider: ASRProvider.dashscopeRealtime.rawValue)

    public init(
        provider: String = ASRProvider.dashscopeInference.rawValue,
        endpoint: String? = nil,
        model: String? = nil,
        apiKey: String = "",
        apiKeyEnv: String = "DASHSCOPE_API_KEY",
        vadThreshold: Double = 0.2,
        vadSilenceMs: Int = 800
    ) {
        let resolved = ASRProvider(name: provider)
        let defaults = resolved ?? .dashscopeInference
        self.provider = resolved?.rawValue ?? provider
        self.endpoint = endpoint ?? defaults.defaultEndpoint
        self.model = model ?? defaults.defaultModel
        self.apiKey = apiKey
        self.apiKeyEnv = apiKeyEnv
        self.vadThreshold = vadThreshold
        self.vadSilenceMs = vadSilenceMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Self.legacyDefaults
        let endpoint = try c.decodeIfPresent(String.self, forKey: .endpoint)
        let provider: ASRProvider
        if c.contains(.provider), try !c.decodeNil(forKey: .provider) {
            guard let name = try? c.decode(String.self, forKey: .provider), let explicit = ASRProvider(name: name) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .provider, in: c, debugDescription: "asr.provider 必须是 dashscope-inference 或 dashscope-realtime"
                )
            }
            provider = explicit
        } else {
            provider = endpoint.flatMap(ASRProvider.inferredFromEndpoint) ?? .dashscopeRealtime
        }
        try self.init(
            provider: provider.rawValue, endpoint: endpoint,
            model: c.decodeIfPresent(String.self, forKey: .model),
            apiKey: c.decodeIfPresent(String.self, forKey: .apiKey) ?? defaults.apiKey,
            apiKeyEnv: c.decodeIfPresent(String.self, forKey: .apiKeyEnv) ?? defaults.apiKeyEnv,
            vadThreshold: c.number(.vadThreshold, default: defaults.vadThreshold,
                                   requirement: "-1.0...1.0 范围内的有限数值") {
                $0.isFinite && (-1.0...1.0).contains($0)
            },
            vadSilenceMs: c.integer(.vadSilenceMs, default: defaults.vadSilenceMs, in: 200...6_000)
        )
    }

    public func resolvedAPIKey(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return (environment[apiKeyEnv] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum ReasoningEffortPolicy: Equatable, Sendable {
    case disabled
    case effort(String)
    case providerDefault

    fileprivate static func normalize(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value.lowercased()
    }
}

public struct LLMConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var baseUrl: String
    public var model: String
    public var apiKey: String
    public var apiKeyEnv: String
    public var disableThinking: Bool
    public var reasoningEffort: String
    public var translateReasoningEffort: String?
    public var temperature: Double
    public var timeoutSeconds: Double
    public var minCharsToPolish: Int
    public var chunkPolishThresholdChars: Int
    public var chunkTargetChars: Int
    public var maxConcurrentChunks: Int

    /// Without an English override, preserve the legacy off switch instead of enabling high effort.
    public init(
        enabled: Bool = true,
        baseUrl: String = "https://ollama.com/v1",
        model: String = "deepseek-v4.1-flash",
        apiKey: String = "",
        apiKeyEnv: String = "OLLAMA_API_KEY",
        disableThinking: Bool = false,
        reasoningEffort: String? = nil,
        temperature: Double = 0.1,
        timeoutSeconds: Double = 120,
        minCharsToPolish: Int = 4,
        chunkPolishThresholdChars: Int = 1800,
        chunkTargetChars: Int = 850,
        maxConcurrentChunks: Int = 3
    ) {
        self.init(
            enabled: enabled, baseUrl: baseUrl, model: model, apiKey: apiKey, apiKeyEnv: apiKeyEnv,
            disableThinking: disableThinking, reasoningEffort: reasoningEffort,
            translateReasoningEffort: disableThinking ? nil : "high",
            temperature: temperature, timeoutSeconds: timeoutSeconds, minCharsToPolish: minCharsToPolish,
            chunkPolishThresholdChars: chunkPolishThresholdChars, chunkTargetChars: chunkTargetChars,
            maxConcurrentChunks: maxConcurrentChunks
        )
    }

    /// An explicit nil always means inherit the base effort.
    public init(
        enabled: Bool = true,
        baseUrl: String = "https://ollama.com/v1",
        model: String = "deepseek-v4.1-flash",
        apiKey: String = "",
        apiKeyEnv: String = "OLLAMA_API_KEY",
        disableThinking: Bool = false,
        reasoningEffort: String? = nil,
        translateReasoningEffort: String?,
        temperature: Double = 0.1,
        timeoutSeconds: Double = 120,
        minCharsToPolish: Int = 4,
        chunkPolishThresholdChars: Int = 1800,
        chunkTargetChars: Int = 850,
        maxConcurrentChunks: Int = 3
    ) {
        self.enabled = enabled
        self.baseUrl = baseUrl
        self.model = model
        self.apiKey = apiKey
        self.apiKeyEnv = apiKeyEnv
        self.disableThinking = disableThinking
        let base = reasoningEffort ?? (disableThinking ? "none" : "low")
        self.reasoningEffort = ReasoningEffortPolicy.normalize(base) ?? ""
        self.translateReasoningEffort = ReasoningEffortPolicy.normalize(translateReasoningEffort)
        self.temperature = temperature
        self.timeoutSeconds = timeoutSeconds
        self.minCharsToPolish = minCharsToPolish
        self.chunkPolishThresholdChars = chunkPolishThresholdChars
        self.chunkTargetChars = chunkTargetChars
        self.maxConcurrentChunks = maxConcurrentChunks
    }

    public var translationInheritsReasoningEffort: Bool {
        ReasoningEffortPolicy.normalize(translateReasoningEffort) == nil
    }

    public func effectiveReasoningPolicy(for mode: OutputMode) -> ReasoningEffortPolicy {
        let override = mode == .translateToEnglish ? ReasoningEffortPolicy.normalize(translateReasoningEffort) : nil
        guard let value = override ?? ReasoningEffortPolicy.normalize(reasoningEffort) else {
            return disableThinking ? .disabled : .providerDefault
        }
        return value == "none" ? .disabled : .effort(value)
    }

    // Existing files, including those without an llm section, predate the new-install defaults.
    fileprivate static let legacyDefaults = LLMConfig(disableThinking: true)

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Self.legacyDefaults
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? defaults.enabled
        self.baseUrl = try c.decodeIfPresent(String.self, forKey: .baseUrl) ?? defaults.baseUrl
        self.model = try c.decodeIfPresent(String.self, forKey: .model) ?? defaults.model
        self.apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? defaults.apiKey
        self.apiKeyEnv = try c.decodeIfPresent(String.self, forKey: .apiKeyEnv) ?? defaults.apiKeyEnv
        self.disableThinking = try c.decodeIfPresent(Bool.self, forKey: .disableThinking) ?? defaults.disableThinking
        let base = try c.decodeIfPresent(String.self, forKey: .reasoningEffort)
        self.reasoningEffort = ReasoningEffortPolicy.normalize(base) ?? (disableThinking ? "none" : "")
        self.translateReasoningEffort = ReasoningEffortPolicy.normalize(
            try c.decodeIfPresent(String.self, forKey: .translateReasoningEffort)
        )
        temperature = try c.number(.temperature, default: defaults.temperature,
                                   requirement: "0.0...2.0 范围内的有限数值") {
            $0.isFinite && (0.0...2.0).contains($0)
        }
        timeoutSeconds = try c.number(.timeoutSeconds, default: defaults.timeoutSeconds,
                                      requirement: "(0, 3600] 范围内的有限数值") {
            $0.isFinite && $0 > 0 && $0 <= 3600
        }
        minCharsToPolish = try c.integer(.minCharsToPolish, default: defaults.minCharsToPolish, in: 0...10_000)
        chunkPolishThresholdChars = try c.integer(.chunkPolishThresholdChars, default: defaults.chunkPolishThresholdChars, in: 0...1_000_000)
        chunkTargetChars = try c.integer(.chunkTargetChars, default: defaults.chunkTargetChars, in: 1...100_000)
        maxConcurrentChunks = try c.integer(.maxConcurrentChunks, default: defaults.maxConcurrentChunks, in: 1...32)
    }

    public func resolvedAPIKey(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return (environment[apiKeyEnv] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum HotkeyMode: String, Codable, Equatable, Sendable {
    case hybrid, toggle
}

public struct HotkeyConfig: Codable, Equatable, Sendable {
    public var key: String
    public var modifiers: [String]

    public init(key: String = "e", modifiers: [String] = ["option"]) {
        self.key = key
        self.modifiers = modifiers
    }

    public static let translationDefault = HotkeyConfig(key: "e", modifiers: ["option", "shift"])

    public static let primaryDefaults = [HotkeyConfig(key: "space"), HotkeyConfig()]
    public static let translationDefaults = [
        HotkeyConfig(key: "space", modifiers: translationDefault.modifiers), translationDefault
    ]

    // Explicit objects (including array elements) keep the legacy E and role-specific modifiers.
    fileprivate static func decodeGroup(from decoder: Decoder, defaults: HotkeyConfig) throws -> [HotkeyConfig] {
        guard var array = try? decoder.unkeyedContainer() else {
            return [try HotkeyConfig(from: decoder, defaults: defaults)]
        }
        var keys: [HotkeyConfig] = []
        while !array.isAtEnd {
            keys.append(try HotkeyConfig(from: array.superDecoder(), defaults: defaults))
        }
        return keys
    }

    public init(from decoder: Decoder) throws {
        try self.init(from: decoder, defaults: HotkeyConfig())
    }

    fileprivate init(from decoder: Decoder, defaults: HotkeyConfig) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decodeIfPresent(String.self, forKey: .key) ?? defaults.key
        modifiers = try c.decodeIfPresent([String].self, forKey: .modifiers) ?? defaults.modifiers
    }
}

public struct EchoConfig: Codable, Equatable, Sendable {
    public var asr: ASRConfig
    public var llm: LLMConfig
    public var hotkeyMode: HotkeyMode
    public var hotkey: [HotkeyConfig]
    private var translationKeys: [HotkeyConfig]
    public var translateHotkey: [HotkeyConfig]? {
        get { translationKeys.isEmpty ? nil : translationKeys }
        set { translationKeys = newValue ?? [] }
    }
    public var vocabPath: String
    public var historyLimit: Int
    public var keepAudioRecordings: Int
    public var pasteRestoreDelayMs: Int
    public var fallbackToRawOnPolishError: Bool
    public var interactionSounds: Bool
    public var muteBackgroundAudio: Bool
    public var silenceAutoStopSeconds: Int

    private enum CodingKeys: String, CodingKey {
        case asr, llm, hotkeyMode, hotkey, translateHotkey, vocabPath, historyLimit, keepAudioRecordings
        case pasteRestoreDelayMs, fallbackToRawOnPolishError, interactionSounds, muteBackgroundAudio
        case silenceAutoStopSeconds
    }

    public init(
        asr: ASRConfig = ASRConfig(),
        llm: LLMConfig = LLMConfig(),
        hotkeyMode: HotkeyMode = .hybrid,
        hotkey: [HotkeyConfig] = HotkeyConfig.primaryDefaults,
        translateHotkey: [HotkeyConfig]? = HotkeyConfig.translationDefaults,
        vocabPath: String = "",
        historyLimit: Int = 1000,
        keepAudioRecordings: Int = 1000,
        pasteRestoreDelayMs: Int = 150,
        fallbackToRawOnPolishError: Bool = true,
        interactionSounds: Bool = false,
        muteBackgroundAudio: Bool = true,
        silenceAutoStopSeconds: Int = 60
    ) {
        self.asr = asr
        self.llm = llm
        self.hotkeyMode = hotkeyMode
        self.hotkey = hotkey
        translationKeys = translateHotkey ?? []
        self.vocabPath = vocabPath
        self.historyLimit = historyLimit
        self.keepAudioRecordings = keepAudioRecordings
        self.pasteRestoreDelayMs = pasteRestoreDelayMs
        self.fallbackToRawOnPolishError = fallbackToRawOnPolishError
        self.interactionSounds = interactionSounds
        self.muteBackgroundAudio = muteBackgroundAudio
        self.silenceAutoStopSeconds = silenceAutoStopSeconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = EchoConfig()
        self.asr = try c.decodeIfPresent(ASRConfig.self, forKey: .asr) ?? ASRConfig.legacyDefaults
        self.llm = try c.decodeIfPresent(LLMConfig.self, forKey: .llm) ?? LLMConfig.legacyDefaults
        hotkeyMode = try c.decodeIfPresent(HotkeyMode.self, forKey: .hotkeyMode) ?? defaults.hotkeyMode
        if try !c.contains(.hotkey) || c.decodeNil(forKey: .hotkey) {
            hotkey = defaults.hotkey
        } else {
            hotkey = try HotkeyConfig.decodeGroup(from: c.superDecoder(forKey: .hotkey), defaults: HotkeyConfig())
        }
        if !c.contains(.translateHotkey) {
            translationKeys = defaults.translationKeys
        } else if try c.decodeNil(forKey: .translateHotkey) {
            translationKeys = []
        } else {
            translationKeys = try HotkeyConfig.decodeGroup(from: c.superDecoder(forKey: .translateHotkey), defaults: .translationDefault)
        }
        self.vocabPath = try c.decodeIfPresent(String.self, forKey: .vocabPath) ?? defaults.vocabPath
        historyLimit = try c.integer(.historyLimit, default: defaults.historyLimit, in: 1...100_000)
        keepAudioRecordings = try c.integer(.keepAudioRecordings, default: defaults.keepAudioRecordings, in: 0...100_000)
        pasteRestoreDelayMs = try c.integer(.pasteRestoreDelayMs, default: defaults.pasteRestoreDelayMs, in: 0...60_000)
        self.fallbackToRawOnPolishError = try c.decodeIfPresent(Bool.self, forKey: .fallbackToRawOnPolishError) ?? defaults.fallbackToRawOnPolishError
        self.interactionSounds = try c.decodeIfPresent(Bool.self, forKey: .interactionSounds) ?? defaults.interactionSounds
        self.muteBackgroundAudio = try c.decodeIfPresent(Bool.self, forKey: .muteBackgroundAudio) ?? defaults.muteBackgroundAudio
        do {
            silenceAutoStopSeconds = try c.decodeIfPresent(Int.self, forKey: .silenceAutoStopSeconds)
                ?? defaults.silenceAutoStopSeconds
        } catch {
            throw Self.invalidSilenceTimeout
        }
        guard silenceAutoStopSeconds == 0 || (20...600).contains(silenceAutoStopSeconds) else {
            throw Self.invalidSilenceTimeout
        }
    }

    fileprivate static var invalidSilenceTimeout: DecodingError {
        .dataCorrupted(.init(codingPath: [CodingKeys.silenceAutoStopSeconds],
                             debugDescription: "silenceAutoStopSeconds 必须是 0 或 20...600 的整数秒"))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(asr, forKey: .asr)
        try c.encode(llm, forKey: .llm)
        try c.encode(hotkeyMode, forKey: .hotkeyMode)
        try c.encode(hotkey, forKey: .hotkey)
        // Encode nil as null: omission would enable the default group on reload.
        try c.encode(translateHotkey, forKey: .translateHotkey)
        try c.encode(vocabPath, forKey: .vocabPath)
        try c.encode(historyLimit, forKey: .historyLimit)
        try c.encode(keepAudioRecordings, forKey: .keepAudioRecordings)
        try c.encode(pasteRestoreDelayMs, forKey: .pasteRestoreDelayMs)
        try c.encode(fallbackToRawOnPolishError, forKey: .fallbackToRawOnPolishError)
        try c.encode(interactionSounds, forKey: .interactionSounds)
        try c.encode(muteBackgroundAudio, forKey: .muteBackgroundAudio)
        try c.encode(silenceAutoStopSeconds, forKey: .silenceAutoStopSeconds)
    }

    public var resolvedVocabURL: URL {
        if vocabPath.isEmpty || (vocabPath == "~/.config/echo/vocab.txt" && EchoPaths.configDirectoryOverride != nil) {
            return EchoPaths.defaultVocabFile
        }
        return EchoPaths.expandTilde(vocabPath)
    }
}

public enum EchoPaths {
    fileprivate static var configDirectoryOverride: String? {
        let path = (ProcessInfo.processInfo.environment["ECHO_CONFIG_DIR"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    public static var configDirectory: URL {
        if let override = configDirectoryOverride {
            return expandTilde(override)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("echo", isDirectory: true)
    }

    public static var configFile: URL {
        configDirectory.appendingPathComponent("config.json", isDirectory: false)
    }

    public static var defaultVocabFile: URL {
        configDirectory.appendingPathComponent("vocab.txt", isDirectory: false)
    }

    public static var latencyLogURL: URL {
        configDirectory.appendingPathComponent("latency.log", isDirectory: false)
    }

    public static var historyDirectory: URL {
        configDirectory.appendingPathComponent("history", isDirectory: true)
    }

    public static var historyFile: URL {
        historyDirectory.appendingPathComponent("entries.jsonl", isDirectory: false)
    }

    public static var recordingsDirectory: URL {
        configDirectory.appendingPathComponent("recordings", isDirectory: true)
    }

    public static func expandTilde(_ path: String) -> URL {
        let expanded = NSString(string: path).expandingTildeInPath
        return URL(fileURLWithPath: expanded)
    }

    public static func ensureDirectories() throws {
        let fm = FileManager.default
        for dir in [configDirectory, historyDirectory, recordingsDirectory] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
    }
}

public enum ConfigLoader {
    /// Missing config is not an error. Never create directories, write defaults or repair permissions.
    package static func readIfPresent(from url: URL = EchoPaths.configFile) throws -> EchoConfig? {
        do {
            let data = try Data(contentsOf: url)
            let config = try JSONDecoder().decode(EchoConfig.self, from: data)
            // JSONDecoder accepts 20.0 and 2e1 as Int. Only the JSON input boundary
            // can distinguish their representation from an integer token.
            let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            if let number = fields?["silenceAutoStopSeconds"] as? NSNumber,
               ["d", "f"].contains(String(cString: number.objCType)) {
                throw EchoConfig.invalidSilenceTimeout
            }
            return config
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    public static func load(from url: URL = EchoPaths.configFile) throws -> EchoConfig {
        let fm = FileManager.default
        if url == EchoPaths.configFile {
            try EchoPaths.ensureDirectories()
        } else {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        if let config = try readIfPresent(from: url) { return config }
        let defaults = EchoConfig()
        try save(defaults, to: url)
        return defaults
    }

    public static func save(_ config: EchoConfig, to url: URL = EchoPaths.configFile) throws {
        let fm = FileManager.default
        let parent = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: parent.path) {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(config)
        data.append(0x0A)
        func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let temp = parent.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? fm.removeItem(at: temp) }
        guard fchmod(fd, 0o600) == 0 else { throw posixError() }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_mode & 0o7777 == 0o600 else {
            throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: url.path])
        }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard rename(temp.path, url.path) == 0 else { throw posixError() }
    }
}
