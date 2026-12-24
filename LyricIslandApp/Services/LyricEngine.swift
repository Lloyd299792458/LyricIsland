import AVFoundation
import Combine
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

/// 核心引擎：支持 Apple Music 实时联动 + 本地 MP3/M4A 真实音频播放 + 零延迟提前补偿 + 自动切歌预加载
@MainActor
final class LyricEngine: NSObject, ObservableObject {
    /// 灵动岛 ActivityKit XPC + SpringBoard 渲染流水线默认提前补偿量（秒）
    private static let liveActivityLeadTime: TimeInterval = 0.72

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

    // 双时间基准：App 内滚动列表 vs 灵动岛提前补偿
    private var lastSyncedLineIndex: Int = -1
    private var islandLineIndex: Int = 0
    private var lastSyncedIslandLineIndex: Int = -1

    private var lastTrackedSongKey: String = ""
    private var lastNowPlayingIndex: Int = NSNotFound
    private var nilNowPlayingSince: Date?
    private var prefetchedNextTrackKey: String = ""

    private var lyricCache: [String: [LyricLine]] = [:]
    private var lyricFetchTask: Task<Void, Never>?
    private var pendingWidgetFallbackTask: Task<Void, Never>?
    private var delayedPollTasks: [Task<Void, Never>] = []
    private var cancellables = Set<AnyCancellable>()
    private var notificationObservers: [NSObjectProtocol] = []
    private var hasStartedSystemMusicNotifications = false

    private var lastPollWallDate: Date = Date()
    private var lastWidgetReloadDate: Date = .distantPast
    private var lastWidgetReloadKey: String = ""
    /// 本地单调平滑时钟锚点，消除 Apple Music systemMusicPlayer.currentPlaybackTime 后台 IPC 缓存停顿造成的顿挫延迟
    private var playbackAnchorWallDate: Date?
    private var playbackAnchorSongTime: TimeInterval = 0
    private var lastRawSystemTime: TimeInterval = -1
    private var lastRawSystemTimeAdvancedAt: Date = .distantPast
    /// 记录最近一次下发给小组件的 playbackStartDate，用于检测流媒体缓冲造成的累计漂移并自动重校准
    private var lastReloadedWidgetStartDate: Date?

    private static let appearanceStorageKey = "lyric_island_appearance_v1"

    var onLyricChanged: ((String, String, Bool, LyricAppearance) -> Void)?

    var currentLineText: String {
        guard lines.indices.contains(currentLineIndex) else {
            return currentSong.title
        }
        return lines[currentLineIndex].text
    }

    var nextLineText: String {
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
        let nextIndex = islandLineIndex + 1
        guard lines.indices.contains(nextIndex) else { return "" }
        return lines[nextIndex].text
    }

    var progress: Double {
        guard currentSong.duration.isFinite, currentSong.duration > 0, currentTime.isFinite else { return 0 }
        return min(max(currentTime / currentSong.duration, 0), 1)
    }

