import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import SwiftUI
import UIKit

/// 基于 AVPictureInPictureController + AVSampleBufferDisplayLayer 的桌面悬浮窗歌词控制器
/// 关键修复：仅在悬浮窗开启期间运行心跳帧渲染（降低后台功耗），并打通画中画内播控按钮回调。
@MainActor
final class PiPLyricController: NSObject, ObservableObject {
    @Published private(set) var isPiPActive: Bool = false
    @Published private(set) var isPiPPossible: Bool = false
    @Published private(set) var statusText: String = "点击开启"

    let displayLayer = AVSampleBufferDisplayLayer()
    var onTogglePlayback: (() -> Void)?

    private var pipController: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private var activeObservation: NSKeyValueObservation?

    private var lastRenderedLine: String = "灵动歌词悬浮窗"
    private var lastRenderedNext: String = "支持桌面与其他 App 顶层悬浮"
    private var lastAppearance: LyricAppearance = LyricAppearance()
    private var isPlayingState: Bool = true
    private var heartbeatTimer: Timer?
    private var isConfigured = false

    override init() {
        super.init()
        displayLayer.videoGravity = .resizeAspect
        configureTimebase()
    }

    deinit {
        heartbeatTimer?.invalidate()
        possibleObservation?.invalidate()
        activeObservation?.invalidate()
    }

    /// 视图挂载完成后初始化 PiP（确保 AVSampleBufferDisplayLayer 已在视图树中且尺寸有效）
    func prepareIfNeeded() {
        guard !isConfigured else { return }
        isConfigured = true
        activateAudioSession()
        configureTimebase()
        renderLyricFrame(currentLine: lastRenderedLine, nextLine: lastRenderedNext, appearance: lastAppearance)

        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            statusText = "设备不支持画中画"
            return
        }

        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        controller.requiresLinearPlayback = true

        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] ctrl, _ in
            Task { @MainActor in
                self?.isPiPPossible = ctrl.isPictureInPicturePossible
                if ctrl.isPictureInPicturePossible && self?.isPiPActive == false {
                    self?.statusText = "已就绪，点击开启"
                }
            }
        }

        activeObservation = controller.observe(\.isPictureInPictureActive, options: [.initial, .new]) { [weak self] ctrl, _ in
            Task { @MainActor in
                guard let self else { return }
                self.isPiPActive = ctrl.isPictureInPictureActive
                self.statusText = ctrl.isPictureInPictureActive ? "悬浮窗运行中" : "已就绪"
                if ctrl.isPictureInPictureActive {
                    self.startHeartbeat()
                } else {
                    self.stopHeartbeat()
                }
            }
        }

        self.pipController = controller
    }

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
    }

    private func configureTimebase() {
        var timebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase
        )
        if let timebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(timebase, rate: 1.0)
            displayLayer.controlTimebase = timebase
        }
    }

    func togglePiP(currentLine: String, nextLine: String, appearance: LyricAppearance) {
        activateAudioSession()
        prepareIfNeeded()

        guard let controller = pipController else {
            statusText = "画中画未就绪"
            return
        }

        if controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        } else {
            lastRenderedLine = currentLine.isEmpty ? "灵动歌词悬浮窗" : currentLine
            lastRenderedNext = nextLine
            lastAppearance = appearance
            renderLyricFrame(currentLine: lastRenderedLine, nextLine: lastRenderedNext, appearance: lastAppearance)
            startHeartbeat()
            statusText = "正在开启悬浮窗..."
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                guard let self, let ctrl = self.pipController else { return }
                if ctrl.isPictureInPicturePossible {
                    ctrl.startPictureInPicture()
                } else {
                    self.renderLyricFrame(
                        currentLine: self.lastRenderedLine,
                        nextLine: self.lastRenderedNext,
                        appearance: self.lastAppearance
                    )
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        ctrl.startPictureInPicture()
                        if !ctrl.isPictureInPictureActive {
                            self.stopHeartbeat()
                            self.statusText = "请在系统设置开启画中画"
                        }
                    }
                }
            }
        }
    }

    func updateLyric(currentLine: String, nextLine: String, isPlaying: Bool, appearance: LyricAppearance) {
        isPlayingState = isPlaying
        lastRenderedLine = currentLine.isEmpty ? "灵动歌词" : currentLine
        lastRenderedNext = nextLine
        lastAppearance = appearance
        renderLyricFrame(currentLine: lastRenderedLine, nextLine: lastRenderedNext, appearance: lastAppearance)
        pipController?.invalidatePlaybackState()
    }

    private func startHeartbeat() {
        guard heartbeatTimer == nil else { return }
        let t = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.renderLyricFrame(
                    currentLine: self.lastRenderedLine,
                    nextLine: self.lastRenderedNext,
                    appearance: self.lastAppearance
                )
            }
        }
        RunLoop.main.add(t, forMode: .common)
        heartbeatTimer = t
    }

    private func stopHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
    }

    func renderLyricFrame(currentLine: String, nextLine: String, appearance: LyricAppearance) {
        let width = 960
        let height = 260

        guard let pixelBuffer = Self.makePixelBuffer(width: width, height: height) else { return }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let context = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return }

        UIGraphicsPushContext(context)
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1.0, y: -1.0)

        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        UIColor(white: 0.07, alpha: appearance.pipOpacity).setFill()
        UIBezierPath(roundedRect: rect, cornerRadius: 28).fill()

        let accentUIColor = UIColor(Color(hex: appearance.accentColorHex))
        accentUIColor.withAlphaComponent(0.35).setFill()
        UIBezierPath(roundedRect: CGRect(x: 420, y: 18, width: 120, height: 6), cornerRadius: 3).fill()

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail

        let mainFont = UIFont.systemFont(ofSize: CGFloat(appearance.fontSize + 10), weight: .bold)
        let mainAttrs: [NSAttributedString.Key: Any] = [
            .font: mainFont,
            .foregroundColor: UIColor.white,
            .paragraphStyle: paragraph
        ]

        let mainY: CGFloat = appearance.showNextLine && !nextLine.isEmpty ? 64 : 96
        let mainRect = CGRect(x: 36, y: mainY, width: CGFloat(width - 72), height: 74)
        (currentLine as NSString).draw(in: mainRect, withAttributes: mainAttrs)

        if appearance.showNextLine && !nextLine.isEmpty {
            let subFont = UIFont.systemFont(ofSize: CGFloat(max(22, appearance.fontSize - 2)), weight: .medium)
            let subAttrs: [NSAttributedString.Key: Any] = [
                .font: subFont,
                .foregroundColor: accentUIColor.withAlphaComponent(0.92),
                .paragraphStyle: paragraph
            ]
            let subRect = CGRect(x: 44, y: 156, width: CGFloat(width - 88), height: 54)
            (nextLine as NSString).draw(in: subRect, withAttributes: subAttrs)
        }

        UIGraphicsPopContext()

        guard let sampleBuffer = Self.makeSampleBuffer(from: pixelBuffer) else { return }

        if displayLayer.sampleBufferRenderer.status == .failed {
            displayLayer.sampleBufferRenderer.flush()
            configureTimebase()
        }
        displayLayer.sampleBufferRenderer.enqueue(sampleBuffer)
    }

    private static func makePixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        return status == kCVReturnSuccess ? pixelBuffer : nil
    }

    private static func makeSampleBuffer(from pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
        var formatDescription: CMVideoFormatDescription?
        let formatStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard formatStatus == noErr, let formatDescription else { return nil }

        let now = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: now,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sampleBuffer
    }
}

