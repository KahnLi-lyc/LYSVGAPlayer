import UIKit
import XCTest
@testable import LYSVGAPlayer

@MainActor
final class LYSVGAResourceSchedulerTests: XCTestCase {
    // MARK: - 资源预算

    /// 每个用例结束后恢复共享预算，避免干扰其他播放和缓存用例。
    override func setUp() {
        super.setUp()
        addTeardownBlock {
            await LYSVGAResources.configure(.default)
            await LYSVGAResources.clearMemoryCaches()
        }
    }

    /// 并发最小为一，预热只使用图片总额度的子集。
    func testConfigurationNormalizesBudgets() async {
        var config = LYSVGAResourceConfiguration.default
        config.maximumConcurrentDecodes = -1
        config.maximumConcurrentPreparations = 0
        config.maximumConcurrentImageDecodes = 0
        config.maximumConcurrentPreheats = 100
        config.imageCacheCountLimit = -1
        config.imageCacheCostLimit = -1
        await LYSVGAResources.configure(config)
        let actual = await LYSVGAResourceScheduler.shared.configuration
        XCTAssertEqual(actual.maximumConcurrentDecodes, 1)
        XCTAssertEqual(actual.maximumConcurrentPreparations, 1)
        XCTAssertEqual(actual.maximumConcurrentImageDecodes, 1)
        XCTAssertEqual(actual.maximumConcurrentPreheats, 1)
        XCTAssertEqual(actual.imageCacheCountLimit, 0)
        XCTAssertEqual(actual.imageCacheCostLimit, 0)
    }

    /// 下调额度不抢占正在执行的工作；前台换图插队，预热取消不影响前台。
    func testShrinkPriorityAndQueuedCancellation() async throws {
        let scheduler = LYSVGAResourceScheduler()
        var config = LYSVGAResourceConfiguration.default
        config.maximumConcurrentImageDecodes = 2
        await scheduler.configure(config)
        try await scheduler.acquire(.preheat)
        try await scheduler.acquire(.image)
        let preheat = Task { try await scheduler.acquire(.preheat) }
        await waitForQueue(scheduler, .preheat, count: 1)
        let image = Task { try await scheduler.acquire(.image) }
        await waitForQueue(scheduler, .image, count: 1)
        config.maximumConcurrentImageDecodes = 1
        await scheduler.configure(config)
        await scheduler.release(.image)
        await waitForQueue(scheduler, .image, count: 1)
        await scheduler.release(.preheat)
        let remaining = await scheduler.waitingCount(.preheat)
        XCTAssertEqual(remaining, 1)
        preheat.cancel()
        if case let .failure(error) = await preheat.result {
            XCTAssertTrue(error is CancellationError)
        } else {
            await scheduler.release(.preheat)
            XCTFail("预热不应抢在前台图片之前")
        }
        try await image.value
        await scheduler.release(.image)
        await waitForQueue(scheduler, .preheat, count: 0)
    }

    /// 在同一额度下交替抛错和成功，验证所有终止路径都会归还额度。
    func testThrowingWorkReleasesPermit() async throws {
        let scheduler = LYSVGAResourceScheduler()
        for _ in 0 ..< 8 {
            do {
                try await scheduler.withPermit(.decode) { throw LYSVGAError.cancelled }
                XCTFail("应传播操作失败")
            } catch {
                XCTAssertEqual(error as? LYSVGAError, .cancelled)
            }
        }
        let peaks = await scheduler.peaks
        XCTAssertEqual(peaks[.decode], 1)
    }

    // MARK: - 端到端并发

    /// 36 个独立播放环境只做一次同键解析，独立键和多个 Loader 同样受全局限额约束。
    func testConcurrentPlayersShareDecodeAndRespectLimits() async throws {
        var config = LYSVGAResourceConfiguration.default
        config.maximumConcurrentDecodes = 2
        config.maximumConcurrentPreparations = 2
        config.maximumConcurrentImageDecodes = 2
        config.maximumConcurrentPreheats = 1
        let data = try TestSupport.fixture("matteBitmap")
        for sameKey in [true, false] {
            await LYSVGAResources.configure(config)
            await LYSVGAResources.clearMemoryCaches()
            LYSVGAResourceMetrics.reset()
            let loaders = [LYSVGAAssetLoader(), LYSVGAAssetLoader()]
            let players = (0 ..< 36).map { _ in LYSVGAPlayerView() }
            let tasks = players.enumerated().map { index, player in
                Task { @MainActor in
                    let key = sameKey ? 0 : index
                    try await player.load(.data(data, cacheKey: "test-\(key)"), using: loaders[key % 2])
                    await player.rendererForTesting?.waitForImagePreheat()
                }
            }
            for task in tasks { try await task.value }
            for player in players {
                XCTAssertEqual(player.playbackState, .ready)
                player.clear()
            }
            let peaks = await LYSVGAResourceScheduler.shared.peaks
            for work in [LYSVGAResourceScheduler.Work.decode, .preparation, .image, .preheat] {
                XCTAssertGreaterThan(peaks[work, default: 0], 0)
                XCTAssertLessThanOrEqual(peaks[work, default: 0], work == .preheat ? 1 : 2)
            }
            XCTAssertEqual(LYSVGAResourceMetrics.snapshot()["assetDecode"], sameKey ? 1 : 36)
        }
    }

