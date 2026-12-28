import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import LYSVGAPlayer

final class LYSVGAImagePreparerTests: XCTestCase {
    override func setUp() {
        super.setUp()
        LYSVGAImagePreparer.resetCacheForTesting()
    }

    func testPreparesValidPNGAndCanonicalizesItsKey() async throws {
        let video = try makeVideo(images: ["pixel.MATTE.PNG": validPNG])

        let images = try await LYSVGAImagePreparer.prepare(video)

        let image = try XCTUnwrap(images["pixel"]?.cgImage)
        XCTAssertEqual(image.width, 1)
        XCTAssertEqual(image.height, 1)
    }

    func testCorruptImageThrowsKeyedPreparationFailure() async throws {
        let video = try makeVideo(images: ["broken.png": Data("not-an-image".utf8)])

        do {
            _ = try await LYSVGAImagePreparer.prepare(video)
            XCTFail("Expected imagePreparationFailure.")
        } catch {
            XCTAssertEqual(error as? LYSVGAError, .imagePreparationFailure("broken"))
        }
    }

    func testLenientPreparationSkipsCorruptImagesAndKeepsValidOnes() async throws {
        let video = try makeVideo(images: [
            "broken.png": Data("not-an-image".utf8),
            "pixel.png": validPNG,
        ])

        let lenient = try await LYSVGAImagePreparer.prepareReportingFailures(video, faultTolerance: .lenient)
        XCTAssertNotNil(lenient.images["pixel"])
        XCTAssertNil(lenient.images["broken"])
        XCTAssertEqual(lenient.failedKeys, ["broken"])

        do {
            _ = try await LYSVGAImagePreparer.prepareReportingFailures(video, faultTolerance: .strict)
            XCTFail("Strict preparation must fail.")
        } catch {
            XCTAssertEqual(error as? LYSVGAError, .imagePreparationFailure("broken"))
        }
    }

    func testTruncatedPNGWithRecognizableContainerThrowsPreparationFailure() async throws {
        let truncatedPNG = Data(validPNG.prefix(33))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(truncatedPNG as CFData, nil))
        XCTAssertGreaterThan(CGImageSourceGetCount(source), 0)
        let video = try makeVideo(images: ["truncated.png": truncatedPNG])

