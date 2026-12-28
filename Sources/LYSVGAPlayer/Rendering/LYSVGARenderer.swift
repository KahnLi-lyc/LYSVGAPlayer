import QuartzCore
import UIKit

@MainActor
final class LYSVGARenderer {
    let rootLayer = CALayer()
    let canvasLayer = CALayer()

    private(set) var video: LYSVGAVideo?
    private(set) var currentFrame: Int?
    private(set) var spriteLayers: [LYSVGASpriteLayer] = []
    private(set) var matteHosts: [LYSVGAMatteHost] = []

    private var missingMatteSpriteIndices: Set<Int> = []
    private var additionalMatteLayers: [LYSVGASpriteLayer] = []
    private var isDisplayingFrame = false
    /// 仅弱引用仍在预热的渲染器，内存警告时统一停止后台解码。
    private static let preheating = NSHashTable<LYSVGARenderer>.weakObjects()
    private var imagePreheatTask: Task<Void, Never>?
    private var imagePreheatRevision: UInt = 0

    init() {
        rootLayer.anchorPoint = .zero
        canvasLayer.anchorPoint = .zero
        canvasLayer.masksToBounds = true
        rootLayer.addSublayer(canvasLayer)
    }

    deinit {
        imagePreheatTask?.cancel()
    }

    @discardableResult
    func prepare(
        video: LYSVGAVideo,
        faultTolerance: LYSVGAFaultTolerance = .strict,
        priority: LYSVGALoadPriority = .normal
    ) async throws -> [LYSVGAWarning] {
        cancelImagePreheat()
        return try await LYSVGAResourceScheduler.shared.withPermit(.preparation, priority: { priority }) {
            try await self.prepareLayers(video: video, faultTolerance: faultTolerance, priority: priority)
        }
    }

    /// 首阶段包含图层构建。后续像素预热仅使用图片预算。
    private func prepareLayers(
        video: LYSVGAVideo,
        faultTolerance: LYSVGAFaultTolerance,
        priority: LYSVGALoadPriority
    ) async throws -> [LYSVGAWarning] {
        try Task.checkCancellation()
        // Vector/clip geometry compiles off the main thread in parallel with image preparation,
        // and is shared by every renderer that displays the same decoded video.
        async let plan = LYSVGARenderPlan.shared(for: video)
        let preparation = try await LYSVGAImagePreparer.prepareReportingFailures(
            video,
            faultTolerance: faultTolerance,
            priority: priority
        )
        let renderPlan = await plan
        try Task.checkCancellation()
        buildLayerTree(video: video, images: preparation.images, plan: renderPlan)
        // 首帧已持有完整像素时，即使缓存随后淘汰该图，也无需再次预热。
        let preparedKeys = preparation.images.compactMap { $0.value.isPixelDecoded ? $0.key : nil }
        if preparedKeys.count < preparation.images.count {
            startImagePreheat(for: video, excluding: Set(preparation.failedKeys).union(preparedKeys))
        }
        return preparation.failedKeys.map { .imageDecodingFailed(key: $0) }
    }

    // MARK: - 后台预热管理

    /// 保留已安装的图层和正在播放的动画。
    static func cancelAllImagePreheats() {
        for renderer in preheating.allObjects {
            renderer.cancelImagePreheat()
        }
    }

    func cancelImagePreheat() {
        Self.preheating.remove(self)
        imagePreheatRevision &+= 1
        imagePreheatTask?.cancel()
        imagePreheatTask = nil
    }

    func waitForImagePreheat() async {
        await imagePreheatTask?.value
    }

    func layout(in bounds: CGRect, contentMode: UIView.ContentMode, clipsToBounds: Bool) {
        withoutAnimations {
            rootLayer.masksToBounds = clipsToBounds
            guard bounds.isFiniteRendererBounds else {
                rootLayer.frame = .zero
                canvasLayer.position = .zero
                canvasLayer.setAffineTransform(.identity)
                return
            }

            rootLayer.frame = bounds
            rootLayer.bounds = CGRect(origin: .zero, size: bounds.size)
            guard let video else {
                canvasLayer.bounds = .zero
                canvasLayer.position = .zero
                canvasLayer.setAffineTransform(.identity)
                return
            }

            let videoSize = CGSize(width: video.canvasSize.width, height: video.canvasSize.height)
            let localBounds = CGRect(origin: .zero, size: bounds.size)
            let canvasFrame = LYSVGACanvasLayout.frame(
                videoSize: videoSize,
                in: localBounds,
                contentMode: contentMode
            )
            guard canvasFrame.isFiniteRendererBounds,
                  canvasFrame.width > 0, canvasFrame.height > 0 else {
                canvasLayer.position = .zero
                canvasLayer.setAffineTransform(.identity)
                return
            }

            canvasLayer.bounds = CGRect(origin: .zero, size: videoSize)
            canvasLayer.anchorPoint = .zero
            canvasLayer.position = canvasFrame.origin
            canvasLayer.setAffineTransform(CGAffineTransform(
                scaleX: canvasFrame.width / videoSize.width,
                y: canvasFrame.height / videoSize.height
            ))
        }
    }

