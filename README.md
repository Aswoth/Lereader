<p align="center">
  <img src="docs/screenshots/app-icon.png" width="112" alt="闲阅 App Icon">
</p>

<h1 align="center">闲阅 · Lereader</h1>

<p align="center">
  一个纯本地的 iOS 电子书阅读器，支持 TXT / EPUB 与在线书源（阅读 3.0 规则），排版与主题全部可调。<br>
  没有账号、没有云端——本地书籍与阅读记录只留在这台设备上。
</p>

<p align="center">
  <img src="https://img.shields.io/badge/platform-iOS%2017.0%2B-lightgrey" alt="iOS 17.0+">
  <img src="https://img.shields.io/badge/Swift-5.0-orange" alt="Swift 5.0">
  <img src="https://img.shields.io/badge/UI-SwiftUI%20%2B%20TextKit%202-blue" alt="SwiftUI + TextKit 2">
  <img src="https://img.shields.io/badge/version-1.0.14-green" alt="1.0.14">
  <img src="https://github.com/Aswoth/Lereader/actions/workflows/release.yml/badge.svg" alt="Build Unsigned IPA">
</p>

## 截图

| 书架 | 阅读 | 设置 |
| :---: | :---: | :---: |
| <img src="docs/screenshots/01-library.png" width="260"> | <img src="docs/screenshots/02-reader.png" width="260"> | <img src="docs/screenshots/03-settings.png" width="260"> |

## 功能

**书架**

- 导入 TXT / EPUB（文件选择器、其它 App 的「用闲阅打开」、文件共享目录）
- 网格 / 列表两种浏览方式，按最近阅读、最近添加、书名、阅读进度排序
- 按书名与作者搜索，只看收藏，重命名，批量管理，删除书籍时一并清掉文件与阅读记录

**TXT / EPUB 解析**

- 自动识别 TXT 编码（UTF-8 / UTF-16 / GB18030 / Big5 等）并按行首正则切分章节，大文件分块索引
- EPUB 解析 OPF / NCX / XHTML / CSS，保留插图与基础排版
- 章节标题可再做一层「标题修正」正则清理

**阅读**

- 分页与滚动两种阅读模式，翻页动画可选；仿真翻页使用系统 `UIPageViewController.pageCurl`（Apple Books 同源内核），支持手指拖动卷曲、松手回弹、单击播放完整卷曲动画
- 全屏九宫格点击翻页：整个屏幕（含正文空白区域）按自定义区域执行上一页 / 下一页 / 菜单，可在阅读设置 → 交互 → 翻页区域中逐格自定义
- 顶部 / 底部工具栏使用随阅读主题适配的毛玻璃材质（系统深色模式下也能保持浅色玻璃）
- 目录（在线书按正文缓存状态灰显未缓存章节）、全文搜索、书签、高亮与笔记、阅读进度与用时统计
- 长按选中文本，使用系统原生菜单复制 / 分享 / 查词典
- 自动隐藏工具栏、阅读时屏幕常亮

**在线书源**

- 导入阅读 3.0（Legado）规则书源，逐源搜索、换源阅读
- 章节正文两级缓存（磁盘 + 内存），预缓存后续章节并预热排版，翻章即时显示
- 高级设置：搜索 / 目录 / 正文请求并发数与超时时间、章节预缓存数量与并发，全部即时生效

**排版**

- 内置字体 + 导入 TTF / OTF / TTC / OTC 自定义字体
- 字号、字重、行距、字间距、段间距、段前间距、首行缩进、页边距
- 两端对齐（含中文标点避头尾）与左 / 右 / 居中 / 两端对齐切换
- 章节标题独立样式：字体、字号、对齐、间距
- 页眉页脚：左 / 中 / 右三栏可自由组合书名、章节名、页码、进度、电量、时间，并支持字号、透明度、颜色与分隔线

**主题**

- 内置纯白、米黄、浅绿、夜间、深灰主题
- 自定义主题：背景色、正文色、强调色，以及本地图片作为阅读背景
- 跟随系统深色模式、按时间段自动切换夜间主题、深色主题自动降低亮度

**规则与数据**

- 替换净化：普通文本 / 正则、全局或仅当前书籍、实时预览、规则导入导出（JSON）；规则编译一次复用，后台执行不阻塞阅读
- 目录规则：章节识别与标题修正，可排序、启停、恢复默认
- 缓存管理：分类查看占用并安全清理，不触碰书籍与阅读数据
- 外观：白天 / 深色 / 跟随系统，六种主题色全 App 联动

