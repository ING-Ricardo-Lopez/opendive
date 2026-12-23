import Foundation

/// Transport boundary for Live-compatible backends and deterministic replay.
public protocol LiveTransport: AnyObject, Sendable {
    var events: AsyncStream<GeminiLive.Event> { get }
    func connect()
    func close(_ reason: String?)
    func sendFrame(_ jpeg: Data, text: String?, turnComplete: Bool)
    func sendAudio(_ pcm: Data)
    func sendText(_ text: String)
    func respond(id: String, output: String, frame: Data?)
}

/// Gemini Live (BidiGenerateContent) client.
///
/// gemini-4-live only answers in AUDIO (TEXT modality is rejected with close code 1007),
/// so the agent acts through one function, `computer(commands)`, and reads the spoken
/// words from outputAudioTranscription. Measured: first tool call ≈0.8 s after the frame.
public final class GeminiLive: LiveTransport, @unchecked Sendable {
    public enum Event: Sendable {
        case ready
        case toolCall(id: String, commands: String, observationID: String)
        case speech(String)
        /// Model voice: 16-bit mono PCM at 24 kHz.
        case audio(Data)
        /// What the user said (input transcription).
        case heard(String)
        /// The user started talking over the model: stop playback.
        case cancelled([String])
        case interrupted
        case turnComplete
        case closed(String)
    }

    public let events: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation
    private let socket: URLSessionWebSocketTask
    private let setup: [String: Any]
    private let lock = NSLock()
    private var closed = false
    private var pendingAudio = 0

    public static let endpoint = URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!

    public init(apiKey: String, model: String, system: String) {
        var request = URLRequest(url: Self.endpoint)
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        socket = URLSession.shared.webSocketTask(with: request)
        socket.maximumMessageSize = 16 << 20
        let tool: [String: Any] = [
            "name": "computer",
            "description": "Run OpenDive commands on the user's Mac, one command per line. Returns the result of every line; a fresh screenshot arrives right before the result.",
            "parameters": ["type": "OBJECT", "required": ["commands", "observationID"],
                           "properties": ["observationID": ["type": "STRING", "description": "Copy the observationID from the latest screenshot message."],
                                          "commands": ["type": "STRING", "description": "Command lines separated by newlines."]]],
        ]
        setup = ["setup": [
            "model": model.hasPrefix("models/") ? model : "models/" + model,
            "generationConfig": Self.generationConfig(),
            "systemInstruction": ["parts": [["text": system]]],
            "outputAudioTranscription": [String: Any](),
            "inputAudioTranscription": [String: Any](),
            // End the user's turn quickly after they stop talking (default waits much longer).
            "realtimeInputConfig": ["automaticActivityDetection": [
                "silenceDurationMs": UserDefaults.standard.object(forKey: "silenceMs") as? Int ?? 350,
                "prefixPaddingMs": 120,
                "endOfSpeechSensitivity": "END_SENSITIVITY_HIGH"]],
            // Images and audio fill the context fast, and every step re-reads all of it:
            // measured 0.8 s at 3k tokens vs 1.8 s at 17k (~1.1k tokens per screenshot).
            // Trim early to keep steps fast (defaults write io.opendive.agent contextTokens -int N).
            "contextWindowCompression": [
                "triggerTokens": UserDefaults.standard.object(forKey: "contextTokens") as? Int ?? 12_000,
                "slidingWindow": ["targetTokens": (UserDefaults.standard.object(forKey: "contextTokens") as? Int ?? 12_000) / 2]],
            "tools": [["functionDeclarations": [tool]]],
        ]]
        (events, continuation) = AsyncStream.makeStream(of: Event.self)
    }

    /// A/B knobs (defaults write io.opendive.agent …): mediaResolution LOW|MEDIUM|HIGH,
    /// thinkingBudget (Int; 0 = no thinking).
    static func generationConfig() -> [String: Any] {
        let d = UserDefaults.standard
        var c: [String: Any] = ["responseModalities": ["AUDIO"],
                                "mediaResolution": "MEDIA_RESOLUTION_" + (d.string(forKey: "mediaResolution") ?? "HIGH")]
        if let budget = d.object(forKey: "thinkingBudget") as? Int { c["thinkingConfig"] = ["thinkingBudget": budget] }
        return c
    }

    public func connect() {
        socket.resume()
        send(setup)
        receive()
    }

    public func close(_ reason: String? = nil) {
        lock.lock(); let was = closed; closed = true; lock.unlock()
        guard !was else { return }
        if let reason { continuation.yield(.closed(reason)) }
        continuation.finish()
        socket.cancel(with: .normalClosure, reason: nil)
    }

    /// Sends a screenshot as a real image turn.
    ///
    /// Do NOT use realtimeInput.video for screenshots: measured on gemini-4-live, a frame sent
    /// that way is effectively invisible ("I cannot view the screenshot", or invented numbers),
    /// while the same JPEG as clientContent inlineData is read exactly.
    public func sendFrame(_ jpeg: Data, text: String? = nil, turnComplete: Bool = false) {
        do { sendPacket(try Self.framePacket(jpeg, text: text, turnComplete: turnComplete)) }
        catch { close("Screenshot encoding failed.") }
    }

