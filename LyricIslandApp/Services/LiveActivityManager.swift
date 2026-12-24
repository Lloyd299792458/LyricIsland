import ActivityKit
import Foundation

/// 管理灵动岛 (Dynamic Island) 与锁屏实时活动 (Live Activity) 的生命周期
/// 关键稳定性修复：
/// 1) 始终传入 staleDate: nil 与 relevanceScore: 100，避免展开收起或与其他媒体活动共存时被系统降权/过期冻结。
/// 2) 每次 activity.update(content) 均附带 1.8s 超时看门狗，彻底杜绝单次 XPC 阻塞导致整个更新队列永久死锁。
/// 3) 去除多余延迟并对相同歌词去重，显著降低刷新延迟同时避免触发系统限流。
@MainActor
final class LiveActivityManager: ObservableObject {
    @Published private(set) var isActive: Bool = false
    @Published private(set) var statusMessage: String = "未开启"

    private var currentActivity: Activity<LyricActivityAttributes>?
    private var stateMonitorTask: Task<Void, Never>?
    private var updateTask: Task<Void, Never>?
    private var pendingState: LyricActivityAttributes.ContentState?
    private var pendingForce: Bool = false
    private var lastSentFingerprint: String = ""
    private var revisionCounter: UInt64 = 1
    private(set) var lastUpdateDate: Date = .distantPast
    private var isTransitioning: Bool = false

    init() {
        attachToExistingActivity()
    }

    deinit {
        stateMonitorTask?.cancel()
        updateTask?.cancel()
    }

    /// App 重启或回到前台时自动恢复接管仍在运行的灵动岛活动，并清理多余实例
    func attachToExistingActivity() {
        let all = Activity<LyricActivityAttributes>.activities
        let liveOnes = all.filter { $0.activityState == .active || $0.activityState == .stale }

        if let primary = liveOnes.first {
            currentActivity = primary
            isActive = true
            statusMessage = "灵动岛歌词运行中"
            observeState(of: primary)

            let extras = all.filter { $0.id != primary.id }
            if !extras.isEmpty {
                Task {
                    for extra in extras {
                        await extra.end(nil, dismissalPolicy: .immediate)
                    }
                }
            }
        } else {
            currentActivity = nil
            isActive = false
            statusMessage = "未开启"
        }
    }

    func start(song: SongMetadata, state: LyricActivityAttributes.ContentState) {
        guard !isTransitioning else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            statusMessage = "请在系统设置中允许实时活动"
            return
        }

        isTransitioning = true
        statusMessage = "正在开启灵动岛..."

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isTransitioning = false }

            self.updateTask?.cancel()
            self.updateTask = nil
            self.pendingState = nil
            self.stateMonitorTask?.cancel()
            self.stateMonitorTask = nil
            self.lastSentFingerprint = ""

            for existing in Activity<LyricActivityAttributes>.activities {
                await existing.end(nil, dismissalPolicy: .immediate)
            }
            self.currentActivity = nil

            var initialState = state
            self.revisionCounter &+= 1
            initialState.revision = self.revisionCounter

            let attributes = LyricActivityAttributes()
            let content = ActivityContent(state: initialState, staleDate: nil, relevanceScore: 100)

            do {
                let created = try Activity.request(
                    attributes: attributes,
                    content: content,
                    pushType: nil
                )
                self.currentActivity = created
                self.isActive = true
                self.lastUpdateDate = Date()
                self.lastSentFingerprint = Self.fingerprint(of: initialState)
                self.statusMessage = "灵动岛歌词运行中"
                self.observeState(of: created)
            } catch {
                self.currentActivity = nil
                self.isActive = false
                self.statusMessage = "开启失败: \(error.localizedDescription)"
            }
        }
    }

    func update(state: LyricActivityAttributes.ContentState, force: Bool = false) {
        guard !isTransitioning else { return }

        guard resolveLiveActivity() != nil else {
            isActive = false
            statusMessage = "未开启"
            return
        }

        let fp = Self.fingerprint(of: state)
        if !force && fp == lastSentFingerprint {
            return
        }

        isActive = true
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
                    self.isActive = false
                    self.statusMessage = "未开启"
                    break
                }

                // 仅对极短突发（<60ms）做合并，绝不人为增加切词延迟
                let elapsed = Date().timeIntervalSince(self.lastUpdateDate)
                if !isForced && elapsed < 0.06 {
                    let waitNs = UInt64((0.06 - elapsed) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: waitNs)
                    if Task.isCancelled { break }
                }

                var stamped = nextState
                self.revisionCounter &+= 1
                stamped.revision = self.revisionCounter

                let content = ActivityContent(state: stamped, staleDate: nil, relevanceScore: 100)

                // 真正的非阻塞看门狗：单次 XPC 更新最多等待 1.4s，超时立即放行队列防止延迟堆积
                await Self.updateWithTimeout(activity: target, content: content, timeoutSeconds: 1.4)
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
        lastSentFingerprint = ""
        stateMonitorTask?.cancel()
        stateMonitorTask = nil

        let all = Activity<LyricActivityAttributes>.activities
        for activity in all {
            await activity.end(
                ActivityContent(state: activity.content.state, staleDate: nil),
                dismissalPolicy: .immediate
            )
        }
        currentActivity = nil
        isActive = false
        statusMessage = "已关闭"
    }

    private static func fingerprint(of state: LyricActivityAttributes.ContentState) -> String {
        "\(state.songTitle)|\(state.artist)|\(state.currentLine)|\(state.nextLine)|\(state.isPlaying)|\(state.accentColorHex)"
    }

    /// 真正的非阻塞超时保护：旧版 withTaskGroup 会等待不可取消的 activity.update 返回才退出，
    /// 改用 withCheckedContinuation + 一次性原语锁，超时 1.5s 立即释放队列，彻底杜绝更新卡顿或死锁。
    private static func updateWithTimeout(
        activity: Activity<LyricActivityAttributes>,
        content: ActivityContent<LyricActivityAttributes.ContentState>,
        timeoutSeconds: Double
    ) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let lock = NSLock()
            var finished = false
            let finishOnce: @Sendable () -> Void = {
                lock.lock()
                let shouldResume = !finished
                finished = true
                lock.unlock()
                if shouldResume {
                    continuation.resume()
                }
            }

            Task.detached(priority: .userInitiated) {
                await activity.update(content)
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
                    self.isActive = true
                    self.statusMessage = "灵动岛歌词运行中"
                case .ended, .dismissed:
                    self.currentActivity = nil
                    self.isActive = false
                    self.statusMessage = "已关闭"
                    return
                default:
                    break
                }
            }
        }
    }
}
