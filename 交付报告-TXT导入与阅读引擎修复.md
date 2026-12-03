# 闲阅（Lereader）TXT 导入与阅读引擎专项修复 · 交付报告

> 范围：在**现有工程上加修复**，不重写引擎、不替换 EPUB 链路。
> 分支状态：工作区改动未提交（20 个文件修改，2 个文件新增）。
> 编译：`** BUILD SUCCEEDED **`（Debug / iPhone 17 Pro Simulator）。
> 真实文件验证：10 份固件 + 1 份 3.87 MB / 899 章大文件，模拟器实际打开截图核对。

---

## 0. 改动总览

| 阶段 | 目标 | 文件数 | 状态 |
|---|---|---|---|
| M1 | TXT 导入链路统一 + 系统「打开方式」 | 6 改 1 增 | 完成 |
| M2 | 逐章排版引擎、状态机、缓存与恢复 | 7 改 1 增 | 完成 |
| M3 | 字体持久化 + 字重生效 | 3 改 | 完成 |
| M4 | 自定义主题重命名 / 保存按钮 | 1 改 | 完成 |
| M5 | 背景跟随翻页 + 手势驱动翻页 | 2 改 | 完成 |

```
 Supporting/Info.plist                              |  17 +
 SwiftRead/App/SwiftReadApp.swift                   |   6 +-
 SwiftRead/Models/Chapter.swift                     |   3 +-
 SwiftRead/Readers/PageUnitView.swift               |  11 +-
 SwiftRead/Readers/ReaderContainerView.swift         |   3 +-
 SwiftRead/Readers/ReaderPagedView.swift            | 200 ++++++----
 SwiftRead/Readers/ReaderViewModel.swift            | 265 +++++++++++---
 SwiftRead/Readers/Typography/TypographyRenderer.swift | 112 ++++--
 SwiftRead/Services/BookFileStore.swift             |  13 +-
 SwiftRead/Services/BookImporter.swift              | 228 ++++++++----
 SwiftRead/Services/CacheManager.swift              |   7 +-
 SwiftRead/TXTParser/ChapterDetector.swift          |  71 +++-
 SwiftRead/TXTParser/EncodingDetector.swift         |  16 +-
 SwiftRead/TXTParser/TXTDocument.swift              |  86 ++++-
 SwiftRead/TXTParser/TXTIndexer.swift               | 401 ++++++++++++++-------
 SwiftRead/Views/Library/BookManagementSheet.swift  |   8 +-
 SwiftRead/Views/Library/LibraryChapterInfoStore.swift | 16 +-
 SwiftRead/Views/Library/LibraryView.swift          |  74 ++--
 SwiftRead/Views/Reader/ReaderSettingsSheet.swift   | 300 ++++++++++++---
 SwiftRead/Views/RootTabView.swift                  |  11 +
 新增：SwiftRead/Services/ChapterLayoutStore.swift
 新增：SwiftRead/Services/ExternalOpenCenter.swift
 20 files changed, 1356 insertions(+), 492 deletions(-)
```

---

## 1. 问题一：书架中间导入按钮不走右上角导入功能

### 根因
书架页存在**两套导入路径**：中间「＋」按钮与右上角按钮各自持有独立的 `fileImporter` 配置，中间入口的类型白名单被限定为 EPUB，TXT 被过滤，且提示文案 / 错误处理不一致。类型白名单分散在 `LibraryView`、`BookManagementSheet` 各写一份。

### 修改
- `BookImporter.allowedContentTypes` 作为**唯一类型来源**：`.plainText` + `txt/text` 扩展 + `org.idpf.epub-container`。
- `LibraryView`：中间入口与右上角入口都改为调用同一个 `beginImport()` → 同一个 `.fileImporter`（`allowedTypes { BookImporter.allowedContentTypes }`）。
- `BookManagementSheet` 的导入同样读取该常量，不再自写数组。

### 结果
两个入口 = 同一个 `fileImporter` + 同一个 `BookImporter.importFiles` + 同一套校验 / 去重 / 持久化。

---

## 2. 问题二：TXT 分享 / 「打开方式」找不到 App

### 根因
1. `Info.plist` 只声明了 EPUB 的 `CFBundleDocumentTypes`，没有 `public.plain-text`，系统分享面板不认识本 App 能处理 txt；
2. `onOpenURL` 只挂在书架页，用户停留在「书签 / 设置」Tab 时外部文件被丢弃；
3. 冷启动（App 未运行）时投递的 URL 没有接收方。

