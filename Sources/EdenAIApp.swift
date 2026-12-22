import SwiftUI
import AVFoundation
import Speech

@main
struct EdenAIApp: App {
    var body: some Scene {
        WindowGroup {
            EdenHomeView()
                .preferredColorScheme(.dark)
                .statusBarHidden(true)
        }
    }
}

// MARK: - Emotions & Sound Actions
enum EdenEmotion: Equatable {
    case idle
    case fallingAsleep
    case sleeping
    case joltingAwake
    case listening
    case thinking
    case speaking
    case happy
    case helpful
    case empathetic
    case confused
}

enum EdenSoundAction: String {
    case activate = "Activate"
    case actionComplete = "ActionComplete"
    case confused = "Confused"
    case deactivate = "Deactivate"
    case deactivateTimeout = "DeactivateTimeout"
    case error = "Error"
}

final class SoundManager {
    private var player: AVAudioPlayer?
    private let supportedExtensions = ["wav", "m4a", "mp3", "caf"]

    func play(_ action: EdenSoundAction) {
        for ext in supportedExtensions {
            if let url = Bundle.main.url(forResource: action.rawValue, withExtension: ext) {
                do {
                    player = try AVAudioPlayer(contentsOf: url)
                    player?.prepareToPlay()
                    player?.play()
                    return
                } catch {
                    print("Audio playback error for \(action.rawValue).\(ext): \(error.localizedDescription)")
                }
            }
        }

        AudioServicesPlaySystemSound(1057)
    }
}

// MARK: - LLM Provider Abstraction
enum LLMProviderKind: String, CaseIterable, Identifiable {
    case groq
    case cloudflareWorkersAI
    case olala

    var id: String { rawValue }
}

protocol ChatProvider {
    func ask(_ prompt: String, systemPrompt: String) async throws -> String
}