本地书籍的数据保存在本机：书籍文件在 App 沙盒内，书架、书签、笔记与规则使用 SwiftData / UserDefaults 持久化。在线书源功能需要访问对应书站网络。

## 技术栈

| 层 | 实现 |
| --- | --- |
| UI | SwiftUI（`NavigationStack` / `TabView`），阅读页玻璃材质使用 `UIVisualEffectView` + 绝对材质 `UIBlurEffect` |
| 排版 | TextKit 2 / CoreText 自定义渲染，`Paginator` 负责分页与页码 |
| 数据 | SwiftData（Book / ReadingProgress / Bookmark / Highlight / ReplacementRule），`UserDefaults` + JSON 存设置与自定义主题 |
| 解析 | 自研 TXT 编码探测与章节索引、EPUB（ZIP / OPF / NCX / XHTML / CSS）解析 |

## 项目结构

```
SwiftRead/
├── App/            应用入口
├── Models/         数据模型（书籍、章节、阅读设置、主题、规则）
├── Readers/        阅读器：分页、滚动、排版渲染、玻璃材质
├── TXTParser/      TXT 编码探测、章节识别、索引
├── EPUBParser/     EPUB / ZIP / OPF / XHTML / CSS 解析
├── Services/       书架、导入、缓存、字体、封面、数据持久化
├── Settings/       设置读写与阅读设置面板的数据适配
├── ThemeManager/   主题与自定义背景管理
├── Utilities/      路径与颜色工具
├── Views/          书架、阅读、书签、设置各页面
└── Resources/      Assets、App Icon
Supporting/Info.plist
docs/screenshots/   README 截图
```

## 构建

需要 Xcode 15 及以上（iOS 17.0 SDK）。

```bash
git clone https://github.com/desire668/Lereader.git
cd Lereader
open SwiftRead.xcodeproj
```

选中 `SwiftRead` target → Signing & Capabilities → 选择自己的 Team，然后运行到真机或模拟器。

命令行构建（模拟器）：

```bash
xcodebuild -project SwiftRead.xcodeproj -scheme SwiftRead \
  -configuration Debug \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build
```

## 未签名 IPA

仓库内置 GitHub Actions 工作流（`.github/workflows/release.yml`）：推送 `v*` 形式的 tag 时，会在 macOS runner 上以 `CODE_SIGNING_ALLOWED=NO` 编译 Release 版本，把 `.app` 打成未签名 `.ipa` 并作为 Release 附件发布；也可以在 Actions 页面手动触发，仅下载构建产物。

```bash
git tag v1.0.14
git push origin v1.0.14
```

产物名为 `Lereader-1.0.14-unsigned.ipa`，**未签名，不能直接安装**，需要自行用 AltStore / Sideloadly / TrollStore 等工具重签后安装，或使用自己的开发者证书签名。

## 版本

当前版本 **1.0.14**（`MARKETING_VERSION = 1.0.14`，`CURRENT_PROJECT_VERSION = 16`）。

v1.0.14：

- 修了 1.0.13 的大黑三角：渲染器里前页/背面两遍的剔除写反了——前页画了卷筒远侧（法线 z<0，颜色直接压成纯黑），背面画了平坦部分（渐变压灰）。对调之后前页是整页正常亮度，背面是浅色纸面 + 镜像文字。绕向是拿 1.0.13 真机截图 + 离线模拟器反推出来的（模拟器里对调剔除能 1:1 复现那张截图）
- 修了刚打开小说翻不动：翻页路径不再现渲染贴图——点按/拖动只查缓存，没就绪就直接换活页（马上翻，无动画），预渲染在后台逐页补，补好之后再翻就有动画；拖动时贴图没好也不丢手势，松手够格直接翻页；预渲染逐页之间让出主线程，不再冻住界面一两秒

v1.0.13：