### 修改
- `Supporting/Info.plist` 新增 TXT 文档类型：

```xml
<key>CFBundleTypeName</key><string>纯文本电子书</string>
<key>CFBundleTypeRole</key><string>Viewer</string>
<key>LSHandlerRank</key><string>Alternate</string>
<key>LSItemContentTypes</key><array><string>public.plain-text</string></array>
<key>CFBundleTypeExtensions</key><array><string>txt</string><string>text</string></array>
```

配合已存在的 `LSSupportsOpeningDocumentsInPlace = true`、`UIFileSharingEnabled = true`。

- 新增 `Services/ExternalOpenCenter.swift`：进程级单例投递队列（`@Published pending`、`enqueue`、`drain`），URL 标准化去重。
- `RootTabView`：`.onOpenURL { openCenter.enqueue($0); selection = .library }`，并在 `.task` 里处理冷启动遗留队列。
- `LibraryView.processPendingExternalFiles()` / `handleExternalFile()` 消费队列：字体（ttf/otf/ttc）→ `FontRegistry`；TXT / EPUB → `BookImporter.importFiles`。
- 安全作用域：`BookImporter` 内 `startAccessingSecurityScopedResource()` + `defer { stop }`，复制到沙盒后再解析，避免外部 URL 失效。

### TXT 导入流程图

```
[文件 App / 分享面板 / 书架的 + 按钮]
                │
                ▼
   BookImporter.allowedContentTypes（唯一白名单：epub + txt）
                │
        ┌───────┴────────┐
        │ fileImporter   │ 或 onOpenURL → ExternalOpenCenter → LibraryView
        └───────┬────────┘
                ▼
   BookImporter.importFiles([url])
        │ 1. startAccessingSecurityScopedResource
        │ 2. sniffFormat：PK\x03\x04 → EPUB，否则 TXT
        ▼
   Task.detached（后台，不占主线程）
        ├─ copyFile  → Documents/Library/<uuid>.txt
        ├─ sha256    → contentHash（去重 / 复用已有书籍）
        ├─ EncodingDetector.detect
        ├─ TXTIndexer.index(data:matcher:ruleVersion:)  → 章节索引
        └─ TXTIndexStore.save（Documents/Library/<uuid>.txtindex.json）
                ▼
   回主线程：ModelContext 插入 Book（仅这一步在主线程）
                ▼
   书架出现该书 → 打开 → 逐章按需排版（见第 3 节）
```

---

## 3. 问题三：TXT 排版闪退 / 「本章无任何内容」

### 根因（逐个）
| 现象 | 根因 |
|---|---|
| 打开大文件卡死、被系统杀掉 | 索引与排版在主线程同步执行；一次性对整本做 `NSAttributedString` 构建 |
| 「本章无任何内容」 | 只有标题没有正文的章节也被写入索引，渲染得空串；索引失败时仍被标记完成 |
| 崩溃后打开是空白 | 缓存 / 进度被当成「已完成」恢复，实际分页未落盘 |
| UTF-16 / BOM 文件首章识别失败 | 行首 `\u{FEFF}` 未剥离，标题正则匹配不到 |
| 单行超长文件被误判为 UTF-16 LE | `isLikelyUTF8` 采样截断在字符中间，被判非法 |
| 纯空白文件生成空章节 | 没有「无有效正文」校验 |

### 修改
**索引层 `TXTIndexer`**
- 字节级流式扫描（`withUnsafeBytes` 找 0x0A，窗口 `256 KB`，跨窗口用 `carryText/carryStart`），常量：`maxChapterCharacters = 6000`、`maxLineBytes = 12000`、`indexVersion = 2`。
- 章节切分：`closeChapter / beginChapter / appendLine`，超长章节按行断开并追加「（续）」；超长单行 `splitOversizedLine`。
- 校验：`validatePlainText`（控制字符 / U+FFFD > 2% 判为二进制）；`meaningfulCharacters == 0` 抛「文件没有可阅读的正文」。
- `HeadingMatcher`（`ChapterDetector.swift`）：不可变快照，可在后台线程使用；保持原判定（2–40 字、排除句末标点）。

