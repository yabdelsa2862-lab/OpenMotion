import Foundation
import Speech
import AVFoundation
import Combine

/// A single timed gimbal velocity step executed by the AI Scene Director.
public struct GimbalChoreographyStep: Identifiable, Codable {
    public var id = UUID()
    public let label: String
    public let yawSpeed: Double
    public let pitchSpeed: Double
    public let rollSpeed: Double
    public let durationSeconds: Double

    enum CodingKeys: String, CodingKey {
        case label, yawSpeed, pitchSpeed, rollSpeed, durationSeconds
    }
}

/// Built-in one-tap AI Director camera movements.
public enum CinematicMovePreset: String, CaseIterable, Identifiable {
    case panLeftReveal = "Slow Pan Left"
    case panRightReveal = "Slow Pan Right"
    case craneUpReveal = "Crane Tilt-Up Reveal"
    case orbitSweep = "180° Panorama Sweep"
    case figureEight = "Smooth Figure-8 Drift"
    case dramaticDutch = "Dutch Roll Wave"

    public var id: String { rawValue }

    public var iconName: String {
        switch self {
        case .panLeftReveal: return "arrow.left.circle.fill"
        case .panRightReveal: return "arrow.right.circle.fill"
        case .craneUpReveal: return "arrow.up.circle.fill"
        case .orbitSweep: return "pano.fill"
        case .figureEight: return "infinity.circle.fill"
        case .dramaticDutch: return "rotate.3d.fill"
        }
    }

    public var steps: [GimbalChoreographyStep] {
        switch self {
        case .panLeftReveal:
            return [
                GimbalChoreographyStep(label: "Ease In Left", yawSpeed: -0.25, pitchSpeed: 0.0, rollSpeed: 0.0, durationSeconds: 1.2),
                GimbalChoreographyStep(label: "Cruise Pan Left", yawSpeed: -0.45, pitchSpeed: 0.05, rollSpeed: 0.0, durationSeconds: 2.8),
                GimbalChoreographyStep(label: "Feather Stop", yawSpeed: -0.15, pitchSpeed: 0.0, rollSpeed: 0.0, durationSeconds: 1.0)
            ]
        case .panRightReveal:
            return [
                GimbalChoreographyStep(label: "Ease In Right", yawSpeed: 0.25, pitchSpeed: 0.0, rollSpeed: 0.0, durationSeconds: 1.2),
                GimbalChoreographyStep(label: "Cruise Pan Right", yawSpeed: 0.45, pitchSpeed: 0.05, rollSpeed: 0.0, durationSeconds: 2.8),
                GimbalChoreographyStep(label: "Feather Stop", yawSpeed: 0.15, pitchSpeed: 0.0, rollSpeed: 0.0, durationSeconds: 1.0)
            ]
        case .craneUpReveal:
            return [
                GimbalChoreographyStep(label: "Tilt Down Prep", yawSpeed: 0.0, pitchSpeed: -0.35, rollSpeed: 0.0, durationSeconds: 1.2),
                GimbalChoreographyStep(label: "Rising Reveal", yawSpeed: 0.0, pitchSpeed: 0.42, rollSpeed: 0.0, durationSeconds: 3.2),
                GimbalChoreographyStep(label: "Horizon Settle", yawSpeed: 0.0, pitchSpeed: 0.10, rollSpeed: 0.0, durationSeconds: 0.8)
            ]
        case .orbitSweep:
            return [
                GimbalChoreographyStep(label: "Sweep Left Edge", yawSpeed: -0.55, pitchSpeed: 0.0, rollSpeed: 0.0, durationSeconds: 1.8),
                GimbalChoreographyStep(label: "Panorama Arc Right", yawSpeed: 0.40, pitchSpeed: 0.04, rollSpeed: 0.0, durationSeconds: 4.5),
                GimbalChoreographyStep(label: "Return Center", yawSpeed: -0.35, pitchSpeed: 0.0, rollSpeed: 0.0, durationSeconds: 1.8)
            ]
        case .figureEight:
            return [
                GimbalChoreographyStep(label: "Arc Up-Right", yawSpeed: 0.30, pitchSpeed: 0.22, rollSpeed: 0.0, durationSeconds: 1.6),
                GimbalChoreographyStep(label: "Arc Down-Right", yawSpeed: 0.25, pitchSpeed: -0.22, rollSpeed: 0.0, durationSeconds: 1.6),
                GimbalChoreographyStep(label: "Arc Up-Left", yawSpeed: -0.30, pitchSpeed: 0.22, rollSpeed: 0.0, durationSeconds: 1.6),
                GimbalChoreographyStep(label: "Arc Down-Left", yawSpeed: -0.25, pitchSpeed: -0.22, rollSpeed: 0.0, durationSeconds: 1.6)
            ]
        case .dramaticDutch:
            return [
                GimbalChoreographyStep(label: "Dutch Roll Left", yawSpeed: 0.15, pitchSpeed: 0.05, rollSpeed: -0.40, durationSeconds: 1.8),
                GimbalChoreographyStep(label: "Dutch Roll Right", yawSpeed: -0.15, pitchSpeed: 0.05, rollSpeed: 0.40, durationSeconds: 2.2),
                GimbalChoreographyStep(label: "Level Horizon", yawSpeed: 0.0, pitchSpeed: 0.0, rollSpeed: -0.20, durationSeconds: 1.0)
            ]
        }
    }
}

