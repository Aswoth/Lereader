import Metal
import SwiftUI
import UIKit
import os.log

/// 仿真翻页（系统卷曲）：爱阅记式 Metal 圆柱卷曲的 SwiftUI 桥接。
///
/// ## 为什么不用 UIPageViewController.pageCurl
/// 系统卷曲有三个真机上确认的问题，换方案就是为了解决它们：
/// 1. 卷曲时整页跟着手指上下晃——系统把整页当刚体拖，平着的正文也动。
///    爱阅记的着色器里 d<0 的区域原样不动，只有卷起的部分动，正文纹丝不动。
/// 2. 偶尔点一次翻两页——系统内置 tap 识别器死灰复燃，和我们的 tap 各翻一次。
///    去掉 UIPageViewController 就没有内置手势了；再加 isTurning 保护，
///    动画进行中忽略一切翻页输入。
/// 3. 跟手感和卷曲形状本身就不如爱阅记——系统卷曲再调也到不了那个程度，
///    必须换真圆柱卷曲。
///
/// ## 怎么画
/// 动画全程只动预先截好的页面贴图（PageSnapshotRenderer，和活页同一个
/// PageUnitView 渲染，像素一致）：底下铺新页贴图，上面盖旧页贴图裹在圆柱上卷，
/// 中间再叠一层阴影。贴图提前在落定后预渲染并缓存（imageCache + 渲染器里的
/// 贴图缓存），手势开始时直接取图，拖动开头不再「咔」。
/// 落定后覆盖层隐藏，露出已经换好的活页面（CurlPageHost），选文与点按不受影响。
///
/// ## 交互契约（本模块最容易改坏的地方，逐条都是历史故障）
/// - 拖动：容器上的 UIPanGestureRecognizer 负责，任何时候可用，与工具栏
///   显隐无关。**禁止在 SwiftUI 层叠加全屏透明 tap 层**——它会吃掉 pan。
/// - 点按：tap 挂在容器 view 上（单一实例，不随页面宿主重建而丢失），空白区与
///   正文区都走同一个九宫格分发器；正文 `PageTextView` 的 tap 也转发到同一
///   分发器（两者互斥，一次触摸只有一个动作）。
/// - 正文专属交互优先：命中正文插图时 tap 不开始（shouldBegin），交给
///   `PageTextView` 打开图片预览；工具栏按钮（UIControl）不接收。
/// - 页码：VM 是唯一事实源。点按翻页走现有链路（tap → handleCurlTap →
///   vm.turnPage → VM 页码变了 → syncFromViewModel 播动画）；拖动翻页结束时
///   用同步轻量提交（`commitUserTurn`），无 await 挂起点，不会与显示状态竞争。
/// - 翻页进行中（isTurning）新的翻页请求不启动第二段动画，等当前这段播完
///   再追平一次，VM 的变化不会丢页。
struct PageCurlContainerView: UIViewControllerRepresentable {
    @ObservedObject var vm: ReaderViewModel
    let availableSize: CGSize
    let contentInsets: EdgeInsets
    let onNoteRequest: (NSRange, String) -> Void
    let onPurifyRequest: (String) -> Void
    let onSelectionMenuRequest: (String, NSRange, CGRect?, Bool) -> Void
    let onSelectionMenuDismiss: () -> Void
    let onImageTap: (ReaderImagePreview, CGRect) -> Void
    /// 点按分发：坐标为容器（整页）坐标，容器层按 tapZones 求值。
    let onTapAction: (CGPoint) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIViewController(context: Context) -> CurlContainerController {
        let controller = CurlContainerController(renderer: context.coordinator.renderer)
        context.coordinator.attach(to: controller)
        if let current = vm.currentSnapshot {
            context.coordinator.showLivePage(for: current, in: controller)
            context.coordinator.prefetchNeighbors(for: current)
        }
        return controller
    }

    func updateUIViewController(_ controller: CurlContainerController, context: Context) {
        context.coordinator.parent = self
        controller.view.backgroundColor = UIColor(vm.theme.background)
        // 画布底色：下一页贴图是整页不透明的，正常画不到它；主题色兜底。
        let bg = UIColor(vm.theme.background)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        bg.getRed(&r, green: &g, blue: &b, alpha: &a)
        controller.curlView.clearColor = MTLClearColor(red: Double(r), green: Double(g),
                                                       blue: Double(b), alpha: Double(a))
        context.coordinator.syncFromViewModel(controller)
    }

