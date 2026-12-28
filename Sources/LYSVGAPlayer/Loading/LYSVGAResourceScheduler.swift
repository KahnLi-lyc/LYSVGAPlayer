import Foundation
import os

/// 同一进程共享额度，等待时挂起协程，实际解析和图片解码在 actor 外执行。
actor LYSVGAResourceScheduler {
    // MARK: - 调度状态

    /// 预热同时消耗图片总额度与预热子额度，一次申请避免嵌套等待。
    enum Work: Sendable {
        case decode, preparation, image, preheat
    }

    /// 每次申请单独标识，以便取消排队中的调用。
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    /// 所有 Loader 和 Renderer 使用同一个调度器。
    static let shared: LYSVGAResourceScheduler = {
        LYSVGAResources.observeMemoryWarnings()
        return LYSVGAResourceScheduler()
    }()

    /// 运行时生效的预算。
    private(set) var configuration = LYSVGAResourceConfiguration.default
    /// 正在实际执行的各类工作数。
    private var active: [Work: Int] = [:]
    /// 各类工作独立 FIFO，前台图片优先于排队中的预热。
    private var queues: [Work: [Waiter]] = [:]
    /// 本轮工作实际并行峰值，供测试和可选汇总使用。
    private(set) var peaks: [Work: Int] = [:]

    /// 延后汇总连续的小批任务，避免预热过程中逐张打印。
    private var summaryTask: Task<Void, Never>?

    // MARK: - 申请与归还

    /// 成功、取消和抛错路径都在工作退出后归还一次额度。
    @concurrent
    nonisolated func withPermit<Value: Sendable>(
        _ work: Work,
        operation: @Sendable () async throws -> Value
    ) async throws -> Value {
        try await acquire(work)
        do {
            try Task.checkCancellation()
            let value = try await operation()
            await release(work)
            return value
        } catch {
            await release(work)
            throw error
        }
    }

    /// 额度已满时挂起，取消与唤醒在同一 actor 上串行处理。
    func acquire(_ work: Work) async throws {
        try Task.checkCancellation()
        if canStart(work) {
            start(work)
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queues[work, default: []].append(Waiter(id: id, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancel(work, id: id) }
        }
    }

    /// 仅移除尚未唤醒的等待者。已唤醒者由 withPermit 检查取消并归还额度。
    private func cancel(_ work: Work, id: UUID) {
        guard let index = queues[work]?.firstIndex(where: { $0.id == id }) else { return }
        queues[work]?.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    /// 实际工作退出后，优先唤醒等待首阶段图片的播放器。
    func release(_ work: Work) {
        active[work, default: 0] -= 1
        drain()
    }

    /// 获取当前等待数量，用于验证排队与取消行为。
    func waitingCount(_ work: Work) -> Int {
        queues[work]?.count ?? 0
    }

    // MARK: - 预算

    /// 更新并发和缓存预算，不取消已在执行的工作。
    func configure(_ requested: LYSVGAResourceConfiguration) {
        summaryTask?.cancel()
        summaryTask = nil
        configuration = requested.normalized
        peaks = active
        peaks[.image] = imageCount
        LYSVGAImagePreparer.configureCache(
            countLimit: configuration.imageCacheCountLimit,
            costLimit: configuration.imageCacheCostLimit
        )
        LYSVGAResourceMetrics.setLogging(configuration.isLoggingEnabled)
        drain()
    }

    /// 实际同时执行的全部图片工作数。
    private var imageCount: Int {
        active[.image, default: 0] + active[.preheat, default: 0]
    }

    /// 预热只使用剩余的图片额度。
    private func canStart(_ work: Work) -> Bool {
        switch work {
        case .decode: active[work, default: 0] < configuration.maximumConcurrentDecodes
        case .preparation: active[work, default: 0] < configuration.maximumConcurrentPreparations
        case .image: imageCount < configuration.maximumConcurrentImageDecodes
        case .preheat:
            imageCount < configuration.maximumConcurrentImageDecodes &&
                active[work, default: 0] < configuration.maximumConcurrentPreheats
        }
    }

    /// 图片峰值包含两种图片工作。
    private func start(_ work: Work) {
        active[work, default: 0] += 1
        peaks[work] = max(peaks[work, default: 0], active[work, default: 0])
        peaks[.image] = max(peaks[.image, default: 0], imageCount)
    }

    /// 使用明确的顺序，避免预热抢占前台请求。
    private func drain() {
        for work in [Work.decode, .preparation, .image, .preheat] {
            while queues[work]?.isEmpty == false, canStart(work) {
                start(work)
                queues[work]?.removeFirst().continuation.resume()
            }
        }
        if configuration.isLoggingEnabled, summaryTask == nil, active.values.allSatisfy({ $0 == 0 }) {
            summaryTask = Task {
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch { return }
                summaryTask = nil
                guard active.values.allSatisfy({ $0 == 0 }) else { return }
                let stats = LYSVGAResourceMetrics.snapshot()
                let summary = "peaks=\(peaks) totals=\(stats)"
                Logger(subsystem: "LYSVGAPlayer", category: "Resources")
                    .info("[LYSVGA][SUMMARY] \(summary, privacy: .public)")
                peaks.removeAll(keepingCapacity: true)
            }
        }
    }
}