/// AI Scene Director that orchestrates automated gimbal choreography, voice commands, and Gemini LLM camera scripts.
@MainActor
public final class AISceneDirector: ObservableObject {
    @Published public var isExecutingMove: Bool = false
    @Published public var activeStepLabel: String = "Idle — Ready"
    @Published public var activeStepsQueue: [GimbalChoreographyStep] = []
    @Published public var directorPrompt: String = ""
    @Published public var geminiAPIKey: String = UserDefaults.standard.string(forKey: "GEMINI_API_KEY") ?? "" {
        didSet {
            UserDefaults.standard.set(geminiAPIKey, forKey: "GEMINI_API_KEY")
        }
    }
    @Published public var isListeningVoice: Bool = false
    @Published public var lastVoiceTranscript: String = ""

    /// Current velocity vector output by the AI Director choreography `(yaw, pitch, roll)`
    @Published public var directorYawSpeed: Double = 0.0
    @Published public var directorPitchSpeed: Double = 0.0
    @Published public var directorRollSpeed: Double = 0.0

    public var onActionTriggered: ((DUMLProtocol.GimbalAction) -> Void)?
    public var onToggleTrackingRequested: ((Bool) -> Void)?

    private var choreographyTask: Task<Void, Never>?
    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let audioEngine = AVAudioEngine()
    private var lastHandledTranscript: String = ""
    private var voiceSessionID: Int = 0

    public init() {}

    // MARK: - Execute Choreography Steps

    public func runPreset(_ preset: CinematicMovePreset) {
        executeSteps(preset.steps, title: preset.rawValue)
    }

    public func stopChoreography() {
        choreographyTask?.cancel()
        choreographyTask = nil
        isExecutingMove = false
        activeStepsQueue.removeAll()
        directorYawSpeed = 0.0
        directorPitchSpeed = 0.0
        directorRollSpeed = 0.0
        activeStepLabel = "Idle — Ready"
    }

    public func executeSteps(_ steps: [GimbalChoreographyStep], title: String) {
        stopChoreography()
        guard !steps.isEmpty else { return }

        isExecutingMove = true
        activeStepsQueue = steps

        choreographyTask = Task { @MainActor in
            for step in steps {
                if Task.isCancelled { break }
                activeStepLabel = "\(title): \(step.label)"
                directorYawSpeed = step.yawSpeed
                directorPitchSpeed = step.pitchSpeed
                directorRollSpeed = step.rollSpeed

                let ns = UInt64(max(0.1, step.durationSeconds) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
            }
            if !Task.isCancelled {
                stopChoreography()
            }
        }
    }

    // MARK: - Natural Language Prompt Director (Local + Optional Gemini API)

    public func runNaturalLanguagePrompt(_ promptText: String) {
        let trimmed = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if !geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Task {
                await generateAndRunGeminiChoreography(prompt: trimmed)
            }
        } else {
            let parsedSteps = parsePromptLocally(trimmed)
            executeSteps(parsedSteps, title: "AI Prompt")
        }
    }

    private func parsePromptLocally(_ text: String) -> [GimbalChoreographyStep] {
        let lower = text.lowercased()

        if lower.contains("recenter") || lower.contains("center") || lower.contains("reset") {
            onActionTriggered?(.recenter)
            return [GimbalChoreographyStep(label: "Recenter Gimbal", yawSpeed: 0, pitchSpeed: 0, rollSpeed: 0, durationSeconds: 0.6)]
        }
        if lower.contains("track") || lower.contains("follow me") {
            onToggleTrackingRequested?(true)
            activeStepLabel = "AI ActiveTrack Enabled"
            return []
        }
        if lower.contains("stop") {
            stopChoreography()
            onToggleTrackingRequested?(false)
            return []
        }

        var steps: [GimbalChoreographyStep] = []
        let speedMultiplier: Double = lower.contains("fast") || lower.contains("quick") ? 0.65 : (lower.contains("slow") ? 0.28 : 0.42)

        if lower.contains("left") {
            steps.append(GimbalChoreographyStep(label: "AI Pan Left", yawSpeed: -speedMultiplier, pitchSpeed: 0.0, rollSpeed: 0.0, durationSeconds: 2.5))
        }
        if lower.contains("right") {
            steps.append(GimbalChoreographyStep(label: "AI Pan Right", yawSpeed: speedMultiplier, pitchSpeed: 0.0, rollSpeed: 0.0, durationSeconds: 2.5))
        }
        if lower.contains("up") || lower.contains("reveal") || lower.contains("sky") {
            steps.append(GimbalChoreographyStep(label: "AI Tilt Up Reveal", yawSpeed: 0.0, pitchSpeed: speedMultiplier, rollSpeed: 0.0, durationSeconds: 2.5))
        }
        if lower.contains("down") {
            steps.append(GimbalChoreographyStep(label: "AI Tilt Down", yawSpeed: 0.0, pitchSpeed: -speedMultiplier, rollSpeed: 0.0, durationSeconds: 2.2))
        }
        if lower.contains("sweep") || lower.contains("orbit") || lower.contains("around") {
            steps.append(contentsOf: CinematicMovePreset.orbitSweep.steps)
        }

        if steps.isEmpty {
            steps = CinematicMovePreset.figureEight.steps
        }
        return steps
    }

