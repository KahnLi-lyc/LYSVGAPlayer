import CoreGraphics
import Foundation

/// 首帧与预热可以并行，只有同一阶段的在途请求才能互相等待。
enum LYSVGAImagePhase: Hashable, Sendable {
    case deferred
    case eager
}

/// 在同一把锁内完成缓存查询和请求登记，避免查空后错过另一请求的写回。
/// 所有可变状态均由 lock 保护，解码、取消任务和恢复等待者都在锁外执行。
final class LYSVGAImageRequests: @unchecked Sendable {
    // MARK: - 请求状态

    /// nil 表示 ImageIO 无法识别图片，调用方各自按资源名和容错策略处理。
    private typealias Waiter = CheckedContinuation<LYSVGAPreparedImage?, Error>

    /// 图片内容与像素解码阶段共同标识在途工作。
    private struct Key: Hashable, Sendable {
        /// 原始编码数据，跨视频、跨资源名复用。
        let data: Data
        /// 只让首帧读取已完成的预热结果，避免等待在途预热。
        let phase: LYSVGAImagePhase
    }

    /// 单次底层解码及其独立的等待者。
    private struct Request {
        /// 使用首位等待者的唯一标识区分同一图片的历次请求。
        let id: UUID
        /// 仅当最后一位等待者退出时取消。
        let task: Task<Void, Never>
        /// 首帧由所有有效等待者共同决定优先级，后台预热不参与业务优先级调度。
        let priority: LYSVGARequestPriority?
        /// 每个调用方独立恢复，取消不会影响其他调用方。
        var waiters: [UUID: Waiter]
        /// 清理缓存前启动的工作仍可交付，但不能重新填充缓存。
        var allowsWrite = true
    }

    /// NSCache 需要引用类型作为缓存值。
    private final class Box {
        /// 已准备的不可变图片。
        let image: LYSVGAPreparedImage

        /// 保存当前阶段的解码结果。
        init(_ image: LYSVGAPreparedImage) {
            self.image = image
        }
    }

    /// 保护缓存配置、在途请求及两者之间的状态切换。
    private let lock = NSLock()
    /// 每份编码数据只保留一个结果，已解码像素的图片优先。
    private let storage = NSCache<NSData, Box>()
    /// 同一份数据最多同时进行一次首帧准备与一次预热。
    private var requests: [Key: Request] = [:]

    /// 初始化进程级图片缓存。
    init() {
        let defaults = LYSVGAResourceConfiguration.default
        configureCache(countLimit: defaults.imageCacheCountLimit, costLimit: defaults.imageCacheCostLimit)
    }

    // MARK: - 在途合并

    /// 热路径无需创建子任务。NSCache 支持并发查询，未命中时在登记前再次检查。
    func cachedImage(for data: Data, phase: LYSVGAImagePhase) -> LYSVGAPreparedImage? {
        guard let image = storage.object(forKey: data as NSData)?.image,
              phase == .deferred || image.isPixelDecoded else { return nil }
        LYSVGAResourceMetrics.record(.imageHit)
        return image
    }