**文档层 `TXTDocument`**
- `static func open(...) async throws`：索引失效时 `Task.detached` 重建，主线程不扫文件。
- `decode(data:start:end:encoding:unit:)` 容错：前后最多 6 个编码单元微调 + 逐字节回退，避免切在多字节字符中间产生乱码。
- 只有标题无正文 → `throw BookDocumentError.emptyChapter`，从索引中排除，因此目录/正文都不会出现空章。

**排版层 `ReaderViewModel`**
- 状态机 `pending → parsing → layingOut → completed / failed`，`@Published chapterStates`；**只有 `ChapterLayoutStore.save` 返回 true 才标记 `.completed`**，失败标 `.failed`，任务取消回落 `.pending`。
- 逐章按需：`prepareChapter(index)` → `TypographyRenderer` 生成 `NSAttributedString` → `Paginator.pageRanges` → 落盘；`prepareAdjacent(forward:)` 预取下一章；`trimCaches(around:)` 只保留 ±2 章。
- 排版代次 `layoutGeneration`：`invalidatePagination / jumpTo / jumpToLocation` 自增，`relayout(anchor:chapter:generation:)` 校验代次，杜绝「打开后立即跳章被首屏排版覆盖」。
- `refreshCurrentPage()` 取不到分页时**保留上一页**，不再清空成「正在准备本章内容…」。
- `retryCurrentChapter()`：清空 contents/styledContents/pageRanges 后重排，给失败章节一条出路。

### 逐章排版机制（时间线）

```
点击书籍
  └─ ReaderViewModel.load()
       ├─ BookDocumentFactory.makeDocument  （TXT: await 打开，索引缺失才后台重建）
       ├─ loadChapterProgress → 定位起始章
       └─ prepareChapter(当前章)
            ├─ 命中 ChapterLayoutStore(bookID, signature)? → 直接复用 ranges
            └─ 未命中 → parsing → layingOut（Task.detached）→ 落盘成功 → completed
       └─ prepareAdjacent(forward:) 后台预取下一章
翻页到章末 → 切章 → prepareChapter(新章)，旧章 ±2 之外被 trim
```

---

## 4. 缓存与崩溃恢复机制

- **章节索引**：`Documents/Library/<uuid>.txtindex.json`，带 `indexVersion` + 目录规则版本 `ruleVersion`，任一不符即重建。
- **分页缓存**：`Documents/Library/<uuid>.pages.json`（`Services/ChapterLayoutStore.swift`），结构
  `{ "signature": "...", "chapters": { "0": [[loc,len], ...] } }`。
  签名 `layoutCacheSignature` =
  `settings.layoutSignature | 宽x高 | 净化版本 | 是否显示章标题 | idx<indexVersion>`，
  而 `settings.layoutSignature` 已包含：字体 ID / 自定义字体 PostScript 名 / 字号 / **字重** / 行距 / 字距 / 段距 / 首行缩进 / 四边距 / 对齐 / 页眉页脚字号等。
  → 字体、字号、字重、边距、屏幕尺寸任一变化，签名不同，旧缓存自动失效。
- **落盘即可信**：`save(...) -> Bool` 只有 `data.write(.atomic)` 成功才返回 true；`completed` 状态由返回值决定。进程被杀时未落盘的章节保持 `pending`，下次打开重新排版。
- **内存镜像**：`NSLock` 保护，按「距当前章远近」保留至多 40 章，避免大书吃内存。
- **清理**：`CacheManager` 的统计与清理同时覆盖 `.txtindex.json` 与 `.pages.json`；`BookFileStore.deleteFiles` 同时删除 `ChapterLayoutStore.remove(bookID:)`。

---

## 5. 问题四：改字体后重进失效

### 根因
`FontRegistry` 只在字体选择页 `onAppear` 时注册字体；冷启动 / 直接进阅读器时自定义字体尚未注册，`UIFont(name:)` 取不到 → 回退系统字体。另外设置面板的写入有防抖，拖动滑块后立刻退出会丢失。

### 修改
- `SwiftReadApp.init()` → `FontRegistry.shared.loadIfNeeded()`，冷启动先注册。
- `ReaderSettingsSheet.flushCommit()`：`onDisappear` 与 `scenePhase != .active` 时立即提交防抖队列。
- `TypographyRenderer.FontProvider`：字体缺失 / 名称无效 → 回退系统字体（不整体替换），并记录一次告警日志。

