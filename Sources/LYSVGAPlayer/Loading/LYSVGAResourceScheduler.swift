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
        /// 合并请求可在等待期间升降级。
        let priority: @Sendable () -> LYSVGALoadPriority
        /// 同类工作获准次数，用于计算等待期间被越过的次数。
        let turn: UInt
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
    /// 图片准备和预热共享计数，其余阶段独立计数。
    private var turns: [Work: UInt] = [:]
    /// 两次预热保底机会之间优先处理的前台图片数。
    private var imagesSincePreheat: UInt = 0
    /// 每等待八次发放，临时提高一级，最高到 high。
    private static let promotionInterval: UInt = 8
    /// 同级保留登记顺序，出队时才计算优先级。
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
        priority: @escaping @Sendable () -> LYSVGALoadPriority = { .normal },
        operation: @Sendable () async throws -> Value
    ) async throws -> Value {
        try await acquire(work, priority: priority)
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
    func acquire(
        _ work: Work,
        priority: @escaping @Sendable () -> LYSVGALoadPriority = { .normal }
    ) async throws {
        try Task.checkCancellation()
        if canStart(work) {
            start(work)
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let turn = turns[work == .preheat ? .image : work, default: 0]
                let waiter = Waiter(id: id, priority: priority, turn: turn, continuation: continuation)
                queues[work, default: []].append(waiter)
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

    /// 按原始入队顺序返回业务优先级，便于验证合并和取消。
    func waitingPriorities(_ work: Work) -> [LYSVGALoadPriority] {
        queues[work]?.map { $0.priority() } ?? []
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
        if work == .image { imagesSincePreheat &+= 1 }
        if work == .preheat { imagesSincePreheat = 0 }
        turns[work == .preheat ? .image : work, default: 0] &+= 1
        active[work, default: 0] += 1
        peaks[work] = max(peaks[work, default: 0], active[work, default: 0])
        peaks[.image] = max(peaks[.image, default: 0], imageCount)
    }

    // MARK: - 优先级与公平性

    /// 取当前有效优先级最高的首个请求，老请求最终也会进入最高档。
    private func resumeNext(_ work: Work) {
        guard let queue = queues[work], !queue.isEmpty else { return }
        let turn = turns[work, default: 0]
        var selected = 0
        var best = -1
        if work != .preheat, queue.count > 1 {
            for (index, waiter) in queue.enumerated() {
                let age = (turn &- waiter.turn) / Self.promotionInterval
                let score = waiter.priority().rawValue + Int(min(age, 2))
                if score > best {
                    selected = index
                    best = score
                    if score >= LYSVGALoadPriority.high.rawValue { break }
                }
            }
        }
        start(work)
        queues[work]?.remove(at: selected).continuation.resume()
    }

    /// 常规情况下首帧优先。持续有前台图片时也为等待过久的预热保留进度。
    private func drain() {
        for work in [Work.decode, .preparation] {
            while queues[work]?.isEmpty == false, canStart(work) { resumeNext(work) }
        }
        while canStart(.image) {
            let hasImage = queues[.image]?.isEmpty == false
            let threshold = 2 * Self.promotionInterval
            if let first = queues[.preheat]?.first, canStart(.preheat),
               !hasImage || (imagesSincePreheat >= threshold && (turns[.image, default: 0] &- first.turn) >= threshold) {
                resumeNext(.preheat)
            } else if hasImage {
                resumeNext(.image)
            } else {
                break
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
