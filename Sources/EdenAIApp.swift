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

// MARK: - Claude API Client
struct ClaudeClient {
    let apiKey: String
    let model: String = "claude-sonnet-4-5"
    let workspaceId: String? = nil

    private struct MessagePayload: Encodable {
        let model: String
        let max_tokens: Int
        let system: String?
        let messages: [ChatMessage]
    }

    private struct ChatMessage: Codable {
        let role: String
        let content: String
    }

    private struct MessagesResponse: Decodable {
        struct ContentBlock: Decodable {
            let type: String
            let text: String?
        }
        let content: [ContentBlock]
    }

    func ask(_ prompt: String, systemPrompt: String = "You are Eden AI, a calm, concise, helpful home assistant.") async throws -> String {
        guard let url = URL(string: "https://api.anthropic.com/v1/messages") else {
            throw URLError(.badURL)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        if let workspaceId, !workspaceId.isEmpty {
            request.setValue(workspaceId, forHTTPHeaderField: "anthropic-workspace-id")
        }

        let body = MessagePayload(
            model: model,
            max_tokens: 256,
            system: systemPrompt,
            messages: [ChatMessage(role: "user", content: prompt)]
        )
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, (200..<300).contains(httpResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }

        let decoded = try JSONDecoder().decode(MessagesResponse.self, for: data)
        let reply = decoded.content.compactMap(\.text).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return reply.isEmpty ? "The device/item was unavailable, or doesn’t exist." : reply
    }
}

// MARK: - View Model & Voice / Animation Controller
final class EdenViewModel: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published var emotion: EdenEmotion = .idle
    @Published var isSleeping: Bool = false
    @Published var sleepProgress: CGFloat = 0.0
    @Published var joltPhase: Int = 0
    @Published var speechEnabled: Bool = true

    private let soundManager = SoundManager()
    private let claudeClient = ClaudeClient(
        apiKey: ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"] ?? "YOUR_CLAUDE_API_KEY"
    )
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

    override init() {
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
        audioEngine.inputNode.removeTap(onBus: 0)
    }

    private func handleUnavailableOrError(message: String = "The device/item was unavailable, or doesn’t exist.") {
        soundManager.play(.error)
        withAnimation(.easeInOut(duration: 0.45)) {
            self.emotion = .confused
        }
        self.speak(message) {
            withAnimation(.easeInOut(duration: 0.7)) {
                self.emotion = .idle
            }
            self.resetInactivityTimer(after: 5.0)
        }
    }

    // MARK: Assistant Responses & Speech Synthesis
    func processCommand(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            soundManager.play(.confused)
            withAnimation(.easeInOut(duration: 0.45)) {
                self.emotion = .confused
            }
            return
        }

        inactivityTimer?.invalidate()

        withAnimation(.easeInOut(duration: 0.5)) {
            emotion = .thinking
        }

        Task { @MainActor [weak self] in
            guard let self = self else { return }
            do {
                let reply = try await self.claudeClient.ask(trimmed)
                self.soundManager.play(.actionComplete)
                withAnimation(.easeInOut(duration: 0.45)) {
                    self.emotion = .helpful
                }
                self.speak(reply) {
                    withAnimation(.easeInOut(duration: 0.7)) {
                        self.emotion = .idle
                    }
                    self.resetInactivityTimer(after: 5.0)
                }
            } catch {
                self.handleUnavailableOrError()
            }
        }
    }

    func speak(_ text: String, completion: @escaping () -> Void) {
        guard speechEnabled else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                completion()
            }
            return
        }

        stopAudioEngine()
        configureAudioSession()

        speechCompletion = completion
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = 0.48
        utterance.pitchMultiplier = 1.05
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")

        if speechSynthesizer.isSpeaking {
            speechSynthesizer.stopSpeaking(at: .immediate)
        }
        speechSynthesizer.speak(utterance)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.speechCompletion?()
            self.speechCompletion = nil
            self.scheduleRecognitionRestart()
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.speechCompletion?()
            self.speechCompletion = nil
            self.scheduleRecognitionRestart()
        }
    }
}

// MARK: - Main Full-Screen Pitch-Black Display
struct EdenHomeView: View {
    @StateObject private var vm = EdenViewModel()
    @State private var isBlinking = false
    @State private var calmDrift: CGFloat = 0
    @State private var sleepBreath = false
    @State private var zzzRise = false

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            if vm.isSleeping {
                VStack {
                    Spacer()
                    HStack(spacing: 36) {
                        Text("z")
                            .font(.system(size: 28, weight: .medium, design: .rounded))
                            .foregroundColor(.white.opacity(zzzRise ? 0.0 : 0.35))
                            .offset(x: -8, y: zzzRise ? -48 : 0)

                        Text("Z")
                            .font(.system(size: 40, weight: .medium, design: .rounded))
                            .foregroundColor(.white.opacity(zzzRise ? 0.0 : 0.45))
                            .offset(x: 4, y: zzzRise ? -72 : -10)

                        Text("z")
                            .font(.system(size: 24, weight: .medium, design: .rounded))
                            .foregroundColor(.white.opacity(zzzRise ? 0.0 : 0.3))
                            .offset(x: 10, y: zzzRise ? -54 : -4)
                    }
                    .padding(.bottom, 120)
                }
                .onAppear {
                    zzzRise = false
                    withAnimation(.easeInOut(duration: 3.4).repeatForever(autoreverses: false)) {
                        zzzRise = true
                    }
                }
                .onDisappear {
                    zzzRise = false
                }
            }