private enum SpokenTextSanitizer {
    static func clean(_ text: String) -> String {
        var result = text
        if let thinkRange = result.range(of: #"<think>[\s\S]*?</think>"#, options: .regularExpression) {
            result.removeSubrange(thinkRange)
        }
        if let finalMarker = result.range(of: "final", options: .caseInsensitive) {
            let tail = String(result[finalMarker.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                result = tail
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Groq Client (OpenAI-Compatible)
struct GroqClient: ChatProvider {
    let apiKey: String
    let model: String

    init(
        apiKey: String = ProcessInfo.processInfo.environment["GROQ_API_KEY"] ?? "",
        model: String = ProcessInfo.processInfo.environment["GROQ_MODEL"] ?? "llama-3.3-70b-versatile"
    ) {
        self.apiKey = apiKey
        self.model = model
    }

    private struct RequestPayload: Encodable {
        let model: String
        let messages: [Message]
        let max_tokens: Int
        let temperature: Double
    }

    private struct Message: Codable {
        let role: String
        let content: String
    }

    private struct ResponsePayload: Decodable {
        struct Choice: Decodable {
            let message: Message
        }
        let choices: [Choice]
    }

    func ask(_ prompt: String, systemPrompt: String) async throws -> String {
        guard !apiKey.isEmpty, let url = URL(string: "https://api.groq.com/openai/v1/chat/completions") else {
            throw URLError(.userAuthenticationRequired)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        let payload = RequestPayload(
            model: model,
            messages: [
                Message(role: "system", content: systemPrompt),
                Message(role: "user", content: prompt)
            ],
            max_tokens: 256,
            temperature: 0.7
        )
        request.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }

        let decoded = try JSONDecoder().decode(ResponsePayload.self, from: data)
        let cleaned = SpokenTextSanitizer.clean(decoded.choices.first?.message.content ?? "")
        return cleaned.isEmpty ? "The device/item was unavailable, or doesn’t exist." : cleaned
    }
}

// MARK: - Cloudflare Workers AI Client
struct CloudflareWorkersAIClient: ChatProvider {
    let accountId: String
    let apiToken: String
    let model: String

    init(
        accountId: String = ProcessInfo.processInfo.environment["CLOUDFLARE_ACCOUNT_ID"] ?? "",
        apiToken: String = ProcessInfo.processInfo.environment["CLOUDFLARE_API_TOKEN"] ?? "",
        model: String = ProcessInfo.processInfo.environment["CLOUDFLARE_MODEL"] ?? "@cf/meta/llama-3.1-8b-instruct"
    ) {
        self.accountId = accountId
        self.apiToken = apiToken
        self.model = model
    }

    private struct RequestPayload: Encodable {
        let messages: [Message]
        let max_tokens: Int
    }

    private struct Message: Codable {
        let role: String
        let content: String
    }

    private struct ResponsePayload: Decodable {
        struct Result: Decodable {
            let response: String?
        }
        let result: Result?
        let success: Bool?
    }

    func ask(_ prompt: String, systemPrompt: String) async throws -> String {
        guard !accountId.isEmpty, !apiToken.isEmpty else {
            throw URLError(.userAuthenticationRequired)
        }

        let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        let urlString = "https://api.cloudflare.com/client/v4/accounts/\(accountId)/ai/run/\(encodedModel)"
        guard let url = URL(string: urlString) else {
            throw URLError(.badURL)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiToken)", forHTTPHeaderField: "Authorization")

        let payload = RequestPayload(
            messages: [
                Message(role: "system", content: systemPrompt),
                Message(role: "user", content: prompt)
            ],
            max_tokens: 256
        )
        request.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }

        let decoded = try JSONDecoder().decode(ResponsePayload.self, from: data)
        if decoded.success == false {
            throw URLError(.badServerResponse)
        }

        let cleaned = SpokenTextSanitizer.clean(decoded.result?.response ?? "")
        return cleaned.isEmpty ? "The device/item was unavailable, or doesn’t exist." : cleaned
    }
}

// MARK: - OVHcloud Olala Client (OpenAI-Compatible)
struct OlalaClient: ChatProvider {
    let apiKey: String
    let baseURL: String = "https://oai.endpoints.kepler.ai.cloud.ovh.net/v1"
    let model: String = "Olala-v1.0-mini-7A1B"

    init(apiKey: String = ProcessInfo.processInfo.environment["OVH_AI_ENDPOINTS_API_KEY"] ?? "") {
        self.apiKey = apiKey
    }

    private struct ChatRequestPayload: Encodable {
        let model: String
        let messages: [ChatMessage]
        let max_tokens: Int
        let temperature: Double
        let top_p: Double
    }

    private struct ChatMessage: Codable {
        let role: String
        let content: String
    }

    private struct ChatCompletionResponse: Decodable {
        struct Choice: Decodable {
            let message: ChatMessage
        }
        let choices: [Choice]
    }

    func ask(_ prompt: String, systemPrompt: String) async throws -> String {
        guard !apiKey.isEmpty, let url = URL(string: "\(baseURL)/chat/completions") else {
            throw URLError(.userAuthenticationRequired)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        let body = ChatRequestPayload(
            model: model,
            messages: [
                ChatMessage(role: "system", content: systemPrompt),
                ChatMessage(role: "user", content: prompt)
            ],
            max_tokens: 256,
            temperature: 0.8,
            top_p: 0.9
        )
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, (200..<300).contains(httpResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }

        let decoded = try JSONDecoder().decode(ChatCompletionResponse.self, from: data)
        let cleaned = SpokenTextSanitizer.clean(decoded.choices.first?.message.content ?? "")
        return cleaned.isEmpty ? "The device/item was unavailable, or doesn’t exist." : cleaned
    }
}

enum ChatProviderFactory {
    static func makeClient(for provider: LLMProviderKind) -> any ChatProvider {
        switch provider {
        case .groq:
            return GroqClient()
        case .cloudflareWorkersAI:
            return CloudflareWorkersAIClient()
        case .olala:
            return OlalaClient()
        }
    }
}

// MARK: - View Model & Voice / Animation Controller
final class EdenViewModel: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published var emotion: EdenEmotion = .idle
    @Published var isSleeping: Bool = false
    @Published var sleepProgress: CGFloat = 0.0
    @Published var joltPhase: Int = 0
    @Published var speechEnabled: Bool = true
    @Published var provider: LLMProviderKind {
        didSet {
            chatClient = ChatProviderFactory.makeClient(for: provider)
        }
    }

    private let soundManager = SoundManager()
    private var chatClient: any ChatProvider
    private let speechSynthesizer = AVSpeechSynthesizer()
    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let audioEngine = AVAudioEngine()

    private var inactivityTimer: Timer?
    private var sleepSettleTimer: Timer?
    private var wakeResetTimer: Timer?
    private var lastWakeWordTrigger = Date.distantPast
    private var speechCompletion: (() -> Void)?
    private var isRestartingRecognition = false

    private let systemPrompt = "You are Eden AI, a calm, concise, helpful home assistant. Reply in plain spoken sentences without markdown or channel tags."

    init(initialProvider: LLMProviderKind = .groq) {
        self.provider = initialProvider
        self.chatClient = ChatProviderFactory.makeClient(for: initialProvider)
        super.init()
        speechSynthesizer.delegate = self
        configureAudioSession()
        requestPermissions()
        resetInactivityTimer()
    }

    deinit {
        inactivityTimer?.invalidate()
        sleepSettleTimer?.invalidate()
        wakeResetTimer?.invalidate()
        stopAudioEngine()
    }

    // MARK: Speech Option Control
    func setSpeechEnabled(_ enabled: Bool) {
        speechEnabled = enabled
        if !enabled && speechSynthesizer.isSpeaking {
            speechSynthesizer.stopSpeaking(at: .immediate)
            speechCompletion?()
            speechCompletion = nil
            scheduleRecognitionRestart()
        }
        resetInactivityTimer()
    }

    func toggleSpeech() {
        let nextState = !speechEnabled
        setSpeechEnabled(nextState)
        soundManager.play(.actionComplete)
        if nextState {
            speak("Speech enabled.") { [weak self] in
                self?.resetInactivityTimer()
            }
        }
    }

    // MARK: Audio Session & Permissions
    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.defaultToSpeaker, .duckOthers, .allowBluetoothHFP]
            )
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            print("Audio session error: \(error.localizedDescription)")
            soundManager.play(.error)
        }
    }

