import CoreGraphics
import Foundation
import ImageIO

/// 创建后只读的 CGImage 可在解码线程和主线程间共享。
struct LYSVGAPreparedImage: @unchecked Sendable {
    /// 供图层直接使用的图片。
    let cgImage: CGImage
    /// 已通过 ImageIO 完成立即像素解码。
    let isPixelDecoded: Bool

    /// 动态图片和首帧准备默认不声明已解码像素。
    init(cgImage: CGImage, isPixelDecoded: Bool = false) {
        self.cgImage = cgImage
        self.isPixelDecoded = isPixelDecoded
    }
}

/// 同一次视频准备的可用图片和失败记录。
struct LYSVGAImagePreparation: Sendable {
    /// 以规范化资源名索引的图片。
    let images: [String: LYSVGAPreparedImage]
    /// 宽容模式下跳过的规范化资源名，按字典序排列。
    let failedKeys: [String]
}

enum LYSVGAImagePreparer {
    // MARK: - 图片准备

    /// 同一视频内共享图片数据的资源名只需提交一次解码。
    private typealias Source = (data: Data, keys: [String])
    /// 跨视频共享的在途请求与已完成图片。
    private static let requests = LYSVGAImageRequests()

    /// 首帧只创建图片，延后像素缓存。
    static var decodeOptions: CFDictionary {
        [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
        ] as CFDictionary
    }