    private func generateAndRunGeminiChoreography(prompt: String) async {
        activeStepLabel = "Gemini AI planning camera move..."
        let key = geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent?key=\(key)") else {
            let fallback = parsePromptLocally(prompt)
            executeSteps(fallback, title: "AI Director")
            return
        }

        let systemInstruction = """
        You are an AI Cinematographer controlling a 3-axis gimbal.
        Convert the user's camera movement request into a JSON array of steps.
        Return ONLY valid JSON matching this schema:
        [{"label": "Step name", "yawSpeed": 0.0, "pitchSpeed": 0.0, "rollSpeed": 0.0, "durationSeconds": 2.0}]
        where yawSpeed (-1.0 left to +1.0 right), pitchSpeed (-1.0 down to +1.0 up), rollSpeed (-1.0 to +1.0), and durationSeconds (0.5 to 5.0).
        """

        let body: [String: Any] = [
            "contents": [
                ["parts": [["text": "\(systemInstruction)\n\nUser request: \(prompt)"]]]
            ],
            "generationConfig": [
                "responseMimeType": "application/json"
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            if let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let candidates = root["candidates"] as? [[String: Any]],
               let content = candidates.first?["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]],
               let text = parts.first?["text"] as? String,
               let jsonData = text.data(using: .utf8) {
                let decoded = try JSONDecoder().decode([GimbalChoreographyStep].self, from: jsonData)
                if !decoded.isEmpty {
                    executeSteps(decoded, title: "Gemini Shot")
                    return
                }
            }
        } catch {
            // Fall back to local choreographer if offline or key invalid
        }

        let fallback = parsePromptLocally(prompt)
        executeSteps(fallback, title: "AI Director")
    }

    // MARK: - Hands-Free Voice Control

    /// Set by the coordinator: turns a spoken sentence into an action (Apple Intelligence) and returns a reply.
    public var onSpokenCommand: ((String) async -> String)?
    @Published public var voiceReply: String = ""
    private var voiceSilenceTask: Task<Void, Never>?

    public func toggleVoiceControl() {
        if isListeningVoice {
            stopVoiceControl()
        } else {
            startVoiceControl()
        }
    }

    public func startVoiceControl() {
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self = self, status == .authorized else { return }
                self.beginSpeechSession()
            }
        }
    }

    public func stopVoiceControl() {
        voiceSilenceTask?.cancel()
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil
        isListeningVoice = false
    }

    private func beginSpeechSession() {
        stopVoiceControl()
        guard let recognizer = speechRecognizer, recognizer.isAvailable else { return }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        self.recognitionRequest = request

        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers])
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            lastVoiceTranscript = "Mic unavailable"
            return
        }

        lastHandledTranscript = ""
        voiceSessionID += 1
        let sessionID = voiceSessionID
        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            lastVoiceTranscript = "Mic unavailable"
            return
        }
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
            isListeningVoice = true
        } catch {
            return
        }

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self = self else { return }
            if let result = result {
                let spoken = result.bestTranscription.formattedString
                Task { @MainActor in
                    // Ignore late callbacks from a task we already cancelled/replaced.
                    guard self.voiceSessionID == sessionID else { return }
                    self.lastVoiceTranscript = spoken
                    let words = spoken.lowercased()
                    // Partial results re-deliver the same text many times; only act on new text.
                    guard words != self.lastHandledTranscript else { return }
                    self.lastHandledTranscript = words
                    // Wait until you stop talking, then hand the whole sentence to Apple Intelligence.
                    self.voiceSilenceTask?.cancel()
                    self.voiceSilenceTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        guard let self, !Task.isCancelled, self.voiceSessionID == sessionID else { return }
                        let phrase = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !phrase.isEmpty else { return }
                        self.voiceReply = "Thinking…"
                        self.voiceReply = await self.onSpokenCommand?(phrase) ?? ""
                        // Start a clean sentence for the next command.
                        self.stopVoiceControl()
                        self.beginSpeechSession()
                    }
                }
            }
            // Recognition tasks time out (~1 min) or finish; restart so voice stays hands-free.
            if error != nil || result?.isFinal == true {
                Task { @MainActor in
                    guard self.voiceSessionID == sessionID else { return }
                    let wasListening = self.isListeningVoice
                    self.stopVoiceControl()
                    if wasListening {
                        try? await Task.sleep(nanoseconds: 300_000_000)
                        self.beginSpeechSession()
                    }
                }
            }
        }
    }
}