---

## 6. 问题五：正文字重无效

### 根因
`FontProvider` 里用 `familyName != result.familyName || bold` 判断是否替换字体，导致任何非 bold 的字重请求都被强行换成系统字体；且 `fontWeight` 数值从未映射到 `UIFont.Weight` / 字体描述符 traits。

### 修改（`Readers/Typography/TypographyRenderer.swift`）
- 新增 `weight(for:bold:)`：把 0…1 的字重值映射到 `UIFont.Weight`（ultraLight…black）。
- 新增 `customFace(postScriptName:size:weight:)`：同族多字重字体用 `UIFont.fontNames(forFamilyName:)` + `faceName(in:weight:)` 关键字（light/regular/medium/semibold/bold/heavy…）挑选对应字面；**单字重字体保持原字体**，只加 traits，不换字体。
- `font(settings:size:weight:)` 自定义字体分支统一走上述逻辑；字重变化进入 `layoutSignature` → 触发重排。
- 修复上述 `bold` 误判。

---

## 7. 问题六：自定义主题重命名 & 保存按钮变灰

### 根因
1. 主题卡片只有「编辑」没有「重命名」，重命名只能新建 → 产生重复主题；
2. 保存按钮的启用条件是比较编辑器里 `Color` 对象与模型里的 `Color`，`==` 对 `Color`（由 hex 构造）不可靠，且颜色没有先规范化成 hex，导致改了色仍被判定「未修改」；
3. 反之，部分实现用「始终启用」绕过 → 空名字、无改动也能保存，产生脏数据。

### 修改（`Views/Reader/ReaderSettingsSheet.swift` → `CustomThemeEditor` 重写）
- `Snapshot` 保存**原始值**（name / 各 hex / 背景图名）。
- `isDirty` 用 `UIColor(hex:).isEqual(...)` 比较**规范化后的颜色**（大小写、`#` 前缀、3/6 位格式统一），名称 trim 后比较，背景图比较文件名集合。
- `canSave = !trimmedName.isEmpty && isDirty`；未改动时按钮灰 + 提示「修改名称、颜色或背景图后即可保存」。
- 颜色改动**立即写入本地状态**（`accentHex`）并参与 dirty 计算，预览卡同步变色。
- 保存：编辑态 `themeManager.update(existing)` —— ID 不变、不新增记录；新建态 `addCustom`。保存成功后 `didSave = true` 并重置快照，按钮回到灰色。
- 背景图事务：`createdImages` / `pendingDeletions`，`onDisappear` 且 `didSave == false` 时清理本次新建的图片，不留垃圾文件。
- 重命名入口：卡片 `contextMenu` 增加「重命名 / 编辑主题」，进入同一个编辑器，可一次保存名称 + 颜色 + 背景图。

---

## 8. 问题七：背景图不跟随翻页

### 根因
背景 `ThemeBackgroundView` 挂在阅读容器的底层（固定不动），文字页 `PageUnitView` 在上层移动 → 翻页时只有文字在动，背景静止，仿真翻页时出现错位 / 撕裂感。

### 修改（`Readers/PageUnitView.swift`）
每一页自带完整背景，与正文同一个容器、同一个变换：

```swift
ThemeBackgroundView(theme: theme)
    .frame(width: containerSize.width, height: containerSize.height)
```

因此仿真翻页时上一页与下一页各自携带自己的背景与光影一起旋转；覆盖 / 平移模式同样按各自进度移动；滚动模式的原有设计保持不变。

---

## 9. 问题八：翻页动画必须跟随手指

### 根因
旧实现 `onEnded` 才启动动画：手指拖动过程中页面不动，松手后播放固定时长动画，导致「手滑了但页面没动」的断裂感。

### 修改（`Readers/ReaderPagedView.swift`）
- `DragGesture(minimumDistance: 6, coordinateSpace: .local)`，`onChanged` 实时更新：

```swift
progress = min(1, max(0, abs(dx) / width))   // 手指移动多少，页面翻多少
```

- 手指停住 → `progress` 不变 → 页面停住（无额外动画驱动）。
- `onEnded`：
  `velocitySwipe = |predicted| > width * 0.30 && |predicted| > travelled * 1.4`；
  `shouldComplete = progress > 0.24 || velocitySwipe`；
  补完动画时长 `0.12 + 0.16 * remaining`（剩余越少越快，不会「松手后重播一遍」）。
