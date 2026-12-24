import AVFoundation
import Combine
import CryptoKit
import Foundation
import MediaPlayer
import UIKit
import WidgetKit

enum LyricSourceMode: String, CaseIterable, Identifiable {
    case appleMusic = "Apple Music"
    case localMusic = "本地音乐 (MP3)"

    var id: String { rawValue }
}

struct LocalAudioTrack: Identifiable, Hashable {
    let id: String
    let fileURL: URL
    let title: String
    let artist: String
    let duration: TimeInterval
}

/// 系统单调时钟：设备休眠期间同样递增，且不受用户修改系统时间影响
fileprivate func lyricMonotonicNow() -> TimeInterval {
    TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000
}

/// 核心引擎
///
/// 时间驱动架构：
/// - 歌词进度完全由「本地单调时钟」驱动（10Hz 计算，零 IPC 开销），系统播放器只负责每 0.5s 校准一次。
///   即使 `systemMusicPlayer.currentPlaybackTime` 在后台卡在旧值，歌词也会继续按真实时间推进，绝不冻结。
/// - 切歌识别基于稳定的「歌名 + 歌手」身份，并对切歌瞬间的短暂暂停做 0.6s 防抖。
/// - 搜词在后台线程并行竞速多个歌词源，结果写入内存 + 磁盘缓存。
@MainActor
final class LyricEngine: NSObject, ObservableObject {
    enum WidgetReloadKind {
        case skip
        case deferredPlaceholder
        case normal
        case important
        case immediate
    }

    private static let liveActivityLeadTime: TimeInterval = 0.72
    private static let appLeadTime: TimeInterval = 0.10
    private static let systemSyncInterval: TimeInterval = 0.5
    private static let pauseDebounce: TimeInterval = 0.6
    private static let appearanceStorageKey = "lyric_island_appearance_v1"
    private static let widgetKind = "LyricHomeWidget"

    @Published var sourceMode: LyricSourceMode = .appleMusic
    @Published var currentSong: SongMetadata = SongMetadata(title: "未在播放", artist: "打开 Apple Music 或导入本地 MP3", duration: 1)
    @Published var lines: [LyricLine] = [LyricLine(timestamp: 0, text: "在 Apple Music 播放歌曲，或切到「本地音乐」导入 MP3")]
    @Published var currentLineIndex: Int = 0
    @Published var currentTime: TimeInterval = 0
    @Published var isPlaying: Bool = false
    @Published var appearance: LyricAppearance {
        didSet {
            Self.saveAppearance(appearance)
        }
    }
    @Published var statusBanner: String = ""

    @Published var localTracks: [LocalAudioTrack] = []
    @Published var activeLocalTrack: LocalAudioTrack?

    let liveActivityManager = LiveActivityManager()
    private let backgroundKeeper = BackgroundAudioKeeper()
    private var localAudioPlayer: AVAudioPlayer?
    private var dispatchTimer: DispatchSourceTimer?
    private let timerQueue = DispatchQueue(label: "com.lyricisland.engine.timer", qos: .userInteractive)
    private let snapshotQueue = DispatchQueue(label: "com.lyricisland.engine.snapshot", qos: .utility)

    // MARK: 本地播放时钟
    private var clockAnchorUptime: TimeInterval = lyricMonotonicNow()
    private var clockAnchorSongTime: TimeInterval = 0
    private var clockRunning: Bool = false

    // MARK: 系统播放器校准状态
    private var lastSystemSyncUptime: TimeInterval = 0
    private var systemSyncSuppressedUntil: TimeInterval = 0
    private var lastRawSystemTime: TimeInterval = -1
    private var previousTrackClockTime: TimeInterval = 0
    private var previousTrackDuration: TimeInterval = 0
    private var trackChangeUptime: TimeInterval = 0
    private var notPlayingSinceUptime: TimeInterval?
    private var nilItemSinceUptime: TimeInterval?
    private var currentItemIdentity: String = ""
    private var followUpSyncTask: Task<Void, Never>?

    // MARK: 歌词加载状态
    private var lyricsRequestID = UUID()
    private var lyricFetchTask: Task<Void, Never>?
    private var lyricsReady: Bool = true
    private var placeholderNextLine: String?
    private var currentLyricsKey: String = ""
    private var currentLyricsAliasKey: String?
    private var itemLyricsKey: String = ""
    private var lyricMemoryCache: [String: [LyricLine]] = [:]
    private var prefetchedNextTrackKey: String = ""

    // MARK: 行索引（App 列表 vs 灵动岛提前补偿）
    private var lastSyncedLineIndex: Int = -1
    private var islandLineIndex: Int = 0
    private var lastSyncedIslandLineIndex: Int = -1

    // MARK: 小组件同步
    private var widgetReloadTask: Task<Void, Never>?
    private var widgetConfirmTask: Task<Void, Never>?
    private var lastWidgetReloadUptime: TimeInterval = 0
    private var lastReloadedWidgetStartDate: Date?
    private var lastSnapshotSaveUptime: TimeInterval = 0

    // MARK: 看门狗
    private var lastCommandPollUptime: TimeInterval = 0
    private var lastWatchdogUptime: TimeInterval = 0

    private var cancellables = Set<AnyCancellable>()
    private var notificationObservers: [NSObjectProtocol] = []
    private var hasStartedSystemMusicNotifications = false

    var onLyricChanged: ((String, String, Bool, LyricAppearance) -> Void)?

    // MARK: - 派生状态

    var currentLineText: String {
        guard lines.indices.contains(currentLineIndex) else {
            return currentSong.title
        }
        return lines[currentLineIndex].text
    }

    var nextLineText: String {
        if let placeholder = placeholderNextLine, lines.count <= 1 {
            return placeholder
        }
        let nextIndex = currentLineIndex + 1
        guard lines.indices.contains(nextIndex) else { return "" }
        return lines[nextIndex].text
    }

    private var islandLineText: String {
        guard lines.indices.contains(islandLineIndex) else {
            return currentLineText
        }
        return lines[islandLineIndex].text
    }

    private var islandNextLineText: String {
        if let placeholder = placeholderNextLine, lines.count <= 1 {
            return placeholder
        }
        let nextIndex = islandLineIndex + 1
        guard lines.indices.contains(nextIndex) else { return "" }
        return lines[nextIndex].text
    }

    var progress: Double {
        guard currentSong.duration.isFinite, currentSong.duration > 0, currentTime.isFinite else { return 0 }
        return min(max(currentTime / currentSong.duration, 0), 1)
    }

    private var safeDuration: TimeInterval {
        (currentSong.duration.isFinite && currentSong.duration > 0) ? currentSong.duration : 180
    }

    // MARK: - 生命周期

    override init() {
        self.appearance = Self.loadAppearance()
        super.init()

        liveActivityManager.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        liveActivityManager.stateProvider = { [weak self] in
            self?.makeActivityState()
        }

        loadLocalMusicLibrary()
        setupAppLifecycleObservers()
        setupWidgetDarwinCommandObserver()

        if liveActivityManager.isActive && sourceMode == .appleMusic {
            backgroundKeeper.ensureActive()
            startTimerIfNeeded()
        }

        saveSnapshot()
    }

    deinit {
        dispatchTimer?.cancel()
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        SharedLyricStore.stopObservingCommands(observer: Unmanaged.passUnretained(self).toOpaque())
        if hasStartedSystemMusicNotifications {
            MPMusicPlayerController.systemMusicPlayer.endGeneratingPlaybackNotifications()
        }
    }

    func ensureBackgroundActive() {
        if sourceMode == .appleMusic {
            backgroundKeeper.ensureActive()
        }
        startTimerIfNeeded()
    }

    // MARK: - 本地播放时钟

    private func clockTime() -> TimeInterval {
        let raw = clockRunning
            ? clockAnchorSongTime + (lyricMonotonicNow() - clockAnchorUptime)
            : clockAnchorSongTime
        return min(max(0, raw), safeDuration)
    }