    // MARK: - Coordinator

    /// 全部主线程工作（手势、贴图、VM 同步），整个类放 MainActor 上，
    /// 否则调 @MainActor 的 ReaderViewModel / PageSnapshotRenderer 会编不过。
    @MainActor
    final class Coordinator: NSObject {
        var parent: PageCurlContainerView
        /// 渲染器：没 GPU 时为 nil，容器退回无动画换页（真机 / 模拟器上都有 Metal）。
        let renderer = MetalPageCurlRenderer()
        private weak var controller: CurlContainerController?

        private var vm: ReaderViewModel { parent.vm }

        /// 贴图缓存：键是快照 version（章节/页码/排版/主题/高亮/净化都参与），
        /// 内容一变键就变，不会取到旧图。只留最近几页，内存紧张时系统自动清。
        private let imageCache = NSCache<NSString, UIImage>()
        /// 正在预渲染的 version，避免同一页重复排队。
        private var prefetching = Set<String>()

        /// 翻页进行中（覆盖层动画或拖动中）：动画期间不启动第二段动画，
        /// 等当前这段播完再追平一次（见动画完成回调）。
        private var isTurning = false
        /// 拖动进行中的信息：起点页、目标页、方向。
        private var dragState: (from: PageSnapshot, to: PageSnapshot,
                                direction: MetalCurlView.TurnDirection)?
        /// 贴图未就绪时开始的拖动：卷曲没启动，只记下目标；
        /// 松手时够格就直接翻页（无动画），不够就什么都不做。
        /// 没有它，刚打开时拖动会直接丢掉，看起来就是「翻不动」。
        private var dragFallback: (from: PageSnapshot, to: PageSnapshot,
                                   direction: MetalCurlView.TurnDirection)?

        private var tapGesture: UITapGestureRecognizer?
        private var panGesture: UIPanGestureRecognizer?

        init(_ parent: PageCurlContainerView) {
            self.parent = parent
            imageCache.totalCostLimit = 60 * 1024 * 1024
            imageCache.countLimit = 6
        }

        func attach(to controller: CurlContainerController) {
            self.controller = controller
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            tap.cancelsTouchesInView = false
            tap.delegate = self
            controller.view.addGestureRecognizer(tap)
            tapGesture = tap
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.cancelsTouchesInView = false
            pan.delegate = self
            controller.view.addGestureRecognizer(pan)
            panGesture = pan
        }

        // MARK: 页面构建

        func buildHost(for snapshot: PageSnapshot?) -> CurlPageHost? {
            guard let snapshot else { return nil }
            return CurlPageHost(snapshot: snapshot,
                                vm: vm,
                                availableSize: parent.availableSize,
                                contentInsets: parent.contentInsets,
                                onTapAction: parent.onTapAction,
                                onNoteRequest: parent.onNoteRequest,
                                onPurifyRequest: parent.onPurifyRequest,
                                onSelectionMenuRequest: parent.onSelectionMenuRequest,
                                onSelectionMenuDismiss: parent.onSelectionMenuDismiss,
                                onImageTap: parent.onImageTap)
        }

        /// 无动画换底下活页面（落定后、跳页、内容版本变化时用）。
        func showLivePage(for snapshot: PageSnapshot, in controller: CurlContainerController) {
            guard let host = buildHost(for: snapshot) else { return }
            controller.setLivePage(host)
        }

        // MARK: 贴图

        /// 取一页的贴图：缓存命中直接返回，否则离线渲染一次并缓存。
        /// `vm.snapshot` 只读已准备好的章节，不触发排版、不阻塞主线程。
        /// 缓存键 = 快照 version + 渲染尺寸：转屏后尺寸变了，旧尺寸的图不能再用。
        private func cacheKey(for snapshot: PageSnapshot) -> NSString {
            "\(snapshot.version)|\(Int(parent.availableSize.width))x\(Int(parent.availableSize.height))" as NSString
        }

