# LYSVGAPlayer 架构

## 目标与边界

LYSVGAPlayer 采用“统一 Sendable 数据模型 + actor 资源管线 + MainActor 渲染内核”的架构。核心使用 UIKit、Core Animation、ImageIO 与 AVFoundation；SwiftUI 只适配同一个 UIKit 播放器，不复制播放状态或渲染实现。

工具链基线为 Swift 6.2 / Xcode 26，语言模式为 Swift 6，最低系统为 iOS 16。Package 只有一个公开 Product `LYSVGAPlayer`，所有公开符号使用 `LYSVGA` 前缀。

## 总体架构

```mermaid
flowchart LR
    UIKit["UIKit Client"] --> Player["LYSVGAPlayerView"]
    SwiftUI["LYSVGAView"] --> Controller["LYSVGAPlayerController"]
    Controller --> Player

    Player --> Loader["LYSVGAAssetLoader actor"]
    Loader --> Requests["Request Coalescer"]
    Loader --> Cache["LYSVGACache actor"]
    Loader --> Pipeline["Decode Pipeline"]

    Pipeline --> V1["V1 ZIP / JSON"]
    Pipeline --> V2["V2 zlib / Protobuf"]
    V1 --> Model["Immutable Sendable Model"]
    V2 --> Model

    Model --> Renderer["MainActor Renderer"]
    Renderer --> Layers["Reusable CALayer Tree"]
    Player --> Clock["CADisplayLink Timeline"]
    Clock --> Renderer
    Clock --> Audio["Audio Scheduler"]
    Exporter["Frame Exporter"] --> Renderer
```

不支持 Mermaid 的阅读环境可按以下文本理解：

```text
Source -> request coalescing/cache -> format detection/decode
       -> immutable video model -> reusable CALayer tree
       -> CADisplayLink timeline -> renderer + audio scheduler
```

## 模块职责

| 目录 | 已实现职责 | 不负责 |
| --- | --- | --- |
| `Public` | 播放器、Delegate、源、缓存策略、错误与版本 | 解析器和内部图层公开化 |
| `Model` | Video、Sprite、Frame、Shape、Transform、Matte、Audio 值模型 | UIKit、网络和播放状态 |
| `Format` | 格式识别、V1/V2 解码、zlib 校验、资源映射 | 缓存与 UI |
| `Loading` | Data/文件/URL、请求合并、取消、内存和磁盘缓存 | 图像解码与渲染 |
| `Rendering` | 位图准备、SVG Path、图层树、matte、动态内容与布局 | 时间线和网络资源策略 |
| `Playback` | DisplayLink 时钟、范围、循环、倒放、倍速与结束行为 | 资源解析 |
| `Audio` | 音频创建、区间调度、定位、暂停恢复、静音与音量 | 全局 `AVAudioSession` |
| `SwiftUI` | `ObservableObject` 控制器与 `UIViewRepresentable` | 第二套播放器实现 |
| `Export` | 指定帧图片、PNG Data 与 PNG 序列写入 | 实时播放状态复用 |

## 资源加载与解析

```mermaid
flowchart TD
    Source["Data / File / Remote URL"] --> Key["Stable Cache Key"]
    Key --> Policy{"Cache Policy"}
    Policy -->|automatic| Memory["Memory LRU"]
    Memory -->|miss| Disk["Raw Data Disk Cache"]
    Policy -->|reload/noCache| Request["Read or HTTP Request"]
    Disk -->|miss/invalid| Request
    Request --> Merge["Same-key Request Coalescing"]
    Merge --> Detect{"ZIP magic?"}
    Detect -->|yes| ZIP["ZIP extraction + Protobuf preferred / JSON fallback"]
    Detect -->|no| Zlib["Validated streaming zlib"]
    Zlib --> Proto["Protobuf decode"]
    ZIP --> Model["LYSVGAVideo"]
    Proto --> Model
    Model --> Memory
    Request --> Disk
```

`LYSVGAAssetLoader` 是 actor。内存未命中后，相同缓存 Key 与缓存策略的并发调用共享同一条完整管线（磁盘读取 → 读取源 → 解码 → 回填缓存），因此磁盘命中也只解码一次，缓存也只写一次；每个调用者拥有独立 waiter，取消一个 waiter 不会取消其他调用者，最后一个 waiter 取消时才终止共享任务。磁盘缓存写入是 best-effort：失败只记录日志，不影响已经成功的加载。

缓存语义：

