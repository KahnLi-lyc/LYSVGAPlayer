# LYSVGAPlayer Benchmarks

The benchmark target records controlled simulator or physical-device measurements for:

- SVGA 1.x and 2.x parsing;
- V2 end-to-end first-playable latency from encoded Data through parsing, image preparation, layer construction, layout, and first pixel rendering;
- warm first-frame rendering diagnostics after a video model already exists;
- 300 rendered frames, including wall time, process CPU time, sampled resident memory, and the proportion of frames exceeding the source frame budget.

Run it on a fixed simulator and write a JSON result:

```bash
Benchmarks/run.sh "platform=iOS Simulator,id=<SIMULATOR_UDID>" Benchmarks/Results/lysvga.json
```

The XCTest benchmark target is for Simulator runs. Swift Package test bundles are not installed as a standalone physical-device runner by this script. For a physical device, use the app-hosted runner in `Demo/LYSVGADemo`: build the Demo in Release, install the app, upload the private fixture to its Documents directory, then launch it with `LYSVGA_DEVICE_BENCHMARK=1`. The app writes `lysvga-device-benchmark.json` to Documents and exits after completion.

```bash
ios-deploy --id <DEVICE_UDID> --bundle_id com.lysvga.demo \
  --upload TestAssets/Local/head_wear_vip9.svga \
  --to Documents/head_wear_vip9.svga --no-wifi

ios-deploy -d -I -u --id <DEVICE_UDID> \
  --bundle <RELEASE_LYSVGADEMO_APP> \
  --args '' \
  --envs LYSVGA_DEVICE_BENCHMARK=1
```

The script always builds the benchmark target in Release with testability enabled. `first-playable.v2` clears the explicit prepared-image cache before every run, warms up 3 times, measures 30 times, and records the median as `wallMilliseconds` plus `p95WallMilliseconds`; its timer ends at the first rendered pixel and does not include the follow-up image preheat wait. The harness then waits for that preheat to quiesce before the next iteration. `continuous-render.v2` resets the image cache, prepares one renderer, waits for its two-stage image pipeline to finish, and measures steady-state frame updates. Parse, image preparation, layer/layout, render, CPU, layer-count, and peak-memory fields remain diagnostics. `first-frame.v2` is retained as a warm-path diagnostic and is not a pass/fail threshold.

The app-hosted runner reads `head_wear_vip9.svga` from Documents by default; `LYSVGA_BENCHMARK_ASSET` can select another uploaded filename. The XCTest runner uses `Fixtures/local-business.svga` when present and otherwise falls back to `rose_2.0.0.svga`. Both private paths are Git-ignored and must not be committed.

`Benchmarks/Results/` is intentionally ignored because measurements depend on the machine, simulator runtime, build configuration, and thermal state. The dropped-frame value is a deterministic render-budget proxy, not a replacement for Instruments or physical-device display-link measurement.

To compare with an independently measured SVGAPlayer-iOS 2.5.8 result using the same assets, output size, iteration counts, simulator, and build configuration:

```bash
ruby Benchmarks/compare_results.rb Benchmarks/Results/lysvga.json Benchmarks/Results/upstream-2.5.8.json
```

The comparison fails when parsing or median end-to-end first-playable time exceeds 110% of upstream, continuous-render CPU exceeds 110%, peak resident memory exceeds 115%, or the over-budget frame rate increases by more than one percentage point. No threshold claim is valid until both JSON files come from the same device, asset, output size, Release configuration, warmup/iteration count, and comparable thermal state.

## 并发冷加载

在已借用的模拟器上，把五份不同的私有 VIP 素材依次命名为 `1.svga` 到 `5.svga`，放入 `$(xcrun simctl getenv "$UDID" SIMULATOR_SHARED_RESOURCES_DIRECTORY)/lysvga-bench`。如果命令返回空值或目录不可读，可改用当前 checkout 的 `Benchmarks/Results/lysvga-bench`。测试优先使用模拟器目录，两个目录都没有完整素材时自动跳过。默认跑一轮，可在同目录的 `repeats.txt` 中写入正整数指定轮数。测完移走本次放入的素材，避免之后的常规测试触发压力场景。

在已登记的构建环境中运行以下命令。关闭并行测试可避免跑到未放素材的模拟器副本上。