        private func snapshotImage(for snapshot: PageSnapshot) -> UIImage {
            let key = cacheKey(for: snapshot)
            if let cached = imageCache.object(forKey: key) { return cached }
            let image = PageSnapshotRenderer.render(snapshot: snapshot,
                                                    vm: vm,
                                                    size: parent.availableSize,
                                                    contentInsets: parent.contentInsets)
            let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
            imageCache.setObject(image, forKey: key, cost: cost)
            return image
        }

        /// 只查缓存，不渲染：翻页路径（点按同步 / 拖动开始）用它判断
        /// 贴图是否就绪。没就绪就直接换活页（马上翻，无动画），
        /// 绝不在手势里现渲染——刚打开时 imageCache 是空的，
        /// 现渲染两张贴图要卡主线程一两秒，看起来就是「翻不动」。
        private func cachedImage(for snapshot: PageSnapshot) -> UIImage? {
            imageCache.object(forKey: cacheKey(for: snapshot))
        }

        /// 落定后预渲染当前页 + 前后两页的贴图（+ 转成 Metal 贴图），错开 0.25 秒，不挡落定动画。
        /// 章节未就绪时跳过，不触发准备。
        /// 当前页也要一起预渲染：刚打开时 imageCache 是空的，第一下点按/拖动
        /// 要现渲染当前页 + 目标页两张贴图（主线程同步画），会卡住不动，
        /// 看起来就是「刚打开翻不了页，得等一会」。只预渲染邻页是不够的。
        /// 逐页渲染、每页之间让出主线程：三张一起连着画要冻住界面一两秒，
        /// 那段时间点的翻页全被堵住；让出来，点按能插进来先翻（无动画直接换页）。
        func prefetchNeighbors(for snapshot: PageSnapshot) {
            let targets = [snapshot] + neighborSnapshots(for: snapshot)
            var todo: [PageSnapshot] = []
            for target in targets {
                let key = cacheKey(for: target)
                guard imageCache.object(forKey: key) == nil,
                      !prefetching.contains(key as String) else { continue }
                prefetching.insert(key as String)
                todo.append(target)
            }
            guard !todo.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                try? await Task.sleep(nanoseconds: 250_000_000)
                for target in todo {
                    let key = self.cacheKey(for: target)
                    if self.imageCache.object(forKey: key) == nil {
                        let image = self.snapshotImage(for: target)
                        // 贴图也提前转好，拖动开始时直接取，不卡第一下。
                        self.renderer?.prewarmTexture(for: target, image: image, size: self.parent.availableSize)
                    }
                    self.prefetching.remove(key as String)
                    await Task.yield()
                }
            }
        }

        /// 前后相邻页的快照（与拖动同一套边界规则）。
        private func neighborSnapshots(for snapshot: PageSnapshot) -> [PageSnapshot] {
            var result: [PageSnapshot] = []
            if let prev = neighborSnapshot(from: snapshot, forward: false) { result.append(prev) }
            if let next = neighborSnapshot(from: snapshot, forward: true) { result.append(next) }
            return result
        }

        /// 指定方向的相邻页快照；边界（书头 / 书尾）或章节未就绪时返回 nil。
        private func neighborSnapshot(from snapshot: PageSnapshot, forward: Bool) -> PageSnapshot? {
            if forward {
                if snapshot.pageIndex + 1 < snapshot.pageCount {
                    return vm.snapshot(forChapter: snapshot.chapterIndex, page: snapshot.pageIndex + 1)
                }
                guard snapshot.chapterIndex + 1 < vm.chapters.count else { return nil }
                return vm.snapshot(forChapter: snapshot.chapterIndex + 1, page: 0)
            }
            if snapshot.pageIndex > 0 {
                return vm.snapshot(forChapter: snapshot.chapterIndex, page: snapshot.pageIndex - 1)
            }
            guard snapshot.chapterIndex > 0,
                  let count = vm.pageCount(forChapter: snapshot.chapterIndex - 1),
                  count > 0 else { return nil }
            return vm.snapshot(forChapter: snapshot.chapterIndex - 1, page: count - 1)
        }

        /// 两页是否相邻（同章 ±1，或跨章相邻）：只有相邻才播卷曲动画，
        /// 跳页（目录 / 搜索）直接换活页。
        private func isAdjacent(from old: PageSnapshot, to new: PageSnapshot) -> Bool {
            if old.chapterIndex == new.chapterIndex {
                return abs(new.pageIndex - old.pageIndex) == 1
            }
            if new.chapterIndex == old.chapterIndex + 1 {
                return new.pageIndex == 0 && old.pageIndex == old.pageCount - 1
            }
            if new.chapterIndex == old.chapterIndex - 1 {
                return new.pageIndex == new.pageCount - 1 && old.pageIndex == 0
            }
            return false
        }

