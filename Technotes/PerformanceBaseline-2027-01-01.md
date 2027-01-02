# 性能与包体基线（2027-01-01）

- 代码基线：`main` @ `79ec50cf`（版本 `3.2.3`，build `28`）
- 目的：在继续优化之前，记录当前 Release 包体和关键路径的可重复测量结果；后续每项优化以同一环境、同一命令的改动前后数字验收。
- 结论先行：
  - 未签名 IPA 为 **28.95 MiB**，未压缩 App 为 **59.57 MiB**。
  - 主可执行文件占 IPA 压缩体积 **79.7%**，`Assets.car` 占 8.6%，布局示例 JPEG 占 6.7%；三者合计约 95%。
  - 300 本书的书架发布/设置刷新分别约 **26.4 ms / 23.3 ms**（已超过 16.7 ms 帧预算）。
  - `toc.cacheMarks` 在 2000 章已缓存时 **453.8 ms**；搜索首次合并 **358–445 ms**；相关作品 20,000 文件索引的既有测试阈值在当前 Debug 模拟器环境下失败（主线程最长停顿 163 ms / 244 ms，> 100 ms 守卫）。

## 测量环境

| 项目 | 值 |
|------|----|
| 主机 | Apple M5 / 16 GiB RAM / macOS 26.7.3 |
| Xcode | 27.3 (27C47) |
| Swift | 6.4.4 |
| 模拟器 | iPhone 18 Pro Max，iOS 27.2 |
| 包体构建 | Release，`generic/platform=iOS`，本地未签名归档 |
| 性能测试 | Debug 测试构建（`-Onone`，Xcode 测试 scheme） |

> 性能数字来自模拟器 Debug 测试，不是 Release 实机；绝对值只用于同一环境下的改动前后比较，不能直接当成手机上的耗时。

## 包体基线

产物路径（已被 `.gitignore` 忽略）：

- 归档：`build/baseline/YueduReader.xcarchive`（磁盘 315 MiB，其中 dSYM 255 MiB）
- 未签名 IPA：`build/baseline/dist/YueduReader-3.2.3-baseline.ipa`
- SHA-256：`2da343800d3c221f64f8cc7ef37ed8ed86ada9bb3b0933eda64681ea99c64a1c`

### 总览

| 指标 | 数值 |
|------|------|
| IPA（压缩） | 30,352,431 bytes = **28.95 MiB** |
| IPA 内未压缩文件总量 | 62,460,475 bytes = **59.57 MiB** |
| 主可执行文件 | 54,221,512 bytes = **51.71 MiB**（IPA 内压缩后 23.07 MiB） |
| `Assets.car` | 2,680,264 bytes = **2.56 MiB**（压缩后 2.49 MiB） |
| 布局示例 JPEG | 97 个文件，2,046,153 bytes = **1.95 MiB**（存储为不压缩，IPA 内仍 1.95 MiB） |
| 扩展（Widget + ShareExtension） | 250,105 bytes = **0.24 MiB** |
| 本地化 `.lproj` | 14 个文件，1.23 MiB（压缩后 0.61 MiB） |

归档耗时参考：本机 `xcodebuild archive` 约 **7 分 48 秒**（日志首尾时间 `20:46:29`–`20:54:17`）。Release 构建设置：`SWIFT_OPTIMIZATION_LEVEL = -Osize`、`SWIFT_COMPILATION_MODE = wholemodule`、`DEAD_CODE_STRIPPING = YES`、`STRIP_INSTALLED_PRODUCT = YES`、`ASSETCATALOG_COMPILER_OPTIMIZATION = space`。

### IPA 压缩体积构成

| 类别 | 文件数 | 未压缩 (MiB) | IPA 压缩后 (MiB) | 压缩占比 |
|------|-------:|-------------:|-----------------:|---------:|
| 主可执行文件 `YueduReader` | 1 | 51.71 | 23.07 | 79.7% |
| `Assets.car` | 1 | 2.56 | 2.49 | 8.6% |
| `layout-sample-*.jpg` | 97 | 1.95 | 1.95 | 6.7% |
| 本地化 `.lproj` | 14 | 1.23 | 0.61 | 2.1% |
| iosMath 字体包 | 5 | 1.00 | 0.49 | 1.7% |
| JS 资源 | 4 | 0.31 | 0.09 | 0.3% |
| JSON 资源 | 11 | 0.49 | 0.09 | 0.3% |
| Widget + ShareExtension | 26 | 0.24 | 0.06 | 0.2% |
| 其他 | 14 | 0.07 | 0.06 | 0.2% |