- `.automatic`：内存模型 -> 磁盘原始数据 -> 读取并解析，成功后回填两级缓存。
- `.reloadIgnoringCache`：跳过读取缓存，成功后更新内存和磁盘。
- `.memoryOnly`：只读取/写入内存模型。
- `.noCache`：不读取、不写入缓存。
- 磁盘缓存通过大小、TTL、访问时间和元数据校验管理；解码取消不会删除仍然有效的数据。
- 只有 `.remote` 与 `.request` 使用磁盘缓存；`.data` 与 `.file` 本身已在本地，只缓存解码后的内存模型。

## 资源调度

`LYSVGAResourceScheduler` 为所有 Loader 共用一个 actor。相同资源与策略在各自 Loader 内合并后，只在磁盘数据或读取结果交给解码器时申请解析额度。独立的准备额度覆盖 Renderer 的矢量计划、图片准备和主线程图层树建立。后台像素预热在首阶段结束后可继续运行，不阻塞播放器进入 ready。

图片按当前阶段上限分批提交。首阶段和动态网络换图优先，预热同时满足图片总额度和预热上限才能执行。排队取消会移除对应等待者；同步解码真正返回后才归还额度。相同编码数据和阶段共用在途任务，失败由各等待者按自己的资源键与容错策略处理。缓存按数据复用，优先保留已解码像素的 CGImage，动态图层和播放进度仍由播放器独立持有。

### 优先级与队列公平性

每个前台阶段出队时读取当前等待者的最高优先级。共享请求保存每位等待者的优先级，加入与取消均不改变原始排队位置。同一队列累计每发放 8 个额度，旧请求的调度优先级提升一级，最高为 high。同级优先选择先登记的工作。图片准备与预热共享发放计数，持续有前台图片时，预热在等满 16 次发放且其间已有 16 次前台执行后才获得一次保底机会，仍受两项并发上限约束。

## 容错

`LYSVGAFaultTolerance` 默认 `.lenient`，与上游一致地跳过损坏或缺失的资源，并以 `LYSVGAWarning` 报告：

| 阶段 | lenient 行为 | Warning |
| --- | --- | --- |
| V1/V2 解码 | 跳过 ZIP/目录中缺失的图片 | `missingResource` |
| 模型修复（`LYSVGAModelSanitizer`） | 裁剪帧数超过影片帧数的 Sprite；过滤 key 为空或区间非法的音频 cue | `spriteFramesTrimmed`、`invalidAudioCueSkipped` |
| 图片准备 | 无法解码的图片不显示位图，其余照常 | `imageDecodingFailed` |
| 音频准备 | 无法创建或准备的音频 cue 被跳过 | `audioUnavailable` |

解码阶段的 Warning 存于 `LYSVGAVideo.warnings`（不参与编码和相等比较），播放器在视频进入 `.ready` 后、自动播放前通过 `playerView(_:didEncounterWarnings:)` 一次性回调全部 Warning。`.strict` 保留“任一资源失败即整体失败”的语义。内部组件 API 默认 strict，公开入口（Loader、PlayerView、Exporter）默认 lenient。

ZIP 若同时包含 `movie.binary` 与 `movie.spec`，优先解析 Protobuf，只有缺少 binary 时才回退 JSON；这与上游 2.5.8 一致，也避免对同一动画重复走体积更大的 JSON 路径。V2 zlib 使用流式解压并校验 CMF/FLG、字典标记、完整输入、Adler-32、尾随数据和 256 MiB 输出上限。ZIP 路径拒绝目录穿越和符号链接逃逸。

## 并发边界

```mermaid
flowchart TB
    Caller["Calling Task"] --> Loader["LYSVGAAssetLoader actor"]
    Loader --> Cache["LYSVGACache actor"]
    Loader --> Decode["Detached Decode Task"]
    Decode --> Values["Sendable Value Model"]
    Values --> Main["MainActor Player / Renderer / Audio"]
    Main --> Concurrent["@concurrent image decode / PNG write"]
```

- `LYSVGAVideo` 及其子模型是不可变 `Sendable` 值类型。
- Protobuf 生成对象只存在于解析任务内，完成后立即映射为统一模型。
- `LYSVGAPlayerView`、Renderer、`CALayer`、`CADisplayLink`、Delegate 和音频播放器限定在 `MainActor`。
- ImageIO 位图准备使用 `@concurrent`，只把内部不可变 `CGImage` 包装传回主线程。
- PNG 目录创建和文件写入使用 `@concurrent`，实际图层渲染仍在主线程。
- 动态远程图片任务可取消，并以 token 保证同 Key 最后请求获胜。