        // MARK: VM → UI 同步

        /// VM 页码变化后跳到对应页（单击翻页、目录跳转、搜索定位、设置重排）。
        /// 相邻页播覆盖层卷曲动画；跳页或同页内容变化直接换活页不播动画。
        func syncFromViewModel(_ controller: CurlContainerController) {
            guard let current = vm.currentSnapshot else { return }
            // 动画进行中：这次 VM 变化先不管，等动画结束再追平。
            // 拖动完成那一下是例外——finishDragTurn 先换了活页再调
            // commitUserTurn，这次同步进来时活页已经是新页，走下面「已对齐」分支。
            if isTurning {
                if let live = controller.liveHost,
                   live.snapshot.chapterIndex == current.chapterIndex,
                   live.snapshot.pageIndex == current.pageIndex,
                   live.snapshot.version == current.version {
                    prefetchNeighbors(for: current)
                }
                return
            }
            guard let live = controller.liveHost else {
                showLivePage(for: current, in: controller)
                prefetchNeighbors(for: current)
                return
            }
            let old = live.snapshot
            if old.chapterIndex == current.chapterIndex, old.pageIndex == current.pageIndex {
                // 同一页但内容版本变了（字号/行距/主题/高亮/净化改动）：
                // 直接换页不播动画，避免「原地卷一下」。
                if old.version != current.version {
                    showLivePage(for: current, in: controller)
                }
                prefetchNeighbors(for: current)
                return
            }
            // 相邻页播动画；跳页、没 GPU、贴图取不到时直接换活页。
            // 注意：这里只查缓存（cachedImage），不现渲染。刚打开时
            // 缓存是空的，现渲染要卡主线程一两秒，点按看起来就是「翻不动」；
            // 没就绪就直接换活页（马上翻，无动画），预渲染在后台慢慢补，
            // 补好之后再翻就有动画了。1.0.8 的系统卷曲也是这个感觉：
            // 页一出现就能翻，动画是其次。
            guard isAdjacent(from: old, to: current),
                  let renderer,
                  controller.curlView.isAvailable,
                  let frontImage = cachedImage(for: old),
                  let underImage = cachedImage(for: current),
                  let frontTexture = renderer.texture(for: old, image: frontImage,
                                                      size: parent.availableSize),
                  let underTexture = renderer.texture(for: current, image: underImage,
                                                      size: parent.availableSize) else {
                showLivePage(for: current, in: controller)
                prefetchNeighbors(for: current)
                return
            }
            let direction: MetalCurlView.TurnDirection =
                (current.chapterIndex, current.pageIndex) > (old.chapterIndex, old.pageIndex)
                ? .forward : .backward
            let size = parent.availableSize
            // 点按从平坦开始：圆柱在页边外（前进 W，后退 0），整页 d≤0 不动；
            // 播到完全翻过去（前进 -πR，后退 W+πR）。
            let startPosition = CGPoint(x: direction == .forward ? size.width : 0,
                                        y: size.height / 2)
            let startDirection = CGVector(dx: 0, dy: direction == .forward ? 1 : -1)
            Logger(subsystem: "com.swiftread.app", category: "PageCurl")
                .info("programmatic turn: \(current.chapterIndex, privacy: .public)/\(current.pageIndex, privacy: .public) dir=\(direction == .forward ? "fwd" : "rev", privacy: .public)")
            isTurning = true
            let curlView = controller.curlView
            // 先起覆盖层动画（第一帧立刻画出来），再换底下活页：
            // 换活页要现建一整页 PageUnitView，放在动画后面做就不会拖住第一帧。
            curlView.beginTurn(front: frontTexture, under: underTexture, direction: direction,
                               startPosition: startPosition, startDirection: startDirection)
            // 底下活页换成新页（盖在覆盖层下面看不见），动画结束只隐藏覆盖层。
            showLivePage(for: current, in: controller)
            curlView.animateToEnd(duration: 0.38) { [weak self, weak controller] in
                guard let self, let controller else { return }
                controller.curlView.hide()
                self.isTurning = false
                self.prefetchNeighbors(for: current)
                // 动画期间如果 VM 又变了（连点），现在追平。
                self.syncFromViewModel(controller)
            }
        }