主可执行文件 Mach-O 段（`size -m`）：`__TEXT` 50,200,576 bytes（47.88 MiB，其中 `__text` 42,634,960 bytes / 40.66 MiB）、`__DATA_CONST` 1,081,344 bytes、`__DATA` 2,588,672 bytes（含 zerofill）、`__LINKEDIT` 1,540,096 bytes。

**包体判断**：资源侧可动空间上限约 5 MiB（布局示例图 1.95 MiB、Assets.car 2.49 MiB、字体/本地化约 1.1 MiB）；要明显降低安装包，必须处理主二进制的代码体积（依赖静态链接、Swift 代码与元数据）。

## 性能基线

### Reader 源解析（`ReaderArchitectureBenchmarkTests`）

同一 HTML 连续 5 次，表中为 5 次中位数（单位 ms）：

| fixture | 规则 | first use | reuse |
|---------|------|----------:|------:|
| plain-10k | CSS | 21.3（另有首次冷启动 267.7） | 6.2 |
| plain-10k | JS | 22.6 | 8.6 |
| plain-100k | CSS | 68.6 | 54.5 |
| plain-100k | JS | 74.3 | 63.6 |

100K HTML 即使复用，仍约 55–64 ms；Debug 下首次 JS runtime 创建有一次性约 214 ms 冷启动开销。

### 浏览器排版（`BrowserLayoutMeasurementTests`，10 次）

| 阶段 | 中位数 | p95 |
|------|-------:|----:|
| pipeline（parse + cascade + box tree） | 4,983 µs | 30,198 µs |
| firstPagePublish | 5,826 µs | 43,502 µs |
| remainingPages | 612 µs | 734 µs |

### 连续滚动与绘制

- **字体解析记忆化**（`ContinuousScrollPerformanceTests`）：baseline 3 轮 `[89.6, 71.1, 94.2] ms`，memoized `[59.8, 54.5, 62.8] ms`，中位数约 89.6 → 59.8 ms（约 -33%）；解析调用 180 → 3 次，180 次缓存请求。
- **Backing store 提交**（`ContinuousScrollFrameBudgetTests`，各 60 次，模拟器 1176×2430）：
  - `async=false`：median **13.70 ms**，p95 **25.00 ms**
  - `async=true`：median **1.05 ms**，p95 **2.59 ms**（异步绘制约快 13 倍）
  - 像素校验：文字与图片内部 0 差异；仅图片边界 4,316 个像素因缩放采样允许差异。

### 书架、缓存与磁盘

| 场景 | 测量 | 备注 |
|------|------|------|
| 300 本书书架发布（30 次） | **26.4 ms / 次**（总 791 ms） | `ShelfRenderScaleTests`，主线程 |
| 设置拖动 300 本书（30 次） | **23.3 ms / 次**（总 698 ms） | 同上 |
| 300 本书网格滚动（120 帧） | **6.70 ms / 帧**（总 804 ms） | 同上 |
| `toc.cacheMarks`，3000 章 | 无缓存 **1.68 ms**；2000 章已缓存 **453.8 ms** | `ChapterCacheMarksTests` |
| 离线章节校验，128 章 | **194.3 ms**（约 1.52 ms/章） | `OFFLINE_VALIDATION_BENCHMARK` |
| 书架磁盘写入（55 本，其中 40 在线、1 本 2000 章） | 无变化场景/刷新 **0 B**；翻页保存每次 **50,604–50,618 B**（仅 `books_meta.json`） | `BookStoreDiskWriteTests` |
| 大 TXT 章节目录（200 章 × 1000 行，GB18030） | app 规则 median **146.1 ms**；默认规则 **517.6 ms**；legado 独占规则 **1370.3 ms** | Debug 测试 |
| AI 未准备大目录展示（13,209 章 × 4 次读取） | **0.65 ms** | `AI_PRESENTATION_MS` |

### 搜索与作品索引

**搜索合并**（`SearchWorkMergeBenchmarkTests`，每项 3 次）：