```bash
set -o pipefail
xcodebuild -scheme LYSVGAPlayer -configuration Release \
  -destination "platform=iOS Simulator,id=$UDID" -parallel-testing-enabled NO \
  -derivedDataPath "$CODEX_CACHE_DIR/DerivedData" \
  ENABLE_TESTABILITY=YES CODE_SIGNING_ALLOWED=NO \
  -only-testing:LYSVGABenchmarks/ResourceLoadBenchmarks/testConcurrentLoads test \
  | tee "$CODEX_EVIDENCE_DIR/resource-load.log"
sed -n 's/^.*LYSVGA_RESOURCE_RESULT //p' "$CODEX_EVIDENCE_DIR/resource-load.log" \
  > "$CODEX_EVIDENCE_DIR/resource-load.jsonl"
test -s "$CODEX_EVIDENCE_DIR/resource-load.jsonl"
```

对比 0.2.0 时，在独立基线 checkout 加入相同的 `ResourceLoadBenchmarks.swift` 和 `LYSVGAResourceMetrics`，在资源解析、两阶段图片解码及缓存命中处插入等价计数。给上述 xcodebuild 命令追加 `'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) LYSVGA_BASELINE'`，另存基线日志。原始 0.2.0 缺少这些计数点。基线每轮 9 行，`limit=0` 表示没有显式并发限制。

每轮依次测试 9、18、36 个播放器。每批从已读入内存的 Data 开始，清空共享 Loader 和图片缓存，保留全部渲染器至预热结束。进程和系统分配器在批次间复用。

| scenario | 素材与资源键 |
| --- | --- |
| same | 全部使用第 1 份素材和同一个资源键 |
| unique | 循环使用五份素材，每个播放器独占一个资源键。相同图片字节仍可复用 |
| mixed | 循环使用五份素材，每份素材固定一个资源键 |

当前版的 `limit` 同时设置解析、准备与图片解码并发上限，分别为 2、4、6。后台预热上限保持 2。仅在 mixed 且并发为 4 时追加图片缓存对照组，分别为 256 条 / 128 MiB 和 128 条 / 64 MiB。跳过与默认预算相同的组合。

每批输出一行 `LYSVGA_RESOURCE_RESULT` JSON，按 `version`、`iteration`、`scenario`、`count`、`limit`、`imageCacheCountLimit`、`imageCacheCostLimit`（字节）区分。

- `p50MS`、`p95MS` 取同一批播放器的中位数和第 95 百分位（向上取整）。从批次发起算到各自第 0 帧的 256×256 离屏位图生成，含排队、解析、准备、布局和渲染。预热等待只计入批次总耗时 `wallMS` 和进程采样。
- `cpuMS` 为进程 CPU 时间。`peakCPUPercent` 约每 10 ms 采样一次，单核满载为 100%。`startRSSBytes`、`peakRSSBytes` 分别是进程起始和采样峰值常驻内存。短峰值可能漏采，批次起始内存也可能不同。
- `assetDecode`、`deferredDecode`、`eagerDecode` 分别统计资源解析、延迟解码和像素预热的实际执行次数。`imageHit` 统计缓存命中，`imageJoin` 统计加入在途图片请求。`imageHitRate` 的分子为命中数，`imageReuseRate` 的分子为命中数加合并数，分母均为两阶段图片解码数、命中数与合并数之和。无图片请求时两项均记为 0。

### 列表滚动对照

在模拟器安装 Release Demo 后，将同一批素材置于 App 的 Documents。使用以下启动参数进入 Mixed 列表并自动执行一次 3 秒预热和 30 秒滚动。分别传入 2、4、6，逐次保存 Documents 中的 `headwear-list-benchmark.json`。默认启动不受影响。

```bash
SIMCTL_CHILD_LYSVGA_LIST_BENCHMARK=1 SIMCTL_CHILD_LYSVGA_LIST_LIMIT=4 \
  xcrun simctl launch --terminate-running-process "$UDID" com.lysvga.demo
```

0.2.0 的对照版本仅补充相同的自动启动逻辑，保持原有无上限调度。列表使用预解析模型，测量复用和滚动开销，冷加载数据以 XCTest 结果为准。