LYSVGAPlayer Target 使用 Swift 6 默认完整并发检查。对整个依赖图额外强制 `SWIFT_STRICT_CONCURRENCY=complete` 会触发 ZIPFoundation 0.9.20 内部可变全局变量诊断，这是外部依赖边界，需要上游修复或隔离编译设置。

## 图层树与逐帧渲染

```text
LYSVGARootLayer
└── canvasLayer (canvas coordinate system and contentMode transform)
    ├── LYSVGASpriteLayer
    │   ├── contents: original or dynamic bitmap CGImage
    │   ├── LYSVGAVectorLayer
    │   │   └── fixed CAShapeLayer pool
    │   └── dynamicTextLayer (when configured)
    ├── LYSVGAMatteHostLayer
    │   ├── content sprite layers
    │   └── mask: reused matte sprite layer
    └── other sprite layers
```

安装 Video 时，Renderer 先在后台通过 ImageIO 校验并创建不可变 `CGImage`，同时关闭立即像素缓存，以便尽快构建图层树并显示第 0 帧。图层树建立后立即启动 `.utility` 优先级的第二阶段任务，只对首阶段成功且尚未解码像素的位图做预热并升级进程内缓存；任务完成后回到 `MainActor` 原位替换 Sprite 和 matte 副本的 `contents`。替换不重建图层层级，也不会覆盖已安装的动态图片；播放器清空、替换视频或释放时会取消旧预热任务。这样既避免首画面前同步解码尚未可见的全部位图，也避免把解码成本永久转移到逐帧播放。准备结果使用有容量上限的进程内缓存复用。Sprite 自身承载位图 `contents`、布局、变换和 clipPath mask，不再额外创建空壳内容层；纯位图 Sprite 也不创建矢量层。播放期间不重建完整层级，每帧只更新：

- `opacity`、layout、仿射变换；
- 位图 `contents` 和 clipPath mask；
- 矢量 path、fill、stroke、dash 与 keep-frame 索引；
- matte 可见性与动态内容；
- Drawing Handler，执行顺序在标准帧属性更新之后。

矢量层按 Sprite 的最大形状数量建立固定 `CAShapeLayer` 池。`LYSVGARenderPlan` 在 Renderer 准备阶段、于 `@concurrent` 上下文与图片准备并行构建：keep-frame 预先解析到最近有效形状帧，每个有效帧的 `CGPath`/颜色/描边参数与 clipPath 一次性编译为不可变描述。播放期间主线程不再解析 SVG Path。Plan 存放在 `LYSVGAVideo` 内部的共享盒子中，同一个解码结果（包括内存缓存返回的副本）被多个播放器使用时只编译一次。

Sprite 的 layout 与 transform 合成与上游一致：本地点 `p` 映射到 `transform · (layout.origin + p)`。矢量形状与 clipPath 使用 Sprite 本地坐标。虚线规则与上游一致：前两个值任一大于 0 时才设置 pattern，并钳制到 `>= 1`、`>= 0.1`，第三个值为 phase。

matte 源可以被多个不连续内容区间引用：第一次复用原 matte 图层，后续 host 创建同模型图层副本。缺失 matte 时被遮罩内容不会降级为无蒙版显示，而是隐藏。

## ContentMode

`LYSVGACanvasLayout` 完整映射 13 种 `UIView.ContentMode`：

| 类型 | 行为 |
| --- | --- |
| `.scaleToFill`、`.redraw` | 非等比铺满容器 |
| `.scaleAspectFit` | 等比完整显示并居中 |
| `.scaleAspectFill` | 等比铺满并居中，超出部分由 `clipsToBounds` 决定是否裁剪 |
| `.center` | 原尺寸居中 |
| `.top`、`.bottom`、`.left`、`.right` | 原尺寸按对应边居中对齐 |
| `.topLeft`、`.topRight`、`.bottomLeft`、`.bottomRight` | 原尺寸按对应角对齐 |

布局变化只更新 root/canvas 几何和变换，不重建视频内容图层。

## 播放时间线

```mermaid
sequenceDiagram
    participant View as LYSVGAPlayerView
    participant Clock as CADisplayLink Clock
    participant Timeline as LYSVGATimeline
    participant Renderer as Renderer
    participant Audio as Audio Scheduler

    View->>Clock: play / resume
    Clock->>Timeline: timestamp
    Timeline-->>View: frame + crossed loops + finish
    View->>Renderer: display(frame)
    View->>Audio: synchronize(frame, direction, rate)
    Renderer-->>View: displayed frame
    View-->>View: Delegate callbacks
```