    override init() {
        self.appearance = Self.loadAppearance()
        super.init()

        liveActivityManager.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        loadLocalMusicLibrary()
        setupAppLifecycleObservers()
        setupWidgetDarwinCommandObserver()

        // 若重启时自动接管了仍在运行的灵动岛，立即启动后台保活与高精度计时器
        if liveActivityManager.isActive && sourceMode == .appleMusic {
            backgroundKeeper.ensureActive()
            startTimerIfNeeded()
        }

        syncToSharedStoreAndWidget(forceWidgetReload: false)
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

    // MARK: - 生命周期与跨进程通知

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
                    self.pushUpdate(force: true)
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
                        self.pollAppleMusic()
                    }
                    self.pushUpdate(force: true)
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
                    self.pollAppleMusic()
                    self.scheduleFollowUpAppleMusicPolls()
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
                    self.pollAppleMusic()
                    self.scheduleFollowUpAppleMusicPolls()
                }
            }
        )
    }

    /// Apple Music 自动切歌时 `nowPlayingItem` 常滞后 0.3s-1.5s 才同步，追加多点补检确保 100% 捕获新歌
    private func scheduleFollowUpAppleMusicPolls() {
        for t in delayedPollTasks { t.cancel() }
        delayedPollTasks.removeAll()

        let delays: [UInt64] = [300_000_000, 900_000_000, 1_800_000_000]
        for ns in delays {
            let task = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: ns)
                guard !Task.isCancelled, let self, self.sourceMode == .appleMusic else { return }
                self.pollAppleMusic()
            }
            delayedPollTasks.append(task)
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
        pendingWidgetFallbackTask?.cancel()
        sourceMode = mode
        lastTrackedSongKey = ""
        lastNowPlayingIndex = NSNotFound
        lastSyncedLineIndex = -1
        lastSyncedIslandLineIndex = -1

        if mode == .appleMusic {
            localAudioPlayer?.pause()
            configureRemoteCommands(enabled: false)
            isPlaying = false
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
                currentSong = SongMetadata(title: "本地曲库为空", artist: "点击右上角导入 MP3 / M4A", duration: 1)
                lines = [LyricLine(timestamp: 0, text: "点击右上角「导入音乐」选择手机里的 MP3 / M4A 文件")]
                currentTime = 0
                currentLineIndex = 0
                islandLineIndex = 0
                statusBanner = "支持从「文件」App 导入 MP3 / M4A / WAV / FLAC"
                pushUpdate(force: true)
            }
        }
    }

    // MARK: - 播放控制

    func togglePlay() {
        if sourceMode == .appleMusic {
            let player = MPMusicPlayerController.systemMusicPlayer
            if player.playbackState == .playing {
                player.pause()
                isPlaying = false
            } else {
                player.play()
                isPlaying = true
                backgroundKeeper.ensureActive()
            }
            startTimerIfNeeded()
            pushUpdate(force: true)
            return
        }

        if localAudioPlayer == nil {
            if let track = activeLocalTrack ?? localTracks.first {
                playLocalTrack(track, autoPlay: true)
            }
            return
        }

        if let player = localAudioPlayer {
            if player.isPlaying {
                player.pause()
                isPlaying = false
            } else {
                configurePlaybackAudioSession()
                player.play()
                isPlaying = true
                startTimerIfNeeded()
            }
            updateNowPlayingInfo()
            pushUpdate(force: true)
        }
    }

    func seek(to time: TimeInterval) {
        let safeDuration = (currentSong.duration.isFinite && currentSong.duration > 0) ? currentSong.duration : 1
        let clamped = time.isFinite ? min(max(time, 0), safeDuration) : 0
        currentTime = clamped
        playbackAnchorWallDate = isPlaying ? Date() : nil
        playbackAnchorSongTime = clamped
        lastRawSystemTime = clamped
        lastRawSystemTimeAdvancedAt = Date()
        if sourceMode == .appleMusic {
            MPMusicPlayerController.systemMusicPlayer.currentPlaybackTime = clamped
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
            scheduleFollowUpAppleMusicPolls()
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
            scheduleFollowUpAppleMusicPolls()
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
            pushUpdate(force: true)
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
        }
        try? FileManager.default.removeItem(at: track.fileURL)
        loadLocalMusicLibrary()

        if wasActive {
            if let next = localTracks.first {
                playLocalTrack(next, autoPlay: false)
            } else {
                currentSong = SongMetadata(title: "本地曲库为空", artist: "点击右上角导入 MP3 / M4A", duration: 1)
                lines = [LyricLine(timestamp: 0, text: "点击右上角「导入音乐」选择手机里的 MP3 / M4A 文件")]
                currentTime = 0
                currentLineIndex = 0
                islandLineIndex = 0
                lastSyncedLineIndex = -1
                lastSyncedIslandLineIndex = -1
                updateNowPlayingInfo()
                pushUpdate(force: true)
            }
        }
    }

    func playLocalTrack(_ track: LocalAudioTrack, autoPlay: Bool) {
        sourceMode = .localMusic
        backgroundKeeper.stop()
        configurePlaybackAudioSession()
        configureRemoteCommands(enabled: true)
        pendingWidgetFallbackTask?.cancel()

        do {
            let player = try AVAudioPlayer(contentsOf: track.fileURL)
            player.delegate = self
            player.prepareToPlay()
            localAudioPlayer = player
            activeLocalTrack = track
            prefetchedNextTrackKey = ""

            let duration = max(player.duration, track.duration, 1)
            currentSong = SongMetadata(title: track.title, artist: track.artist, duration: duration)
            currentTime = 0
            currentLineIndex = 0
            islandLineIndex = 0
            lastSyncedLineIndex = -1
            lastSyncedIslandLineIndex = -1
            lastTrackedSongKey = "local|\(track.id)|\(track.title)|\(track.artist)"

            if autoPlay {
                player.play()
                isPlaying = true
                startTimerIfNeeded()
            } else {
                isPlaying = false
            }

            // 1) 优先检查同目录同名 .lrc 文件
            let sidecarLRC = track.fileURL.deletingPathExtension().appendingPathExtension("lrc")
            if let raw = try? String(contentsOf: sidecarLRC, encoding: .utf8) {
                let parsed = LRCParser.parse(raw)
                if !parsed.isEmpty {
                    lines = parsed
                    statusBanner = "已加载本地同名 LRC 歌词（共 \(parsed.count) 行）"
                    updateNowPlayingInfo()
                    updateLineIndices(suppressPush: true)
                    pushUpdate(force: true)
                    return
                }
            }

            // 2) 若缓存已有（例如已提前预加载），0ms 立即生效！
            let cacheKey = Self.lyricCacheKey(title: track.title, artist: track.artist)
            if let cached = lyricCache[cacheKey], !cached.isEmpty {
                lines = cached
                let widgetHint = SharedLyricStore.isAppGroupAvailable ? "" : " · 未检测到AppGroup"
                statusBanner = "已同步歌词（缓存，\(cached.count)行）\(widgetHint)"
                updateNowPlayingInfo()
                updateLineIndices(suppressPush: true)
                pushUpdate(force: true)
                return
            }

            // 3) 立即更新灵动岛展示新歌名，但先不浪费小组件刷新配额，等歌词搜到后一次性刷新小组件
            lines = [LyricLine(timestamp: 0, text: "正在为《\(track.title)》匹配同步歌词...")]
            updateNowPlayingInfo()
            pushUpdate(force: true, reloadWidget: false)
            scheduleWidgetFallbackReload()

            let expectedKey = lastTrackedSongKey
            lyricFetchTask?.cancel()
            lyricFetchTask = Task {
                await fetchSyncedLyricsWithBackgroundProtection(
                    title: track.title,
                    artist: track.artist,
                    duration: duration,
                    expectedSongKey: expectedKey
                )
            }
        } catch {
            statusBanner = "无法播放该音频文件: \(error.localizedDescription)"
        }
    }

    /// 歌曲结束前 15 秒静默预加载下一首本地曲目的歌词，自动切歌时 0ms 无缝换词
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
        guard prefetchedNextTrackKey != cacheKey, lyricCache[cacheKey] == nil else { return }
        prefetchedNextTrackKey = cacheKey

        // 若本地已有同名 .lrc 无需网络请求
        let sidecarLRC = next.fileURL.deletingPathExtension().appendingPathExtension("lrc")
        if FileManager.default.fileExists(atPath: sidecarLRC.path) { return }

        Task {
            if let fetched = await resolveLyricsFromAllSources(title: next.title, artist: next.artist, duration: next.duration) {
                self.lyricCache[cacheKey] = fetched
            }
        }
    }

    func importManualLRC(text: String) {
        let parsed = LRCParser.parse(text)
        guard !parsed.isEmpty else { return }
        lines = parsed
        lastSyncedLineIndex = -1
        lastSyncedIslandLineIndex = -1
        statusBanner = "已手动导入 LRC 歌词（共 \(parsed.count) 行）"
        updateLineIndices(suppressPush: true)
        pushUpdate(force: true)
    }

    /// 手动指定歌名和歌手重新搜索歌词
    func manualSearchLyrics(title: String, artist: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let a = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let cacheKey = Self.lyricCacheKey(title: t, artist: a)
        lyricCache.removeValue(forKey: cacheKey)
        currentSong.title = t
        if !a.isEmpty { currentSong.artist = a }
        lastTrackedSongKey = "manual|\(currentSong.title)|\(currentSong.artist)"
        lines = [LyricLine(timestamp: 0, text: "正在重新搜索《\(t)》歌词...")]
        currentLineIndex = 0
        islandLineIndex = 0
        lastSyncedLineIndex = -1
        lastSyncedIslandLineIndex = -1
        pushUpdate(force: true, reloadWidget: false)
        scheduleWidgetFallbackReload()
        let expectedKey = lastTrackedSongKey
        lyricFetchTask?.cancel()
        lyricFetchTask = Task {
            await fetchSyncedLyricsWithBackgroundProtection(
                title: t,
                artist: a,
                duration: currentSong.duration,
                expectedSongKey: expectedKey
            )
        }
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
                    self.statusBanner = "已连接 Apple Music"
                    self.setupSystemMusicNotificationsIfNeeded()
                    self.startTimerIfNeeded()
                    self.pollAppleMusic()
                    if self.isPlaying || self.liveActivityManager.isActive {
                        self.backgroundKeeper.ensureActive()
                    }
                default:
                    self.statusBanner = "请在系统设置中开启媒体与 Apple Music 权限"
                }
            }
        }
    }

    private func pollAppleMusic() {
        let player = MPMusicPlayerController.systemMusicPlayer
        guard let item = player.nowPlayingItem else {
            // 切歌间隙 nowPlayingItem 可能短暂为 nil，防抖 1.5s 避免误判暂停
            if nilNowPlayingSince == nil {
                nilNowPlayingSince = Date()
            } else if Date().timeIntervalSince(nilNowPlayingSince!) >= 1.5 {
                if isPlaying {
                    isPlaying = false
                    pushUpdate(force: true)
                }
                statusBanner = "当前未检测到 Apple Music 正在播放"
            }
            return
        }
        nilNowPlayingSince = nil

        let title = item.title ?? "未知歌曲"
        let artist = item.artist ?? ""
        let rawDuration = item.playbackDuration
        let safeDuration = (rawDuration.isFinite && rawDuration > 0 && rawDuration < 86400)
            ? rawDuration
            : max(currentSong.duration, 180)

        let queueIndex = player.indexOfNowPlayingItem
        let songKey = "\(item.persistentID)|\(item.playbackStoreID)|\(title)|\(artist)"

        let now = Date()
        let elapsedWall = now.timeIntervalSince(lastPollWallDate)
        lastPollWallDate = now

        let wasPlaying = isPlaying
        let previousTime = currentTime

        let newIsPlaying = (player.playbackState == .playing)
        let rawTime = player.currentPlaybackTime
        let rawTimeValid = rawTime.isFinite && rawTime >= 0 && rawTime < 86400
        let clampedRaw = rawTimeValid ? min(rawTime, safeDuration) : previousTime

        // 本地单调平滑时钟：若 systemMusicPlayer.currentPlaybackTime 在后台短暂卡在旧缓存值，
        // 利用本地单调时钟继续丝滑推进（最多 3.5s），一旦检测到真实跳变/拖拽则立即对齐锚点！
        let safeTime: TimeInterval
        if newIsPlaying {
            let systemClockAdvanced = rawTimeValid && abs(clampedRaw - lastRawSystemTime) > 0.005
            if systemClockAdvanced {
                lastRawSystemTime = clampedRaw
                lastRawSystemTimeAdvancedAt = now
            }

            if let anchorWall = playbackAnchorWallDate, wasPlaying {
                let predicted = min(max(0, playbackAnchorSongTime + now.timeIntervalSince(anchorWall)), safeDuration)
                if systemClockAdvanced {
                    if abs(clampedRaw - predicted) > 0.45 {
                        // 发生拖拽或真实缓冲校正：立即对齐真实时间
                        playbackAnchorWallDate = now
                        playbackAnchorSongTime = clampedRaw
                        safeTime = clampedRaw
                    } else {
                        // 轻微平滑校准，避免 0.1s~0.3s 抖动来回跳词
                        let blended = predicted * 0.35 + clampedRaw * 0.65
                        playbackAnchorWallDate = now
                        playbackAnchorSongTime = blended
                        safeTime = blended
                    }
                } else if now.timeIntervalSince(lastRawSystemTimeAdvancedAt) <= 3.5 {
                    // systemMusicPlayer IPC 短暂未更新，依靠平滑锚点精准推进，杜绝歌词卡慢！
                    safeTime = predicted
                } else {
                    playbackAnchorWallDate = now
                    playbackAnchorSongTime = clampedRaw
                    safeTime = clampedRaw
                }
            } else {
                playbackAnchorWallDate = now
                playbackAnchorSongTime = clampedRaw
                safeTime = clampedRaw
            }
        } else {
            playbackAnchorWallDate = nil
            playbackAnchorSongTime = clampedRaw
            lastRawSystemTime = clampedRaw
            safeTime = clampedRaw
        }

        isPlaying = newIsPlaying
        currentTime = safeTime

        // 无条件维持后台音频保活，确保切到桌面或锁屏后自动切歌时 App 依然活着
        if liveActivityManager.isActive || newIsPlaying {
            backgroundKeeper.ensureActive()
        }

        // 检测歌曲播完时间轴回绕（例如从曲末跳回 0s，但 systemMusicPlayer 尚未刷新 nowPlayingItem）
        let wrappedFromSongEnd = previousTime > max(8.0, currentSong.duration - 6.0) && safeTime < 3.5
        if wrappedFromSongEnd && songKey == lastTrackedSongKey {
            scheduleFollowUpAppleMusicPolls()
        }

        let songChanged = (songKey != lastTrackedSongKey) || (queueIndex != NSNotFound && lastNowPlayingIndex != NSNotFound && queueIndex != lastNowPlayingIndex && title != currentSong.title)
        let playStateChanged = (newIsPlaying != wasPlaying)
        let didScrubInAppleMusic = newIsPlaying && wasPlaying && elapsedWall > 0 && elapsedWall < 2.5
            && abs(safeTime - (previousTime + elapsedWall)) > 1.8

        if songChanged {
            lastTrackedSongKey = songKey
            lastNowPlayingIndex = queueIndex
            playbackAnchorWallDate = newIsPlaying ? now : nil
            playbackAnchorSongTime = safeTime
            lastRawSystemTime = safeTime
            lastRawSystemTimeAdvancedAt = now
            lastReloadedWidgetStartDate = nil
            currentSong = SongMetadata(title: title, artist: artist.isEmpty ? "未知歌手" : artist, duration: safeDuration)
            currentLineIndex = 0
            islandLineIndex = 0
            lastSyncedLineIndex = -1
            lastSyncedIslandLineIndex = -1
            pendingWidgetFallbackTask?.cancel()

            // 若缓存已命中，立即切歌且一次刷新小组件
            let cacheKey = Self.lyricCacheKey(title: title, artist: artist)
            if let cached = lyricCache[cacheKey], !cached.isEmpty {
                applyFetchedLyrics(cached, for: cacheKey, sourceName: "缓存", expectedSongKey: songKey)
                return
            }

            // 灵动岛立即展示新歌名，小组件等待真实歌词落盘后一次性刷新（不浪费小组件后台刷新配额）
            lines = [LyricLine(timestamp: 0, text: "正在为《\(title)》匹配同步歌词...")]
            pushUpdate(force: true, reloadWidget: false)
            scheduleWidgetFallbackReload()

            let expectedKey = songKey
            lyricFetchTask?.cancel()
            lyricFetchTask = Task {
                await fetchSyncedLyricsWithBackgroundProtection(
                    title: title,
                    artist: artist,
                    duration: safeDuration,
                    expectedSongKey: expectedKey
                )
            }
            return
        }

        lastNowPlayingIndex = queueIndex

        if abs(currentSong.duration - safeDuration) > 1.0 {
            currentSong.duration = safeDuration
        }

        // 累计漂移自动校准：若流媒体起播缓冲导致小组件时间轴与当前真实播放时刻偏差 > 0.45s，自动重校准一次
        var widgetDrifted = false
        if newIsPlaying, let widgetStart = lastReloadedWidgetStartDate, lines.count >= 2 {
            let currentStart = now.addingTimeInterval(-safeTime)
            if abs(currentStart.timeIntervalSince(widgetStart)) > 0.45
                && now.timeIntervalSince(lastWidgetReloadDate) >= 4.0 {
                widgetDrifted = true
            }
        }

        if playStateChanged || didScrubInAppleMusic || wrappedFromSongEnd || widgetDrifted {
            updateLineIndices(suppressPush: true)
            pushUpdate(force: true)
            return
        }

        updateLineIndices(suppressPush: false)
    }

    /// 兜底：若搜词超过 2.5s 仍未完成，先刷新一次小组件展示新歌名，避免小组件残留上一首
    private func scheduleWidgetFallbackReload() {
        pendingWidgetFallbackTask?.cancel()
        pendingWidgetFallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self else { return }
            self.syncToSharedStoreAndWidget(forceWidgetReload: true)
        }
    }

    // MARK: - 精准多源搜词（带后台任务保护）

    private static func lyricCacheKey(title: String, artist: String) -> String {
        "\(title.lowercased())|\(artist.lowercased())"
    }

    private func fetchSyncedLyricsWithBackgroundProtection(
        title: String,
        artist: String,
        duration: TimeInterval,
        expectedSongKey: String
    ) async {
        var bgTaskID: UIBackgroundTaskIdentifier = .invalid
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "LyricIslandFetchLyrics") {
            if bgTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskID)
                bgTaskID = .invalid
            }
        }
        defer {
            if bgTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskID)
                bgTaskID = .invalid
            }
        }

        await fetchSyncedLyrics(title: title, artist: artist, duration: duration, expectedSongKey: expectedSongKey)
    }

    private func fetchSyncedLyrics(title: String, artist: String, duration: TimeInterval, expectedSongKey: String) async {
        let cacheKey = Self.lyricCacheKey(title: title, artist: artist)
        if let cached = lyricCache[cacheKey], !cached.isEmpty {
            applyFetchedLyrics(cached, for: cacheKey, sourceName: "缓存", expectedSongKey: expectedSongKey)
            return
        }

        let cleanTitle = Self.normalizeQuery(title)
        let cleanArtist = artist == "本地音乐" || artist == "未知歌手" ? "" : Self.normalizeQuery(artist)

        if let netease = await fetchFromNetEase(title: cleanTitle, artist: cleanArtist, duration: duration) {
            applyFetchedLyrics(netease, for: cacheKey, sourceName: "网易云", expectedSongKey: expectedSongKey)
            return
        }

        if let gqb = await fetchFromGequbao(title: cleanTitle, artist: cleanArtist) {
            applyFetchedLyrics(gqb, for: cacheKey, sourceName: "歌曲宝", expectedSongKey: expectedSongKey)
            return
        }

        if let lrcapi = await fetchFromLrcApi(title: cleanTitle, artist: cleanArtist) {
            applyFetchedLyrics(lrcapi, for: cacheKey, sourceName: "LrcAPI", expectedSongKey: expectedSongKey)
            return
        }

        if let lrclib = await fetchFromLRCLIB(title: cleanTitle, artist: cleanArtist, duration: duration) {
            applyFetchedLyrics(lrclib, for: cacheKey, sourceName: "LRCLIB", expectedSongKey: expectedSongKey)
            return
        }

        guard !Task.isCancelled, lastTrackedSongKey == expectedSongKey else { return }
        pendingWidgetFallbackTask?.cancel()
        self.statusBanner = "未匹配到精准歌词，可点「换词」手动搜索"
        self.lines = [LyricLine(timestamp: 0, text: "\(title)（未找到匹配歌词，可点换词或导入 LRC）")]
        self.lastSyncedLineIndex = -1
        self.lastSyncedIslandLineIndex = -1
        self.pushUpdate(force: true)
    }

    private func resolveLyricsFromAllSources(title: String, artist: String, duration: TimeInterval) async -> [LyricLine]? {
        let cleanTitle = Self.normalizeQuery(title)
        let cleanArtist = artist == "本地音乐" || artist == "未知歌手" ? "" : Self.normalizeQuery(artist)
        if let netease = await fetchFromNetEase(title: cleanTitle, artist: cleanArtist, duration: duration) { return netease }
        if let gqb = await fetchFromGequbao(title: cleanTitle, artist: cleanArtist) { return gqb }
        if let lrcapi = await fetchFromLrcApi(title: cleanTitle, artist: cleanArtist) { return lrcapi }
        if let lrclib = await fetchFromLRCLIB(title: cleanTitle, artist: cleanArtist, duration: duration) { return lrclib }
        return nil
    }

    private func applyFetchedLyrics(_ parsed: [LyricLine], for cacheKey: String, sourceName: String, expectedSongKey: String) {
        lyricCache[cacheKey] = parsed
        guard !Task.isCancelled, lastTrackedSongKey == expectedSongKey else { return }
        pendingWidgetFallbackTask?.cancel()
        let widgetHint = SharedLyricStore.isAppGroupAvailable ? "" : " · 未检测到AppGroup"
        self.statusBanner = "已同步歌词（\(sourceName)，\(parsed.count)行）\(widgetHint)"
        self.lines = parsed
        self.lastSyncedLineIndex = -1
        self.lastSyncedIslandLineIndex = -1
        self.updateLineIndices(suppressPush: true)
        self.pushUpdate(force: true)
    }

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

    private func makeRequest(url: URL, referer: String? = nil) -> URLRequest {
        var req = URLRequest(url: url, timeoutInterval: 5.0)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        req.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        if let referer {
            req.setValue(referer, forHTTPHeaderField: "Referer")
        }
        return req
    }

    // MARK: - 源 1：网易云音乐
    private func fetchFromNetEase(title: String, artist: String, duration: TimeInterval) async -> [LyricLine]? {
        guard let searchURL = URL(string: "https://music.163.com/api/search/get/web") else { return nil }
        var req = makeRequest(url: searchURL, referer: "https://music.163.com/")
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let query = artist.isEmpty ? title : "\(title) \(artist)"
        let encoded = Self.formURLEncode(query)
        req.httpBody = "s=\(encoded)&type=1&limit=10&offset=0".data(using: .utf8)

        guard let (searchData, _) = try? await URLSession.shared.data(for: req),
              let root = try? JSONSerialization.jsonObject(with: searchData) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let songs = result["songs"] as? [[String: Any]],
              !songs.isEmpty else {
            return nil
        }

        let ranked: [(song: [String: Any], score: Int)] = songs.compactMap { song in
            let name = song["name"] as? String ?? ""
            let artistNames = (song["artists"] as? [[String: Any]])?.compactMap { $0["name"] as? String }.joined(separator: " ") ?? ""
            var score = Self.matchScore(candidateTitle: name, candidateArtist: artistNames, targetTitle: title, targetArtist: artist)
            if duration > 10, let durMs = song["duration"] as? Double {
                let diff = abs(durMs / 1000.0 - duration)
                if diff <= 5 { score += 30 }
                else if diff <= 15 { score += 10 }
                else if diff > 45 { score -= 20 }
            }
            return score >= 40 ? (song, score) : nil
        }.sorted { $0.score > $1.score }

        for item in ranked.prefix(3) {
            guard let songId = item.song["id"] as? Int,
                  let lyricURL = URL(string: "https://music.163.com/api/song/lyric?id=\(songId)&lv=1&tv=-1"),
                  let (lyricData, _) = try? await URLSession.shared.data(for: makeRequest(url: lyricURL, referer: "https://music.163.com/")),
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

    // MARK: - 源 2：歌曲宝
    private func fetchFromGequbao(title: String, artist: String) async -> [LyricLine]? {
        let query = artist.isEmpty ? title : "\(title) \(artist)"
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let searchURL = URL(string: "https://www.gequbao.com/s/\(encoded)"),
              let (data, _) = try? await URLSession.shared.data(for: makeRequest(url: searchURL, referer: "https://www.gequbao.com/")),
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

        let sortedCandidates = candidates.sorted { $0.score > $1.score }
        for cand in sortedCandidates.prefix(3) {
            guard let detailURL = URL(string: "https://www.gequbao.com/music/\(cand.id)"),
                  let (detailData, _) = try? await URLSession.shared.data(for: makeRequest(url: detailURL, referer: searchURL.absoluteString)),
                  let detailHTML = String(data: detailData, encoding: .utf8) else {
                continue
            }
            if let lrcRaw = Self.extractGequbaoLRC(from: detailHTML) {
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

    // MARK: - 源 3：LrcAPI
    private func fetchFromLrcApi(title: String, artist: String) async -> [LyricLine]? {
        var comp = URLComponents(string: "https://api.lrc.cx/lyrics")
        comp?.queryItems = [
            URLQueryItem(name: "title", value: title),
            URLQueryItem(name: "artist", value: artist)
        ]
        guard let url = comp?.url,
              let (data, response) = try? await URLSession.shared.data(for: makeRequest(url: url)),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let lrcText = String(data: data, encoding: .utf8),
              !lrcText.isEmpty else {
            return nil
        }
        let parsed = LRCParser.parse(lrcText)
        return parsed.count >= 3 ? parsed : nil
    }

    // MARK: - 源 4：LRCLIB
    private func fetchFromLRCLIB(title: String, artist: String, duration: TimeInterval) async -> [LyricLine]? {
        var getComp = URLComponents(string: "https://lrclib.net/api/get")
        getComp?.queryItems = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "duration", value: String(Int(duration)))
        ]
        if let url = getComp?.url,
           let (data, _) = try? await URLSession.shared.data(for: makeRequest(url: url)),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let synced = json["syncedLyrics"] as? String, !synced.isEmpty {
            let parsed = LRCParser.parse(synced)
            if !parsed.isEmpty { return parsed }
        }
        return nil
    }

    // MARK: - 高精度后台定时驱动（DispatchSourceTimer 100ms）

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
        handlePendingWidgetCommand()

        if sourceMode == .appleMusic {
            pollAppleMusic()
        } else if let player = localAudioPlayer {
            let wasPlaying = isPlaying
            isPlaying = player.isPlaying
            currentTime = player.currentTime
            prefetchNextLocalTrackLyricsIfNeeded()
            if isPlaying != wasPlaying {
                updateNowPlayingInfo()
                updateLineIndices(suppressPush: true)
                pushUpdate(force: true)
                return
            }
            updateLineIndices(suppressPush: false)
        }

        // 仅在长间奏超过 25s 无更新时发送极低频心跳，不浪费 ActivityKit 刷新配额
        if liveActivityManager.isActive && isPlaying {
            if Date().timeIntervalSince(liveActivityManager.lastUpdateDate) >= 25.0 {
                liveActivityManager.update(state: makeActivityState(), force: true)
            }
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
        let appMatched = matchedLineIndex(for: max(0, currentTime + userOffset + 0.10))
        let islandMatched = matchedLineIndex(for: max(0, currentTime + userOffset + Self.liveActivityLeadTime))

        currentLineIndex = appMatched
        islandLineIndex = islandMatched

        let appChanged = (appMatched != lastSyncedLineIndex)
        let islandChanged = (islandMatched != lastSyncedIslandLineIndex)

        if appChanged {
            lastSyncedLineIndex = appMatched
        }
        if islandChanged {
            lastSyncedIslandLineIndex = islandMatched
        }

        guard !suppressPush else { return }

        if islandChanged && liveActivityManager.isActive {
            liveActivityManager.update(state: makeActivityState(), force: false)
        }
        if appChanged {
            onLyricChanged?(currentLineText, nextLineText, isPlaying, appearance)
            syncToSharedStoreAndWidget(forceWidgetReload: false)
        }
    }

    func pushUpdate(force: Bool, reloadWidget: Bool? = nil) {
        let state = makeActivityState()
        if liveActivityManager.isActive {
            liveActivityManager.update(state: state, force: force)
        }
        onLyricChanged?(currentLineText, nextLineText, isPlaying, appearance)
        let shouldReloadWidget = reloadWidget ?? force
        syncToSharedStoreAndWidget(forceWidgetReload: shouldReloadWidget)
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

    private func syncToSharedStoreAndWidget(forceWidgetReload: Bool) {
        let safeTime = currentTime.isFinite ? max(0, currentTime) : 0
        let safeDuration = (currentSong.duration.isFinite && currentSong.duration > 0) ? currentSong.duration : 180
        let startDate: Date? = isPlaying ? Date().addingTimeInterval(-safeTime) : nil
        let persistedLines = Array(lines.prefix(250))

        let snapshot = SharedLyricSnapshot(
            songTitle: currentSong.title,
            artist: currentSong.artist,
            currentLine: currentLineText,
            nextLine: nextLineText,
            isPlaying: isPlaying,
            progress: progress,
            duration: safeDuration,
            playbackStartDate: startDate,
            lines: persistedLines,
            accentColorHex: appearance.accentColorHex,
            lyricOffset: appearance.lyricOffset,
            updatedAt: Date()
        )
        SharedLyricStore.save(snapshot)

        if forceWidgetReload {
            let reloadKey = "\(currentSong.title)|\(currentSong.artist)|\(isPlaying)|\(persistedLines.count)|\(appearance.accentColorHex)|\(appearance.lyricOffset)"
            let now = Date()
            if reloadKey != lastWidgetReloadKey || now.timeIntervalSince(lastWidgetReloadDate) >= 0.8 {
                lastWidgetReloadKey = reloadKey
                lastWidgetReloadDate = now
                lastReloadedWidgetStartDate = startDate
                WidgetCenter.shared.reloadTimelines(ofKind: "LyricHomeWidget")
            }
        }
    }
}

extension LyricEngine: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        // 同步执行切歌并持有后台任务断言，绝不给系统在两首歌切换间隙挂起进程的机会
        let handleFinish: @MainActor () -> Void = { [weak self] in
            guard let self, player === self.localAudioPlayer else { return }
            var bgID: UIBackgroundTaskIdentifier = .invalid
            bgID = UIApplication.shared.beginBackgroundTask(withName: "LyricIslandLocalAutoNext") {
                if bgID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgID)
                    bgID = .invalid
                }
            }
            defer {
                if bgID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgID)
                    bgID = .invalid
                }
            }

            if self.localTracks.count > 1 {
                self.playNextTrack()
            } else {
                self.isPlaying = false
                self.currentTime = 0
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