    func display(frame index: Int) {
        guard isDisplayingFrame == false else { return }
        isDisplayingFrame = true
        defer { isDisplayingFrame = false }
        withoutAnimations {
            guard let video, (0 ..< video.frameCount).contains(index) else {
                currentFrame = nil
                spriteLayers.forEach { $0.hide() }
                additionalMatteLayers.forEach { $0.hide() }
                matteHosts.forEach { $0.layer.isHidden = true }
                return
            }

            currentFrame = index
            for spriteLayer in spriteLayers {
                spriteLayer.display(frame: index)
            }
            for matteLayer in additionalMatteLayers {
                matteLayer.display(frame: index)
            }
            for index in missingMatteSpriteIndices {
                spriteLayers[index].hide()
            }
            for host in matteHosts {
                host.layer.isHidden = host.matteLayer.isHidden || host.contentLayers.allSatisfy(\.isHidden)
            }
        }
    }

    func applyDynamicContents(_ contents: LYSVGADynamicContentStore, contentsScale: CGFloat) {
        for spriteLayer in spriteLayers {
            spriteLayer.applyDynamicContent(
                contents.entry(forSpriteKey: spriteLayer.imageKeyForDynamicContent),
                contentsScale: contentsScale
            )
        }
        for matteLayer in additionalMatteLayers {
            matteLayer.applyDynamicContent(
                contents.entry(forSpriteKey: matteLayer.imageKeyForDynamicContent),
                contentsScale: contentsScale
            )
        }
        if isDisplayingFrame == false, let currentFrame {
            display(frame: currentFrame)
        }
    }

    private func buildLayerTree(
        video: LYSVGAVideo,
        images: [String: LYSVGAPreparedImage],
        plan: LYSVGARenderPlan
    ) {
        withoutAnimations {
            canvasLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
            canvasLayer.mask = nil
            canvasLayer.masksToBounds = true
            currentFrame = nil
            self.video = video
            matteHosts = []
            missingMatteSpriteIndices = []
            additionalMatteLayers = []

            let canvasSize = CGSize(width: video.canvasSize.width, height: video.canvasSize.height)
            canvasLayer.bounds = CGRect(origin: .zero, size: canvasSize)
            spriteLayers = zip(video.sprites, plan.sprites).map { sprite, spritePlan in
                let key = LYSVGAResourceKey.canonicalize(sprite.imageKey)
                return LYSVGASpriteLayer(
                    sprite: sprite,
                    image: images[key]?.cgImage,
                    canvasSize: canvasSize,
                    plan: spritePlan
                )
            }

            let matteResolution = resolveMattes(in: video.sprites)
            missingMatteSpriteIndices = matteResolution.missing
            let matteIndices = Set(matteResolution.contentToMatte.values)
            var matteHostCounts: [Int: Int] = [:]
            var activeHost: LYSVGAMatteHost?
            var activeMatteIndex: Int?

            for (index, spriteLayer) in spriteLayers.enumerated() {
                if matteIndices.contains(index) {
                    activeHost = nil
                    activeMatteIndex = nil
                    continue
                }
                if missingMatteSpriteIndices.contains(index) {
                    activeHost = nil
                    activeMatteIndex = nil
                    spriteLayer.hide()
                    continue
                }
                guard let matteIndex = matteResolution.contentToMatte[index] else {
                    activeHost = nil
                    activeMatteIndex = nil
                    canvasLayer.addSublayer(spriteLayer)
                    continue
                }

                let host: LYSVGAMatteHost
                if activeMatteIndex == matteIndex, let activeHost {
                    host = activeHost
                } else {
                    let useCount = matteHostCounts[matteIndex, default: 0]
                    let matteLayer: LYSVGASpriteLayer
                    if useCount == 0 {
                        matteLayer = spriteLayers[matteIndex]
                    } else {
                        let matteSprite = video.sprites[matteIndex]
                        let image = images[LYSVGAResourceKey.canonicalize(matteSprite.imageKey)]?.cgImage
                        matteLayer = LYSVGASpriteLayer(
                            sprite: matteSprite,
                            image: image,
                            canvasSize: canvasSize,
                            plan: plan.sprites[matteIndex]
                        )
                        additionalMatteLayers.append(matteLayer)
                    }
                    host = LYSVGAMatteHost(matteLayer: matteLayer, canvasSize: canvasSize)
                    matteHostCounts[matteIndex] = useCount + 1
                    matteHosts.append(host)
                    canvasLayer.addSublayer(host.layer)
                    activeHost = host
                    activeMatteIndex = matteIndex
                }
                host.addContentLayer(spriteLayer)
            }

            layout(
                in: CGRect(origin: .zero, size: canvasSize),
                contentMode: .center,
                clipsToBounds: false
            )
        }
    }