DisplayLink 通过弱代理持有回调，避免 target 循环引用。`preferredFrameRateRange` 设为“视频 FPS × 倍速”（上限 120），20fps 的动画不会按 60/120Hz 唤醒主线程。Timeline 使用 timestamp 而不是 tick 次数计算逻辑帧；`allowsFrameSkipping` 开启时直接追赶目标帧，关闭时每次最多推进一个逻辑帧。

范围和方向被归一化为闭区间。循环模式为 `.once`、`.count(UInt)`、`.forever`；一次 tick 跨过多个循环边界时 Delegate 会收到实际数量。播放结束后按 `.clear`、`.holdStartFrame` 或 `.holdEndFrame` 更新画面。

回调可能重入播放器，所以播放器用 mutation revision 防止旧 tick 或旧异步安装覆盖 Delegate 中发生的新操作。

## 音频

Audio Scheduler 为模型中的 audio cue 创建 `AVAudioPlayer`，按 `startFrame...endFrame` 与 `startTime` 计算区间。定位进入音频区间时从相应偏移开始；暂停、恢复、倍速、循环和静音与视频时间线同步。

- `isMuted` 只影响有效音量，不暂停音频时钟。
- `audioVolume` 钳制到 `0...1`。
- 倒放不启动音频。
- 库不调用 `AVAudioSession.setCategory` 或 `setActive`。

## 动态内容

动态 Key 通过统一标准化处理，可使用原始 Sprite Key，也可移除 `.matte`、`.vector`、`.png`、`.jpg`、`.jpeg`、`.webp`、`.gif` 后使用。动态隐藏覆盖位图、矢量、文本、绘制回调以及作为 matte 副本的图层。

动态富文本在 Sprite layout 内居中；动态图片替换原位图；Drawing Handler 在每帧标准更新后执行，并有重入保护。远程图片验证 HTTP 响应和状态码，支持 caller cancellation、覆盖旧请求和播放器释放清理。

## SwiftUI

`LYSVGAPlayerController` 是 `@MainActor ObservableObject`，持有唯一 `LYSVGAPlayerView` 并转发播放器 API。`LYSVGAView` 只负责把这个实例放入 SwiftUI 层级并同步 `contentMode`、`clipsToBounds`，因此 SwiftUI 视图重算不会创建第二套播放时间线。`LYSVGAView` 不观察 Controller；`contentMode`/`clipsToBounds` 未变化时不触发重布局；`publishesFrameUpdates = false` 时播放中不逐帧发布帧与进度，避免观察者按动画帧率重算。

适配层使用 iOS 16 可用的 `ObservableObject/@Published`，不依赖 iOS 17 Observation。

## 导出

`LYSVGAFrameExporter` 初始化时准备并持有同一个 Renderer。单帧导出按请求尺寸、scale 与 contentMode 布局后绘制 `UIImage`，PNG Data 在内存编码，PNG 序列逐帧渲染，并在后台逐帧写入文件。

导出校验帧范围、有限正尺寸、scale、文件 URL、前缀和取消；输出限制为单边 16384 像素、总计 64 MP。

## 生命周期清理

播放器监听应用 inactive/background/active 通知并跟踪 Window 分离原因。多个中断原因可叠加，只有全部解除且中断前确实处于播放状态时才自动恢复。

`clear()` 会取消动态请求、使时钟失效、清理音频、移除 Renderer root layer、释放 Video/Timeline 并移除通知。播放器释放时远程动态图片协调器也会取消剩余任务。

## 验证边界

- 单元测试覆盖格式、zlib 边界、缓存取消、SVG Path、matte、clipPath、keep-frame、全部 contentMode、时间线、生命周期、音频调度、动态内容、SwiftUI 和导出。
- 像素快照覆盖 V1/V2 位图、矢量和 matte，固定为 128 x 128、scale 1、sRGB 并使用通道容差。
- Demo 已在 iOS Simulator 运行 V1、V2、matte 和音频公开样例。
- Benchmark 可输出解析、端到端首个可见画面中位数/P95、暖路径首帧诊断、连续渲染、CPU、内存与帧预算 JSON。
- 没有同机同配置的上游 2.5.8 JSON 前，不判定 110%/115% 性能门槛。
- iOS 16 deployment target 可通过构建验证；真实 iOS 16 行为仍需 iOS 16 Runtime 或设备。
- 生产兼容性最终需要业务方把未提交素材放入 `TestAssets/Local/` 完成验收。
