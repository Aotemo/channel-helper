import Foundation
import Observation

@MainActor
@Observable
public final class SyncManager {
    public private(set) var tasks: [SyncTaskConfig] = []
    public private(set) var states: [UUID: SyncTaskState] = [:]
    public private(set) var lastSummaries: [UUID: SyncRunSummary] = [:]
    public private(set) var logs: [UUID: [String]] = [:]
    public private(set) var persistenceError: String?
    public private(set) var keychainError: String?

    private var autoActiveIDs: Set<UUID> = []
    private var watchers: [UUID: LocalDirectoryWatcher] = [:]
    private var timerTasks: [UUID: Task<Void, Never>] = [:]
    private var activeSyncTasks: [UUID: Task<Void, Never>] = [:]
    private var activeTokens: [UUID: RsyncCancellationToken] = [:]
    private var stoppingTokens: [UUID: [RsyncCancellationToken]] = [:]
    private var dryRunTokens: [UUID: RsyncCancellationToken] = [:]
    private var pendingResyncReasons: [UUID: String] = [:]
    private var failedWithAuthError: Set<UUID> = []
    private var lastNotifiedFailure: [UUID: (message: String, at: Date)] = [:]
    private var nextScheduledDates: [UUID: Date] = [:]
    private var didShutdown = false

    private let maxLogLines = 100
    private let notificationCooldownSeconds: TimeInterval = 300

    public init() {
        let loadResult = SyncPersistence.loadWithDiagnostics()
        tasks = loadResult.tasks
        persistenceError = loadResult.errorMessage
        for task in tasks {
            states[task.id] = .idle
        }
    }

    public var activeCount: Int {
        states.values.filter { $0.isActive }.count
    }

    public var syncingCount: Int {
        states.values.filter { $0.isSyncing }.count
    }

    public var failedActiveCount: Int {
        states.values.filter {
            if case .failed(_, let isAutoActive) = $0 {
                return isAutoActive
            }
            return false
        }.count
    }

    public func state(for id: UUID) -> SyncTaskState {
        states[id] ?? .idle
    }

    public func lastSummary(for id: UUID) -> SyncRunSummary? {
        lastSummaries[id]
    }

    public func logs(for id: UUID) -> [String] {
        logs[id] ?? []
    }

    public func isAutoActive(for id: UUID) -> Bool {
        autoActiveIDs.contains(id)
    }

    public func startAutoStartTasks() {
        for task in tasks where task.autoStartOnLaunch && task.supportsAutoSync {
            if !autoActiveIDs.contains(task.id) {
                startAutoSync(id: task.id)
            }
        }
    }

    public func saveTask(
        _ config: SyncTaskConfig,
        password: String?,
        clearSavedPassword: Bool = false
    ) {
        var updated = config
        var keychainFailureMessage: String?

        if let password, !password.isEmpty {
            do {
                try KeychainStore.save(
                    password: password,
                    for: updated.id,
                    service: KeychainStore.syncService
                )
                updated.usesPassword = true
                keychainError = nil
            } catch {
                let message = "保存密码到 Keychain 失败: \(error.localizedDescription)"
                keychainFailureMessage = message
                keychainError = message
            }
        } else if clearSavedPassword {
            KeychainStore.delete(for: updated.id, service: KeychainStore.syncService)
            updated.usesPassword = false
            keychainError = nil
        }

        failedWithAuthError.remove(updated.id)
        lastNotifiedFailure.removeValue(forKey: updated.id)

        if let index = tasks.firstIndex(where: { $0.id == updated.id }) {
            tasks[index] = updated
        } else {
            tasks.insert(updated, at: 0)
            states[updated.id] = .idle
        }

        if let keychainFailureMessage {
            appendLog(id: updated.id, line: keychainFailureMessage)
        }
        persistTasks()
    }

    public func deleteTask(id: UUID) {
        stopAutoSync(id: id)
        KeychainStore.delete(for: id, service: KeychainStore.syncService)
        tasks.removeAll { $0.id == id }
        states.removeValue(forKey: id)
        lastSummaries.removeValue(forKey: id)
        logs.removeValue(forKey: id)
        failedWithAuthError.remove(id)
        lastNotifiedFailure.removeValue(forKey: id)
        nextScheduledDates.removeValue(forKey: id)
        persistTasks()
    }

    public func startAutoSync(
        id: UUID,
        passwordOverride: String? = nil,
        restartIfRunning: Bool = false
    ) {
        guard let config = tasks.first(where: { $0.id == id }) else { return }
        guard config.supportsAutoSync else {
            syncNow(id: id, passwordOverride: passwordOverride)
            return
        }

        stopSchedulersOnly(id: id)
        autoActiveIDs.insert(id)
        failedWithAuthError.remove(id)

        if config.needsLocalWatcher {
            startLocalWatcher(for: config)
        }

        if activeSyncTasks[id] == nil && !restartIfRunning {
            updateIdleOrAutoState(for: config)
        }
        appendLog(id: id, line: "已开启自动同步（\(config.triggerSummary)），开始首次同步")
        triggerSync(
            id: id,
            reason: "首次同步",
            passwordOverride: passwordOverride,
            cancelInFlight: restartIfRunning
        )
    }