    /// 仅处理首阶段校验通过的资源。
    private func startImagePreheat(for video: LYSVGAVideo, excluding skippedKeys: Set<String>) {
        Self.preheating.add(self)
        imagePreheatRevision &+= 1
        let revision = imagePreheatRevision
        imagePreheatTask = Task(priority: .utility) { [weak self] in
            let images = try? await LYSVGAImagePreparer.prepareEagerly(
                video,
                faultTolerance: .lenient,
                excluding: skippedKeys
            )
            guard let self, imagePreheatRevision == revision else { return }
            Self.preheating.remove(self)
            imagePreheatTask = nil
            guard let images, !Task.isCancelled else { return }
            installPreheatedImages(images)
        }
    }

    private func installPreheatedImages(_ images: [String: LYSVGAPreparedImage]) {
        withoutAnimations {
            for layer in spriteLayers + additionalMatteLayers {
                let key = LYSVGAResourceKey.canonicalize(layer.imageKeyForDynamicContent)
                guard let image = images[key]?.cgImage else { continue }
                layer.replaceOriginalImage(image)
            }
        }
    }

    private func resolveMattes(
        in sprites: [LYSVGASprite]
    ) -> (contentToMatte: [Int: Int], missing: Set<Int>) {
        var exact: [String: Int] = [:]
        var canonical: [String: Int] = [:]
        for (index, sprite) in sprites.enumerated() {
            if exact[sprite.imageKey] == nil {
                exact[sprite.imageKey] = index
            }
            let key = LYSVGAResourceKey.canonicalize(sprite.imageKey)
            if canonical[key] == nil {
                canonical[key] = index
            }
        }

        var contentToMatte: [Int: Int] = [:]
        var missing: Set<Int> = []
        for (index, sprite) in sprites.enumerated() {
            guard let matteKey = sprite.matteKey, matteKey.isEmpty == false else { continue }
            if let matteIndex = exact[matteKey] ?? canonical[LYSVGAResourceKey.canonicalize(matteKey)],
               matteIndex != index {
                contentToMatte[index] = matteIndex
            } else {
                missing.insert(index)
            }
        }
        return (contentToMatte, missing)
    }

    private func withoutAnimations(_ updates: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updates()
        CATransaction.commit()
    }
}

@MainActor
final class LYSVGAMatteHost {
    let layer = CALayer()
    let matteLayer: LYSVGASpriteLayer
    private(set) var contentLayers: [LYSVGASpriteLayer] = []

    init(matteLayer: LYSVGASpriteLayer, canvasSize: CGSize) {
        self.matteLayer = matteLayer
        layer.anchorPoint = .zero
        layer.position = .zero
        layer.bounds = CGRect(origin: .zero, size: canvasSize)
        layer.mask = matteLayer
        layer.isHidden = true
    }

    func addContentLayer(_ contentLayer: LYSVGASpriteLayer) {
        contentLayers.append(contentLayer)
        layer.addSublayer(contentLayer)
    }
}

private extension CGRect {
    var isFiniteRendererBounds: Bool {
        origin.x.isFinite && origin.y.isFinite &&
            width.isFinite && height.isFinite && width > 0 && height > 0
    }
}