    func requestPermissions() {
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] micGranted in
            SFSpeechRecognizer.requestAuthorization { speechStatus in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if micGranted && speechStatus == .authorized {
                        self.startListeningForWakeWord()
                    } else {
                        print("Permissions not granted — mic: \(micGranted), speech: \(speechStatus.rawValue)")
                        self.soundManager.play(.error)
                    }
                }
            }
        }
    }

    // MARK: Sleep Transition, Deactivate & Wake ("Jolt Awake")
    func resetInactivityTimer(after delay: TimeInterval = 5.0) {
        inactivityTimer?.invalidate()
        inactivityTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            guard !self.speechSynthesizer.isSpeaking, self.emotion != .joltingAwake else {
                self.resetInactivityTimer(after: 3.0)
                return
            }
            self.beginSleepTransition(sound: .deactivateTimeout)
        }
    }

    func deactivateNow() {
        inactivityTimer?.invalidate()
        beginSleepTransition(sound: .deactivate)
    }

    private func beginSleepTransition(sound: EdenSoundAction) {
        guard !isSleeping, emotion != .fallingAsleep else { return }
        sleepSettleTimer?.invalidate()
        soundManager.play(sound)

        withAnimation(.easeInOut(duration: 0.95)) {
            self.emotion = .fallingAsleep
            self.sleepProgress = 1.0
        }

        sleepSettleTimer = Timer.scheduledTimer(withTimeInterval: 0.95, repeats: false) { [weak self] _ in
            guard let self = self, self.emotion == .fallingAsleep else { return }
            withAnimation(.easeInOut(duration: 0.45)) {
                self.isSleeping = true
                self.emotion = .sleeping
            }
        }
    }

    func userInteracted() {
        if isSleeping || emotion == .fallingAsleep {
            joltAwake(listenAfter: false)
        } else {
            resetInactivityTimer()
        }
    }

    func joltAwake(listenAfter: Bool = true) {
        inactivityTimer?.invalidate()
        sleepSettleTimer?.invalidate()
        wakeResetTimer?.invalidate()
        isSleeping = false

        soundManager.play(.activate)

        withAnimation(.interpolatingSpring(mass: 0.45, stiffness: 420, damping: 11, initialVelocity: 8)) {
            self.sleepProgress = 0.0
            self.emotion = .joltingAwake
            self.joltPhase += 1
        }

        wakeResetTimer = Timer.scheduledTimer(withTimeInterval: 0.65, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            withAnimation(.easeInOut(duration: 0.55)) {
                self.emotion = listenAfter ? .listening : .idle
            }
            self.resetInactivityTimer(after: listenAfter ? 7.0 : 5.0)
        }
    }

    // MARK: Speech Recognition (Wake Word & Commands)
    func startListeningForWakeWord() {
        guard !speechSynthesizer.isSpeaking else { return }
        guard let speechRecognizer = speechRecognizer, speechRecognizer.isAvailable else { return }

        stopAudioEngine()
        configureAudioSession()

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        self.recognitionRequest = request

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.recognitionRequest?.append(buffer)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            print("AudioEngine failed to start: \(error.localizedDescription)")
            soundManager.play(.error)
            return
        }

        recognitionTask = speechRecognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self = self else { return }

            if let result = result {
                let transcript = result.bestTranscription.formattedString.lowercased()
                let hasWakeWord = transcript.contains("hey eden") || transcript.contains("eden")

                if hasWakeWord && Date().timeIntervalSince(self.lastWakeWordTrigger) > 1.8 {
                    self.lastWakeWordTrigger = Date()
                    DispatchQueue.main.async {
                        self.handleWakeWordDetected(fullTranscript: transcript)
                    }
                }

                if result.isFinal {
                    DispatchQueue.main.async {
                        self.scheduleRecognitionRestart()
                    }
                }
            }

            if error != nil {
                DispatchQueue.main.async {
                    self.scheduleRecognitionRestart()
                }
            }
        }
    }

    private func handleWakeWordDetected(fullTranscript: String) {
        let cleaned = fullTranscript
            .replacingOccurrences(of: "hey eden", with: "")
            .replacingOccurrences(of: "eden", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if cleaned.contains("sleep") || cleaned.contains("deactivate") || cleaned.contains("go to sleep") {
            deactivateNow()
            scheduleRecognitionRestart()
            return
        }

        if cleaned.contains("mute speech") || cleaned.contains("turn off speech") || cleaned.contains("disable speech") {
            setSpeechEnabled(false)
            soundManager.play(.actionComplete)
            scheduleRecognitionRestart()
            return
        }

        if cleaned.contains("enable speech") || cleaned.contains("turn on speech") || cleaned.contains("speak again") {
            setSpeechEnabled(true)
            soundManager.play(.actionComplete)
            speak("Speech enabled.") { [weak self] in
                self?.resetInactivityTimer()
            }
            return
        }

        if isSleeping || emotion == .fallingAsleep {
            joltAwake(listenAfter: cleaned.isEmpty)
            if !cleaned.isEmpty {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                    self.processCommand(cleaned)
                }
            }
        } else if !cleaned.isEmpty {
            processCommand(cleaned)
        } else {
            soundManager.play(.activate)
            withAnimation(.easeInOut(duration: 0.4)) {
                emotion = .listening
            }
            resetInactivityTimer(after: 6.0)
        }

        scheduleRecognitionRestart()
    }

    private func scheduleRecognitionRestart() {
        guard !isRestartingRecognition, !speechSynthesizer.isSpeaking else { return }
        isRestartingRecognition = true

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self = self else { return }
            self.isRestartingRecognition = false
            if !self.speechSynthesizer.isSpeaking {
                self.startListeningForWakeWord()
            }
        }
    }

    private func stopAudioEngine() {
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil

        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus
