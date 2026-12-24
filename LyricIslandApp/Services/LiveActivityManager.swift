import ActivityKit
import Foundation

/// 管理灵动岛 (Dynamic Island) 与锁屏实时活动 (Live Activity) 的生命周期
/// - 始终 staleDate: nil + relevanceScore: 100，避免被系统降权 / 判为过期冻结。
/// - 单次 XPC 更新 1.4s 超时放行，且同时在途的更新最多 2 个，不会无限堆积。
/// - 开启完成后自动补发最新状态；掉线后可被引擎看门狗重新接管。
@MainActor
final class LiveActivityManager: ObservableObject {
    @Published private(set) var isActive: Bool = false
    @Published private(set) var statusMessage: String = "未开启"

    /// 由引擎提供最新歌词状态，用于开启完成后的补发
    var stateProvider: (@MainActor () -> LyricActivityAttributes.ContentState?)?

    private var currentActivity: Activity<LyricActivityAttributes>?
    private var stateMonitorTask: Task<Void, Never>?
    private var updateTask: Task<Void, Never>?
    private var pendingState: LyricActivityAttributes.ContentState?
    private var pendingForce: Bool = false
    private var lastSentFingerprint: String = ""
    private var revisionCounter: UInt64 = 1
    private var inFlightUpdates: Int = 0
    private(set) var lastUpdateDate: Date = .distantPast
    private var isTransitioning: Bool = false

    init() {
        attachToExistingActivity()
    }

    deinit {
        stateMonitorTask?.cancel()
        updateTask?.cancel()
    }

    private func setStatus(active: Bool, message: String) {
        if isActive != active { isActive = active }
        if statusMessage != message { statusMessage = message }
    }

    /// 接管系统中仍在运行的实时活动（App 重启 / 回到前台 / 看门狗巡检时调用）
    @discardableResult
    func attachToExistingActivity() -> Bool {
        guard !isTransitioning else { return isActive }

        let all = Activity<LyricActivityAttributes>.activities
        let liveOnes = all.filter { $0.activityState == .active || $0.activityState == .stale }

        guard let primary = liveOnes.first else {
            currentActivity = nil
            setStatus(active: false, message: statusMessage == "已关闭" ? "已关闭" : "未开启")
            return false
        }

        let isNewAttach = currentActivity?.id != primary.id
        currentActivity = primary
        setStatus(active: true, message: "灵动岛歌词运行中")
        if isNewAttach {
            lastSentFingerprint = ""
            observeState(of: primary)
        }

        let extras = liveOnes.filter { $0.id != primary.id }
        if !extras.isEmpty {
            Task {
                for extra in extras {
                    await extra.end(nil, dismissalPolicy: .immediate)
                }
            }
        }
        return true
    }

    func start(song: SongMetadata, state: LyricActivityAttributes.ContentState) {
        guard !isTransitioning else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            setStatus(active: false, message: "请在系统设置中允许实时活动")
            return
        }

        isTransitioning = true
        setStatus(active: isActive, message: "正在开启灵动岛...")