    private func setClock(_ songTime: TimeInterval, running: Bool) {
        clockAnchorUptime = lyricMonotonicNow()
        clockAnchorSongTime = songTime.isFinite ? max(0, songTime) : 0
        clockRunning = running
    }

    // MARK: - 外观持久化

    private static func loadAppearance() -> LyricAppearance {
        if let data = UserDefaults.standard.data(forKey: appearanceStorageKey),
           let decoded = try? JSONDecoder().decode(LyricAppearance.self, from: data) {
            return decoded
        }
        return LyricAppearance()
    }

    private static func saveAppearance(_ value: LyricAppearance) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: appearanceStorageKey)
        }
    }

    // MARK: - App 生命周期与跨进程通知

    private func setupAppLifecycleObservers() {
        let center = NotificationCenter.default

        notificationObservers.append(
            center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    if self.sourceMode == .appleMusic && (self.liveActivityManager.isActive || self.isPlaying) {
                        self.backgroundKeeper.ensureActive()
                        self.startTimerIfNeeded()
                    }
                    // 前台最后一刻立即刷新（无后台配额限制，不等待防抖延时）
                    self.pushUpdate(force: true, widgetReload: .immediate)
                }
            }
        )

        notificationObservers.append(
            center.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.liveActivityManager.attachToExistingActivity()
                    if self.sourceMode == .appleMusic {
                        if self.liveActivityManager.isActive || self.isPlaying {
                            self.backgroundKeeper.ensureActive()
                        }
                        self.syncWithSystemPlayer(ignoreSuppression: true)
                    }
                    self.pushUpdate(force: true, widgetReload: .immediate)
                }
            }
        )

        notificationObservers.append(
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.sourceMode == .appleMusic else { return }
                    self.syncWithSystemPlayer(ignoreSuppression: true)
                    self.scheduleFollowUpSyncs(ignoreSuppression: true)
                }
            }
        )
    }

    private func setupWidgetDarwinCommandObserver() {
        let observer = Unmanaged.passUnretained(self).toOpaque()
        SharedLyricStore.startObservingCommands(observer: observer) { _, observerPtr, _, _, _ in
            guard let observerPtr else { return }
            let engine = Unmanaged<LyricEngine>.fromOpaque(observerPtr).takeUnretainedValue()
            Task { @MainActor in
                engine.handlePendingWidgetCommand()
            }
        }
    }

    private func handlePendingWidgetCommand() {
        guard let cmd = SharedLyricStore.consumeCommand() else { return }
        switch cmd {
        case "togglePlay":
            togglePlay()
        case "nextLine", "nextTrack":
            playNextTrack()
        default:
            break
        }
    }

    private func setupSystemMusicNotificationsIfNeeded() {
        guard !hasStartedSystemMusicNotifications else { return }
        hasStartedSystemMusicNotifications = true

        let player = MPMusicPlayerController.systemMusicPlayer
        player.beginGeneratingPlaybackNotifications()

        let center = NotificationCenter.default
        notificationObservers.append(
            center.addObserver(
                forName: .MPMusicPlayerControllerNowPlayingItemDidChange,
                object: player,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.sourceMode == .appleMusic else { return }
                    self.syncWithSystemPlayer(ignoreSuppression: true)
                    self.scheduleFollowUpSyncs(ignoreSuppression: true)
                }
            }
        )
        notificationObservers.append(
            center.addObserver(
                forName: .MPMusicPlayerControllerPlaybackStateDidChange,
                object: player,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.sourceMode == .appleMusic else { return }
                    self.syncWithSystemPlayer(ignoreSuppression: false)
                    self.scheduleFollowUpSyncs(ignoreSuppression: false)
                }
            }
        )
    }

    /// Apple Music 切歌时 `nowPlayingItem` 常滞后 0.3s~1.5s 才同步，追加多点补检确保捕获新歌
    private func scheduleFollowUpSyncs(
        delays: [TimeInterval] = [0.3, 0.9, 1.8],
        ignoreSuppression: Bool
    ) {
        followUpSyncTask?.cancel()
        followUpSyncTask = Task { @MainActor [weak self] in
            var elapsed: TimeInterval = 0
            for delay in delays {
                let wait = max(0, delay - elapsed)
                elapsed = delay
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                guard !Task.isCancelled, let self, self.sourceMode == .appleMusic else { return }
                self.syncWithSystemPlayer(ignoreSuppression: ignoreSuppression)
            }
        }
    }

    private func configureRemoteCommands(enabled: Bool) {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.removeTarget(nil)
        center.pauseCommand.removeTarget(nil)
        center.togglePlayPauseCommand.removeTarget(nil)
        center.nextTrackCommand.removeTarget(nil)
        center.previousTrackCommand.removeTarget(nil)
        center.changePlaybackPositionCommand.removeTarget(nil)

        center.playCommand.isEnabled = enabled
        center.pauseCommand.isEnabled = enabled
        center.togglePlayPauseCommand.isEnabled = enabled
        center.nextTrackCommand.isEnabled = enabled
        center.previousTrackCommand.isEnabled = enabled
        center.changePlaybackPositionCommand.isEnabled = enabled

        guard enabled else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }

        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self, self.sourceMode == .localMusic, !self.isPlaying else { return }
                self.togglePlay()
            }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self, self.sourceMode == .localMusic, self.isPlaying else { return }
                self.togglePlay()
            }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self, self.sourceMode == .localMusic else { return }
                self.togglePlay()
            }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self, self.sourceMode == .localMusic else { return }
                self.playNextTrack()
            }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self, self.sourceMode == .localMusic else { return }
                self.playPreviousTrack()
            }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let targetTime = posEvent.positionTime
            Task { @MainActor in
                guard let self, self.sourceMode == .localMusic else { return }
                self.seek(to: targetTime)
            }
            return .success
        }
    }

    // MARK: - 模式切换

    func switchMode(_ mode: LyricSourceMode) {
        lyricFetchTask?.cancel()
        lyricsRequestID = UUID()
        followUpSyncTask?.cancel()
        sourceMode = mode
        currentItemIdentity = ""
        itemLyricsKey = ""
        lastSyncedLineIndex = -1
        lastSyncedIslandLineIndex = -1
        notPlayingSinceUptime = nil
        nilItemSinceUptime = nil

        if mode == .appleMusic {
            localAudioPlayer?.pause()
            configureRemoteCommands(enabled: false)
            isPlaying = false
            setClock(0, running: false)
            currentTime = 0
            lyricsReady = true
            placeholderNextLine = nil
            lines = [LyricLine(timestamp: 0, text: "正在读取 Apple Music 当前播放...")]
            currentLineIndex = 0
            islandLineIndex = 0
            if liveActivityManager.isActive {
                backgroundKeeper.ensureActive()
            }
            pushUpdate(force: true)
            requestAppleMusicPermissionAndSync()
        } else {
            backgroundKeeper.stop()
            configureRemoteCommands(enabled: true)
            loadLocalMusicLibrary()
            if let active = activeLocalTrack {
                playLocalTrack(active, autoPlay: false)
            } else if let first = localTracks.first {
                playLocalTrack(first, autoPlay: false)
            } else {
                showEmptyLocalLibrary()
            }
        }
    }

    private func showEmptyLocalLibrary() {
        currentSong = SongMetadata(title: "本地曲库为空", artist: "点击右上角导入 MP3 / M4A", duration: 1)
        isPlaying = false
        setClock(0, running: false)
        currentTime = 0
        lyricsReady = true
        placeholderNextLine = nil
        lines = [LyricLine(timestamp: 0, text: "点击右上角「导入音乐」选择手机里的 MP3 / M4A 文件")]
        currentLineIndex = 0
        islandLineIndex = 0
        lastSyncedLineIndex = -1
        lastSyncedIslandLineIndex = -1
        statusBanner = "支持从「文件」App 导入 MP3 / M4A / WAV / FLAC"
        updateNowPlayingInfo()
        pushUpdate(force: true)
    }

    // MARK: - 播放控制

    func togglePlay() {
        if sourceMode == .appleMusic {
            let player = MPMusicPlayerController.systemMusicPlayer
            let position = clockTime()
            if player.playbackState == .playing {
                player.pause()
                isPlaying = false
                setClock(position, running: false)
            } else {
                player.play()
                isPlaying = true
                setClock(position, running: true)
                backgroundKeeper.ensureActive()
            }
            notPlayingSinceUptime = nil
            // 系统播放状态需要几百毫秒才同步，期间忽略校准，避免状态来回闪烁
            systemSyncSuppressedUntil = lyricMonotonicNow() + 0.9
            currentTime = clockTime()
            startTimerIfNeeded()
            pushUpdate(force: true)
            return
        }

        guard let player = localAudioPlayer else {
            if let track = activeLocalTrack ?? localTracks.first {
                playLocalTrack(track, autoPlay: true)
            }
            return
        }

        if player.isPlaying {
            player.pause()
            isPlaying = false
        } else {
            configurePlaybackAudioSession()
            player.play()
            isPlaying = true
            startTimerIfNeeded()
        }
        setClock(player.currentTime, running: isPlaying)
        updateNowPlayingInfo()
        pushUpdate(force: true)
    }

    func seek(to time: TimeInterval) {
        let clamped = time.isFinite ? min(max(time, 0), safeDuration) : 0
        currentTime = clamped
        setClock(clamped, running: isPlaying)
        lastRawSystemTime = clamped
        if sourceMode == .appleMusic {
            MPMusicPlayerController.systemMusicPlayer.currentPlaybackTime = clamped
            systemSyncSuppressedUntil = lyricMonotonicNow() + 1.0
        } else {
            localAudioPlayer?.currentTime = clamped
            updateNowPlayingInfo()
        }
        updateLineIndices(suppressPush: true)
        pushUpdate(force: true)
    }

    func jumpToLine(index: Int) {
        guard lines.indices.contains(index) else { return }
        seek(to: lines[index].timestamp)
    }

    func playPreviousTrack() {
        if sourceMode == .appleMusic {
            MPMusicPlayerController.systemMusicPlayer.skipToPreviousItem()
            scheduleFollowUpSyncs(delays: [0.15, 0.5, 1.0, 2.0], ignoreSuppression: true)
            return
        }
        guard !localTracks.isEmpty else { return }
        if let active = activeLocalTrack, let idx = localTracks.firstIndex(of: active) {
            let prev = localTracks[(idx - 1 + localTracks.count) % localTracks.count]
            playLocalTrack(prev, autoPlay: true)
        } else if let first = localTracks.first {
            playLocalTrack(first, autoPlay: true)
        }
    }

    func playNextTrack() {
        if sourceMode == .appleMusic {
            MPMusicPlayerController.systemMusicPlayer.skipToNextItem()
            scheduleFollowUpSyncs(delays: [0.15, 0.5, 1.0, 2.0], ignoreSuppression: true)
            return
        }
        guard !localTracks.isEmpty else { return }
        if let active = activeLocalTrack, let idx = localTracks.firstIndex(of: active) {
            let next = localTracks[(idx + 1) % localTracks.count]
            playLocalTrack(next, autoPlay: true)
        } else if let first = localTracks.first {
            playLocalTrack(first, autoPlay: true)
        }
    }

    func toggleLiveActivity() {
        if liveActivityManager.isActive {
            Task { await liveActivityManager.stop() }
        } else {
            ensureBackgroundActive()
            updateLineIndices(suppressPush: true)
            liveActivityManager.start(song: currentSong, state: makeActivityState())
        }
    }

    // MARK: - 本地 MP3 / M4A 曲库管理

    private var localMusicDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("LocalMusic", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    func loadLocalMusicLibrary() {
        let fm = FileManager.default
        let exts: Set<String> = ["mp3", "m4a", "wav", "aac", "flac"]
        guard let urls = try? fm.contentsOfDirectory(at: localMusicDirectory, includingPropertiesForKeys: nil) else {
            return
        }
        let audioFiles = urls.filter { exts.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var tracks: [LocalAudioTrack] = []
        for url in audioFiles {
            let parsed = Self.extractMetadata(from: url)
            tracks.append(LocalAudioTrack(
                id: url.lastPathComponent,
                fileURL: url,
                title: parsed.title,
                artist: parsed.artist,
                duration: parsed.duration
            ))
        }
        localTracks = tracks
    }

    func importLocalAudioFiles(urls: [URL]) {
        var lastImported: LocalAudioTrack?
        for url in urls {
            let granted = url.startAccessingSecurityScopedResource()
            defer { if granted { url.stopAccessingSecurityScopedResource() } }

            let dest = localMusicDirectory.appendingPathComponent(url.lastPathComponent)
            if FileManager.default.fileExists(atPath: dest.path) {
                try? FileManager.default.removeItem(at: dest)
            }
            if (try? FileManager.default.copyItem(at: url, to: dest)) != nil {
                let meta = Self.extractMetadata(from: dest)
                lastImported = LocalAudioTrack(
                    id: dest.lastPathComponent,
                    fileURL: dest,
                    title: meta.title,
                    artist: meta.artist,
                    duration: meta.duration
                )
            }
        }
        loadLocalMusicLibrary()
        sourceMode = .localMusic
        configureRemoteCommands(enabled: true)
        if let track = lastImported {
            playLocalTrack(track, autoPlay: true)
        }
    }

    func deleteLocalTrack(_ track: LocalAudioTrack) {
        let wasActive = (activeLocalTrack == track)
        if wasActive {
            localAudioPlayer?.stop()
            localAudioPlayer = nil
            activeLocalTrack = nil
            isPlaying = false
            lyricFetchTask?.cancel()
            lyricsRequestID = UUID()
        }
        try? FileManager.default.removeItem(at: track.fileURL)
        loadLocalMusicLibrary()

        if wasActive {
            if let next = localTracks.first {
                playLocalTrack(next, autoPlay: false)
            } else {
                currentItemIdentity = ""
                itemLyricsKey = ""
                showEmptyLocalLibrary()
            }
        }
    }

    func playLocalTrack(_ track: LocalAudioTrack, autoPlay: Bool) {
        sourceMode = .localMusic
        backgroundKeeper.stop()
        configurePlaybackAudioSession()
        configureRemoteCommands(enabled: true)
        followUpSyncTask?.cancel()

        do {
            let player = try AVAudioPlayer(contentsOf: track.fileURL)
            player.delegate = self
            player.prepareToPlay()
            localAudioPlayer = player
            activeLocalTrack = track
            prefetchedNextTrackKey = ""

            let duration = max(player.duration, track.duration, 1)
            currentSong = SongMetadata(title: track.title, artist: track.artist, duration: duration)
            currentItemIdentity = "local|\(track.id)"
            itemLyricsKey = Self.lyricCacheKey(title: track.title, artist: track.artist)
            currentTime = 0

            if autoPlay {
                player.play()
                isPlaying = true
                startTimerIfNeeded()
            } else {
                isPlaying = false
            }
            setClock(0, running: autoPlay)

            // 1) 同目录同名 .lrc 文件优先
            let sidecarLRC = track.fileURL.deletingPathExtension().appendingPathExtension("lrc")
            if let raw = try? String(contentsOf: sidecarLRC, encoding: .utf8) {
                let parsed = LRCParser.parse(raw)
                if !parsed.isEmpty {
                    lyricFetchTask?.cancel()
                    lyricsRequestID = UUID()
                    currentLyricsKey = itemLyricsKey
                    currentLyricsAliasKey = nil
                    updateNowPlayingInfo()
                    applyResolvedLyrics(parsed, banner: "已加载本地同名 LRC 歌词（共 \(parsed.count) 行）")
                    return
                }
            }

            // 2) 缓存 / 网络
            updateNowPlayingInfo()
            startLyricsLoad(title: track.title, artist: track.artist, duration: duration)
        } catch {
            statusBanner = "无法播放该音频文件: \(error.localizedDescription)"
        }
    }

    /// 曲末前 15 秒静默预加载下一首本地曲目的歌词，自动切歌时 0ms 换词
    private func prefetchNextLocalTrackLyricsIfNeeded() {
        guard sourceMode == .localMusic,
              isPlaying,
              localTracks.count > 1,
              let active = activeLocalTrack,
              let idx = localTracks.firstIndex(of: active) else {
            return
        }
        let remaining = currentSong.duration - currentTime
        guard remaining > 0 && remaining <= 15.0 else { return }

        let next = localTracks[(idx + 1) % localTracks.count]
        let cacheKey = Self.lyricCacheKey(title: next.title, artist: next.artist)
        guard prefetchedNextTrackKey != cacheKey, lyricMemoryCache[cacheKey] == nil else { return }
        prefetchedNextTrackKey = cacheKey

        let sidecarLRC = next.fileURL.deletingPathExtension().appendingPathExtension("lrc")
        if FileManager.default.fileExists(atPath: sidecarLRC.path) { return }

        let title = next.title
        let artist = next.artist
        let duration = next.duration
        Task { [weak self] in
            var resolved = await LyricDiskCache.load(key: cacheKey)
            if resolved == nil, let result = await LyricSearchService.search(title: title, artist: artist, duration: duration) {
                resolved = result.lines
                LyricDiskCache.save(result.lines, key: cacheKey)
            }
            guard let self, let resolved else { return }
            self.lyricMemoryCache[cacheKey] = resolved
        }
    }

    func importManualLRC(text: String) {
        let parsed = LRCParser.parse(text)
        guard !parsed.isEmpty else { return }
        lyricFetchTask?.cancel()
        lyricsRequestID = UUID()

        // 记住手动导入的歌词：下次播放同一首歌直接使用
        let key = itemLyricsKey.isEmpty ? currentLyricsKey : itemLyricsKey
        if !key.isEmpty {
            lyricMemoryCache[key] = parsed
            LyricDiskCache.save(parsed, key: key)
        }
        applyResolvedLyrics(parsed, banner: "已手动导入 LRC 歌词（共 \(parsed.count) 行）")
    }

    /// 手动指定歌名和歌手重新搜索歌词（不会被下一次系统轮询覆盖）
    func manualSearchLyrics(title: String, artist: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let a = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }

        let manualKey = Self.lyricCacheKey(title: t, artist: a)
        lyricMemoryCache.removeValue(forKey: manualKey)
        LyricDiskCache.remove(key: manualKey)

        // 同时记到原曲目的缓存键下，下次同一首歌自动使用修正后的歌词
        let aliasKey: String? = (!itemLyricsKey.isEmpty && itemLyricsKey != manualKey) ? itemLyricsKey : nil

        currentSong.title = t
        if !a.isEmpty { currentSong.artist = a }
        startLyricsLoad(title: t, artist: a, duration: currentSong.duration, aliasKey: aliasKey, bypassCache: true)
    }

    private func configurePlaybackAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
    }

    private func updateNowPlayingInfo() {
        let info: [String: Any] = [
            MPMediaItemPropertyTitle: currentSong.title,
            MPMediaItemPropertyArtist: currentSong.artist,
            MPMediaItemPropertyPlaybackDuration: currentSong.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private static func extractMetadata(from url: URL) -> (title: String, artist: String, duration: TimeInterval) {
        let asset = AVURLAsset(url: url)
        var title = ""
        var artist = ""
        for item in asset.commonMetadata {
            if item.commonKey == .commonKeyTitle, let v = item.stringValue, !v.isEmpty {
                title = v
            } else if item.commonKey == .commonKeyArtist, let v = item.stringValue, !v.isEmpty {
                artist = v
            }
        }
        let stem = url.deletingPathExtension().lastPathComponent
        if title.isEmpty {
            let parts = stem.components(separatedBy: " - ")
            if parts.count >= 2 {
                title = parts[0].trimmingCharacters(in: .whitespaces)
                if artist.isEmpty {
                    artist = parts[1].trimmingCharacters(in: .whitespaces)
                }
            } else {
                title = stem
            }
        }
        if artist.isEmpty { artist = "本地音乐" }
        let dur = CMTimeGetSeconds(asset.duration)
        return (title, artist, dur.isFinite && dur > 0 ? dur : 180)
    }

    // MARK: - Apple Music 联动

    func requestAppleMusicPermissionAndSync() {
        MPMediaLibrary.requestAuthorization { [weak self] status in
            Task { @MainActor in
                guard let self else { return }
                switch status {
                case .authorized:
                    self.setupSystemMusicNotificationsIfNeeded()
                    self.startTimerIfNeeded()
                    guard self.sourceMode == .appleMusic else { return }
                    self.statusBanner = "已连接 Apple Music"
                    self.syncWithSystemPlayer(ignoreSuppression: true)
                    if self.isPlaying || self.liveActivityManager.isActive {
                        self.backgroundKeeper.ensureActive()
                    }
                default:
                    self.statusBanner = "请在系统设置中开启媒体与 Apple Music 权限"
                }
            }
        }
    }

    /// 稳定的曲目身份：优先使用「歌名 + 歌手」，避免切歌瞬间 persistentID / playbackStoreID 闪变导致重复触发切歌
    private static func trackIdentity(title: String, artist: String, item: MPMediaItem) -> String {
        if !title.isEmpty {
            return "am|\(title.lowercased())|\(artist.lowercased())"
        }
        return "am|pid:\(item.persistentID)|sid:\(item.playbackStoreID)"
    }

    /// 与系统播放器校准（默认每 0.5s 一次，或在系统通知 / 补检时触发）。
    /// 歌词推进本身不依赖这里：系统时间卡住时本地时钟继续走，只在检测到真实跳变时才对齐。
    private func syncWithSystemPlayer(ignoreSuppression: Bool = false) {
        let now = lyricMonotonicNow()
        if !ignoreSuppression && now < systemSyncSuppressedUntil { return }
        lastSystemSyncUptime = now

        let player = MPMusicPlayerController.systemMusicPlayer
        guard let item = player.nowPlayingItem else {
            // 切歌间隙 nowPlayingItem 可能短暂为 nil，防抖 1.5s
            if let since = nilItemSinceUptime {
                if now - since >= 1.5 {
                    if isPlaying {
                        isPlaying = false
                        setClock(clockTime(), running: false)
                        currentTime = clockTime()
                        pushUpdate(force: true)
                    }
                    statusBanner = "当前未检测到 Apple Music 正在播放"
                }
            } else {
                nilItemSinceUptime = now
            }
            return
        }
        nilItemSinceUptime = nil

        let title = (item.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = (item.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawDuration = item.playbackDuration
        // 切歌瞬间若系统返回空占位元数据，等待补检而不误闪“未知歌曲”
        if title.isEmpty && artist.isEmpty && (!rawDuration.isFinite || rawDuration <= 0) {
            scheduleFollowUpSyncs(ignoreSuppression: true)
            return
        }
        let duration = (rawDuration.isFinite && rawDuration > 0 && rawDuration < 86_400)
            ? rawDuration
            : max(currentSong.duration, 180)
        let identity = Self.trackIdentity(title: title, artist: artist, item: item)
        let state = player.playbackState
        let systemPlaying = (state == .playing)
        let rawTime = player.currentPlaybackTime
        let rawValid = rawTime.isFinite && rawTime >= 0 && rawTime < 86_400

        if identity != currentItemIdentity {
            handleSystemTrackChange(
                identity: identity,
                title: title.isEmpty ? "未知歌曲" : title,
                artist: artist,
                duration: duration,
                rawTime: rawTime,
                rawValid: rawValid,
                state: state
            )
            return
        }

        let durationChanged = abs(currentSong.duration - duration) > 2.0
        if abs(currentSong.duration - duration) > 1.0 {
            currentSong.duration = duration
        }

        // 播放状态 0.6s 防抖：Apple Music 切歌 / 缓冲时会短暂报告暂停，不能据此冻结小组件时间轴
        let wasPlaying = isPlaying
        var newPlaying = wasPlaying
        if systemPlaying {
            notPlayingSinceUptime = nil
            newPlaying = true
        } else if wasPlaying {
            let since = notPlayingSinceUptime ?? now
            notPlayingSinceUptime = since
            if now - since >= Self.pauseDebounce {
                newPlaying = false
            }
        } else {
            notPlayingSinceUptime = nil
        }

        let clockBefore = clockTime()
        var timelineJumped = false

        // 切歌后 2.5s 内若系统仍吐出上一首曲末的陈旧时间戳，坚决忽略，防止新歌歌词被拉到结尾卡死
        let isStalePrevTrackTime = rawValid
            && (now - trackChangeUptime) < 2.5
            && rawTime > 5.0
            && (abs(rawTime - previousTrackClockTime) < 8.0
                || (previousTrackDuration > 10 && rawTime >= previousTrackDuration - 8.0))

        if newPlaying {
            if rawValid && !isStalePrevTrackTime {
                let clampedRaw = min(rawTime, duration)
                let rawAdvanced = abs(rawTime - lastRawSystemTime) > 0.01
                if !clockRunning {
                    setClock(clampedRaw, running: true)
                    lastRawSystemTime = rawTime
                } else if rawAdvanced {
                    lastRawSystemTime = rawTime
                    let drift = clampedRaw - clockBefore
                    if drift > 1.0 || drift < -1.5 {
                        // 真实跳变（拖动进度 / 单曲循环回到开头）：立即对齐
                        setClock(clampedRaw, running: true)
                        timelineJumped = true
                    } else if abs(drift) > 0.08 {
                        // 小幅偏差平滑修正，避免歌词来回跳
                        setClock(clockBefore + drift * 0.4, running: true)
                    }
                }
                // 系统时间没变化 = IPC 返回了缓存值：继续按本地时钟推进，绝不冻结
            } else if !clockRunning {
                setClock(clockBefore, running: true)
            }

            // 曲末时间轴回绕但 nowPlayingItem 尚未刷新：追加补检
            if rawValid && !isStalePrevTrackTime && rawTime < 3.0 && clockBefore > max(8.0, duration - 6.0) {
                scheduleFollowUpSyncs(ignoreSuppression: true)
            }
        } else {
            let pausedAt = (rawValid && !isStalePrevTrackTime) ? min(rawTime, duration) : clockBefore
            if clockRunning || abs(pausedAt - clockAnchorSongTime) > 0.3 {
                if abs(pausedAt - clockBefore) > 1.5 { timelineJumped = true }
                setClock(pausedAt, running: false)
            }
            if rawValid && !isStalePrevTrackTime {
                lastRawSystemTime = rawTime
            }
        }

        if newPlaying != wasPlaying {
            isPlaying = newPlaying
            if newPlaying { backgroundKeeper.ensureActive() }
        }
        currentTime = clockTime()

        if newPlaying != wasPlaying || timelineJumped || durationChanged {
            updateLineIndices(suppressPush: true)
            pushUpdate(force: true)
        }
    }

    private func handleSystemTrackChange(
        identity: String,
        title: String,
        artist: String,
        duration: TimeInterval,
        rawTime: TimeInterval,
        rawValid: Bool,
        state: MPMusicPlaybackState
    ) {
        let now = lyricMonotonicNow()
        let hadPreviousTrack = !currentItemIdentity.isEmpty
        let wasPlaying = isPlaying
        let clockBefore = clockTime()
        let prevDuration = currentSong.duration

        currentItemIdentity = identity
        itemLyricsKey = Self.lyricCacheKey(title: title, artist: artist)
        previousTrackClockTime = clockBefore
        previousTrackDuration = prevDuration
        trackChangeUptime = now

        let systemPlaying = (state == .playing)
        // 若上一首正在播放，切歌瞬间的短暂 paused/stopped/interrupted 同样走 0.6s 防抖，不提前冻结时间轴
        let newPlaying = systemPlaying || wasPlaying
        notPlayingSinceUptime = (newPlaying && !systemPlaying) ? now : nil

        // 使用未裁剪的 rawTime 判定陈旧曲末时间戳（防止新歌时长短于旧歌时 min(rawTime, duration) 漏判）
        let isStalePrevTime = hadPreviousTrack && rawValid && rawTime > 5.0
            && (rawTime >= clockBefore - 3.0 || (prevDuration > 10 && rawTime >= prevDuration - 8.0))
        let start: TimeInterval = (!rawValid || isStalePrevTime) ? 0 : min(rawTime, duration)

        currentSong = SongMetadata(title: title, artist: artist.isEmpty ? "未知歌手" : artist, duration: duration)
        if isPlaying != newPlaying { isPlaying = newPlaying }
        setClock(start, running: newPlaying)
        // 统一记录未裁剪的 rawTime，与 syncWithSystemPlayer 保持同一尺度
        lastRawSystemTime = rawValid ? rawTime : -1
        currentTime = start

        if newPlaying { backgroundKeeper.ensureActive() }
        scheduleFollowUpSyncs(ignoreSuppression: true)
        startLyricsLoad(title: title, artist: artist, duration: duration)
    }

    // MARK: - 歌词加载（并行竞速 + 内存 / 磁盘缓存）

    private static func lyricCacheKey(title: String, artist: String) -> String {
        "\(title.lowercased())|\(artist.lowercased())"
    }

    private func startLyricsLoad(
        title: String,
        artist: String,
        duration: TimeInterval,
        aliasKey: String? = nil,
        bypassCache: Bool = false
    ) {
        lyricFetchTask?.cancel()
        let requestID = UUID()
        lyricsRequestID = requestID
        let key = Self.lyricCacheKey(title: title, artist: artist)
        currentLyricsKey = key
        currentLyricsAliasKey = aliasKey
        currentLineIndex = 0
        islandLineIndex = 0
        lastSyncedLineIndex = -1
        lastSyncedIslandLineIndex = -1

        if !bypassCache, let cached = lyricMemoryCache[key], !cached.isEmpty {
            applyLyrics(cached, sourceName: "缓存", requestID: requestID)
            return
        }

        if !bypassCache, let disk = LyricDiskCache.loadSync(key: key), !disk.isEmpty {
            lyricMemoryCache[key] = disk
            applyLyrics(disk, sourceName: "本地缓存", requestID: requestID)
            return
        }

        let displayTitle = title.isEmpty ? currentSong.title : title
        lyricsReady = false
        placeholderNextLine = "正在匹配同步歌词…"
        lines = [LyricLine(timestamp: 0, text: "♪ \(displayTitle)")]
        statusBanner = "正在匹配《\(displayTitle)》同步歌词…"
        updateLineIndices(suppressPush: true)
        // 灵动岛立即切换新歌标题；小组件立即落盘但延迟 1.4s 刷新，避免快搜命中时白耗一次小组件配额
        pushUpdate(force: true, widgetReload: .deferredPlaceholder)

        lyricFetchTask = Task { [weak self] in
            let bgID = self?.beginBackgroundTask("LyricIslandFetchLyrics") ?? .invalid
            defer {
                if bgID != .invalid { UIApplication.shared.endBackgroundTask(bgID) }
            }

            let result = await LyricSearchService.search(title: title, artist: artist, duration: duration)

            guard let self else { return }
            if let result {
                self.lyricMemoryCache[key] = result.lines
            }
            guard !Task.isCancelled, self.lyricsRequestID == requestID else { return }

            if let result {
                self.applyLyrics(result.lines, sourceName: result.sourceName, requestID: requestID)
            } else {
                self.applyLyricsNotFound(title: displayTitle, requestID: requestID)
            }
        }
    }

    private func beginBackgroundTask(_ name: String) -> UIBackgroundTaskIdentifier {
        var identifier: UIBackgroundTaskIdentifier = .invalid
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) {
            if identifier != .invalid {
                UIApplication.shared.endBackgroundTask(identifier)
                identifier = .invalid
            }
        }
        return identifier
    }

    private func applyLyrics(_ parsed: [LyricLine], sourceName: String, requestID: UUID) {
        guard requestID == lyricsRequestID, !parsed.isEmpty else { return }
        lyricMemoryCache[currentLyricsKey] = parsed
        if sourceName != "缓存" && sourceName != "本地缓存" {
            LyricDiskCache.save(parsed, key: currentLyricsKey)
        }
        if let alias = currentLyricsAliasKey {
            lyricMemoryCache[alias] = parsed
            LyricDiskCache.save(parsed, key: alias)
        }
        let widgetHint = SharedLyricStore.isAppGroupAvailable ? "" : " · 未检测到AppGroup"
        applyResolvedLyrics(parsed, banner: "已同步歌词（\(sourceName)，\(parsed.count)行）\(widgetHint)")
    }

    private func applyResolvedLyrics(_ parsed: [LyricLine], banner: String) {
        lyricsReady = true
        placeholderNextLine = nil
        lines = parsed
        lastSyncedLineIndex = -1
        lastSyncedIslandLineIndex = -1
        statusBanner = banner
        updateLineIndices(suppressPush: true)
        pushUpdate(force: true, widgetReload: .important)
    }

    private func applyLyricsNotFound(title: String, requestID: UUID) {
        guard requestID == lyricsRequestID else { return }
        lyricsReady = true
        placeholderNextLine = "未匹配到歌词 · 可在 App 内换词"
        lines = [LyricLine(timestamp: 0, text: "♪ \(title)")]
        lastSyncedLineIndex = -1
        lastSyncedIslandLineIndex = -1
        statusBanner = "未匹配到精准歌词，可点「换词」手动搜索"
        updateLineIndices(suppressPush: true)
        pushUpdate(force: true, widgetReload: .important)
    }

    // MARK: - 定时驱动（10Hz 本地时钟 + 2Hz 系统校准）

    private func startTimerIfNeeded() {
        guard dispatchTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(15))
        timer.setEventHandler { [weak self] in
            Task { @MainActor in
                self?.tick()
            }
        }
        timer.resume()
        dispatchTimer = timer
    }

    private func tick() {
        let now = lyricMonotonicNow()

        if now - lastCommandPollUptime >= 1.0 {
            lastCommandPollUptime = now
            handlePendingWidgetCommand()
        }

        switch sourceMode {
        case .appleMusic:
            if now - lastSystemSyncUptime >= Self.systemSyncInterval {
                syncWithSystemPlayer()
            }
            let t = clockTime()
            if abs(t - currentTime) > 0.001 {
                currentTime = t
            }
        case .localMusic:
            if let player = localAudioPlayer {
                let wasPlaying = isPlaying
                let playing = player.isPlaying
                if playing != wasPlaying { isPlaying = playing }
                currentTime = player.currentTime
                setClock(player.currentTime, running: playing)
                prefetchNextLocalTrackLyricsIfNeeded()
                if playing != wasPlaying {
                    updateNowPlayingInfo()
                    updateLineIndices(suppressPush: true)
                    pushUpdate(force: true)
                }
            }
        }

        updateLineIndices(suppressPush: false)

        if now - lastWatchdogUptime >= 2.0 {
            lastWatchdogUptime = now
            runWatchdogs(now: now)
        }
    }

    private func runWatchdogs(now: TimeInterval) {
        // 1. 灵动岛掉线（被系统重置 / App 重启）后自动重新接管
        if !liveActivityManager.isActive {
            if liveActivityManager.attachToExistingActivity() {
                pushUpdate(force: true, widgetReload: .skip)
            }
        }

        // 2. 后台保活巡检
        if sourceMode == .appleMusic && (liveActivityManager.isActive || isPlaying) {
            backgroundKeeper.ensureActive()
        }

        // 3. 长间奏心跳（25s 无更新时补发一次）
        if liveActivityManager.isActive && isPlaying
            && Date().timeIntervalSince(liveActivityManager.lastUpdateDate) >= 25.0 {
            liveActivityManager.update(state: makeActivityState(), force: true)
        }

        // 4. 小组件时间轴漂移校准
        if isPlaying, lyricsReady, lines.count >= 2, let widgetStart = lastReloadedWidgetStartDate {
            let currentStart = Date().addingTimeInterval(-clockTime())
            if abs(currentStart.timeIntervalSince(widgetStart)) > 0.45
                && now - lastWidgetReloadUptime >= 4.0 {
                requestWidgetReload(important: false)
            }
        }

        // 5. 播放中每 10s 落盘一次快照，保证小组件自发刷新时读到准确数据
        if isPlaying && now - lastSnapshotSaveUptime >= 10.0 {
            saveSnapshot()
        }
    }

    private func matchedLineIndex(for targetTime: TimeInterval) -> Int {
        guard !lines.isEmpty else { return 0 }
        var matched = 0
        for (idx, line) in lines.enumerated() {
            if line.timestamp <= targetTime {
                matched = idx
            } else {
                break
            }
        }
        return matched
    }

    private func updateLineIndices(suppressPush: Bool = false) {
        guard !lines.isEmpty else { return }

        let userOffset = appearance.lyricOffset.isFinite ? appearance.lyricOffset : 0.0
        let appMatched = matchedLineIndex(for: max(0, currentTime + userOffset + Self.appLeadTime))
        let islandMatched = matchedLineIndex(for: max(0, currentTime + userOffset + Self.liveActivityLeadTime))

        if currentLineIndex != appMatched { currentLineIndex = appMatched }
        islandLineIndex = islandMatched

        let appChanged = (appMatched != lastSyncedLineIndex)
        let islandChanged = (islandMatched != lastSyncedIslandLineIndex)
        if appChanged { lastSyncedLineIndex = appMatched }
        if islandChanged { lastSyncedIslandLineIndex = islandMatched }

        guard !suppressPush else { return }

        if islandChanged && liveActivityManager.isActive {
            liveActivityManager.update(state: makeActivityState(), force: false)
        }
        if appChanged {
            onLyricChanged?(currentLineText, nextLineText, isPlaying, appearance)
        }
    }

    // MARK: - 状态分发

    func pushUpdate(force: Bool, widgetReload: WidgetReloadKind? = nil) {
        if liveActivityManager.isActive {
            liveActivityManager.update(state: makeActivityState(), force: force)
        }
        onLyricChanged?(currentLineText, nextLineText, isPlaying, appearance)

        switch widgetReload ?? (force ? .normal : .skip) {
        case .skip:
            break
        case .deferredPlaceholder:
            saveSnapshot()
            scheduleDeferredPlaceholderReload()
        case .normal:
            requestWidgetReload(important: false)
        case .important:
            requestWidgetReload(important: true)
        case .immediate:
            widgetReloadTask?.cancel()
            widgetConfirmTask?.cancel()
            performWidgetReload()
        }
    }

    private func makeActivityState() -> LyricActivityAttributes.ContentState {
        LyricActivityAttributes.ContentState(
            songTitle: currentSong.title,
            artist: currentSong.artist,
            currentLine: islandLineText,
            nextLine: islandNextLineText,
            isPlaying: isPlaying,
            progress: progress,
            accentColorHex: appearance.accentColorHex
        )
    }

    private func makeSnapshot() -> SharedLyricSnapshot {
        let position = clockTime()
        let startDate: Date? = isPlaying ? Date().addingTimeInterval(-position) : nil
        return SharedLyricSnapshot(
            songTitle: currentSong.title,
            artist: currentSong.artist,
            currentLine: currentLineText,
            nextLine: nextLineText,
            isPlaying: isPlaying,
            progress: safeDuration > 0 ? min(max(position / safeDuration, 0), 1) : 0,
            duration: safeDuration,
            playbackStartDate: startDate,
            lines: Array(lines.prefix(300)),
            accentColorHex: appearance.accentColorHex,
            lyricOffset: appearance.lyricOffset,
            updatedAt: Date(),
            lyricsReady: lyricsReady
        )
    }

    private func saveSnapshot() {
        let snapshot = makeSnapshot()
        lastSnapshotSaveUptime = lyricMonotonicNow()
        snapshotQueue.async {
            SharedLyricStore.save(snapshot)
        }
    }

    /// 搜索中占位延迟刷新：若 1.4s 内歌词还未返回，再刷新小组件显示“正在匹配”，否则直接等歌词到位一次刷完
    private func scheduleDeferredPlaceholderReload() {
        widgetReloadTask?.cancel()
        widgetConfirmTask?.cancel()
        widgetReloadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            guard !Task.isCancelled, let self, !self.lyricsReady else { return }
            self.performWidgetReload()
        }
    }

    /// 小组件刷新：合并切歌瞬间连发的状态变化，每首歌通常仅消耗 1 次后台配额；
    /// 仅当刚在 1.5s 内刷过一次（例如先刷了“正在匹配”占位）时，追加一次 2.4s 确认刷新防止被系统合并丢弃。
    private func requestWidgetReload(important: Bool) {
        saveSnapshot()
        let hadRecentReload = (lyricMonotonicNow() - lastWidgetReloadUptime) < 1.5
        let delayNs: UInt64 = important ? 250_000_000 : 300_000_000

        widgetReloadTask?.cancel()
        widgetReloadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self else { return }
            self.performWidgetReload()
        }

        if important && hadRecentReload {
            widgetConfirmTask?.cancel()
            widgetConfirmTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_400_000_000)
                guard !Task.isCancelled, let self else { return }
                self.performWidgetReload()
            }
        }
    }

    private func performWidgetReload() {
        let snapshot = makeSnapshot()
        let now = lyricMonotonicNow()
        lastWidgetReloadUptime = now
        lastSnapshotSaveUptime = now
        lastReloadedWidgetStartDate = snapshot.playbackStartDate
        let kind = Self.widgetKind
        snapshotQueue.async {
            SharedLyricStore.save(snapshot)
            WidgetCenter.shared.reloadTimelines(ofKind: kind)
        }
    }
}

