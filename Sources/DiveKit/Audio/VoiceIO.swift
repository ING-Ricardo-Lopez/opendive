import AVFoundation

/// Two-way voice for Live sessions: microphone → 16 kHz PCM16 chunks, and the model's
/// 24 kHz PCM16 voice → speakers. Voice processing is on, so the model does not hear itself
/// through the speakers (echo cancellation) and the user can talk over it.
public final class VoiceIO: @unchecked Sendable {
    public enum VoiceError: Error, CustomStringConvertible {
        case microphoneDenied, engine(String)
        public var description: String {
            switch self {
            case .microphoneDenied: return "Microphone access is off"
            case .engine(let m): return "Couldn’t start voice: \(m)"
            }
        }
    }

    /// Called on an audio thread with ~100 ms of 16 kHz mono PCM16.
    var onRouteChange: (() -> Void)?
    private var routeObserver: NSObjectProtocol?
    public var onSpeechStart: (() -> Void)?
    private var onset = SpeechOnset()
    private var overPlayback = SpeechOnset()
    private var duckedUntil = Date.distantPast
    public var onMicrophone: ((Data) -> Void)?
    /// Input level 0…1, for the UI.
    public var onLevel: ((Float) -> Void)?
    /// Raw microphone buffers (native format), e.g. for on-device recognition.
    public var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    public private(set) var muted = false

    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    private let micFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?
    private var pending = Data()
    private let lock = NSLock()
    private var playbackGeneration = 0
    private var scheduled = 0
    private var quietUntil = Date.distantPast
    public private(set) var running = false
    public private(set) var echoCancellationActive = false

    public init() {}