        // MARK: 点按手势（单一实例，挂在容器 view 上）

        @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
            // 拖动进行中（第二根手指点下来）：不接，避免 VM 在拖动落定
            // 提交前被改掉、拖动又按旧目标提交回去。点按动画进行中的连点
            // 不拦：VM 先变，动画播完在完成回调里追平。
            guard dragState == nil, let view = gesture.view else { return }
            parent.onTapAction(gesture.location(in: view))
        }

        // MARK: 拖动翻页

        @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard let controller else { return }
            switch gesture.state {
            case .began, .changed:
                handlePanChanged(gesture, in: controller.view)
            case .ended, .cancelled, .failed:
                handlePanEnded(gesture)
            default:
                break
            }
        }

        private func handlePanChanged(_ gesture: UIPanGestureRecognizer, in view: UIView) {
            guard let controller else { return }
            let location = gesture.location(in: view)
            let translation = gesture.translation(in: view)
            if let drag = dragState {
                // 拖动进行中：圆柱跟手指走，正文不动（着色器里 d<0 的区域原样不动）。
                let radius = controller.curlView.radius
                controller.curlView.updateCylinder(
                    position: cylinderPosition(for: location, direction: drag.direction,
                                               radius: radius, size: parent.availableSize),
                    direction: cylinderDirection(for: translation, direction: drag.direction))
                return
            }
            if isTurning { return } // 点按动画进行中，忽略拖动
            // 还没开始：横向位移够了（>12pt）且横向为主才启动；
            // 纵向为主的留给 SwiftUI 的下拉退出手势。
            guard abs(translation.x) > 12, abs(translation.y) < abs(translation.x) * 1.5 else { return }
            let forward = translation.x < 0
            let direction: MetalCurlView.TurnDirection = forward ? .forward : .backward
            guard let from = controller.liveHost?.snapshot ?? vm.currentSnapshot,
                  let to = neighborSnapshot(from: from, forward: forward) else {
                return // 边界（书头 / 书尾）或章节未就绪：不启动
            }
            // 贴图没就绪不启动卷曲（也不现渲染，会卡住手势），
            // 只记下这次拖动：松手时够格就直接翻页，不丢手势。
            guard let renderer, controller.curlView.isAvailable,
                  let frontImage = cachedImage(for: from),
                  let underImage = cachedImage(for: to),
                  let frontTexture = renderer.texture(for: from, image: frontImage,
                                                      size: parent.availableSize),
                  let underTexture = renderer.texture(for: to, image: underImage,
                                                      size: parent.availableSize) else {
                dragFallback = (from: from, to: to, direction: direction)
                return
            }
            let radius = controller.curlView.radius
            isTurning = true
            dragState = (from: from, to: to, direction: direction)
            dragFallback = nil
            controller.curlView.beginTurn(
                front: frontTexture, under: underTexture, direction: direction,
                startPosition: cylinderPosition(for: location, direction: direction,
                                                radius: radius, size: parent.availableSize),
                startDirection: cylinderDirection(for: translation, direction: direction))
        }

        private func handlePanEnded(_ gesture: UIPanGestureRecognizer) {
            guard let controller else { return }
            if let drag = dragState {
                dragState = nil
                let translation = gesture.translation(in: controller.view)
                let velocity = gesture.velocity(in: controller.view)
                // 进度：手指横向位移占页宽的比例；速度：沿翻页方向的甩动。
                // 完成阈值：位移过 30% 页宽，或沿翻页方向甩动超过 500pt/s。
                let progress = abs(translation.x) / max(parent.availableSize.width, 1)
                let flickSpeed: CGFloat = drag.direction == .forward ? -velocity.x : velocity.x
                let shouldComplete = progress > 0.3 || flickSpeed > 500
                let curlView = controller.curlView
                if gesture.state == .cancelled || gesture.state == .failed || !shouldComplete {
                    // 取消：播回起点，不改 VM，活页还是旧页。
                    curlView.animateToStart(duration: 0.25) { [weak self, weak controller] in
                        guard let self, let controller else { return }
                        controller.curlView.hide()
                        self.isTurning = false
                        self.syncFromViewModel(controller)
                    }
                } else {
                    // 完成：按剩余进度给时长，播到结束再提交。
                    let remaining = max(0, 1 - progress)
                    let duration = max(0.15, 0.38 * remaining)
                    curlView.animateToEnd(duration: duration) { [weak self, weak controller] in
                        self?.finishDragTurn(to: drag.to, in: controller)
                    }
                }
                return
            }
            // 卷曲没启动的拖动：如果是贴图未就绪记下的那次（dragFallback），
            // 按位移 / 速度判断，够格就直接翻页（无动画），不够就什么都不做。
            // 刚打开时贴图还没好，拖动不能白白丢掉。
            if let fallback = dragFallback {
                dragFallback = nil
                let translation = gesture.translation(in: controller.view)
                let velocity = gesture.velocity(in: controller.view)
                let progress = abs(translation.x) / max(parent.availableSize.width, 1)
                let flickSpeed: CGFloat = fallback.direction == .forward ? -velocity.x : velocity.x
                guard progress > 0.3 || flickSpeed > 500 else { return }
                vm.commitUserTurn(chapter: fallback.to.chapterIndex, page: fallback.to.pageIndex)
                showLivePage(for: fallback.to, in: controller)
                prefetchNeighbors(for: fallback.to)
            }
            // 其它没启动的拖动（边界 / 纵向 / 位移不够）：什么都不做。
        }

        /// 拖动翻页落定：先提交 VM，再换活页、隐藏覆盖层；
        /// 随后来的 syncFromViewModel 看到活页已对齐，不会再播动画。
        private func finishDragTurn(to target: PageSnapshot, in controller: CurlContainerController?) {
            guard let controller else {
                isTurning = false
                return
            }
            Logger(subsystem: "com.swiftread.app", category: "PageCurl")
                .info("user turn finished: \(target.chapterIndex, privacy: .public)/\(target.pageIndex, privacy: .public) vm=\(self.vm.currentChapter, privacy: .public)/\(self.vm.currentPage, privacy: .public)")
            vm.commitUserTurn(chapter: target.chapterIndex, page: target.pageIndex)
            showLivePage(for: target, in: controller)
            controller.curlView.hide()
            isTurning = false
            prefetchNeighbors(for: target)
            syncFromViewModel(controller)
        }

        // MARK: 圆柱映射

        /// 「卷轴跟手指」：卷轴（折线）就落在手指正下方，1:1 跟手。
        /// 前进（右缘被抓住向左拖）：cylX = finger.x，钳在 [-πR, W]——
        /// 手指到左缘时整页刚好翻过去（右缘 d = W > πR，已翻到背面）；
        /// 后退镜像：cylX = finger.x，钳在 [0, W+πR]。
        /// 不要用「页边落在手指上」反推（cylX = (fingerX + W - πR)/2）：
        /// 那个式子只在页边已完全翻过去（d > πR）的末段成立，全程用它
        /// 会让卷轴只以一半速度跟手指，手指划过整页卷轴才走到一半。
        /// 圆柱点取手指高度，卷轴穿过手指位置。
        private func cylinderPosition(for finger: CGPoint, direction: MetalCurlView.TurnDirection,
                                      radius: CGFloat, size: CGSize) -> CGPoint {
            let piR = CGFloat.pi * radius
            switch direction {
            case .forward:
                return CGPoint(x: min(max(finger.x, -piR), size.width), y: finger.y)
            case .backward:
                return CGPoint(x: min(max(finger.x, 0), size.width + piR), y: finger.y)
            }
        }

        /// 圆柱方向从拖动向量来：卷轴与拖动方向垂直。
        /// 纯横向拖动时严格竖直；位移小于 20pt 时方向不明也取竖直；
        /// 倾斜钳在竖直 ±30° 内。
        private func cylinderDirection(for translation: CGPoint,
                                       direction: MetalCurlView.TurnDirection) -> CGVector {
            let baseY: CGFloat = direction == .forward ? 1 : -1
            let dx = translation.x, dy = translation.y
            let length = hypot(dx, dy)
            guard length > 20 else { return CGVector(dx: 0, dy: baseY) }
            let dirX = dy / length
            let dirY = -dx / length
            // 与竖直方向的夹角，钳在 ±30° 内。
            let tilt = atan2(dirX, dirY * baseY)
            let maxTilt = CGFloat.pi / 6
            let clamped = min(max(tilt, -maxTilt), maxTilt)
            return CGVector(dx: sin(clamped), dy: baseY * cos(clamped))
        }
    }
}