    /// 清空旧视图应直接撤销排队的解析和准备，即使调用方没有额外取消 Task。
    func testClearRemovesQueuedPlayerWork() async throws {
        var config = LYSVGAResourceConfiguration.default
        config.maximumConcurrentDecodes = 1
        config.maximumConcurrentPreparations = 1
        await LYSVGAResources.configure(config)
        let scheduler = LYSVGAResourceScheduler.shared
        let data = try TestSupport.fixture("matteBitmap")
        let video = try await LYSVGAAssetLoader().load(.data(data))
        let player = LYSVGAPlayerView()
        LYSVGAResourceMetrics.reset()
        for stage in [LYSVGAResourceScheduler.Work.decode, .preparation] {
            try await scheduler.acquire(stage)
            let task = Task {
                if stage == .decode {
                    try await player.load(.data(data), using: LYSVGAAssetLoader())
                } else {
                    try await player.setVideo(video)
                }
            }
            await waitForQueue(scheduler, stage, count: 1)
            player.clear()
            await waitForQueue(scheduler, stage, count: 0)
            await scheduler.release(stage)
            let result = await task.result
            XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? LYSVGAError, .cancelled) }
            XCTAssertNil(player.video)
        }
        XCTAssertTrue(LYSVGAResourceMetrics.snapshot().isEmpty)
    }

    /// 清理前排队的任务允许交付，但必须阻止旧模型回填。
    func testClearWhileQueuedDoesNotRefillModelCache() async throws {
        let scheduler = LYSVGAResourceScheduler.shared
        var config = LYSVGAResourceConfiguration.default
        config.maximumConcurrentDecodes = 1
        await LYSVGAResources.configure(config)
        let source = LYSVGASource.data(try TestSupport.fixture("matteRect"))
        await LYSVGAResources.clearMemoryCaches()
        try await scheduler.acquire(.decode)
        let task = Task { try await LYSVGAAssetLoader.shared.load(source) }
        await waitForQueue(scheduler, .decode, count: 1)
        await LYSVGAResources.clearMemoryCaches()
        await scheduler.release(.decode)
        let original = try await task.value
        let next = try await LYSVGAAssetLoader.shared.load(source)
        XCTAssertFalse(original.renderPlanBox === next.renderPlanBox)
    }

    /// 内存警告应取消排队预热并释放共享缓存，保留当前播放和自定义 Loader。
    func testMemoryWarningClearsSharedResourcesAndKeepsPlayback() async throws {
        let source = LYSVGASource.data(try TestSupport.fixture("matteBitmap"))
        let custom = LYSVGAAssetLoader()
        let customVideo = try await custom.load(source)
        let video = try await LYSVGAAssetLoader.shared.load(source)
        let player = LYSVGAPlayerView()
        var config = LYSVGAResourceConfiguration.default
        config.maximumConcurrentPreheats = 1
        await LYSVGAResources.configure(config)
        await LYSVGAResources.clearPreparedImageCache()
        let scheduler = LYSVGAResourceScheduler.shared
        try await scheduler.acquire(.preheat)
        do {
            try await player.setVideo(video)
            player.repeatMode = .forever
            try player.play()
            await waitForQueue(scheduler, .preheat, count: 1)
            NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
            await waitForQueue(scheduler, .preheat, count: 0)
            XCTAssertEqual(player.playbackState, .playing)
            player.clear()
        } catch {
            await scheduler.release(.preheat)
            throw error
        }
        await scheduler.release(.preheat)
        // 预热取消和共享 Loader 清理分属不同的 actor，等待两者都完成。
        let deadline = ContinuousClock.now + .seconds(3)
        var refreshed = try await LYSVGAAssetLoader.shared.load(source)
        while refreshed.renderPlanBox === video.renderPlanBox, ContinuousClock.now < deadline {
            await Task.yield()
            refreshed = try await LYSVGAAssetLoader.shared.load(source)
        }
        let reused = try await custom.load(source)
        XCTAssertFalse(video.renderPlanBox === refreshed.renderPlanBox)
        XCTAssertTrue(customVideo.renderPlanBox === reused.renderPlanBox)
        LYSVGAResourceMetrics.reset()
        _ = try await LYSVGAImagePreparer.prepare(refreshed)
        XCTAssertGreaterThan(LYSVGAResourceMetrics.snapshot()["deferredDecode", default: 0], 0)
    }

    /// 等到指定队列状态，超时给出实际工作类型。
    private func waitForQueue(
        _ scheduler: LYSVGAResourceScheduler,
        _ work: LYSVGAResourceScheduler.Work,
        count: Int
    ) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while await scheduler.waitingCount(work) != count {
            guard ContinuousClock.now < deadline else { return XCTFail("等待 \(work) 队列超时") }
            await Task.yield()
        }
    }
}