    public static var permission: String {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return "authorized"; case .denied: return "denied"
        case .restricted: return "restricted"; default: return "notDetermined"
        }
    }

    public static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    /// Whether the model's voice is still playing.
    public var speaking: Bool { lock.lock(); defer { lock.unlock() }; return scheduled > 0 }

    public func start(echoCancellation: Bool = false) async throws {
        guard !running else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw VoiceError.microphoneDenied }
        let processing = echoCancellation || UserDefaults.standard.bool(forKey: "voiceProcessing")
        do {
            try startGraph(processing: processing, configure: configure)
        } catch {
            // Core Audio can still be releasing the failed voice-processing graph.
            guard processing else { throw error }
            engine = AVAudioEngine()
            player = AVAudioPlayerNode()
            try await Task.sleep(for: .milliseconds(450))
            try Task.checkCancellation()
            try configure(processing: false)
        }
    }

    func startGraph(processing: Bool, configure: (Bool) throws -> Void) throws {
        do { try configure(processing) }
        catch {
            guard processing else { throw error }
            // Some devices accept voice processing but reject the graph at start.
            // Retry once with a clean graph and retain the software echo gate.
            engine = AVAudioEngine()
            player = AVAudioPlayerNode()
            try configure(false)
        }
    }

    private func configure(processing: Bool) throws {
        let input = engine.inputNode
        if processing { try input.setVoiceProcessingEnabled(true) }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: outFormat)

        let hw = input.outputFormat(forBus: 0)
        guard hw.sampleRate > 0, let conv = AVAudioConverter(from: hw, to: micFormat) else {
            throw VoiceError.engine("no microphone input")
        }
        converter = conv
        input.installTap(onBus: 0, bufferSize: 2048, format: hw) { [weak self] buffer, _ in
            self?.capture(buffer)
        }
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            engine.stop()
            throw VoiceError.engine(error.localizedDescription)
        }
        echoCancellationActive = input.isVoiceProcessingEnabled
        // Leave headroom to distinguish a nearby speaker from playback on fallback devices.
        player.volume = echoCancellationActive ? 1 : 0.25
        player.play()
        running = true
        routeObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
            object: engine, queue: .main) { [weak self] _ in
            guard let self, self.running else { return }
            self.stop()
            self.onRouteChange?()
        }
    }

    public func stop() {
        guard running else { return }
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver); self.routeObserver = nil }
        engine.inputNode.removeTap(onBus: 0)
        player.stop()
        engine.stop()
        echoCancellationActive = false
        running = false
        lock.lock(); playbackGeneration &+= 1; scheduled = 0; pending.removeAll(); onset = SpeechOnset(); overPlayback = SpeechOnset(); duckedUntil = .distantPast; quietUntil = .distantPast; lock.unlock()
    }

    public func setMuted(_ on: Bool) { muted = on }

    private func capture(_ buffer: AVAudioPCMBuffer) {
        guard let converter else { return }
        if !muted, !speaking { onBuffer?(buffer) }
        if let ch = buffer.floatChannelData?[0] {
            var peak: Float = 0
            for i in stride(from: 0, to: Int(buffer.frameLength), by: 8) { peak = max(peak, abs(ch[i])) }
            onLevel?(min(1, peak * 2))
        }
        let ratio = micFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: micFormat, frameCapacity: capacity) else { return }
        var consumed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if consumed { status.pointee = .noDataNow; return nil }
            consumed = true; status.pointee = .haveData; return buffer
        }
        guard error == nil, out.frameLength > 0, let samples = out.int16ChannelData?[0] else { return }
        let chunk = Data(bytes: samples, count: Int(out.frameLength) * 2)
        lock.lock()
        let now = Date()
        let audio = UnsafeBufferPointer(start: samples, count: Int(out.frameLength))
        let playing = !echoCancellationActive && (scheduled > 0 || now < quietUntil)
        // A sustained, louder voice opens the fallback gate and ducks the local reply.
        let duck = overPlayback.observe(samples: audio, gated: muted || !playing, threshold: 900)
        if duck || (playing && now < duckedUntil && onset.active) { duckedUntil = now.addingTimeInterval(3) }
        let echo = playing && now >= duckedUntil
        let began = onset.observe(samples: audio, gated: muted || echo)
        pending.append(muted || echo ? Data(count: chunk.count) : chunk)
        let ready = pending.count >= 3200 ? pending : nil   // 100 ms
        if ready != nil { pending.removeAll(keepingCapacity: true) }
        lock.unlock()
        if duck {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.running, !self.echoCancellationActive else { return }
                self.lock.lock()
                let active = Date() < self.duckedUntil
                self.lock.unlock()
                guard active else { return }
                self.player.volume = 0
                self.restoreAfterSpeech()
            }
        }
        if began { onSpeechStart?() }
        if let ready { onMicrophone?(ready) }
    }

    private func restoreAfterSpeech() {
        guard running, !echoCancellationActive else { return }
        lock.lock()
        let delay = duckedUntil.timeIntervalSinceNow
        lock.unlock()
        if delay <= 0 { player.volume = 0.25 }
        else { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.restoreAfterSpeech() } }
    }

    /// Plays model audio (24 kHz mono PCM16).
    public func play(_ pcm: Data) {
        guard running else { return }
        let frames = pcm.count / 2
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        let dst = buffer.floatChannelData![0]
        pcm.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            for i in 0..<frames { dst[i] = Float(Int16(littleEndian: src[i])) / 32768 }
        }
        lock.lock(); let generation = playbackGeneration; scheduled += 1; lock.unlock()
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            guard generation == self.playbackGeneration else { self.lock.unlock(); return }
            self.scheduled = max(0, self.scheduled - 1)
            if self.scheduled == 0 { self.quietUntil = Date().addingTimeInterval(0.4) }
            self.lock.unlock()
        }
        if !player.isPlaying { player.play() }
    }

    /// The user talked over the model: drop what is queued.
    public func flush() {
        guard running else { return }
        let wasPlaying = speaking
        player.stop()
        lock.lock()
        playbackGeneration &+= 1
        scheduled = 0
        quietUntil = wasPlaying && Date() >= duckedUntil ? Date().addingTimeInterval(0.4) : .distantPast
        duckedUntil = .distantPast
        lock.unlock()
        if !echoCancellationActive { player.volume = 0.25 }
        player.play()
    }
}

// A sustained rise in local energy freezes input while the remote transcript is in flight.
// Only a subsequent request can authorize further actions.
struct SpeechOnset {
    private var loud = 0
    private var quiet = 0
    private(set) var active = false
    mutating func observe(samples: UnsafeBufferPointer<Int16>, gated: Bool, threshold: Double = 220) -> Bool {
        let power = gated ? 0 : samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        guard power > Double(samples.count) * threshold * threshold else {
            quiet += samples.count
            loud = 0
            if quiet >= 4000 { active = false }
            return false
        }
        quiet = 0
        loud += samples.count
        guard !active, loud >= 1280 else { return false }
        active = true
        return true
    }
}

final class AudioMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks = 0
    private var peak: Int = 0
    func add(_ pcm: Data) {
        var p = 0
        pcm.withUnsafeBytes { raw in
            for v in raw.bindMemory(to: Int16.self) { p = max(p, abs(Int(v))) }
        }
        lock.lock(); chunks += 1; peak = max(peak, p); lock.unlock()
    }
    func take() -> (Int, Int) {
        lock.lock(); defer { chunks = 0; peak = 0; lock.unlock() }
        return (chunks, peak)
    }
}