extension PageCurlContainerView.Coordinator: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === tapGesture {
            // 点按与 pan、其它 tap 互斥：否则「单击 + 微小位移」会同时翻页
            // （双翻），插图点击会双动作。长按选文允许并行。
            if other is UIPanGestureRecognizer { return false }
            if other is UITapGestureRecognizer { return false }
            return true
        }
        if gestureRecognizer === panGesture {
            // 卷曲 pan 与长按选文、点按互斥：长按拖动选区时不触发卷曲。
            // 其它手势（如下拉退出）允许并行。
            if other is UILongPressGestureRecognizer { return false }
            if other is UITapGestureRecognizer { return false }
            return true
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGesture, let pan = gestureRecognizer as? UIPanGestureRecognizer {
            // 明显纵向的拖动不启动卷曲，留给 SwiftUI 的下拉退出手势；
            // 方向还不明时放行，.changed 里再按方向决定是否启动。
            let translation = pan.translation(in: pan.view)
            if abs(translation.y) > 8, abs(translation.y) > abs(translation.x) * 1.5 {
                return false
            }
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === tapGesture {
            // 一次触摸只能有一个点按拥有者，否则同一次点击会被分发两遍：
            // 中间区域「开了又立刻关」（工具栏永远看不见）、左右区域一次翻两页。
            // - 正文 UITextView：PageTextView 的 tap（插图预览 / 收起选区 /
            //   九宫格分发，见 CurlPageHost.onTap），本 tap 不接收
            // - 控件（工具栏按钮等）：控件自身处理
            // 其余区域（页边距、页眉页脚、背景）才由本 tap 走九宫格。
            var responder: UIResponder? = touch.view
            while let current = responder {
                if current is UITextView || current is UIControl { return false }
                responder = current.next
            }
            return true
        }
        if gestureRecognizer === panGesture {
            // 工具栏按钮上的拖动不翻页；正文上的拖动就是翻页手势，要接。
            var responder: UIResponder? = touch.view
            while let current = responder {
                if current is UIControl { return false }
                responder = current.next
            }
            return true
        }
        return true
    }
}

