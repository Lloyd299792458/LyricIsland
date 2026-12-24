import AVFoundation
import Foundation

/// 后台音频保活器（高可靠性次声波防挂起版）：
/// 1) 44.1kHz 标准采样率 + 4秒整周期无缝 16Hz 次声波（amplitude=260, volume=0.025 -> ~-74 dBFS，
///    远低于人耳听觉阈值与手机扬声器频响下限，完全不可闻；但在 16/24-bit 混音中严格非零，
///    彻底避免旧版 0.64 LSB 被硬件混音量化为全零静音从而被 iOS 挂起后台进程的问题）。
/// 2) 监听音频打断、音频路由切换及媒体服务重置，且 ensureActive() 无条件恢复保活。
final class BackgroundAudioKeeper {
    private var player: AVAudioPlayer?
    private var isDesiredActive = false
    private var observers: [NSObjectProtocol] = []

    init() {
        let center = NotificationCenter.default

        observers.append(
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let self, self.isDesiredActive else { return }
                if let info = notification.userInfo,
                   let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                   let type = AVAudioSession.InterruptionType(rawValue: typeVal),
                   type == .ended {
                    self.start()
                }
            }
        )

        observers.append(
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.isDesiredActive else { return }
                self.start()
            }
        )

        observers.append(
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.isDesiredActive else { return }
                self.player = nil
                self.start()
            }
        )
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func start() {
        isDesiredActive = true
        configureAudioSession()
        if player == nil {
            let wavData = Self.makeSubAudibleSineWavData(durationSeconds: 4.0, sampleRate: 44100, frequency: 16.0)
            player = try? AVAudioPlayer(data: wavData)
            player?.numberOfLoops = -1
            player?.volume = 0.025
            player?.prepareToPlay()
        }
        if player?.isPlaying == false {
            player?.play()
        }
    }

    /// 无条件确保后台保活运行中（修复旧版在重接管实时活动时因 isDesiredActive==false 静默跳过的 Bug）
    func ensureActive() {
        if !isDesiredActive || player == nil || player?.isPlaying == false {
            start()
        }
    }

    func stop() {
        isDesiredActive = false
        player?.stop()
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playback,
                mode: .default,
                options: [.mixWithOthers]
            )
            try session.setActive(true)
        } catch {
            print("[BackgroundAudioKeeper] AudioSession 配置失败: \(error.localizedDescription)")
        }
    }

    /// 构造 44.1kHz 整周期 16Hz 次声波 PCM WAV（64 个完整周期，无缝循环无爆音、非全零静音、人耳完全不可闻）
    private static func makeSubAudibleSineWavData(durationSeconds: Double, sampleRate: UInt32, frequency: Double) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let numSamples = UInt32(durationSeconds * Double(sampleRate))
        let dataSize = numSamples * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let chunkSize = 36 + dataSize
        let byteRate = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)

        var data = Data()
        data.append("RIFF".data(using: .ascii)!)
        data.append(withUnsafeBytes(of: chunkSize.littleEndian) { Data($0) })
        data.append("WAVE".data(using: .ascii)!)
        data.append("fmt ".data(using: .ascii)!)
        data.append(withUnsafeBytes(of: UInt32(16).littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: UInt16(1).littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: numChannels.littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: sampleRate.littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: byteRate.littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: blockAlign.littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: bitsPerSample.littleEndian) { Data($0) })
        data.append("data".data(using: .ascii)!)
        data.append(withUnsafeBytes(of: dataSize.littleEndian) { Data($0) })

        var pcm = Data(capacity: Int(dataSize))
        let twoPi = 2.0 * Double.pi
        let sr = Double(sampleRate)
        let amplitude = 260.0
        for i in 0..<Int(numSamples) {
            let phase = twoPi * frequency * Double(i) / sr
            let sample = Int16((sin(phase) * amplitude).rounded())
            pcm.append(withUnsafeBytes(of: sample.littleEndian) { Data($0) })
        }
        data.append(pcm)
        return data
    }
}