- 卷曲按爱阅记实测值重做：圆柱半径从拍脑袋的页宽 22% 改成实测的页宽 10%（视频里卷筒宽约 140px / 页宽 720px，卷筒屏上宽度 ≈ 2R）；背面渐变也不再用程序生成的黑底，换成爱阅记原文件 `BackPageGradient.png` 的真实 256 像素（灰色渐变，预乘 alpha 0.94→0.80），背面是浅色纸面、镜像文字依稀可见，不再是一大片黑
- 修了刚打开小说时翻不了页：点按翻页先等当前章排好再决定翻下一页还是下一章，之前 `chapterPageCount` 还是初始值 0 时会把「下一页」误判成「下一章」；打开后当前页贴图也一起预渲染，第一下点按/拖动不再现画两张贴图卡住

v1.0.12：

- 系统卷曲换成爱阅记式 Metal 圆柱卷曲：不再用 `UIPageViewController.pageCurl`，按爱阅记 3.6.1 的着色器算法自己写——前后页贴图裹在圆柱上卷，卷轴附近压暗加阴影，翻过去的背面是同一张贴图从背后看
- 拖动翻页时正文纹丝不动：着色器里卷轴前面的区域原样不动，只有卷起的部分动；点一次翻两页修了：没有系统内置手势了，动画进行中忽略一切翻页输入
- 拖动跟手：卷轴落在手指正下方 1:1 跟着走，方向跟着拖动向量走（纯横向严格竖直，倾斜钳在 ±30° 内）；松手按位移（过 30% 页宽）或甩动速度决定完成还是回弹；点按翻页 0.38 秒、取消回弹 0.25 秒
- 轻量仿真、滚动模式都没动
- 设置里新增“检查更新”，有新版时直接在 App 里下载更新，不用再去找 IPA

v1.0.11：

- 系统卷曲改成卷贴图：翻页前把前后页预先截成图（落定后预渲染并缓存），拖动翻页时系统只卷这两张图，不再现场排版活文本，拖动开头不再卡顿
- 贴图与活页用同一个页面渲染，落定后自动换回活页面，选文、点按、插图预览不受影响；改字号、换主题、高亮变化都会让贴图缓存失效重截
- 羊皮纸底色按爱阅记实测值改深：#EFE3CB → #DFD0A5，次要文字色同步加深到 #8C7B5E

v1.0.10：

- 修了轻量仿真向后翻页后页面上留一条暗带的 bug：向后翻的阴影强度改成从 0 起、中间最深、落定时回到 0，翻完方向也复位，静止页面不再带阴影
- 轻量仿真翻页去掉翻动页面的动态阴影：阴影每帧都要离屏重绘，是拖动时掉帧的主因；折页明暗仍由两层渐变承担

v1.0.9：

- 仿真翻页新增「仿真方式」：系统卷曲 / 轻量仿真（阅读设置 → 翻页 → 仿真方式），默认系统卷曲；轻量仿真走 3D 折页，翻页更跟手；页面快照按版本缓存最近 8 页，翻页时不再重复排版
- 书架网格大小小 / 中 / 大三档（书架右上角菜单 → 书架大小），中为原大小，切换后持久保存
- 内置主题长按「复制并编辑」，可改背景、文字、次要文字、强调色
- 分页模式全屏下拉超过 120pt 退出阅读（阅读设置 → 交互 → 下拉退出阅读，可开关）；滚动模式不启用

v1.0.8：

- 仿真翻页升级为系统 `UIPageViewController.pageCurl`：真实纸张卷曲、动态光影、正反面，手指拖动实时跟手，松手按距离与速度完成或回弹
- 单击翻页播放完整卷曲动画，页码以阅读状态为唯一事实源；手势翻页完成后原子提交，取消翻页不改页码与进度
- 关闭 pageCurl 内置的「点按半屏翻页」识别器，九宫格翻页区域配置完全生效（左中设成下一页即翻下一页）
- 正文交互优先级：插图点击只开预览不翻页，长按选文、复制菜单、工具栏按钮互不干扰
- 兼容 TXT / EPUB / 远程书籍与全部排版设置，其他翻页模式不受影响

主要更新（v1.0.2 → v1.0.7）：

- 在线书源：书源导入与搜索、换源阅读、章节预缓存与排版预热
- 高级设置：搜索 / 目录 / 正文并发与超时、章节预缓存策略
- 全屏九宫格点击翻页区域（阅读设置 → 交互 → 翻页区域）
- 阅读页目录按正文缓存状态灰显
- 替换净化性能优化与缓存管理增强

## 说明

- 本项目仅用于个人阅读与学习，请阅读你有权访问的书籍内容。
- 书籍、阅读记录与设置全部保存在本机，卸载 App 会一并删除。