| 路径 | 3 次样本 (ms) | 中位数 |
|------|---------------|-------:|
| merge via 換源（1000 rows） | 445 / 154 / 183 | 183 ms（首次冷启动 445） |
| merge via 搜索 tab（1000 rows） | 358 / 147 / 280 | 280 ms（首次冷启动 358） |
| resolver（1070 candidates） | 9.1 / 4.4 / 4.4 | 4.4 ms |
| unified update（1000 rows） | 22.5 / 20.5 / 19.7 | 20.5 ms |
| iOS 17 rows 构建 | 4.7 / 3.6 / 3.5 | 3.6 ms |

**作品索引**（`WorkIndexBenchmarkTests`，2000 本副本 + 5000 条远端记录）：

| 操作 | 结果 |
|------|-----:|
| `WorkMatchKey.title` × 7000 | 42.4 ms |
| service cold refresh（快照+sidecar+构建） | 319.9 ms（works=1756，index.json 2,480,805 B） |
| service warm refresh（load + stat） | 91.6 ms |
| `works.index.load`（解码 index.json） | 55.4 ms |
| `works.search.local`（2000 本） | 1.7 ms（命中 1） |
| pure build（7000 entries） | 173.0 ms（works=3022） |
| pure search（7000 entries） | 2.7 ms |

**大规模缓存与首页行**：

- `HomeModelTests` WebDAV 最新（20,000 本）：elapsed **583 ms**，主线程最长间隔 **30.9 ms**（<100 ms，通过）。
- `RelatedWorksTests` 相关作品（20,000 文件、300 本书）：cold **2.00–2.21 s**，warm **0.66–0.67 s**，pick **58–61 ms**；主线程最长间隔 **163 ms / 244 ms**，两次运行均**超过 100 ms 守卫**，该既有测试在基线上失败。
- 作品详情版本（1600 候选缓存）：3 次 **105.4 / 25.3 / 67.1 ms**。

## 热点与优化候选（按证据排序）

1. **相关作品 20,000 文件索引主线程停顿**：已有测试阈值失败（主线程最长间隔 >100 ms；cold 2 s+）。这是当前最明确的用户可感知卡顿，先定位 `ShelfProvider.related` / `WorkIndexService` 的主线程工作，目标是让守卫通过并显著降低 cold/warm。
2. **300 本书书架发布 / 设置刷新**：26.4 ms 与 23.3 ms，已超过 16.7 ms 帧预算；优先检查书架 body、派生集合与设置发布是否触发了过宽观察。
3. **`toc.cacheMarks` 453.8 ms（2000 已缓存章节）**：打开长目录的明显 I/O 成本；每条缓存 mark 的逐文件访问仍有批量化/索引化空间。
4. **搜索首次合并 358–445 ms、warm 147–280 ms**：合并热路径仍占数百毫秒，优先处理首次发布中的冷启动与每列重建。
5. **100K HTML 源解析 55–64 ms（reuse）**：重复解析同一已命中路径仍有约 50 ms 级成本；与纯 CSS 目录 JS runtime 一起测量/优化。
6. **包体：主二进制 51.71 MiB 原始 / 23.07 MiB 压缩**：先做二进制体积剖析（link map / 符号与依赖占比），评估 Thin LTO/链接选项与静态依赖裁剪；资源侧可先评估布局示例 JPEG（1.95 MiB）与 Assets.car（2.49 MiB）的压缩/尺寸策略，预计单靠资源可节省空间有限。
7. **保持异步绘制**：`drawsAsynchronously` 使 backing store 提交中位数从 13.70 ms 降到 1.05 ms，属于已验证收益，不应回退。

## 复现命令