            HStack(spacing: 84) {
                EdenEyeView(
                    emotion: vm.emotion,
                    isBlinking: isBlinking,
                    sleepProgress: vm.sleepProgress,
                    sleepBreath: sleepBreath,
                    isLeft: true
                )
                EdenEyeView(
                    emotion: vm.emotion,
                    isBlinking: isBlinking,
                    sleepProgress: vm.sleepProgress,
                    sleepBreath: sleepBreath,
                    isLeft: false
                )
            }
            .offset(
                x: vm.emotion == .joltingAwake ? -4 : calmDrift * 4,
                y: vm.emotion == .joltingAwake
                    ? -22
                    : (vm.isSleeping
                        ? (sleepBreath ? 14 : 6)
                        : (10.0 * vm.sleepProgress) + (calmDrift * (1.0 - vm.sleepProgress) * 3))
            )
            .scaleEffect(vm.emotion == .joltingAwake ? 1.14 : 1.0)
            .onChange(of: vm.isSleeping) { sleeping in
                if sleeping {
                    withAnimation(.easeInOut(duration: 2.6).repeatForever(autoreverses: true)) {
                        sleepBreath = true
                    }
                } else {
                    withAnimation(.easeOut(duration: 0.4)) {
                        sleepBreath = false
                    }
                }
            }
            .onAppear {
                startCalmAmbientMotion()
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            vm.userInteracted()
        }
        .onLongPressGesture(minimumDuration: 0.8) {
            vm.toggleSpeech()
        }
    }

    private func startCalmAmbientMotion() {
        withAnimation(.easeInOut(duration: 3.8).repeatForever(autoreverses: true)) {
            calmDrift = 1.0
        }

        Timer.scheduledTimer(withTimeInterval: 4.5, repeats: true) { _ in
            guard vm.emotion == .idle && !vm.isSleeping && vm.sleepProgress == 0 else { return }
            withAnimation(.easeInOut(duration: 0.16)) {
                isBlinking = true
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                withAnimation(.easeInOut(duration: 0.22)) {
                    isBlinking = false
                }
            }
        }
    }
}

// MARK: - Ring Eye Renderer
struct EdenEyeView: View {
    let emotion: EdenEmotion
    let isBlinking: Bool
    let sleepProgress: CGFloat
    let sleepBreath: Bool
    let isLeft: Bool

    var body: some View {
        ZStack {
            switch emotion {
            case .sleeping:
                Path { path in
                    path.addArc(
                        center: CGPoint(x: 56, y: 52),
                        radius: 44,
                        startAngle: .degrees(12),
                        endAngle: .degrees(168),
                        clockwise: false
                    )
                }
                .stroke(
                    Color.white.opacity(sleepBreath ? 0.72 : 0.92),
                    style: StrokeStyle(lineWidth: 14, lineCap: .round)
                )
                .frame(width: 112, height: 112)
                .scaleEffect(y: sleepBreath ? 0.64 : 0.75)

            case .fallingAsleep:
                let clamped = max(0, min(1, sleepProgress))
                let startDeg = 0.0 + (12.0 * clamped)
                let endDeg = 360.0 - (192.0 * clamped)
                let yScale = 1.0 - (0.25 * clamped)

                Path { path in
                    path.addArc(
                        center: CGPoint(x: 56, y: 56),
                        radius: 44,
                        startAngle: .degrees(startDeg),
                        endAngle: .degrees(endDeg),
                        clockwise: false
                    )
                }
                .stroke(
                    Color.white,
                    style: StrokeStyle(lineWidth: 15, lineCap: .round)
                )
                .frame(width: 112, height: 112)
                .scaleEffect(y: yScale)

            case .happy:
                Path { path in
                    path.addArc(
                        center: CGPoint(x: 56, y: 74),
                        radius: 44,
                        startAngle: .degrees(192),
                        endAngle: .degrees(348),
                        clockwise: false
                    )
                }
                .stroke(
                    Color.white,
                    style: StrokeStyle(lineWidth: 15, lineCap: .round)
                )
                .frame(width: 112, height: 112)

            case .confused:
                Circle()
                    .stroke(Color.white, lineWidth: 16)
                    .frame(width: 112, height: 112)
                    .offset(y: isLeft ? -8 : 8)

            default:
                Circle()
                    .stroke(Color.white, lineWidth: emotion == .joltingAwake ? 18 : 16)
                    .frame(width: 112, height: 112)
                    .scaleEffect(
                        x: emotion == .joltingAwake ? 1.08 : 1.0,
                        y: isBlinking ? 0.05 : (emotion == .joltingAwake ? 1.16 : 1.0)
                    )

                if emotion == .thinking || emotion == .listening {
                    Circle()
                        .fill(Color.white.opacity(emotion == .listening ? 0.22 : 0.35))
                        .frame(width: 44, height: 44)
                        .scaleEffect(isBlinking ? 0.85 : 1.08)
                        .animation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true), value: isBlinking)
                }
            }
        }
        .frame(width: 120, height: 120)
    }
}
