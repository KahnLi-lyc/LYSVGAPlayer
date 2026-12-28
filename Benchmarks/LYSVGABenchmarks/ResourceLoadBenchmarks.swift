import Darwin
import Foundation
import QuartzCore
import UIKit
import XCTest
@testable import LYSVGAPlayer

/// 只有已放入五份私有素材时，才测量多播放器同时冷加载的成本。
@MainActor
final class ResourceLoadBenchmarks: XCTestCase {
    // MARK: - 测试矩阵

    private enum Scenario: String, CaseIterable {
        case same, unique, mixed

        /// unique 仅隔离资源键，图片内容仍可复用，便于和 mixed 比较。
        func sources(count: Int, assets: [Data]) -> [LYSVGASource] {
            (0 ..< count).map { index in
                let fixture = self == .same ? 0 : index % assets.count
                let key = self == .unique ? index : fixture
                return .data(assets[fixture], cacheKey: "bench-\(key)")
            }
        }
    }

    func testConcurrentLoads() async throws {
        // 回退路径已被 Git 忽略，避免把私有素材作为 SwiftPM 资源打包。
        let shared = ProcessInfo.processInfo.environment["SIMULATOR_SHARED_RESOURCES_DIRECTORY"]
        var roots: [URL] = []
        if let shared, !shared.isEmpty {
            roots.append(URL(fileURLWithPath: shared))
        }
        roots.append(URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Results"))
        let directories = roots.map { $0.appendingPathComponent("lysvga-bench") }
        guard let directory = directories.first(where: { folder in
            (1 ... 5).allSatisfy { FileManager.default.isReadableFile(atPath: folder.appendingPathComponent("\($0).svga").path) }
        }) else {
            throw XCTSkip("未放入 lysvga-bench/1.svga 至 5.svga。")
        }
        let assets = try (1 ... 5).map { try Data(contentsOf: directory.appendingPathComponent("\($0).svga")) }
        let repeats = directory.appendingPathComponent("repeats.txt")
        let repeatCount: Int
        if FileManager.default.fileExists(atPath: repeats.path) {
            let text = try String(contentsOf: repeats, encoding: .utf8)
            repeatCount = try XCTUnwrap(Int(text.trimmingCharacters(in: .whitespacesAndNewlines)))
            guard repeatCount > 0 else { return XCTFail("repeats.txt 必须是正整数。") }
        } else {
            repeatCount = 1
        }

        #if LYSVGA_BASELINE
            // 0.2.0 的图片缓存上限固定，0 表示没有显式并发限制。
            let limits = [0]
            let standard = (count: 128, cost: 128 * 1_048_576)
        #else
            let limits = [2, 4, 6]
            let defaults = LYSVGAResourceConfiguration.default
            let standard = (count: defaults.imageCacheCountLimit, cost: defaults.imageCacheCostLimit)
            addTeardownBlock {
                await LYSVGAResources.configure(.default)
                await LYSVGAResources.clearMemoryCaches()
            }
        #endif

        for iteration in 1 ... repeatCount {
            for count in [9, 18, 36] {
                for scenario in Scenario.allCases {
                    let sources = scenario.sources(count: count, assets: assets)
                    for limit in limits {
                        var caches = [standard]
                        if limit == 4, scenario == .mixed {
                            for cache in [(256, 128 * 1_048_576), (128, 64 * 1_048_576)] where cache != standard {
                                caches.append(cache)
                            }
                        }
                        for cache in caches {
                            try await measureBatch(
                                sources, scenario: scenario, iteration: iteration, limit: limit, cache: cache
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - 批次测量

    private func measureBatch(
        _ sources: [LYSVGASource],
        scenario: Scenario,
        iteration: Int,
        limit: Int,
        cache: (count: Int, cost: Int)
    ) async throws {
        #if LYSVGA_BASELINE
            let version = "baseline"
            await LYSVGAAssetLoader.shared.clearMemoryCache()
            LYSVGAImagePreparer.resetCacheForTesting()
        #else
            let version = "current"
            var config = LYSVGAResourceConfiguration.default
            config.maximumConcurrentDecodes = limit
            config.maximumConcurrentPreparations = limit
            config.maximumConcurrentImageDecodes = limit
            config.maximumConcurrentPreheats = 2
            config.imageCacheCountLimit = cache.count
            config.imageCacheCostLimit = cache.cost
            await LYSVGAResources.configure(config)
            await LYSVGAResources.clearMemoryCaches()
        #endif
        LYSVGAResourceMetrics.reset()

        let sampler = ProcessSampler()
        sampler.start()
        let start = ProcessInfo.processInfo.systemUptime
        // 同批共用起点，包含调度和排队。保留所有渲染器，模拟多个播放器同时在屏。
        let frames = try await withThrowingTaskGroup(of: (LYSVGARenderer, Double).self) { group in
            for source in sources {
                group.addTask {
                    let video = try await LYSVGAAssetLoader.shared.load(source, cachePolicy: .memoryOnly)
                    return try await Self.firstFrame(video, start: start)
                }
            }
            var frames: [(LYSVGARenderer, Double)] = []
            for try await frame in group {
                frames.append(frame)
            }
            return frames
        }
        for (renderer, _) in frames {
            await renderer.waitForImagePreheat()
        }
        let wallMS = (ProcessInfo.processInfo.systemUptime - start) * 1_000
        var output = sampler.finish()
        let times = frames.map { $0.1 }.sorted()
        let metrics = LYSVGAResourceMetrics.snapshot()
        XCTAssertGreaterThan(metrics["assetDecode", default: 0], 0, "未记录资源解析，请检查计数点和缓存重置。")
        let hits = metrics["imageHit", default: 0]
        let joins = metrics["imageJoin", default: 0]
        let decodes = metrics["deferredDecode", default: 0] + metrics["eagerDecode", default: 0]
        let requests = Double(hits + joins + decodes)

        let middle = times.count / 2
        let median = times.count.isMultiple(of: 2) ? (times[middle - 1] + times[middle]) / 2 : times[middle]
        output.merge([
            "version": version,
            "scenario": scenario.rawValue,
            "count": frames.count,
            "iteration": iteration,
            "limit": limit,
            "imageCacheCountLimit": cache.count,
            "imageCacheCostLimit": cache.cost,
            "p50MS": median,
            "p95MS": times[Int(ceil(Double(times.count) * 0.95)) - 1],
            "wallMS": wallMS,
            "imageHitRate": requests > 0 ? Double(hits) / requests : 0,
            "imageReuseRate": requests > 0 ? Double(hits + joins) / requests : 0,
        ]) { _, value in value }
        for key in ["assetDecode", "deferredDecode", "eagerDecode", "imageHit", "imageJoin"] {
            output[key] = metrics[key, default: 0]
        }
        let json = try JSONSerialization.data(withJSONObject: output, options: .sortedKeys)
        print("LYSVGA_RESOURCE_RESULT \(String(decoding: json, as: UTF8.self))")
    }

    /// 和单播放器基准一致，计时到第 0 帧的离屏位图生成完成。
    private static func firstFrame(_ video: LYSVGAVideo, start: TimeInterval) async throws -> (LYSVGARenderer, Double) {
        let renderer = LYSVGARenderer()
        try await renderer.prepare(video: video)
        let bounds = CGRect(x: 0, y: 0, width: 256, height: 256)
        renderer.layout(in: bounds, contentMode: .scaleAspectFit, clipsToBounds: true)
        renderer.display(frame: 0)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 256 * 4, space: space,
                  bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { throw CocoaError(.coderInvalidValue) }
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        renderer.rootLayer.render(in: context)
        guard context.makeImage() != nil else { throw CocoaError(.coderInvalidValue) }
        return (renderer, (ProcessInfo.processInfo.systemUptime - start) * 1_000)
    }
}

// MARK: - 进程采样

/// 独立串行队列负责所有采样状态，避免主线程渲染阻塞采样。
private final class ProcessSampler: @unchecked Sendable {
    private let queue = DispatchQueue(label: "LYSVGABenchmarks.process")
    private lazy var timer = DispatchSource.makeTimerSource(queue: queue)
    private var startCPU = 0.0
    private var previousCPU = 0.0
    private var previousTime = 0.0
    private var peakCPU = 0.0
    private var startRSS: UInt64 = 0
    private var peakRSS: UInt64 = 0

    func start() {
        queue.sync {
            startRSS = residentBytes()
            peakRSS = startRSS
            startCPU = cpuSeconds()
            previousCPU = startCPU
            previousTime = ProcessInfo.processInfo.systemUptime
            timer.setEventHandler { [weak self] in self?.sample() }
            timer.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10))
            timer.resume()
        }
    }

    func finish() -> [String: Any] {
        queue.sync {
            timer.cancel()
            sample()
            return [
                "cpuMS": (cpuSeconds() - startCPU) * 1_000,
                "peakCPUPercent": peakCPU,
                "startRSSBytes": startRSS,
                "peakRSSBytes": peakRSS,
            ]
        }
    }

    /// CPU 按实际时间差折算为单核百分比。忽略过短的尾段，避免微秒级抖动放大峰值。
    private func sample() {
        peakRSS = max(peakRSS, residentBytes())
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - previousTime
        guard elapsed >= 0.001 else { return }
        let cpu = cpuSeconds()
        peakCPU = max(peakCPU, (cpu - previousCPU) * 100 / elapsed)
        previousCPU = cpu
        previousTime = now
    }

    private func cpuSeconds() -> Double {
        var value = timespec()
        guard clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &value) == 0 else { return 0 }
        return Double(value.tv_sec) + Double(value.tv_nsec) / 1_000_000_000
    }

    private func residentBytes() -> UInt64 {
        var info = mach_task_basic_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.resident_size) : 0
    }
}