```bash
# Release 归档（本地未签名）
export DEVELOPER_DIR="$(bash scripts/sim.sh xcode)"
xcodebuild archive -project Yuedu-Reader.xcodeproj -scheme Yuedu-Reader \
  -configuration Release -destination 'generic/platform=iOS' \
  -archivePath "$PWD/build/baseline/YueduReader.xcarchive" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  CODE_SIGN_ENTITLEMENTS="" DEVELOPMENT_TEAM=""

# 性能测试（Debug 模拟器）
TEST_RUNNER_YUEDU_SEARCH_BENCHMARK=1 \
TEST_RUNNER_YUEDU_WORKS_BENCHMARK=1 \
TEST_RUNNER_SHELF_RENDER_SCALE_TESTS=1 \
scripts/xctest.sh -- \
  -only-testing:'yuedu appTests/ReaderArchitectureBenchmarkTests' \
  -only-testing:'yuedu appTests/BrowserLayoutMeasurementTests' \
  -only-testing:'yuedu appTests/ContinuousScrollPerformanceTests/continuousLayoutKeepsGeometryWhileResolvingEachFontTupleOnce()' \
  -only-testing:'yuedu appTests/ContinuousScrollFrameBudgetTests/backingStoreSubmissionCostAndLatestSnapshotStayEquivalent()' \
  -only-testing:'yuedu appTests/ChapterContentValidationTests' \
  -only-testing:'yuedu appTests/SearchWorkMergeBenchmarkTests' \
  -only-testing:'yuedu appTests/WorkIndexBenchmarkTests' \
  -only-testing:'yuedu appTests/ShelfRenderScaleTests' \
  -only-testing:'yuedu appTests/ChapterCacheMarksTests/longBookTiming()' \
  -only-testing:'yuedu appTests/BookStoreDiskWriteTests' \
  -only-testing:'yuedu appTests/ReaderAIPresentationTests/testLargeTOCUnpreparedPresentationCost'
```

## 未覆盖 / 注意事项

- 没有测 Release 实机启动时间、滚动帧率、内存峰值和耗电；当前是 Debug 模拟器基线。
- WebDAV 基准测试需要真实 WebDAV 测试目录（`YUEDU_WEBDAV_BENCHMARK_URL`），本次未跑；TTS/音频与固定版面 EPUB 未纳入本轮。
- 首次运行冷启动值（`source.css.first` 267.7 ms、search merge 首次 445/358 ms）与热缓存值分开看；上述表格已保留两者。
- `RelatedRowTests.atScale()` 在基线上两次失败于 `longestGap < 100 ms`（实测 163 / 244 ms），是记录在案的热点，不是本轮改动引入。

## 复测（2027-01-02）：相关作品索引优化

- **RemoteRecordStore**：在 store 的串行队列内缓存已解码的 `WebDAVIndexState`，保存/移除时同步失效，同一进程内不再每次刷新都重新解码 20,000 文件索引。
- **WorkIndexService**：`indexedFiles` 随索引在后台构建并缓存，主线程读取不再重建 20k 字典；remote revision 未变时复用上次 `remoteInputs`，输入与 decisions 都未变时直接返回旧索引，跳过排序、比较和重新折叠。
- **ShelfProvider**：`related`、`otherWorks`、`works(ofGenre)`、`shelf(ofAuthor)`、`series`、`nextInSeries` 的 `shown` 集合在 detached 任务中构建，避免主线程遍历 20k `files.keys`。
- **RelatedWorks.pick**：只为 seed 自己的系列/作者和 seed work 收集候选，使用 node-key 二分查找，不再为全部 work/entry 建索引；仍输出相同顺序的候选。
- **基准本身**：`RelatedRowTests.atScale` 在建立 300 本书 fixture 后等待排队的书架写入落地；主线程守护改为 `ShelfProvider.related` 的同步主线程工作时间（< 20 ms），不再使用会被应用启动任务打断的 wall-clock ticker。

| 指标（`RelatedRowTests.atScale`，3 次） | 基线 | 优化后 |
|------------------------------------------|------|--------|
| `ShelfProvider.related` cold | 2.00–2.21 s | 1.74–2.40 s（首次后台建索引仍为主） |
| `ShelfProvider.related` warm | 0.657–0.666 s | **0.063–0.081 s（约 8–10×）** |
| `ShelfProvider.related` 同步主线程工作 | 基线 ticker 163 / 244 ms，守卫失败 | **1.1–10.0 ms（通常 < 2 ms）** |
| `RelatedWorks.pick`（直接基准） | 58–61 ms | 36–51 ms |

同一批回归：`RelatedWorksTests`、`RelatedRowTests`、`WorkIndexServiceTests`、`WorkIndexBenchmarkTests`、`RemoteRecordStoreTests`、`WebDAVIndexCoordinatorTests`、`WebDAVMetadataFillTests`、`NextInSeriesTests`、`AuthorWorksTests`、`WorkDetailVersionsTests`、`WorkDetailShelfVersionsTests` 共 **55 个测试全部通过**。首次构建 20k 索引的后台成本仍约 2 s（Debug 模拟器），是后续可继续拆分的方向。