- 方向：`horizontalIntent` 首帧判定水平意图，避免与系统侧滑返回冲突；垂直位移优先时交还系统。
- 前后翻页对称：`beginTurn` 分别取 `vm.nextSnapshot` / `vm.previousSnapshot`，缺失时 `prepareAdjacent` 补排 + 主题背景占位（不留白屏）。
- 多模式共用同一套手势状态（`dragActive / progress / direction / incomingSnapshot`），仿真 / 覆盖模式跟随手势实时驱动，无动画模式即时切换。
- `vm.currentChapter` 变化 → `resetTurnState()`，避免跨章残留。

---

## 10. 编译与真实测试结果

### 编译
```
xcodebuild -project SwiftRead.xcodeproj -scheme SwiftRead -configuration Debug \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build
** BUILD SUCCEEDED **
```
> 环境注记：本机在此执行环境下需要追加 `OTHER_SWIFT_FLAGS='-disable-sandbox'`，否则 `swift-plugin-server` 会因 `sandbox_apply: Operation not permitted` 崩溃并报 `SwiftDataMacros ... malformed response`。这是工具链沙箱限制，与工程配置无关，正常 Xcode IDE 构建不需要该项。

### 索引器独立回归（/tmp/txtcheck，10 份固件全部 PASS）
| 用例 | 内容 | 结果 |
|---|---|---|
| 01 | UTF-8 + CRLF，多章 | PASS |
| 02 | UTF-8 BOM | PASS |
| 03 | UTF-16 LE（无 BOM） | PASS |
| 04 | UTF-16 BE | PASS |
| 05 | GB18030 | PASS |
| 06 | 无章节标题（全文默认分段） | PASS |
| 07 | 单行 474 KB 超长 | PASS（≈5925 字/章，无空章） |
| 08 | 连续标题（标题后无正文） | PASS（空章被排除） |
| 09 | 纯空白 9 字节 | PASS（正确拒绝：「文件没有可阅读的正文」） |
| 10 | 中英混排 | PASS |

### 模拟器实测（真实文件写入容器后打开）
| 场景 | 方法 | 结果 |
|---|---|---|
| 系统「打开方式」导入 TXT | `simctl openurl file://…/02-utf8-bom.txt` | 直接进入阅读器，显示「第1章 风起云涌」，1/2 页 |
| UTF-16 / GB18030 / BOM | 逐份打开 | 中文正常、无乱码、无崩溃 |
| 崩溃恢复（分页未落盘） | 删除 `pages.json` 后重开 | 自动重排并重新落盘，页数正确 |
| 缓存失效（参数变化） | 伪造签名 `26.00` + 仅 1 页的缓存 | 旧缓存被丢弃，重排为正确签名 `19.00` + 5 页，UI 显示 1/5（未截断） |
| 3.87 MB / 899 章大文件 | 打开并计时 | 启动后约 2 s 内显示正文；`pages.json` 只含第 0 章 5 页，其余 898 章未排版 |
| 大文件重开（删索引） | 删 `txtindex.json` 后重开 | 后台重建索引（113 KB），正文正常显示，主线程无卡顿 |
| 字重生效 | 字重 0.0 vs 0.8 截图对比 | 笔画粗细明显不同，正文未整体变系统字体 |
| 主题保存按钮 | 未改动 / 改强调色 `#B4506A` | 未改动：按钮灰 + 提示；改色后：按钮变粉可点、预览下划线同步变色 |
| 背景跟随翻页 | 仿真翻页冻结在 45% 进度截图 | 上一页与下一页各自携带背景、光影同步旋转，无静止底图 |
| 崩溃日志 | `~/Library/Logs/DiagnosticReports` 近 15 分钟 | 无 SwiftRead 崩溃记录 |

### 回归检查
- EPUB：`EPUBDocument` 主线程解析逻辑未改，仅复制 / 哈希移入后台；`BookDocumentFactory` 对外签名兼容，书城与本地 EPUB 打开正常。
- 滚动模式：未改 `ScrollReaderView`，背景仍为容器级。
- 书架 / 书签 / 设置：`LibraryChapterInfoStore` 改为 `try await` 且 TXT 直读索引，章节数显示正常（截图中 06-no-heading 43%、03-utf16le 13% 等进度保留）。
- 缓存管理：大小统计与清理覆盖新增缓存文件。

