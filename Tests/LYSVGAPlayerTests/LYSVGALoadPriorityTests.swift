import XCTest
@testable import LYSVGAPlayer

@MainActor
final class LYSVGALoadPriorityTests: XCTestCase {
    /// 每类额度设为一个，便于逐次核对实际出队顺序。
    override func setUp() {
        super.setUp()
        addTeardownBlock {
            await LYSVGAResources.configure(.default)
            await LYSVGAResources.clearMemoryCaches()
        }
    }

    /// 配置串行预算，避免使用时间间隔推断是否插队。
    private func prepareScheduler() async -> LYSVGAResourceScheduler {
        var config = LYSVGAResourceConfiguration.default
        config.maximumConcurrentImageDecodes = 1
        config.maximumConcurrentPreparations = 1
        config.maximumConcurrentDecodes = 1
        await LYSVGAResources.configure(config)
        await LYSVGAResources.clearMemoryCaches()
        return .shared
    }

    // MARK: - 调度顺序

    /// 前台三个阶段都支持高优先级插队、同级先到先得，已运行的工作不受影响。
    func testPriorityAndFIFOWithoutPreemption() async throws {
        for work in [LYSVGAResourceScheduler.Work.decode, .preparation, .image] {
            let order = try await dispatch([.low, .normal, .high, .high, .normal], work: work)
            XCTAssertEqual(order, [2, 3, 1, 4, 0])
        }
    }

    /// 连续高优先级到达时，低优先级等待 16 次后以原有位置进入最高档。
    func testLowPriorityCannotStarve() async throws {
        let order = try await dispatch([.low] + Array(repeating: .high, count: 24), work: .decode)
        XCTAssertEqual(order.firstIndex(of: 0), 16)
        XCTAssertEqual(order.filter { $0 != 0 }, Array(1 ... 24))
    }

    /// 先占住额度，按已确认的登记顺序提交，再放行并记录实际运行次序。
    private func dispatch(
        _ priorities: [LYSVGALoadPriority],
        work: LYSVGAResourceScheduler.Work
    ) async throws -> [Int] {
        let scheduler = await prepareScheduler()
        try await scheduler.acquire(work)
        var order: [Int] = []
        var tasks: [Task<Void, Error>] = []
        for (index, priority) in priorities.enumerated() {
            tasks.append(Task { @MainActor in
                try await scheduler.acquire(work, priority: { priority })
                order.append(index)
                await scheduler.release(work)
            })
            await wait(work, for: Array(priorities.prefix(index + 1)))
        }
        XCTAssertTrue(order.isEmpty)
        await scheduler.release(work)
        for task in tasks { try await task.value }
        return order
    }

    // MARK: - 合并、取消及兼容性

    /// 多个不同优先级调用者共用一次解析，取消最高者后回到仍有效的最高值。
    func testMergedAssetTracksActiveWaiters() async throws {
        let scheduler = await prepareScheduler()
        let source = LYSVGASource.data(try TestSupport.fixture("matteRect"))
        let loader = LYSVGAAssetLoader()
        LYSVGAResourceMetrics.reset()
        try await scheduler.acquire(.decode)
        let first = Task { try await loader.load(source, priority: .low) }
        await wait(.decode, for: [.low])
        let legacy = Task { try await loader.load(source) }
        await wait(.decode, for: [.normal])
        let high = Task { try await loader.load(source, priority: .high) }
        await wait(.decode, for: [.high])
        high.cancel()
        let cancelled = await high.result
        XCTAssertThrowsError(try cancelled.get()) { XCTAssertEqual($0 as? LYSVGAError, .cancelled) }
        await wait(.decode, for: [.normal])
        legacy.cancel()
        await wait(.decode, for: [.low])
        await scheduler.release(.decode)
        _ = try await first.value
        XCTAssertEqual(LYSVGAResourceMetrics.snapshot()["assetDecode"], 1)
    }

    /// 加载时固定优先级，修改默认值只影响后续请求，旧入口保持普通优先级。
    func testPlayerCarriesPriorityThroughAllForegroundStages() async throws {
        let scheduler = await prepareScheduler()
        let player = LYSVGAPlayerView()
        XCTAssertEqual(player.loadPriority, .normal)
        XCTAssertEqual(LYSVGAImageView().loadPriority, .normal)
        let controller = LYSVGAPlayerController()
        XCTAssertEqual(controller.loadPriority, .normal)
        controller.loadPriority = .low
        XCTAssertEqual(controller.loadPriority, .low)
        let source = LYSVGASource.data(try TestSupport.fixture("matteBitmap"))
        let stages = [LYSVGAResourceScheduler.Work.decode, .preparation, .image]
        for work in stages { try await scheduler.acquire(work) }
        player.loadPriority = .high
        let task = Task { try await player.load(source, using: .shared) }
        for work in stages {
            await wait(work, for: [.high])
            player.loadPriority = .low
            await scheduler.release(work)
        }
        try await task.value
        XCTAssertEqual(player.playbackState, .ready)
        let video = try XCTUnwrap(player.video)
        try await scheduler.acquire(.preparation)
        let override = Task { try await player.setVideo(video, priority: .normal) }
        await wait(.preparation, for: [.normal])
        await scheduler.release(.preparation)
        try await override.value
        XCTAssertEqual(player.loadPriority, .low)
        player.clear()
    }

    /// 按实时队列判断合并和降级，超时后继续释放所持额度。
    private func wait(
        _ work: LYSVGAResourceScheduler.Work,
        for priorities: [LYSVGALoadPriority],
        line: UInt = #line
    ) async {
        let scheduler = LYSVGAResourceScheduler.shared
        let deadline = ContinuousClock.now + .seconds(3)
        while await scheduler.waitingPriorities(work) != priorities {
            guard ContinuousClock.now < deadline else {
                let actual = await scheduler.waitingPriorities(work)
                return XCTFail("\(work): \(actual) != \(priorities)", line: line)
            }
            await Task.yield()
        }
    }
}
