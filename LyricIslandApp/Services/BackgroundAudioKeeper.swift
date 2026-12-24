import AVFoundation
import Foundation
import UIKit

/// 后台音频保活器：
/// 1) 44.1kHz 无缝 16Hz 次声波（约 -74 dBFS），人耳与扬声器不可闻，但在数字混音中严格非零，
///    避免被 iOS 判定为纯静音而挂起后台进程（挂起后灵动岛 / 小组件都会停止刷新）。
/// 2) 音频被打断（来电 / Siri）时申请后台任务并每秒重试恢复，最多 25 秒，
///    覆盖系统不发送「打断结束」通知的常见情况。
@MainActor
final class BackgroundAudioKeeper {
    private var player: AVAudioPlayer?
    private var isDesiredActive = false
    private var observers: [NSObjectProtocol] = []
    private var recoveryTimer: Timer?
    private var recoveryAttempts = 0
    private var recoveryBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    init() {
        let center = NotificationCenter.default

        observers.append(
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                MainActor.assumeIsolated {
                    guard let self, self.isDesiredActive,
                          let typeValue,
                          let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
                    switch type {
                    case .began:
                        self.beginInterruptionRecovery()
                    case .ended:
                        self.start()
                        if self.player?.isPlaying == true {
                            self.stopInterruptionRecovery()
                        }
                    @unknown default:
                        break
                    }
                }
            }
        )

        observers.append(
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isDesiredActive else { return }
                    self.ensureActive()
                }
            }
        )

        observers.append(
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isDesiredActive else { return }
                    self.player = nil
                    self.start()
                }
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

    /// 无条件确保后台保活运行中
    func ensureActive() {
        if !isDesiredActive || player == nil || player?.isPlaying == false {
            start()
        }
    }

    func stop() {
        isDesiredActive = false
        stopInterruptionRecovery()
        player?.stop()
    }

    // MARK: - 打断恢复

    private func beginInterruptionRecovery() {
        if recoveryBackgroundTask == .invalid {
            recoveryBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "LyricIslandAudioRecovery") { [weak self] in
                MainActor.assumeIsolated {
                    self?.stopInterruptionRecovery()
                }
            }
        }
        recoveryTimer?.invalidate()
        recoveryAttempts = 0
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.recoveryTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        recoveryTimer = timer
    }

    private func recoveryTick() {
        recoveryAttempts += 1
        guard isDesiredActive else {
            stopInterruptionRecovery()
            return
        }
        start()
        if player?.isPlaying == true || recoveryAttempts >= 25 {
            stopInterruptionRecovery()
        }
    }

    private func stopInterruptionRecovery() {
        recoveryTimer?.invalidate()
        recoveryTimer = nil
        recoveryAttempts = 0
        if recoveryBackgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(recoveryBackgroundTask)
            recoveryBackgroundTask = .invalid
        }
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            print("[BackgroundAudioKeeper] AudioSession 配置失败: \(error.localizedDescription)")
        }
    }

    /// 44.1kHz 整周期 16Hz 次声波 PCM WAV（64 个完整周期，无缝循环、无爆音、非全零）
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