    public func stopAutoSync(id: UUID) {
        autoActiveIDs.remove(id)
        stopSchedulersOnly(id: id)
        pendingResyncReasons.removeValue(forKey: id)
        if let token = activeTokens.removeValue(forKey: id) {
            stoppingTokens[id, default: []].append(token)
            token.cancel()
        }
        if let pending = stoppingTokens[id] {
            for token in pending where token.isRunning {
                token.cancel()
            }
        }
        activeSyncTasks[id]?.cancel()
        activeSyncTasks.removeValue(forKey: id)
        nextScheduledDates.removeValue(forKey: id)
        states[id] = .idle
        if tasks.contains(where: { $0.id == id }) {
            appendLog(id: id, line: "已停止同步任务")
        }
    }

    public func stopAllTasks() {
        let activeIDs = Array(
            Set(autoActiveIDs)
                .union(activeSyncTasks.keys)
                .union(watchers.keys)
                .union(timerTasks.keys)
        )
        for id in activeIDs {
            stopAutoSync(id: id)
        }
    }

    public func syncNow(id: UUID, passwordOverride: String? = nil) {
        guard tasks.contains(where: { $0.id == id }) else { return }
        failedWithAuthError.remove(id)
        triggerSync(id: id, reason: "手动同步", passwordOverride: passwordOverride)
    }

    public func cancelCurrentSync(id: UUID) {
        pendingResyncReasons.removeValue(forKey: id)
        activeTokens[id]?.cancel()
        if tasks.contains(where: { $0.id == id }) {
            appendLog(id: id, line: "正在取消当前同步...")
        }
    }

    public func runDryRun(
        config: SyncTaskConfig,
        passwordOverride: String? = nil,
        cancellationToken: RsyncCancellationToken = RsyncCancellationToken()
    ) async throws -> SyncDryRunResult {
        let resolvedPassword = try resolvePassword(for: config, passwordOverride: passwordOverride)
        let runID = UUID()
        dryRunTokens[runID] = cancellationToken
        defer {
            dryRunTokens.removeValue(forKey: runID)
        }
        let outcome = try await RsyncProcessRunner.runSync(
            config: config,
            password: resolvedPassword,
            dryRun: true,
            cancellationToken: cancellationToken
        )
        return SyncDryRunResult(items: outcome.items)
    }

    public func resolvePassword(
        for config: SyncTaskConfig,
        passwordOverride: String? = nil
    ) throws -> String? {
        if let passwordOverride, !passwordOverride.isEmpty {
            return passwordOverride
        }
        guard config.usesPassword else { return nil }
        switch KeychainStore.loadResult(for: config.id, service: KeychainStore.syncService) {
        case .success(let secret):
            return secret
        case .failure(let error):
            throw error
        }
    }

    public func handleSystemWakeOrNetworkChange(reason: String) {
        for task in tasks where autoActiveIDs.contains(task.id) {
            guard !failedWithAuthError.contains(task.id) else { continue }
            appendLog(id: task.id, line: "\(reason)，正在恢复同步...")
            if task.needsLocalWatcher && watchers[task.id] == nil {
                startLocalWatcher(for: task)
            }
            triggerSync(id: task.id, reason: reason, cancelInFlight: true)
        }
    }

    public func shutdown() {
        guard !didShutdown else { return }
        didShutdown = true

        autoActiveIDs.removeAll()
        pendingResyncReasons.removeAll()

        for watcher in watchers.values {
            watcher.stop()
        }
        watchers.removeAll()

        for task in timerTasks.values {
            task.cancel()
        }
        timerTasks.removeAll()

        var allTokens: [RsyncCancellationToken] = Array(activeTokens.values)
        for list in stoppingTokens.values {
            allTokens.append(contentsOf: list)
        }
        allTokens.append(contentsOf: dryRunTokens.values)
        activeTokens.removeAll()
        stoppingTokens.removeAll()
        dryRunTokens.removeAll()

        for task in activeSyncTasks.values {
            task.cancel()
        }
        activeSyncTasks.removeAll()

        nextScheduledDates.removeAll()
        for id in states.keys {
            states[id] = .idle
        }

        RsyncCancellationToken.terminateAllSynchronously(allTokens)
    }

