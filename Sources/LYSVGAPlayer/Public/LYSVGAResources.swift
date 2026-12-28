import UIKit

/// 进程内所有播放器共享的资源预算，解析结果缓存仍由各 Loader 独立管理。
public struct LYSVGAResourceConfiguration: Sendable {
    // MARK: - 并发上限

    /// 同时解析的 SVGA 文件数，不含网络和文件读取。
    public var maximumConcurrentDecodes = 4
    /// 同时构建首阶段渲染环境的播放器数。
    public var maximumConcurrentPreparations = 4
    /// 首阶段准备、动态换图和预热共享的图片解码数。
    public var maximumConcurrentImageDecodes = 4
    /// 其中允许用于后台像素预热的数量。
    public var maximumConcurrentPreheats = 2

    // MARK: - 图片缓存与诊断

    /// 图片缓存条目数，设为零时禁用缓存。
    public var imageCacheCountLimit = 128
    /// 图片缓存成本上限，单位为字节，设为零时禁用缓存。
    public var imageCacheCostLimit = 128 * 1_024 * 1_024
    /// 是否在一批资源工作结束时输出汇总，默认关闭。
    public var isLoggingEnabled = false

    /// 默认预算，无需显式配置。
    public static let `default` = Self()

    /// 创建默认配置，可按需修改后交给资源管理入口。
    public init() {}

    /// 仅在应用配置时归一化，避免属性赋值顺序影响最终值。
    var normalized: Self {
        var result = self
        result.maximumConcurrentDecodes = max(1, maximumConcurrentDecodes)
        result.maximumConcurrentPreparations = max(1, maximumConcurrentPreparations)
        result.maximumConcurrentImageDecodes = max(1, maximumConcurrentImageDecodes)
        result.maximumConcurrentPreheats = min(max(1, maximumConcurrentPreheats), result.maximumConcurrentImageDecodes)
        result.imageCacheCountLimit = max(0, imageCacheCountLimit)
        result.imageCacheCostLimit = max(0, imageCacheCostLimit)
        return result
    }
}

/// 公共资源配置与内存管理。清理缓存不会停止播放或移除磁盘文件。
public enum LYSVGAResources {
    // MARK: - 共享预算

    /// 更新共享预算。下调并发时允许已运行的任务自然结束。
    public static func configure(_ configuration: LYSVGAResourceConfiguration) async {
        await LYSVGAResourceScheduler.shared.configure(configuration)
    }

    // MARK: - 内存管理

    /// 仅清空进程共享的图片准备缓存，播放器仍持有当前显示内容。
    public static func clearPreparedImageCache() async {
        LYSVGAImagePreparer.clearCache()
    }

    /// 清空共享 Loader 和图片缓存。自定义 Loader 请单独调用 clearMemoryCache()。
    public static func clearMemoryCaches() async {
        await clearPreparedImageCache()
        await LYSVGAAssetLoader.shared.clearMemoryCache()
    }

    /// 首次使用调度器时安装一次进程级监听，不持有任何播放器。
    static func observeMemoryWarnings() {
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { _ in
            Task { @MainActor in
                LYSVGARenderer.cancelAllImagePreheats()
                await clearMemoryCaches()
            }
        }
    }
}