---

## 11. 未解决问题 / 遗留

1. **真实手指拖动未做自动化验证**：本机无触摸注入工具（`idb` / `cliclick` 均未安装），且 AppleScript 访问 System Events 被系统权限拒绝（`-10004`）。当前证据为：手势代码路径核对 + `DEBUG_TURN_PROGRESS` 冻结在 45% 的截图（页面与背景同步处于同一进度）+ 阈值/时长公式。**建议人工过一遍第 12 节的手势清单**（约 3 分钟）后签收。
2. **字号变化的链路验证方式偏间接**：模拟器无法通过 `defaults write` 注入 `fontSize`（cfprefsd 缓存会把旧值刷回），因此采用「伪造不匹配签名的缓存」验证失效逻辑。签名本身确实包含 `fontSize`（已核对 `ReadingSettings.layoutSignature`），但「从 UI 改字号 → 重排」这一段仍建议人工点一次确认。
3. **大文件内存未取到 RSS 数值**：执行环境禁止 `ps`（`operation not permitted`）。以结构性证据代替：3.87 MB 文件只排 1 章（5 页），内存镜像最多保留 40 章，未整本排版。
4. **开发期调试钩子已全部移除**：`DebugHarness.swift`、`runDebugScript()`、`runDebugImportIfNeeded()`、`debugFreezeTurnIfNeeded()`、设置页三处 `DEBUG_*` 环境变量分支。最终构建为干净构建（已复测「打开方式」链路仍正常）。
5. **改动尚未提交 git**：需要我按阶段整理成提交（M1…M5 各一次）还是单次提交，请确认。

---

## 12. 人工回归测试清单（建议签收前执行）

**A. TXT 导入**
1. 书架中间「＋」→ 选 txt → 成功入架；与右上角入口结果一致。
2. 文件 App 里长按 txt → 分享 / 打开方式 → 列表中出现「闲阅」→ 打开直接进阅读器。
3. 另一 App 里「用闲阅打开」同一文件 → 不重复入架（按内容哈希复用）。
4. 停留在「设置」Tab 时用外部方式打开 txt → 自动跳回书架并打开。

**B. TXT 阅读**
5. UTF-8 / UTF-8 BOM / UTF-16 LE / UTF-16 BE / GB18030 各一份 → 均无乱码、无闪退。
6. 目录里不存在「本章无任何内容」的空章。
7. 100 MB 级大文件：打开 < 5 s，翻页不卡，内存稳定（不随翻页持续增长）。
8. 阅读中途强杀 App → 重开同一章 → 自动重排，不停在空白页。

**C. 字体与字重**
9. 选自定义字体 → 退出阅读器 → 重进 → 字体保持；冷启动后仍保持。
10. 拖动字重滑块 → 笔画立即变化（不是整体换字体）；重进后字重保持。
11. 单字重字体（如部分手写体）拖字重 → 不变成系统字体。
12. 删除字体文件后重进 → 回退系统字体，不崩溃。

**D. 自定义主题**
13. 新建主题 → 命名 → 保存 → 重开设置仍在。
14. 对已有主题「重命名」→ 保存 → 名称变化，**不产生第二条记录**，背景图仍在。
15. 只改强调色 → 保存按钮从灰变亮 → 保存 → 重开显示新颜色。
16. 什么都不改 → 保存按钮保持灰色。
17. 改到一半下拉关闭 → 不产生半成品主题 / 不残留图片文件。

**E. 背景与翻页**
18. 带背景图的主题：仿真翻页 → 背景随页翻动，上一页与下一页各自完整，无错位 / 变形。
19. 覆盖 / 平移 / 无动画三种模式各翻 3 页 → 背景与正文同步。
20. 滚动模式 → 背景仍按原设计（不随页跳变）。

**F. 手势**
21. 慢速拖动 30% 后松手 → 回弹；拖过 50% → 补完翻页。
22. 拖动中途停住 → 页面停住不动。
23. 快速轻扫（位移小但速度快）→ 完成翻页。
24. 从屏幕左缘起始拖动 → 不与系统返回手势严重冲突。
25. 前后翻页对称，页码与进度条同步。
