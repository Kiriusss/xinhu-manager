import AVFoundation

@MainActor protocol DeskAudioDevice: AnyObject {
    var volume: Float { get set }
    func push(_ pcm: Data) -> Bool
    func stop()
}

/// Playback only. The output route, sample rate and system volume remain under macOS control.
@MainActor final class DeskAudio: DeskAudioDevice {
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var epoch: UInt64 = 0
    private var scheduled = 0
    var volume: Float = 0.6 {
        didSet { player?.volume = volume }
    }

    static func decode(_ pcm: Data) -> AVAudioPCMBuffer? {
        guard (4...16384).contains(pcm.count), pcm.count % 4 == 0,
              let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2) else { return nil }
        let frames = pcm.count / 4
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let channels = buffer.floatChannelData else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        pcm.withUnsafeBytes { bytes in
            for i in 0..<frames {
                let l = bytes.loadUnaligned(fromByteOffset: i * 4, as: Int16.self)
                let r = bytes.loadUnaligned(fromByteOffset: i * 4 + 2, as: Int16.self)
                channels[0][i] = Float(Int16(littleEndian: l)) / 32768
                channels[1][i] = Float(Int16(littleEndian: r)) / 32768
            }
        }
        return buffer
    }

    func push(_ pcm: Data) -> Bool {
        guard let buffer = Self.decode(pcm) else { return false }
        if engine?.isRunning == false { stop() }
        if engine == nil {
            let e = AVAudioEngine()
            let out = e.outputNode.outputFormat(forBus: 0)
            guard out.sampleRate > 0, out.channelCount > 0 else { return false }
            let p = AVAudioPlayerNode()
            p.volume = volume
            e.attach(p)
            e.connect(p, to: e.mainMixerNode, format: buffer.format)
            do { try e.start() } catch { return false }
            engine = e
            player = p
        }
        guard let player else { return false }
        // Keep the queue short even if the playback device stalls.
        let frames = Int(buffer.frameLength)
        guard scheduled + frames <= 9600 else { return true }
        scheduled += frames
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self, epoch] _ in
            Task { @MainActor in
                guard let self, self.epoch == epoch else { return }
                self.scheduled -= frames
            }
        }
        if !player.isPlaying { player.play() }
        return true
    }

    func stop() {
        epoch &+= 1
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        scheduled = 0
    }
}