/// 卷曲页容器：普通 UIViewController，底下是活页面，上面盖 Metal 卷曲层。
///
/// 活页面只负责平时显示与交互；翻页动画期间 MetalCurlView 盖在上面画贴图，
/// 落定后隐藏，露出已经换好的新活页。
final class CurlContainerController: UIViewController {
    let curlView: MetalCurlView
    private(set) var liveHost: CurlPageHost?

    init(renderer: MetalPageCurlRenderer?) {
        self.curlView = MetalCurlView(renderer: renderer)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.addSubview(curlView)
        curlView.frame = view.bounds
        curlView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        curlView.frame = view.bounds
    }

    /// 无动画换底下活页面：旧宿主整个拆掉，新宿主盖在容器里、卷曲层下面。
    func setLivePage(_ host: CurlPageHost) {
        liveHost?.willMove(toParent: nil)
        liveHost?.view.removeFromSuperview()
        liveHost?.removeFromParent()
        liveHost = host
        addChild(host)
        view.insertSubview(host.view, belowSubview: curlView)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.didMove(toParent: self)
    }
}

/// 单页宿主：把 SwiftUI 的 PageUnitView 装进容器需要的 UIViewController。
///
/// 背景不透明：页面内容自带 ThemeBackgroundView，同色叠加无视觉差异。
///
/// 点按不在本视图挂手势——统一由 Coordinator 挂在容器 view 上，
/// 单一实例，不随页面重建丢失。
final class CurlPageHost: UIViewController {
    let snapshot: PageSnapshot
    private let vm: ReaderViewModel
    private let availableSize: CGSize
    private let contentInsets: EdgeInsets
    private let onTapAction: (CGPoint) -> Void
    private let onNoteRequest: (NSRange, String) -> Void
    private let onPurifyRequest: (String) -> Void
    private let onSelectionMenuRequest: (String, NSRange, CGRect?, Bool) -> Void
    private let onSelectionMenuDismiss: () -> Void
    private let onImageTap: (ReaderImagePreview, CGRect) -> Void
    private var host: UIHostingController<AnyView>?