    /// 命中缓存、加入现有请求或启动新任务。取消只移除本次调用的等待者。
    func image(
        for data: Data,
        phase: LYSVGAImagePhase,
        priority: LYSVGALoadPriority,
        decode: @escaping @Sendable (LYSVGARequestPriority?) async throws -> LYSVGAPreparedImage?
    ) async throws -> LYSVGAPreparedImage? {
        let key = Key(data: data, phase: phase)
        let id = UUID()
        let image: LYSVGAPreparedImage? = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<LYSVGAPreparedImage?, Error>? = lock.withLock {
                    // 取消处理可能先于登记执行，必须在同一个临界区再次检查。
                    guard !Task.isCancelled else { return .failure(CancellationError()) }
                    if let cached = cachedImage(for: data, phase: phase) {
                        return .success(cached)
                    }
                    if requests[key] != nil {
                        requests[key]?.waiters[id] = continuation
                        requests[key]?.priority?.add(priority, id: id)
                        LYSVGAResourceMetrics.record(.imageJoin)
                        return nil
                    }
                    let shared = phase == .deferred ? LYSVGARequestPriority(priority, id: id) : nil
                    let task = Task {
                        do {
                            try Task.checkCancellation()
                            let image = try await decode(shared)
                            complete(key, id: id, result: .success(image))
                        } catch {
                            complete(key, id: id, result: .failure(error))
                        }
                    }
                    requests[key] = Request(id: id, task: task, priority: shared, waiters: [id: continuation])
                    return nil
                }
                if let immediate { continuation.resume(with: immediate) }
            }
        } onCancel: {
            self.cancel(key, waiterID: id)
        }
        try Task.checkCancellation()
        return image
    }

    /// 先移除失去全部等待者的请求，允许相同数据立即发起新一轮解码。
    private func cancel(_ key: Key, waiterID: UUID) {
        var task: Task<Void, Never>?
        let waiter = lock.withLock { () -> Waiter? in
            guard let waiter = requests[key]?.waiters.removeValue(forKey: waiterID) else { return nil }
            requests[key]?.priority?.remove(id: waiterID)
            if requests[key]?.waiters.isEmpty == true {
                task = requests.removeValue(forKey: key)?.task
            }
            return waiter
        }
        task?.cancel()
        waiter?.resume(throwing: CancellationError())
    }

    /// 同步 ImageIO 可能在任务取消后才返回，旧任务不能覆盖新结果或唤醒新等待者。
    private func complete(_ key: Key, id: UUID, result: Result<LYSVGAPreparedImage?, Error>) {
        var delivery = result
        let request = lock.withLock { () -> Request? in
            guard requests[key]?.id == id, let current = requests.removeValue(forKey: key) else {
                return nil
            }
            if current.allowsWrite, case let .success(image?) = result {
                delivery = .success(insertPreferred(image, for: key.data))
            }
            return current
        }
        guard let request else { return }
        for waiter in request.waiters.values { waiter.resume(with: delivery) }
    }

    // MARK: - 缓存管理

    /// 任一上限为零时禁用缓存，仍保留请求合并。
    func configureCache(countLimit: Int, costLimit: Int) {
        lock.withLock {
            if countLimit < storage.countLimit || costLimit < storage.totalCostLimit {
                removeAllLocked()
            }
            storage.countLimit = max(0, countLimit)
            storage.totalCostLimit = max(0, costLimit)
        }
    }

    /// 释放所有缓存图片，保留当前调用方仍在等待的工作。
    func clearCache() {
        lock.withLock { removeAllLocked() }
    }

    /// 清理时阻止之前登记的工作在完成后重新写入。
    private func removeAllLocked() {
        storage.removeAllObjects()
        for key in requests.keys { requests[key]?.allowsWrite = false }
    }

    /// 在锁内写入结果，较晚完成的首帧准备不能把已解码的缓存降级。
    private func insertPreferred(_ image: LYSVGAPreparedImage, for data: Data) -> LYSVGAPreparedImage {
        guard storage.countLimit > 0, storage.totalCostLimit > 0 else { return image }
        let key = data as NSData
        if let cached = storage.object(forKey: key)?.image, cached.isPixelDecoded || !image.isPixelDecoded {
            return cached
        }
        let cost = Self.cost(of: image.cgImage, encodedDataCount: data.count)
        if cost <= storage.totalCostLimit {
            storage.setObject(Box(image), forKey: key, cost: cost)
        }
        return image
    }

    /// 编码数据和像素内存都计入缓存成本，溢出时按最大值计算。
    private static func cost(of image: CGImage, encodedDataCount: Int) -> Int {
        let (decodedCost, multiplicationOverflow) = image.bytesPerRow.multipliedReportingOverflow(
            by: image.height
        )
        guard multiplicationOverflow == false else { return Int.max }
        let (totalCost, additionOverflow) = decodedCost.addingReportingOverflow(encodedDataCount)
        return additionOverflow ? Int.max : totalCost
    }
}