extension PiPLyricController: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.isPiPActive = true
            self.statusText = "悬浮窗运行中"
            self.startHeartbeat()
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.isPiPActive = false
            self.statusText = "已就绪"
            self.stopHeartbeat()
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor in
            self.isPiPActive = false
            self.stopHeartbeat()
            self.statusText = "启动失败: \(error.localizedDescription)"
        }
    }
}

extension PiPLyricController: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        Task { @MainActor in
            if playing != self.isPlayingState {
                self.onTogglePlayback?()
            }
            self.isPlayingState = playing
            pictureInPictureController.invalidatePlaybackState()
        }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: CMTime(seconds: 3600, preferredTimescale: 600))
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}

/// 真实尺寸的内联画中画预览承载层（iOS 真机启动 PiP 的关键条件）
struct PiPHostView: UIViewRepresentable {
    let displayLayer: AVSampleBufferDisplayLayer
    let onReady: () -> Void

    final class ContainerView: UIView {
        weak var displayLayer: AVSampleBufferDisplayLayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            displayLayer?.frame = bounds
        }
    }

    func makeUIView(context: Context) -> ContainerView {
        let view = ContainerView()
        view.backgroundColor = .clear
        view.clipsToBounds = true
        view.layer.cornerRadius = 14
        view.displayLayer = displayLayer
        displayLayer.frame = view.bounds
        view.layer.addSublayer(displayLayer)
        DispatchQueue.main.async {
            onReady()
        }
        return view
    }

    func updateUIView(_ uiView: ContainerView, context: Context) {
        displayLayer.frame = uiView.bounds
    }
}