    /// 预热阶段立即解码像素并保留缓存。
    static var eagerDecodeOptions: CFDictionary {
        [
            kCGImageSourceShouldCache: true,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary
    }

    /// 严格准备首帧。测试检查点必须按资源名独立执行，绕过缓存和请求合并。
    @concurrent
    static func prepare(
        _ video: LYSVGAVideo,
        checkpoint: (@Sendable () async -> Void)? = nil
    ) async throws -> [String: LYSVGAPreparedImage] {
        try await prepareImmediately(
            video,
            checkpoint: checkpoint,
            faultTolerance: .strict,
            phase: .deferred
        ).images
    }

    /// 按调用方优先级准备首帧，并在宽容模式下返回无法解码的资源名。
    @concurrent
    static func prepareReportingFailures(
        _ video: LYSVGAVideo,
        faultTolerance: LYSVGAFaultTolerance,
        priority: LYSVGALoadPriority = .normal
    ) async throws -> LYSVGAImagePreparation {
        try await prepareImmediately(video, faultTolerance: faultTolerance, phase: .deferred, priority: priority)
    }

    /// 复用已解码像素的缓存，跳过首帧准备时已确认损坏的资源。
    @concurrent
    static func prepareEagerly(
        _ video: LYSVGAVideo,
        faultTolerance: LYSVGAFaultTolerance = .strict,
        excluding failedKeys: Set<String> = []
    ) async throws -> [String: LYSVGAPreparedImage] {
        try await prepareImmediately(
            video,
            faultTolerance: faultTolerance,
            phase: .eager,
            excluding: failedKeys
        ).images
    }

    /// 保留原有的资源名规范化规则，在单次准备内归并相同图片的别名。
    private static func sources(
        in video: LYSVGAVideo,
        excluding failedKeys: Set<String>,
        groupAliases: Bool
    ) -> [Source] {
        var canonical: [String: Data] = [:]
        canonical.reserveCapacity(video.images.count)
        for (sourceKey, data) in video.images {
            let key = LYSVGAResourceKey.canonicalize(sourceKey)
            if !failedKeys.contains(key) { canonical[key] = data }
        }
        guard groupAliases else { return canonical.map { ($0.value, [$0.key]) } }
        var aliases: [Data: [String]] = [:]
        for (key, data) in canonical { aliases[data, default: []].append(key) }
        return aliases.map { ($0.key, $0.value) }
    }

    /// 根据当前阶段的并发上限填充任务组，每收回一项再补充一项。
    private static func prepareImmediately(
        _ video: LYSVGAVideo,
        checkpoint: (@Sendable () async -> Void)? = nil,
        faultTolerance: LYSVGAFaultTolerance,
        phase: LYSVGAImagePhase,
        priority: LYSVGALoadPriority = .normal,
        excluding failedKeys: Set<String> = []
    ) async throws -> LYSVGAImagePreparation {
        try Task.checkCancellation()
        let inputs = sources(in: video, excluding: failedKeys, groupAliases: checkpoint == nil)
        let configuration = await LYSVGAResourceScheduler.shared.configuration
        let limit = phase == .eager
            ? configuration.maximumConcurrentPreheats
            : configuration.maximumConcurrentImageDecodes
        return try await withThrowingTaskGroup(
            of: ([String], LYSVGAPreparedImage?).self
        ) { group in
            var pending = inputs.makeIterator()
            var result: [String: LYSVGAPreparedImage] = [:]
            var failures: [String] = []
            result.reserveCapacity(video.images.count)
            func enqueueNext() throws {
                while let source = pending.next() {
                    try Task.checkCancellation()
                    if checkpoint == nil, let image = requests.cachedImage(for: source.data, phase: phase) {
                        for key in source.keys { result[key] = image }
                        continue
                    }
                    enqueue(source)
                    break
                }
            }
            func enqueue(_ source: Source) {
                group.addTask {
                    try Task.checkCancellation()
                    let image: LYSVGAPreparedImage?
                    if let checkpoint {
                        await checkpoint()
                        try Task.checkCancellation()
                        image = try await decode(source.data, phase: phase)
                    } else {
                        image = try await requests.image(for: source.data, phase: phase, priority: priority) { shared in
                            try await decode(source.data, phase: phase, priority: shared)
                        }
                    }
                    try Task.checkCancellation()
                    if image == nil, faultTolerance == .strict, let key = source.keys.min() {
                        throw LYSVGAError.imagePreparationFailure(key)
                    }
                    return (source.keys, image)
                }
            }

            for _ in 0 ..< min(limit, inputs.count) {
                try enqueueNext()
            }
            while let (keys, image) = try await group.next() {
                try Task.checkCancellation()
                if let image {
                    for key in keys { result[key] = image }
                } else {
                    failures.append(contentsOf: keys)
                }
                try enqueueNext()
            }
            try Task.checkCancellation()
            return LYSVGAImagePreparation(images: result, failedKeys: failures.sorted())
        }
    }

    // MARK: - 解码与缓存

    /// 仅底层工作占用额度，调度器选取首帧请求时再读取有效等待者的最高优先级。
    private static func decode(
        _ data: Data,
        phase: LYSVGAImagePhase,
        priority: LYSVGARequestPriority? = nil
    ) async throws -> LYSVGAPreparedImage? {
        let eager = phase == .eager
        return try await LYSVGAResourceScheduler.shared.withPermit(
            eager ? .preheat : .image,
            priority: { priority?.current ?? .normal }
        ) {
            try Task.checkCancellation()
            LYSVGAResourceMetrics.record(eager ? .eagerDecode : .deferredDecode)
            guard let source = CGImageSourceCreateWithData(
                data as CFData,
                [kCGImageSourceShouldCache: true] as CFDictionary
            ), let image = CGImageSourceCreateImageAtIndex(
                source,
                0,
                eager ? eagerDecodeOptions : decodeOptions
            ) else { return nil }
            return LYSVGAPreparedImage(cgImage: image, isPixelDecoded: eager)
        }
    }

    /// 设置进程级图片缓存的张数和字节上限，任一为零时禁用。
    static func configureCache(countLimit: Int, costLimit: Int) {
        requests.configureCache(countLimit: countLimit, costLimit: costLimit)
    }

    /// 清除已完成图片，不影响已安装在图层上的内容。
    static func clearCache() {
        requests.clearCache()
    }

    /// 保留测试与基准入口，沿用当前缓存配置。
    static func resetCacheForTesting() {
        clearCache()
    }
}