    // Standard unwrapped base64 contains no quotes, backslashes or control bytes.
    // Append it directly instead of escaping and copying the largest field as JSON.
    package static func framePacket(_ jpeg: Data, text: String?, turnComplete: Bool) throws -> Data {
        guard !jpeg.isEmpty else { throw InputError("Screenshot encoding failed.") }
        var packet = Data(#"{"clientContent":{"turns":[{"role":"user","parts":[{"inlineData":{"mimeType":"image/jpeg","data":""#.utf8)
        packet.reserveCapacity(256 + 4 * ((jpeg.count + 2) / 3) + (text?.utf8.count ?? 0))
        packet.append(jpeg.base64EncodedData())
        packet.append(contentsOf: #""}}"#.utf8)
        if let text {
            packet.append(0x2C)
            packet.append(try JSONSerialization.data(withJSONObject: ["text": text], options: .withoutEscapingSlashes))
        }
        packet.append(contentsOf: #"]}],"turnComplete":\#(turnComplete)}}"#.utf8)
        return packet
    }

    /// Microphone audio: 16-bit mono PCM at 16 kHz.
    public func sendAudio(_ pcm: Data) {
        // At 16 kHz mono Int16, 64 KB is two seconds of unsent microphone data.
        let accepted = lock.withLock {
            guard !closed, pendingAudio + pcm.count <= 64_000 else { return false }
            pendingAudio += pcm.count
            return true
        }
        guard accepted else { close("Microphone upload stalled. Reconnect to continue."); return }
        send(["realtimeInput": ["audio": ["mimeType": "audio/pcm;rate=16000", "data": pcm.base64EncodedString()]]],
             audioBytes: pcm.count)
    }
    public func sendText(_ text: String) {
        send(["realtimeInput": ["text": text]])
    }
    /// Answers a tool call, then shows the new screenshot with the results.
    ///
    /// Measured on gemini-4-live: an image sent before the toolResponse is never seen, and a
    /// normal toolResponse makes the model answer from the OLD image first. A SILENT response
    /// followed by an image turn makes it act on the new screenshot directly.
    public func respond(id: String, output: String, frame: Data?) {
        guard let frame else {
            send(["toolResponse": ["functionResponses": [["id": id, "name": "computer", "response": ["output": output]]]]])
            return
        }
        // Prepare the follow-up before promising a screenshot in a SILENT response.
        guard let packet = try? Self.framePacket(frame, text: output, turnComplete: true) else {
            close("Screenshot encoding failed.")
            return
        }
        send(["toolResponse": ["functionResponses": [["id": id, "name": "computer",
              "response": ["output": "Commands ran. The results and a new screenshot follow."], "scheduling": "SILENT"]]]])
        sendPacket(packet)
    }

    private func send(_ object: [String: Any], audioBytes: Int = 0) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes) else {
            close("Message encoding failed.")
            return
        }
        sendPacket(data, audioBytes: audioBytes)
    }

    private func sendPacket(_ data: Data, audioBytes: Int = 0) {
        socket.send(.data(data)) { [weak self] error in
            if let self, audioBytes > 0 { self.lock.withLock { self.pendingAudio -= audioBytes } }
            if let error { self?.close("send failed: \(error.localizedDescription)") }
        }
    }

    private func receive() {
        socket.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                let reason = self.socket.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? ""
                self.close(reason.isEmpty ? error.localizedDescription : "Live closed: \(reason.prefix(240))")
            case .success(let message):
                var data = Data()
                if case .data(let d) = message { data = d }
                if case .string(let s) = message { data = Data(s.utf8) }
                self.handle(data)
                self.receive()
            }
        }
    }

    func handle(_ data: Data) {
        guard let packet = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if packet["setupComplete"] != nil { continuation.yield(.ready) }
        let content = packet["serverContent"] as? [String: Any]
        if packet["toolCallCancellation"] != nil || content?["interrupted"] as? Bool == true {
            if let cancellation = packet["toolCallCancellation"] as? [String: Any],
               let ids = cancellation["ids"] as? [String], !ids.isEmpty {
                continuation.yield(.cancelled(ids))
            } else {
                continuation.yield(.interrupted)
            }
            if let t = (content?["inputTranscription"] as? [String: Any])?["text"] as? String, !t.isEmpty {
                continuation.yield(.heard(t))
            }
            return
        }
        if let call = packet["toolCall"] as? [String: Any] {
            let calls = call["functionCalls"] as? [[String: Any]] ?? []
            // The desktop is serial. Reject a parallel packet atomically before any input.
            if calls.count > 1 {
                let ids = calls.compactMap { $0["id"] as? String }
                guard ids.count == calls.count, ids.allSatisfy({ !$0.isEmpty }) else { close("Invalid parallel calls"); return }
                send(["toolResponse": ["functionResponses": ids.map {
                    ["id": $0, "name": "computer", "response": ["output": "Nothing executed. Send one computer call at a time."]]
                }]])
                return
            }
            for f in calls {
                guard f["name"] as? String == "computer",
                      let id = f["id"] as? String, !id.isEmpty,
                      let args = f["args"] as? [String: Any] else {
                    close("Malformed computer call")
                    return
                }
                continuation.yield(.toolCall(id: id,
                                             commands: args["commands"] as? String ?? "",
                                             observationID: args["observationID"] as? String ?? ""))
            }
        }
        if let content {
            for part in (content["modelTurn"] as? [String: Any])?["parts"] as? [[String: Any]] ?? [] {
                if let inline = part["inlineData"] as? [String: Any], (inline["mimeType"] as? String ?? "").hasPrefix("audio/"),
                   let b64 = inline["data"] as? String, let pcm = Data(base64Encoded: b64) {
                    continuation.yield(.audio(pcm))
                }
            }
            if let t = (content["outputTranscription"] as? [String: Any])?["text"] as? String, !t.isEmpty {
                continuation.yield(.speech(t))
            }
            if let t = (content["inputTranscription"] as? [String: Any])?["text"] as? String, !t.isEmpty {
                continuation.yield(.heard(t))
            }
            if content["turnComplete"] as? Bool == true { continuation.yield(.turnComplete) }
        }
        if let away = packet["goAway"] as? [String: Any] {
            close("Live session ending (\(away["timeLeft"] as? String ?? "goAway"))")
        }
    }
}