    init(snapshot: PageSnapshot,
         vm: ReaderViewModel,
         availableSize: CGSize,
         contentInsets: EdgeInsets,
         onTapAction: @escaping (CGPoint) -> Void,
         onNoteRequest: @escaping (NSRange, String) -> Void,
         onPurifyRequest: @escaping (String) -> Void,
         onSelectionMenuRequest: @escaping (String, NSRange, CGRect?, Bool) -> Void,
         onSelectionMenuDismiss: @escaping () -> Void,
         onImageTap: @escaping (ReaderImagePreview, CGRect) -> Void) {
        self.snapshot = snapshot
        self.vm = vm
        self.availableSize = availableSize
        self.contentInsets = contentInsets
        self.onTapAction = onTapAction
        self.onNoteRequest = onNoteRequest
        self.onPurifyRequest = onPurifyRequest
        self.onSelectionMenuRequest = onSelectionMenuRequest
        self.onSelectionMenuDismiss = onSelectionMenuDismiss
        self.onImageTap = onImageTap
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(vm.theme.background)
        install()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            self?.install()
        }
    }

    /// 正文 UITextView（PageUnitView 内唯一一个）。
    func bodyTextView() -> UITextView? {
        Self.firstTextView(in: view)
    }

    private static func firstTextView(in root: UIView) -> UITextView? {
        if let textView = root as? UITextView { return textView }
        for child in root.subviews {
            if let found = firstTextView(in: child) { return found }
        }
        return nil
    }

    private func install() {
        host?.view.removeFromSuperview()
        host = nil
        let snapshot = self.snapshot
        let onNoteRequest = self.onNoteRequest
        let onSelectionMenuDismiss = self.onSelectionMenuDismiss
        let unit = PageUnitView(snapshot: snapshot,
                                settings: vm.settings,
                                theme: vm.theme,
                                bookTitle: vm.book.title,
                                author: vm.book.author,
                                pageSize: vm.pageSize,
                                containerSize: availableSize,
                                contentInsets: contentInsets,
                                headerHeight: vm.headerHeight,
                                footerHeight: vm.footerHeight,
                                onTap: { [weak self] point, _ in
                                    // 正文 tap 与容器 tap 走同一分发器：
                                    // 互斥保证单动作，双路径保证正文无死区。
                                    self?.forwardTap(fromBodyPoint: point)
                                },
                                onNote: { range in
                                    let text = (snapshot.attributed.string as NSString)
                                        .substring(with: range)
                                    onNoteRequest(range, text)
                                },
                                onPurify: { [onPurifyRequest] text in onPurifyRequest(text) },
                                onMenuRequest: { [onSelectionMenuRequest] text, range, anchor in
                                    onSelectionMenuRequest(text, range, anchor, true)
                                },
                                onMenuDismiss: onSelectionMenuDismiss,
                                onSelectionChanged: { active in
                                    if !active { onSelectionMenuDismiss() }
                                },
                                onChromeTap: {
                                    // 页眉 / 页脚区域由宿主 tap 统一分发（九宫格语义），
                                    // 这里不再另发一次，否则一次点击会被处理两遍。
                                },
                                onImageTap: onImageTap)
        let hosting = UIHostingController(rootView: AnyView(unit))
        hosting.view.backgroundColor = UIColor(vm.theme.background)
        hosting.sizingOptions = []
        addChild(hosting)
        view.addSubview(hosting.view)
        hosting.view.frame = view.bounds
        hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        hosting.didMove(toParent: self)
        self.host = hosting
    }

    /// 正文 tap 的坐标在 textView 内，换算到容器坐标后走同一分发器。
    private func forwardTap(fromBodyPoint point: CGPoint) {
        guard vm.currentSnapshot != nil else { return }
        let containerPoint: CGPoint
        if let textView = bodyTextView() {
            containerPoint = view.convert(point, from: textView)
        } else {
            containerPoint = point
        }
        onTapAction(containerPoint)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        host?.view.frame = view.bounds
    }
}
