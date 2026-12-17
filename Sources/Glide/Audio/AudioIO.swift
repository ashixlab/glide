import AVFoundation

/// Microphone capture -> PCM16 mono chunks at the provider's rate, and
/// PCM16 playback of model speech. Uses voice processing for echo cancellation
/// so the model does not hear itself.
final class AudioIO {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var converter: AVAudioConverter?
    private var inputRate: Double = 24_000
    private var outputFormat: AVAudioFormat?
    private var onChunk: ((Data) -> Void)?
    private(set) var running = false
    var muted = false
    /// Rough "user is speaking" level for the UI.
    var onLevel: ((Float) -> Void)?

    /// True when echo cancellation is on (the model won't hear its own voice).
    private(set) var echoCancelling = false

    func start(inputRate: Double, outputRate: Double, onChunk: @escaping (Data) -> Void) throws {
        stop()
        self.inputRate = inputRate
        self.onChunk = onChunk
        do {
            try configure(voiceProcessing: true, outputRate: outputRate)
        } catch {
            // Some setups (aggregate devices, some headsets) refuse voice processing: run without it.
            teardown()
            try configure(voiceProcessing: false, outputRate: outputRate)
        }
        running = true
    }

    private func configure(voiceProcessing: Bool, outputRate: Double) throws {
        // The output side must exist before voice processing is enabled, or the engine
        // fails to initialise with -10875 (kAudioUnitErr_FailedInitialization).
        _ = engine.outputNode
        _ = engine.mainMixerNode
        let input = engine.inputNode
        if voiceProcessing { try input.setVoiceProcessingEnabled(true) }
        echoCancelling = voiceProcessing

        let hwFormat = input.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw NSError(domain: "Glide.Audio", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone input available"])
        }
        // Voice processing exposes several channels; channel 0 is the cleaned-up voice. Convert mono only.
        let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hwFormat.sampleRate, channels: 1, interleaved: false)!
        let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: inputRate, channels: 1, interleaved: true)!
        converter = AVAudioConverter(from: mono, to: target)

        input.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { [weak self] buf, _ in
            self?.handle(buf, mono: mono, target: target)
        }

        let out = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: outputRate, channels: 1, interleaved: false)!
        outputFormat = out
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: out)
        engine.prepare()
        try engine.start()
        player.play()
    }

    private func teardown() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if engine.attachedNodes.contains(player) { engine.detach(player) }
        try? engine.inputNode.setVoiceProcessingEnabled(false)
        echoCancelling = false
    }

    func stop() {
        guard running else { return }
        player.stop()
        teardown()
        running = false
    }

    private func handle(_ raw: AVAudioPCMBuffer, mono: AVAudioFormat, target: AVAudioFormat) {
        guard let converter, !muted, let src = raw.floatChannelData,
              let buf = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: raw.frameLength) else { return }
        buf.frameLength = raw.frameLength
        buf.floatChannelData![0].update(from: src[0], count: Int(raw.frameLength))
        let ratio = target.sampleRate / buf.format.sampleRate
        let cap = AVAudioFrameCount(Double(buf.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return }
        var fed = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return buf
        }
        guard err == nil, out.frameLength > 0, let ch = out.int16ChannelData else { return }
        let n = Int(out.frameLength)
        var peak: Int16 = 0
        for i in stride(from: 0, to: n, by: 8) { peak = max(peak, abs(ch[0][i] == Int16.min ? Int16.max : ch[0][i])) }
        onLevel?(Float(peak) / Float(Int16.max))
        onChunk?(Data(bytes: ch[0], count: n * 2))
    }

    /// Queue a chunk of PCM16 mono model speech.
    func play(pcm16 data: Data) {
        guard running, let fmt = outputFormat else { return }
        let count = data.count / 2
        guard count > 0, let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(count)) else { return }
        buf.frameLength = AVAudioFrameCount(count)
        data.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            let dst = buf.floatChannelData![0]
            for i in 0..<count { dst[i] = Float(Int16(littleEndian: src[i])) / 32768 }
        }
        player.scheduleBuffer(buf, completionHandler: nil)
        if !player.isPlaying { player.play() }
    }

    /// Barge-in: drop whatever speech is queued.
    func flushPlayback() {
        guard running else { return }
        player.stop()
        player.play()
    }
}