        do {
            _ = try await LYSVGAImagePreparer.prepare(video)
            XCTFail("Expected imagePreparationFailure.")
        } catch {
            XCTAssertEqual(error as? LYSVGAError, .imagePreparationFailure("truncated"))
        }
    }

    func testEmptyImagesReturnEmptyDictionary() async throws {
        let images = try await LYSVGAImagePreparer.prepare(makeVideo(images: [:]))

        XCTAssertTrue(images.isEmpty)
    }

    func testDecodeOptionsDeferPixelCachingUntilFirstDisplay() {
        let options = LYSVGAImagePreparer.decodeOptions as NSDictionary

        XCTAssertEqual(options[kCGImageSourceShouldCache as String] as? Bool, false)
        XCTAssertEqual(options[kCGImageSourceShouldCacheImmediately as String] as? Bool, false)
    }

    func testEagerDecodeOptionsCachePixelsImmediately() {
        let options = LYSVGAImagePreparer.eagerDecodeOptions as NSDictionary

        XCTAssertEqual(options[kCGImageSourceShouldCache as String] as? Bool, true)
        XCTAssertEqual(options[kCGImageSourceShouldCacheImmediately as String] as? Bool, true)
    }

    func testEagerPreparationReplacesDeferredCacheEntry() async throws {
        let video = try makeVideo(images: ["pixel.png": validPNG])
        let deferred = try await LYSVGAImagePreparer.prepare(video)
        let eager = try await LYSVGAImagePreparer.prepareEagerly(video)
        let reused = try await LYSVGAImagePreparer.prepare(video)

        let deferredImage = try XCTUnwrap(deferred["pixel"]?.cgImage)
        let eagerImage = try XCTUnwrap(eager["pixel"]?.cgImage)
        let reusedImage = try XCTUnwrap(reused["pixel"]?.cgImage)
        XCTAssertFalse(deferredImage === eagerImage)
        XCTAssertTrue(eagerImage === reusedImage)
    }

    func testReusesPreparedImageForIdenticalDataAcrossVideosAndResourceKeys() async throws {
        let firstImages = try await LYSVGAImagePreparer.prepare(
            makeVideo(images: ["first.png": validPNG])
        )
        let secondImages = try await LYSVGAImagePreparer.prepare(
            makeVideo(images: ["second.png": validPNG])
        )

        let firstImage = try XCTUnwrap(firstImages["first"]?.cgImage)
        let secondImage = try XCTUnwrap(secondImages["second"]?.cgImage)
        XCTAssertTrue(firstImage === secondImage)
    }

    func testReusesPreparedImageForIdenticalDataWithinOneVideo() async throws {
        let images = try await LYSVGAImagePreparer.prepare(
            makeVideo(images: ["first.png": validPNG, "second.png": validPNG])
        )

        let firstImage = try XCTUnwrap(images["first"]?.cgImage)
        let secondImage = try XCTUnwrap(images["second"]?.cgImage)
        XCTAssertTrue(firstImage === secondImage)
    }

    func testConcurrentPreparationsConvergeOnOnePreparedImage() async throws {
        let firstVideo = try makeVideo(images: ["first.png": validPNG])
        let secondVideo = try makeVideo(images: ["second.png": validPNG])

        async let firstImages = LYSVGAImagePreparer.prepare(firstVideo)
        async let secondImages = LYSVGAImagePreparer.prepare(secondVideo)
        let (firstResult, secondResult) = try await (firstImages, secondImages)

        let firstImage = try XCTUnwrap(firstResult["first"]?.cgImage)
        let secondImage = try XCTUnwrap(secondResult["second"]?.cgImage)
        XCTAssertTrue(firstImage === secondImage)
    }

    // MARK: - 共享解码与取消

    /// 同一图片仅排队一次，新等待者可提升优先级，逐个取消后恢复到仍在等待的最高级别。
    func testQueuedFirstFrameTracksHighestRemainingWaiterPriority() async throws {
        let data = validPNG
        let first = try makeVideo(images: ["first.png": data])
        let second = try makeVideo(images: ["second.png": data])
        let third = try makeVideo(images: ["third.png": data])
        let scheduler = LYSVGAResourceScheduler.shared
        LYSVGAResourceMetrics.reset()
        defer { LYSVGAResourceMetrics.setLogging(false) }

        let held = try await holdImagePermits()
        let low = Task {
            try await LYSVGAImagePreparer.prepareReportingFailures(first, faultTolerance: .strict, priority: .low)
        }
        await waitUntil { await scheduler.waitingPriorities(.image) == [.low] }
        let normal = Task {
            try await LYSVGAImagePreparer.prepareReportingFailures(second, faultTolerance: .strict)
        }
        await waitUntil { await scheduler.waitingPriorities(.image) == [.normal] }
        let high = Task {
            try await LYSVGAImagePreparer.prepareReportingFailures(third, faultTolerance: .strict, priority: .high)
        }
        await waitUntil { await scheduler.waitingPriorities(.image) == [.high] }

        high.cancel()
        await waitUntil { await scheduler.waitingPriorities(.image) == [.normal] }
        normal.cancel()
        await waitUntil { await scheduler.waitingPriorities(.image) == [.low] }
        await releaseImagePermits(held)

        let highResult = await high.result
        let normalResult = await normal.result
        XCTAssertThrowsError(try highResult.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertThrowsError(try normalResult.get()) { XCTAssertTrue($0 is CancellationError) }
        let prepared = try await low.value
        XCTAssertNotNil(prepared.images["first"])
        let metrics = LYSVGAResourceMetrics.snapshot()
        XCTAssertEqual(metrics["imageJoin"], 2)
        XCTAssertEqual(metrics["deferredDecode"], 1)
    }

    /// 首位等待者退出后，第二位仍取得同一次预热的结果，后续预热直接命中缓存。
    func testCancellingFirstPreheatWaiterPreservesSharedWorkAndEagerCache() async throws {
        let data = validPNG
        let first = try makeVideo(images: ["first.png": data])
        let second = try makeVideo(images: ["second.png": data])
        LYSVGAResourceMetrics.reset()
        defer { LYSVGAResourceMetrics.setLogging(false) }

        let held = try await holdImagePermits()
        let owner = Task { try await LYSVGAImagePreparer.prepareEagerly(first) }
        await waitUntil { await LYSVGAResourceScheduler.shared.waitingCount(.preheat) == 1 }
        let other = Task { try await LYSVGAImagePreparer.prepareEagerly(second) }
        await waitUntil { LYSVGAResourceMetrics.snapshot()["imageJoin"] == 1 }

        let finished = ImagePreparationCheckpointCounter()
        let observation = Task {
            let result = await owner.result
            await finished.increment()
            return result
        }
        owner.cancel()
        await waitUntil { await finished.count == 1 }
        let queued = await LYSVGAResourceScheduler.shared.waitingCount(.preheat)
        await releaseImagePermits(held)
        let ownerResult = await observation.value
        XCTAssertThrowsError(try ownerResult.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(queued, 1)
        let shared = try await other.value
        let reused = try await LYSVGAImagePreparer.prepareEagerly(first)
        let image = try XCTUnwrap(shared["second"])
        XCTAssertTrue(image.isPixelDecoded)
        XCTAssertTrue(image.cgImage === reused["first"]?.cgImage)
        let metrics = LYSVGAResourceMetrics.snapshot()
        XCTAssertEqual(metrics["eagerDecode"], 1)
        XCTAssertEqual(metrics["imageHit"], 1)
    }

    /// 多个视频共用损坏数据时，只解码一次，每个调用者按各自的资源名和策略报告失败。
    func testSharedDecodeFailureKeepsEachWaitersKeysAndTolerance() async throws {
        let invalid = Data("broken-image".utf8)
        let strict = try makeVideo(images: ["strict.png": invalid])
        let lenient = try makeVideo(images: ["z.png": invalid, "a.matte.png": invalid])
        LYSVGAResourceMetrics.reset()
        defer { LYSVGAResourceMetrics.setLogging(false) }

        let held = try await holdImagePermits()
        let owner = Task {
            try await LYSVGAImagePreparer.prepareReportingFailures(lenient, faultTolerance: .lenient)
        }
        await waitUntil { await LYSVGAResourceScheduler.shared.waitingCount(.image) == 1 }
        let joined = Task { try await LYSVGAImagePreparer.prepare(strict) }
        await waitUntil { LYSVGAResourceMetrics.snapshot()["imageJoin"] == 1 }
        await releaseImagePermits(held)

        let failures = try await owner.value
        XCTAssertEqual(failures.failedKeys, ["a", "z"])
        XCTAssertTrue(failures.images.isEmpty)
        let strictResult = await joined.result
        XCTAssertThrowsError(try strictResult.get()) {
            XCTAssertEqual($0 as? LYSVGAError, .imagePreparationFailure("strict"))
        }
        XCTAssertEqual(LYSVGAResourceMetrics.snapshot()["deferredDecode"], 1)
    }

    /// 首帧提权不影响预热，取消最后一位预热等待者只撤销对应的工作。
    func testLastWaiterCancelsOnlyItsStageAndAllowsRetry() async throws {
        let video = try makeVideo(images: ["pixel.png": validPNG])
        LYSVGAResourceMetrics.reset()
        defer { LYSVGAResourceMetrics.setLogging(false) }

        let held = try await holdImagePermits()
        let preheat = Task { try await LYSVGAImagePreparer.prepareEagerly(video) }
        await waitUntil { await LYSVGAResourceScheduler.shared.waitingCount(.preheat) == 1 }
        let first = Task {
            try await LYSVGAImagePreparer.prepareReportingFailures(video, faultTolerance: .strict, priority: .high)
        }
        await waitUntil { await LYSVGAResourceScheduler.shared.waitingPriorities(.image) == [.high] }
        let background = await LYSVGAResourceScheduler.shared.waitingPriorities(.preheat)
        XCTAssertEqual(background, [.normal])
        preheat.cancel()
        await waitUntil { await LYSVGAResourceScheduler.shared.waitingCount(.preheat) == 0 }
        await releaseImagePermits(held)

        let cancelled = await preheat.result
        XCTAssertThrowsError(try cancelled.get()) { XCTAssertTrue($0 is CancellationError) }
        let firstImages = try await first.value.images
        XCTAssertEqual(firstImages["pixel"]?.isPixelDecoded, false)
        XCTAssertNil(LYSVGAResourceMetrics.snapshot()["eagerDecode"])
        let retry = try await LYSVGAImagePreparer.prepareEagerly(video)
        XCTAssertEqual(retry["pixel"]?.isPixelDecoded, true)
        let metrics = LYSVGAResourceMetrics.snapshot()
        XCTAssertEqual(metrics["deferredDecode"], 1)
        XCTAssertEqual(metrics["eagerDecode"], 1)
    }

    /// 清缓存前登记的任务仍能交付本次结果，但不会在清理后重新写入缓存。
    func testClearingCachePreventsOldRequestFromRefillingIt() async throws {
        let video = try makeVideo(images: ["pixel.png": validPNG])
        LYSVGAResourceMetrics.reset()
        defer { LYSVGAResourceMetrics.setLogging(false) }

        let held = try await holdImagePermits()
        let pending = Task { try await LYSVGAImagePreparer.prepare(video) }
        await waitUntil { await LYSVGAResourceScheduler.shared.waitingCount(.image) == 1 }
        LYSVGAImagePreparer.clearCache()
        await releaseImagePermits(held)

        let first = try await pending.value
        XCTAssertNotNil(first["pixel"])
        _ = try await LYSVGAImagePreparer.prepare(video)
        XCTAssertEqual(LYSVGAResourceMetrics.snapshot()["deferredDecode"], 2)
    }

    /// 禁用缓存时，单次准备仍只解码每份数据一次，预热不再尝试首帧失败的资源。
    func testZeroCacheLimitsKeepAliasesAndSkipFailedKeysDuringPreheat() async throws {
        let data = validPNG
        let video = try makeVideo(images: [
            "a.png": data,
            "b.png": data,
            "bad.png": Data("bad".utf8),
        ])
        let configuration = await LYSVGAResourceScheduler.shared.configuration
        LYSVGAResourceMetrics.reset()
        defer {
            LYSVGAResourceMetrics.setLogging(configuration.isLoggingEnabled)
            LYSVGAImagePreparer.configureCache(
                countLimit: configuration.imageCacheCountLimit,
                costLimit: configuration.imageCacheCostLimit
            )
        }

        LYSVGAImagePreparer.configureCache(countLimit: 0, costLimit: 1_024)
        let first = try await LYSVGAImagePreparer.prepareReportingFailures(video, faultTolerance: .lenient)
        XCTAssertEqual(first.failedKeys, ["bad"])
        XCTAssertEqual(first.images.count, 2)
        XCTAssertTrue(first.images["a"]?.cgImage === first.images["b"]?.cgImage)
        _ = try await LYSVGAImagePreparer.prepareReportingFailures(video, faultTolerance: .lenient)
        XCTAssertEqual(LYSVGAResourceMetrics.snapshot()["deferredDecode"], 4)

        LYSVGAImagePreparer.configureCache(countLimit: 8, costLimit: 0)
        for _ in 0 ..< 2 {
            let eager = try await LYSVGAImagePreparer.prepareEagerly(video, excluding: Set(first.failedKeys))
            XCTAssertEqual(Set(eager.keys), ["a", "b"])
        }
        XCTAssertEqual(LYSVGAResourceMetrics.snapshot()["eagerDecode"], 2)
    }

    /// 动态图片须等待图片总额度，但不混入视频资源解码计数。
    func testDynamicImageSharesImageBudgetWithoutRecordingMovieDecode() async throws {
        let data = validPNG
        LYSVGAResourceMetrics.reset()
        defer { LYSVGAResourceMetrics.setLogging(false) }
        let held = try await holdImagePermits()
        let dynamic = Task { try await LYSVGADynamicImageDecoder.decode(data, key: "dynamic") }
        await waitUntil { await LYSVGAResourceScheduler.shared.waitingCount(.image) == 1 }
        await releaseImagePermits(held)
        let image = try await dynamic.value
        XCTAssertEqual(image.cgImage.width, 1)
        XCTAssertNil(LYSVGAResourceMetrics.snapshot()["deferredDecode"])
        XCTAssertNil(LYSVGAResourceMetrics.snapshot()["eagerDecode"])
    }

    // MARK: - 检查点与独立图片

    func testDoesNotReusePreparedImageForDifferentEncodedData() async throws {
        let firstImages = try await LYSVGAImagePreparer.prepare(
            makeVideo(images: ["pixel.png": validPNG])
        )
        let secondImages = try await LYSVGAImagePreparer.prepare(
            makeVideo(images: ["pixel.png": png(pixels: [0x00, 0x00, 0xFF, 0xFF])])
        )

        let firstImage = try XCTUnwrap(firstImages["pixel"]?.cgImage)
        let secondImage = try XCTUnwrap(secondImages["pixel"]?.cgImage)
        XCTAssertFalse(firstImage === secondImage)
    }

    func testPreparationRespondsToTaskCancellation() async throws {
        let gate = ImagePreparationGate()
        let video = try makeVideo(images: ["pixel.png": validPNG])
        let task = Task {
            try await LYSVGAImagePreparer.prepare(video) {
                await gate.waitAtCheckpoint()
            }
        }

        await gate.waitUntilEntered()
        task.cancel()
        await gate.release()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation.")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testCheckpointBypassesAnExistingPreparedImageCacheEntry() async throws {
        let video = try makeVideo(images: ["pixel.png": validPNG])
        _ = try await LYSVGAImagePreparer.prepare(video)
        let counter = ImagePreparationCheckpointCounter()

        _ = try await LYSVGAImagePreparer.prepare(video) {
            await counter.increment()
        }

        let checkpointCount = await counter.count
        XCTAssertEqual(checkpointCount, 1)
    }

    func testPreparationProcessesIndependentImagesConcurrently() async throws {
        let gate = ParallelImagePreparationGate(requiredEntrants: 2)
        let video = try makeVideo(images: [
            "one.png": validPNG,
            "two.png": validPNG,
            "three.png": validPNG,
            "four.png": validPNG,
        ])
        let task = Task {
            try await LYSVGAImagePreparer.prepare(video) {
                await gate.enterAndWait()
            }
        }

        for _ in 0 ..< 100 where await gate.maximumEntrants < 2 {
            try await Task.sleep(for: .milliseconds(2))
        }
        let maximumEntrants = await gate.maximumEntrants
        await gate.releaseAll()
        let images = try await task.value

        XCTAssertGreaterThanOrEqual(maximumEntrants, 2)
        XCTAssertEqual(images.count, 4)
    }

    // MARK: - 测试辅助

    /// 在提交请求前占满真实额度，确保解码不会在等待者合并前完成。
    private func holdImagePermits() async throws -> Int {
        let scheduler = LYSVGAResourceScheduler.shared
        let count = await scheduler.configuration.maximumConcurrentImageDecodes
        var held = 0
        do {
            for _ in 0 ..< count {
                try await scheduler.acquire(.image)
                held += 1
            }
            return held
        } catch {
            await releaseImagePermits(held)
            throw error
        }
    }

    /// 精确归还本测试持有的额度。
    private func releaseImagePermits(_ count: Int) async {
        for _ in 0 ..< count { await LYSVGAResourceScheduler.shared.release(.image) }
    }

    /// 以实际队列状态或合并计数作为同步条件，超时后继续归还额度。
    private func waitUntil(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () async -> Bool
    ) async {
        for _ in 0 ..< 500 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("Timed out waiting for image work.", file: file, line: line)
    }

    private var validPNG: Data {
        png(pixels: [0xFF, 0x00, 0x00, 0xFF])
    }

    private func png(pixels: [UInt8]) -> Data {
        let pixels = Data(pixels)
        let provider = CGDataProvider(data: pixels as CFData)!
        let image = CGImage(
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        )!
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func makeVideo(images: [String: Data]) throws -> LYSVGAVideo {
        try LYSVGAVideo(
            version: "test",
            canvasSize: LYSVGASize(width: 100, height: 100),
            fps: 20,
            frameCount: 1,
            images: images,
            audioData: [:],
            sprites: [],
            audios: []
        )
    }
}

private actor ImagePreparationGate {
    private var didEnter = false
    private var enteredContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func waitAtCheckpoint() async {
        didEnter = true
        enteredContinuation?.resume()
        enteredContinuation = nil
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitUntilEntered() async {
        guard didEnter == false else {
            return
        }
        await withCheckedContinuation { continuation in
            enteredContinuation = continuation
        }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor ParallelImagePreparationGate {
    private let requiredEntrants: Int
    private var entrants = 0
    private var released = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    private(set) var maximumEntrants = 0

    init(requiredEntrants: Int) {
        self.requiredEntrants = requiredEntrants
    }

    func enterAndWait() async {
        guard released == false else { return }
        entrants += 1
        maximumEntrants = max(maximumEntrants, entrants)
        if entrants >= requiredEntrants {
            releaseAll()
            return
        }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func releaseAll() {
        released = true
        let pending = continuations
        continuations.removeAll()
        pending.forEach { $0.resume() }
    }
}

private actor ImagePreparationCheckpointCounter {
    private(set) var count = 0

    func increment() {
        count += 1
    }
}