        Task { @MainActor [weak self] in
            guard let self else { return }

            self.updateTask?.cancel()
            self.updateTask = nil
            self.pendingState = nil
            self.pendingForce = false
            self.stateMonitorTask?.cancel()
            self.stateMonitorTask = nil
            self.lastSentFingerprint = ""
            self.inFlightUpdates = 0

            for existing in Activity<LyricActivityAttributes>.activities {
                await existing.end(nil, dismissalPolicy: .immediate)
            }
            self.currentActivity = nil

            var initialState = self.stateProvider?() ?? state
            self.revisionCounter &+= 1
            initialState.revision = self.revisionCounter
            let content = ActivityContent(state: initialState, staleDate: nil, relevanceScore: 100)

            do {
                let created = try Activity.request(
                    attributes: LyricActivityAttributes(),
                    content: content,
                    pushType: nil
                )
                self.currentActivity = created
                self.lastUpdateDate = Date()
                self.lastSentFingerprint = Self.fingerprint(of: initialState)
                self.setStatus(active: true, message: "灵动岛歌词运行中")
                self.observeState(of: created)
                self.isTransitioning = false

                // 开启过程中歌词可能已推进，立即补发一次最新状态（内容相同会被去重）
                if let latest = self.stateProvider?() {
                    self.update(state: latest, force: false)
                }
            } catch {
                self.currentActivity = nil
                self.setStatus(active: false, message: "开启失败: \(error.localizedDescription)")
                self.isTransitioning = false
            }
        }
    }

    func update(state: LyricActivityAttributes.ContentState, force: Bool = false) {
        guard !isTransitioning else { return }

        guard resolveLiveActivity() != nil else {
            setStatus(active: false, message: statusMessage == "已关闭" ? "已关闭" : "未开启")
            return
        }

        let fp = Self.fingerprint(of: state)
        if !force && fp == lastSentFingerprint && pendingState == nil {
            return
        }

        setStatus(active: true, message: "灵动岛歌词运行中")
        pendingState = state
        if force {
            pendingForce = true
        }

        guard updateTask == nil else { return }

        updateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.updateTask = nil }

            while let nextState = self.pendingState {
                let isForced = self.pendingForce
                self.pendingState = nil
                self.pendingForce = false

                guard let target = self.resolveLiveActivity() else {
                    self.setStatus(active: false, message: "未开启")
                    break
                }

                // 仅合并极短突发（<60ms），不人为增加切词延迟
                let elapsed = Date().timeIntervalSince(self.lastUpdateDate)
                if !isForced && elapsed < 0.06 {
                    try? await Task.sleep(nanoseconds: UInt64((0.06 - elapsed) * 1_000_000_000))
                    if Task.isCancelled { break }
                }

                // 同时在途更新最多 2 个；若 3s 内仍未完成，视为系统丢弃回调，重置计数继续发送
                var waited: TimeInterval = 0
                while self.inFlightUpdates >= 2 && waited < 3.0 {
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    waited += 0.08
                    if Task.isCancelled { return }
                }
                if self.inFlightUpdates >= 2 {
                    self.inFlightUpdates = 0
                }

                // 等待期间若有更新的状态到达，直接发送最新的
                var stamped = self.pendingState ?? nextState
                if self.pendingState != nil {
                    self.pendingState = nil
                    self.pendingForce = false
                }
                self.revisionCounter &+= 1
                stamped.revision = self.revisionCounter

                let content = ActivityContent(state: stamped, staleDate: nil, relevanceScore: 100)
                self.inFlightUpdates += 1
                await Self.updateWithTimeout(activity: target, content: content, timeoutSeconds: 1.4) { [weak self] in
                    Task { @MainActor in
                        guard let self else { return }
                        self.inFlightUpdates = max(0, self.inFlightUpdates - 1)
                    }
                }
                self.lastUpdateDate = Date()
                self.lastSentFingerprint = Self.fingerprint(of: stamped)
            }
        }
    }

    func stop() async {
        isTransitioning = true
        defer { isTransitioning = false }

        updateTask?.cancel()
        updateTask = nil
        pendingState = nil
        pendingForce = false
        lastSentFingerprint = ""
        inFlightUpdates = 0
        stateMonitorTask?.cancel()
        stateMonitorTask = nil

        for activity in Activity<LyricActivityAttributes>.activities {
            await activity.end(
                ActivityContent(state: activity.content.state, staleDate: nil),
                dismissalPolicy: .immediate
            )
        }
        currentActivity = nil
        setStatus(active: false, message: "已关闭")
    }

    private static func fingerprint(of state: LyricActivityAttributes.ContentState) -> String {
        "\(state.songTitle)|\(state.artist)|\(state.currentLine)|\(state.nextLine)|\(state.isPlaying)|\(state.accentColorHex)"
    }

    private final class OnceGate: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if finished { return false }
            finished = true
            return true
        }
    }

    /// 非阻塞超时：超时后立即放行队列，真正完成时再回调 onActualCompletion
    private static func updateWithTimeout(
        activity: Activity<LyricActivityAttributes>,
        content: ActivityContent<LyricActivityAttributes.ContentState>,
        timeoutSeconds: Double,
        onActualCompletion: @escaping @Sendable () -> Void
    ) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let gate = OnceGate()
            let finishOnce: @Sendable () -> Void = {
                if gate.claim() {
                    continuation.resume()
                }
            }

            Task.detached(priority: .userInitiated) {
                await activity.update(content)
                onActualCompletion()
                finishOnce()
            }

            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds) {
                finishOnce()
            }
        }
    }

    private func resolveLiveActivity() -> Activity<LyricActivityAttributes>? {
        if let current = currentActivity,
           current.activityState == .active || current.activityState == .stale {
            return current
        }
        if let found = Activity<LyricActivityAttributes>.activities.first(where: {
            $0.activityState == .active || $0.activityState == .stale
        }) {
            currentActivity = found
            observeState(of: found)
            return found
        }
        currentActivity = nil
        return nil
    }

    private func observeState(of activity: Activity<LyricActivityAttributes>) {
        stateMonitorTask?.cancel()
        let activityID = activity.id
        stateMonitorTask = Task { @MainActor [weak self] in
            for await state in activity.activityStateUpdates {
                guard let self, self.currentActivity?.id == activityID else { return }
                switch state {
                case .active, .stale:
                    self.setStatus(active: true, message: "灵动岛歌词运行中")
                case .ended, .dismissed:
                    self.currentActivity = nil
                    self.setStatus(active: false, message: "已关闭")
                    return
                default:
                    break
                }
            }
        }
    }
}