extension LyricEngine: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let handleFinish: @MainActor () -> Void = { [weak self] in
            guard let self, player === self.localAudioPlayer else { return }
            let bgID = self.beginBackgroundTask("LyricIslandLocalAutoNext")
            defer {
                if bgID != .invalid { UIApplication.shared.endBackgroundTask(bgID) }
            }

            if self.localTracks.count > 1 {
                self.playNextTrack()
            } else {
                self.isPlaying = false
                self.currentTime = 0
                self.setClock(0, running: false)
                self.updateNowPlayingInfo()
                self.pushUpdate(force: true)
            }
        }

        if Thread.isMainThread {
            MainActor.assumeIsolated {
                handleFinish()
            }
        } else {
            Task { @MainActor in
                handleFinish()
            }
        }
    }
}

// MARK: - 歌词磁盘缓存（重复播放的歌曲 0ms 出词）

enum LyricDiskCache {
    private static let ioQueue = DispatchQueue(label: "com.lyricisland.lyriccache", qos: .utility)

    private static var directory: URL? {
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = base.appendingPathComponent("LyricCache", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private static func fileURL(for key: String) -> URL? {
        guard !key.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory?.appendingPathComponent("\(digest).json")
    }

    static func loadSync(key: String) -> [LyricLine]? {
        guard let url = fileURL(for: key),
              let data = try? Data(contentsOf: url),
              let lines = try? JSONDecoder().decode([LyricLine].self, from: data),
              !lines.isEmpty else {
            return nil
        }
        return lines
    }

    static func load(key: String) async -> [LyricLine]? {
        loadSync(key: key)
    }

    static func save(_ lines: [LyricLine], key: String) {
        guard !lines.isEmpty, !key.isEmpty else { return }
        ioQueue.async {
            guard let url = fileURL(for: key),
                  let data = try? JSONEncoder().encode(lines) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    static func remove(key: String) {
        ioQueue.async {
            guard let url = fileURL(for: key) else { return }
            try? FileManager.default.removeItem(at: url)
        }
    }
}

// MARK: - 多源歌词搜索（后台线程并行竞速）

struct LyricSearchResult {
    let lines: [LyricLine]
    let sourceName: String
}

private enum LyricSearchEvent {
    case source(Int, [LyricLine]?)
    case grace
    case timeout
}

/// 4 个歌词源同时发起请求：优先级 网易云 > 歌曲宝 > LrcAPI > LRCLIB。
/// 高优先级源命中立即返回；低优先级源先命中时最多再等 1.2s 给高优先级源；整体 9s 超时。
/// 全部在后台线程执行，HTML / JSON 解析不再阻塞主线程的歌词计时。
enum LyricSearchService {
    private static let sourceNames = ["网易云", "歌曲宝", "LrcAPI", "LRCLIB"]

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 9
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    static func search(title: String, artist: String, duration: TimeInterval) async -> LyricSearchResult? {
        let cleanTitle = normalizeQuery(title)
        guard !cleanTitle.isEmpty else { return nil }
        let cleanArtist = (artist == "本地音乐" || artist == "未知歌手") ? "" : normalizeQuery(artist)

        return await withTaskGroup(of: LyricSearchEvent.self) { group -> LyricSearchResult? in
            group.addTask { .source(0, await fetchFromNetEase(title: cleanTitle, artist: cleanArtist, duration: duration)) }
            group.addTask { .source(1, await fetchFromGequbao(title: cleanTitle, artist: cleanArtist)) }
            group.addTask { .source(2, await fetchFromLrcApi(title: cleanTitle, artist: cleanArtist)) }
            group.addTask { .source(3, await fetchFromLRCLIB(title: cleanTitle, artist: cleanArtist, duration: duration)) }
            group.addTask {
                try? await Task.sleep(nanoseconds: 9_000_000_000)
                return .timeout
            }

            var finished = Set<Int>()
            var successes: [Int: [LyricLine]] = [:]
            var graceScheduled = false

            while let event = await group.next() {
                switch event {
                case .source(let index, let lines):
                    finished.insert(index)
                    if let lines, !lines.isEmpty {
                        successes[index] = lines
                    }
                    if let bestIndex = successes.keys.min(), let bestLines = successes[bestIndex] {
                        let higherPriorityDone = (0..<bestIndex).allSatisfy { finished.contains($0) }
                        if higherPriorityDone {
                            group.cancelAll()
                            return LyricSearchResult(lines: bestLines, sourceName: sourceNames[bestIndex])
                        }
                        if !graceScheduled {
                            graceScheduled = true
                            group.addTask {
                                try? await Task.sleep(nanoseconds: 1_200_000_000)
                                return .grace
                            }
                        }
                    } else if finished.count == sourceNames.count {
                        group.cancelAll()
                        return nil
                    }
                case .grace, .timeout:
                    group.cancelAll()
                    if let bestIndex = successes.keys.min(), let bestLines = successes[bestIndex] {
                        return LyricSearchResult(lines: bestLines, sourceName: sourceNames[bestIndex])
                    }
                    if case .timeout = event { return nil }
                }
            }

            if let bestIndex = successes.keys.min(), let bestLines = successes[bestIndex] {
                return LyricSearchResult(lines: bestLines, sourceName: sourceNames[bestIndex])
            }
            return nil
        }
    }

    // MARK: 工具

    private static func normalizeQuery(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            #"\s*\([^)]*(Live|Remix|Version|Ver\.|Feat\.|feat\.|伴奏|纯音乐|Remaster)[^)]*\)"#,
            #"\s*（[^）]*(Live|Remix|现场|伴奏|纯音乐)[^）]*）"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                s = regex.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "")
            }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func formURLEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func matchScore(candidateTitle: String, candidateArtist: String, targetTitle: String, targetArtist: String) -> Int {
        let ct = candidateTitle.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let tt = targetTitle.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let ca = candidateArtist.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let ta = targetArtist.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)

        var score = 0
        if ct == tt {
            score += 100
        } else if ct.contains(tt) || tt.contains(ct) {
            score += 50
        } else {
            return -100
        }

        if !ta.isEmpty {
            if ca == ta {
                score += 80
            } else if ca.contains(ta) || ta.contains(ca) {
                score += 50
            } else {
                score -= 40
            }
        }
        if ct.contains("伴奏") || ct.contains("dj") || ct.contains("翻唱") || ct.contains("live") {
            score -= 25
        }
        return score
    }

    private static func makeRequest(url: URL, referer: String? = nil) -> URLRequest {
        var req = URLRequest(url: url, timeoutInterval: 5.0)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        req.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        if let referer {
            req.setValue(referer, forHTTPHeaderField: "Referer")
        }
        return req
    }

    // MARK: 源 1：网易云音乐（歌名 + 歌手 + 时长评分）
    private static func fetchFromNetEase(title: String, artist: String, duration: TimeInterval) async -> [LyricLine]? {
        guard let searchURL = URL(string: "https://music.163.com/api/search/get/web") else { return nil }
        var req = makeRequest(url: searchURL, referer: "https://music.163.com/")
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let query = artist.isEmpty ? title : "\(title) \(artist)"
        req.httpBody = "s=\(formURLEncode(query))&type=1&limit=10&offset=0".data(using: .utf8)

        guard let (searchData, _) = try? await session.data(for: req),
              let root = try? JSONSerialization.jsonObject(with: searchData) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let songs = result["songs"] as? [[String: Any]],
              !songs.isEmpty else {
            return nil
        }

        let ranked: [(song: [String: Any], score: Int)] = songs.compactMap { song in
            let name = song["name"] as? String ?? ""
            let artistNames = (song["artists"] as? [[String: Any]])?.compactMap { $0["name"] as? String }.joined(separator: " ") ?? ""
            var score = matchScore(candidateTitle: name, candidateArtist: artistNames, targetTitle: title, targetArtist: artist)
            if duration > 10, let durMs = song["duration"] as? Double {
                let diff = abs(durMs / 1000.0 - duration)
                if diff <= 5 { score += 30 }
                else if diff <= 15 { score += 10 }
                else if diff > 45 { score -= 20 }
            }
            return score >= 40 ? (song, score) : nil
        }.sorted { $0.score > $1.score }

        for item in ranked.prefix(3) {
            if Task.isCancelled { return nil }
            guard let songId = item.song["id"] as? Int,
                  let lyricURL = URL(string: "https://music.163.com/api/song/lyric?id=\(songId)&lv=1&tv=-1"),
                  let (lyricData, _) = try? await session.data(for: makeRequest(url: lyricURL, referer: "https://music.163.com/")),
                  let lyricJSON = try? JSONSerialization.jsonObject(with: lyricData) as? [String: Any],
                  let lrcDict = lyricJSON["lrc"] as? [String: Any],
                  let lrcText = lrcDict["lyric"] as? String,
                  !lrcText.isEmpty else {
                continue
            }
            let parsed = LRCParser.parse(lrcText)
            if parsed.count >= 3 {
                return parsed
            }
        }
        return nil
    }

    // MARK: 源 2：歌曲宝（严格匹配链接标题与歌手）
    private static func fetchFromGequbao(title: String, artist: String) async -> [LyricLine]? {
        let query = artist.isEmpty ? title : "\(title) \(artist)"
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let searchURL = URL(string: "https://www.gequbao.com/s/\(encoded)"),
              let (data, _) = try? await session.data(for: makeRequest(url: searchURL, referer: "https://www.gequbao.com/")),
              let html = String(data: data, encoding: .utf8) else {
            return nil
        }

        let anchorPattern = #"<a[^>]*href=["']/music/(\d+)["'][^>]*>([\s\S]*?)</a>"#
        guard let regex = try? NSRegularExpression(pattern: anchorPattern, options: [.caseInsensitive]) else {
            return nil
        }
        let nsHTML = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: nsHTML.length))

        var candidates: [(id: String, score: Int)] = []
        var seen = Set<String>()
        let lowerTitle = title.lowercased()
        let lowerArtist = artist.lowercased()

        for m in matches {
            let mid = nsHTML.substring(with: m.range(at: 1))
            guard seen.insert(mid).inserted else { continue }
            let rawLabel = nsHTML.substring(with: m.range(at: 2))
                .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let lowerLabel = rawLabel.lowercased()

            guard lowerLabel.contains(lowerTitle) else { continue }
            var score = 50
            if !lowerArtist.isEmpty && lowerLabel.contains(lowerArtist) {
                score += 80
            }
            if lowerLabel.contains("伴奏") || lowerLabel.contains("dj") {
                score -= 30
            }
            candidates.append((mid, score))
        }

        for cand in candidates.sorted(by: { $0.score > $1.score }).prefix(3) {
            if Task.isCancelled { return nil }
            guard let detailURL = URL(string: "https://www.gequbao.com/music/\(cand.id)"),
                  let (detailData, _) = try? await session.data(for: makeRequest(url: detailURL, referer: searchURL.absoluteString)),
                  let detailHTML = String(data: detailData, encoding: .utf8) else {
                continue
            }
            if let lrcRaw = extractGequbaoLRC(from: detailHTML) {
                let parsed = LRCParser.parse(lrcRaw)
                if parsed.count >= 3 {
                    return parsed
                }
            }
        }
        return nil
    }

    private static func extractGequbaoLRC(from html: String) -> String? {
        let containerPattern = #"id=["']content-lrc["'][^>]*>([\s\S]*?)</div>"#
        var snippet = html
        if let regex = try? NSRegularExpression(pattern: containerPattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: html, range: NSRange(location: 0, length: (html as NSString).length)) {
            snippet = (html as NSString).substring(with: match.range(at: 1))
        }

        var cleaned = snippet
            .replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "</p>", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "\r\n", with: "\n")

        if cleaned.contains("[00:") && !cleaned.contains("\n") {
            cleaned = cleaned.replacingOccurrences(of: #"(?=\[\d{1,2}:\d{2})"#, with: "\n", options: .regularExpression)
        }
        return cleaned.contains("[") ? cleaned : nil
    }

    // MARK: 源 3：LrcAPI
    private static func fetchFromLrcApi(title: String, artist: String) async -> [LyricLine]? {
        var comp = URLComponents(string: "https://api.lrc.cx/lyrics")
        comp?.queryItems = [
            URLQueryItem(name: "title", value: title),
            URLQueryItem(name: "artist", value: artist)
        ]
        guard let url = comp?.url,
              let (data, response) = try? await session.data(for: makeRequest(url: url)),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let lrcText = String(data: data, encoding: .utf8),
              !lrcText.isEmpty else {
            return nil
        }
        let parsed = LRCParser.parse(lrcText)
        return parsed.count >= 3 ? parsed : nil
    }

    // MARK: 源 4：LRCLIB
    private static func fetchFromLRCLIB(title: String, artist: String, duration: TimeInterval) async -> [LyricLine]? {
        var getComp = URLComponents(string: "https://lrclib.net/api/get")
        getComp?.queryItems = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "duration", value: String(Int(duration)))
        ]
        guard let url = getComp?.url,
              let (data, _) = try? await session.data(for: makeRequest(url: url)),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let synced = json["syncedLyrics"] as? String, !synced.isEmpty else {
            return nil
        }
        let parsed = LRCParser.parse(synced)
        return parsed.isEmpty ? nil : parsed
    }
}