    private func stopSchedulersOnly(id: UUID) {
        if let watcher = watchers.removeValue(forKey: id) {
            watcher.stop()
        }
        timerTasks[id]?.cancel()
        timerTasks.removeValue(forKey: id)
        nextScheduledDates.removeValue(forKey: id)
    }

    private func startLocalWatcher(for config: SyncTaskConfig) {
        let localPath = config.expandedLocalPath
        guard !localPath.isEmpty else { return }

        if config.direction == .bidirectional {
            try? FileManager.default.createDirectory(atPath: localPath, withIntermediateDirectories: true)
        }

        let taskID = config.id
        let watcher = LocalDirectoryWatcher(
            path: localPath,
            excludePatterns: config.excludePatterns,
            debounceInterval: 1.2
        ) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.autoActiveIDs.contains(taskID) else { return }
                guard !self.failedWithAuthError.contains(taskID) else { return }
                self.triggerSync(id: taskID, reason: "检测到本地文件改动")
            }
        }
        if watcher.start() {
            watchers[taskID] = watcher
        } else {
            appendLog(id: taskID, line: "警告：无法启动本地目录监听（\(localPath)）")
        }
    }

    private func scheduleNextTimerRun(for config: SyncTaskConfig) {
        let taskID = config.id
        timerTasks[taskID]?.cancel()
        timerTasks.removeValue(forKey: taskID)
        nextScheduledDates.removeValue(forKey: taskID)

        guard autoActiveIDs.contains(taskID),
              !failedWithAuthError.contains(taskID),
              config.triggerMode == .interval || config.needsRemotePolling else {
            return
        }

        let interval = max(5, config.activeIntervalSeconds)
        let nextDate = Date().addingTimeInterval(TimeInterval(interval))
        nextScheduledDates[taskID] = nextDate

        timerTasks[taskID] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(interval))
            guard !Task.isCancelled, let self else { return }
            self.timerTasks.removeValue(forKey: taskID)
            guard self.autoActiveIDs.contains(taskID),
                  !self.failedWithAuthError.contains(taskID),
                  let latest = self.tasks.first(where: { $0.id == taskID }) else {
                return
            }
            let reason = latest.triggerMode == .interval ? "定时同步" : "远端定时轮询"
            self.triggerSync(id: taskID, reason: reason)
        }
    }

    private func triggerSync(
        id: UUID,
        reason: String,
        passwordOverride: String? = nil,
        cancelInFlight: Bool = false
    ) {
        guard let config = tasks.first(where: { $0.id == id }) else { return }

        if activeSyncTasks[id] != nil {
            if cancelInFlight {
                pendingResyncReasons.removeValue(forKey: id)
                if let existingToken = activeTokens.removeValue(forKey: id) {
                    stoppingTokens[id, default: []].append(existingToken)
                    existingToken.cancel()
                }
                activeSyncTasks[id]?.cancel()
                activeSyncTasks.removeValue(forKey: id)
            } else {
                pendingResyncReasons[id] = reason
                return
            }
        }

        timerTasks[id]?.cancel()
        timerTasks.removeValue(forKey: id)
        nextScheduledDates.removeValue(forKey: id)

        let resolvedPassword: String?
        do {
            resolvedPassword = try resolvePassword(for: config, passwordOverride: passwordOverride)
        } catch {
            let message = "读取密码失败: \(error.localizedDescription)"
            appendLog(id: id, line: message)
            let isAuto = autoActiveIDs.contains(id)
            states[id] = .failed(message: message, isAutoActive: isAuto)
            notifyFailureIfNeeded(config: config, message: message)
            if isAuto {
                scheduleNextTimerRun(for: config)
            }
            return
        }

        let token = RsyncCancellationToken()
        activeTokens[id] = token
        states[id] = .syncing(phase: "准备同步...")
        appendLog(id: id, line: "开始同步（\(reason)）: \(config.pathSummary)")

        let pendingStops = stoppingTokens[id] ?? []

        activeSyncTasks[id] = Task { [weak self] in
            if !pendingStops.isEmpty {
                for oldToken in pendingStops {
                    await oldToken.cancelAndWait()
                }
                guard let self, self.activeTokens[id] === token, !Task.isCancelled else { return }
                self.stoppingTokens[id]?.removeAll { !$0.isRunning }
                if self.stoppingTokens[id]?.isEmpty == true {
                    self.stoppingTokens.removeValue(forKey: id)
                }
            }

            guard let self, self.activeTokens[id] === token else { return }
            let currentConfig = self.tasks.first(where: { $0.id == id }) ?? config
            let shouldSuppressWatcher = currentConfig.direction == .download || currentConfig.direction == .bidirectional
            let watcher = self.watchers[id]
            if shouldSuppressWatcher {
                watcher?.beginSuppression()
            }
            defer {
                if shouldSuppressWatcher {
                    watcher?.endSuppression(cooldown: 1.8)
                }
            }

            do {
                let outcome = try await RsyncProcessRunner.runSync(
                    config: currentConfig,
                    password: resolvedPassword,
                    dryRun: false,
                    cancellationToken: token,
                    onPhase: { [weak self] phase in
                        Task { @MainActor [weak self] in
                            guard let self, self.activeTokens[id] === token else { return }
                            self.states[id] = .syncing(phase: phase)
                        }
                    },
                    onLog: { [weak self] line in
                        Task { @MainActor [weak self] in
                            self?.appendLog(id: id, line: line)
                        }
                    }
                )

                guard self.activeTokens[id] === token else { return }
                self.finishSyncSuccess(id: id, config: currentConfig, outcome: outcome)
            } catch {
                guard self.activeTokens[id] === token else { return }
                self.finishSyncFailure(id: id, config: currentConfig, error: error)
            }
        }
    }

    private func finishSyncSuccess(
        id: UUID,
        config: SyncTaskConfig,
        outcome: SyncExecutionOutcome
    ) {
        activeTokens.removeValue(forKey: id)
        activeSyncTasks.removeValue(forKey: id)
        failedWithAuthError.remove(id)
        lastNotifiedFailure.removeValue(forKey: id)
        lastSummaries[id] = outcome.summary
        appendLog(id: id, line: "同步完成（\(outcome.summary.message)）")

        if let nextReason = pendingResyncReasons.removeValue(forKey: id),
           tasks.contains(where: { $0.id == id }) {
            triggerSync(id: id, reason: nextReason)
            return
        }

        if let latest = tasks.first(where: { $0.id == id }) {
            scheduleNextTimerRun(for: latest)
            updateIdleOrAutoState(for: latest)
        } else {
            states[id] = .idle
        }
    }

    private func finishSyncFailure(
        id: UUID,
        config: SyncTaskConfig,
        error: Error
    ) {
        activeTokens.removeValue(forKey: id)
        activeSyncTasks.removeValue(forKey: id)
        pendingResyncReasons.removeValue(forKey: id)

        if let rsyncError = error as? RsyncError, case .cancelled = rsyncError {
            appendLog(id: id, line: "已取消本次同步")
            if let latest = tasks.first(where: { $0.id == id }) {
                scheduleNextTimerRun(for: latest)
                updateIdleOrAutoState(for: latest)
            } else {
                states[id] = .idle
            }
            return
        }

        let message = error.localizedDescription
        appendLog(id: id, line: "同步失败: \(message)")

        if let rsyncError = error as? RsyncError, rsyncError.isAuthFailure {
            failedWithAuthError.insert(id)
            if autoActiveIDs.contains(id) {
                autoActiveIDs.remove(id)
                stopSchedulersOnly(id: id)
            }
        }

        let isAuto = autoActiveIDs.contains(id)
        states[id] = .failed(message: message, isAutoActive: isAuto)
        notifyFailureIfNeeded(config: config, message: message)

        if isAuto, let latest = tasks.first(where: { $0.id == id }) {
            scheduleNextTimerRun(for: latest)
        }
    }

    private func updateIdleOrAutoState(for config: SyncTaskConfig) {
        let id = config.id
        guard autoActiveIDs.contains(id) else {
            states[id] = .idle
            return
        }
        switch config.triggerMode {
        case .manual:
            states[id] = .idle
        case .interval:
            let nextDate = nextScheduledDates[id]
                ?? Date().addingTimeInterval(TimeInterval(config.activeIntervalSeconds))
            states[id] = .scheduled(nextRunAt: nextDate)
        case .watch:
            let nextPoll = config.needsRemotePolling ? nextScheduledDates[id] : nil
            states[id] = .watching(nextPollAt: nextPoll)
        }
    }

    private func notifyFailureIfNeeded(config: SyncTaskConfig, message: String) {
        let now = Date()
        if let previous = lastNotifiedFailure[config.id],
           previous.message == message,
           now.timeIntervalSince(previous.at) < notificationCooldownSeconds {
            return
        }
        lastNotifiedFailure[config.id] = (message: message, at: now)
        SyncNotificationService.notifyFailure(taskName: config.displayName, errorMessage: message)
    }

    private func appendLog(id: UUID, line: String) {
        guard tasks.contains(where: { $0.id == id }) else { return }
        let timestamp = Self.timeFormatter.string(from: Date())
        var list = logs[id] ?? []
        list.append("[\(timestamp)] \(line)")
        if list.count > maxLogLines {
            list.removeFirst(list.count - maxLogLines)
        }
        logs[id] = list
    }

    private func persistTasks() {
        do {
            try SyncPersistence.save(tasks)
            persistenceError = nil
        } catch {
            persistenceError = "保存同步配置失败: \(error.localizedDescription)"
        }
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}
