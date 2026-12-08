import SwiftUI
import UIKit
import os.log

/// 仿真翻页（pageCurl）：系统 `UIPageViewController` 的 SwiftUI 桥接。
///
/// ## 为什么用原生
/// pageCurl 内核就是 Apple Books 同源的实现：真实纸张卷曲、动态光影、
/// 正反面纹理、边缘回弹全部由系统渲染，并自动获得 ProMotion 与辅助特性。
/// 开源 Metal 方案不引入（GMPageCurl 无许可证且停更、XBPageCurl 是已废弃的
/// OpenGL ES 2.0），仅作算法印证。
///
/// ## 交互契约（本模块最容易改坏的地方，逐条都是历史故障）
/// - 拖动：完全由 UIPageViewController 内置手势负责，任何时候可用，与工具栏
///   显隐无关。**禁止在 SwiftUI 层叠加全屏透明 tap 层**——它会吃掉系统 pan。
/// - 点按：tap 挂在 `UIPageViewController.view` 上（单一实例，不随页面宿主
///   重建而丢失），空白区与正文区都走同一个九宫格分发器；正文 `PageTextView`
///   的 tap 也转发到同一分发器（两者互斥，一次触摸只有一个动作）。
/// - 正文专属交互优先：命中正文插图时 tap 不开始（shouldBegin），交给
///   `PageTextView` 打开图片预览；工具栏按钮（UIControl）不接收。
/// - 页码：VM 是唯一事实源。手势翻页用同步轻量提交（`commitUserTurn`），
///   无 await 挂起点，不会与显示状态竞争；程序化导航（单击翻页/目录跳转）
///   用 `animated: true` 播放真实卷曲动画。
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

    func makeUIViewController(context: Context) -> UIPageViewController {
        let controller = UIPageViewController(transitionStyle: .pageCurl,
                                              navigationOrientation: .horizontal)
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        controller.view.backgroundColor = UIColor(vm.theme.background)
        let first = context.coordinator.buildHost(for: vm.currentSnapshot)
        controller.setViewControllers([first].compactMap { $0 }, direction: .forward, animated: false)
        context.coordinator.pageController = controller
        context.coordinator.installTap(on: controller)
        return controller
    }

    func updateUIViewController(_ controller: UIPageViewController, context: Context) {
        context.coordinator.parent = self
        controller.view.backgroundColor = UIColor(vm.theme.background)
        context.coordinator.syncFromViewModel(controller)
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: PageCurlContainerView
        /// 程序化翻页动画进行中：期间不接受新的程序化导航，动画结束后追平。
        private var isProgrammaticTransition = false
        /// 宿主控制器弱引用（tap delegate 需要读当前可见页做图片命中判断）。
        weak var pageController: UIPageViewController?

        init(_ parent: PageCurlContainerView) {
            self.parent = parent
        }

        private var vm: ReaderViewModel { parent.vm }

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

        // MARK: UIPageViewControllerDataSource

        func pageViewController(_ pageViewController: UIPageViewController,
                                viewControllerBefore viewController: UIViewController) -> UIViewController? {
            guard let host = viewController as? CurlPageHost else { return nil }
            let s = host.snapshot
            if s.pageIndex > 0 {
                return buildHost(for: vm.snapshot(forChapter: s.chapterIndex,
                                                  page: s.pageIndex - 1))
            }
            // 章节第一页：向前是上一章最后一页（需已就绪，不触发排版）。
            guard s.chapterIndex > 0,
                  let count = vm.pageCount(forChapter: s.chapterIndex - 1),
                  count > 0 else { return nil }
            return buildHost(for: vm.snapshot(forChapter: s.chapterIndex - 1,
                                              page: count - 1))
        }

        func pageViewController(_ pageViewController: UIPageViewController,
                                viewControllerAfter viewController: UIViewController) -> UIViewController? {
            guard let host = viewController as? CurlPageHost else { return nil }
            let s = host.snapshot
            if s.pageIndex + 1 < s.pageCount {
                return buildHost(for: vm.snapshot(forChapter: s.chapterIndex,
                                                  page: s.pageIndex + 1))
            }
            guard s.chapterIndex + 1 < vm.chapters.count,
                  let count = vm.pageCount(forChapter: s.chapterIndex + 1),
                  count > 0 else { return nil }
            return buildHost(for: vm.snapshot(forChapter: s.chapterIndex + 1,
                                              page: 0))
        }

        // MARK: UIPageViewControllerDelegate

        func pageViewController(_ pageViewController: UIPageViewController,
                                didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController],
                                transitionCompleted completed: Bool) {
            // 只有真正完成才提交；取消时页码、进度、快照全部保持原状。
            guard finished, completed else { return }
            guard let host = pageViewController.viewControllers?.first as? CurlPageHost else { return }
            let s = host.snapshot
            Logger(subsystem: "com.swiftread.app", category: "PageCurl")
                .info("user turn finished: \(s.chapterIndex, privacy: .public)/\(s.pageIndex, privacy: .public) vm=\(self.vm.currentChapter, privacy: .public)/\(self.vm.currentPage, privacy: .public)")
            // 同步原子提交：页面已由数据源确认就绪，不需要异步准备。
            vm.commitUserTurn(chapter: s.chapterIndex, page: s.pageIndex)
        }

        // MARK: VM → UI 同步

        /// VM 页码变化后跳到对应页（单击翻页、目录跳转、搜索定位、设置重排）。
        /// 使用 `animated: true`，让程序化翻页同样播放真实卷曲动画。
        func syncFromViewModel(_ controller: UIPageViewController) {
            guard !isProgrammaticTransition else { return }
            guard let current = vm.currentSnapshot else { return }
            if let visible = controller.viewControllers?.first as? CurlPageHost,
               visible.snapshot.chapterIndex == current.chapterIndex,
               visible.snapshot.pageIndex == current.pageIndex,
               visible.snapshot.version == current.version {
                return // 已显示目标页（手势翻页后的正常收敛），无需跳转
            }
            let direction: UIPageViewController.NavigationDirection
            if let visible = controller.viewControllers?.first as? CurlPageHost {
                let v = visible.snapshot
                direction = (current.chapterIndex, current.pageIndex) > (v.chapterIndex, v.pageIndex)
                    ? .forward : .reverse
            } else {
                direction = .forward
            }
            guard let target = buildHost(for: current) else { return }
            Logger(subsystem: "com.swiftread.app", category: "PageCurl")
                .info("programmatic turn: \(current.chapterIndex, privacy: .public)/\(current.pageIndex, privacy: .public) dir=\(direction == .forward ? "fwd" : "rev", privacy: .public)")
            isProgrammaticTransition = true
            controller.setViewControllers([target], direction: direction, animated: true) { [weak self, weak controller] _ in
                guard let self, let controller else { return }
                self.isProgrammaticTransition = false
                // 动画期间 VM 可能又前进（连续单击），结束后追平一次。
                self.syncFromViewModel(controller)
            }
        }

        // MARK: 点按手势（单一实例，挂在 UIPageViewController.view）

        func installTap(on controller: UIPageViewController) {
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            tap.cancelsTouchesInView = false
            tap.delegate = self
            controller.view.addGestureRecognizer(tap)
        }

        @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            parent.onTapAction(gesture.location(in: view))
        }
    }
}

extension PageCurlContainerView.Coordinator: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // 系统 pageCurl pan 与其它 tap 都与本 tap 互斥：否则「单击 + 微小位移」
        // 会同时翻页（双翻），插图点击会双动作。长按选文允许并行。
        if other is UIPanGestureRecognizer { return false }
        if other is UITapGestureRecognizer { return false }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldReceive touch: UITouch) -> Bool {
        // 控件（工具栏按钮等）的点按完全归控件自身。
        // 正文 UITextView 不能排除——排除后正文中间区域会失去分发入口。
        var responder: UIResponder? = touch.view
        while let current = responder {
            if current is UIControl { return false }
            responder = current.next
        }
        return true
    }

    /// 正文专属交互优先：触摸落在正文插图内时本 tap 不开始，
    /// 交给 PageTextView 打开图片预览（竞争 tap 是先到先得，
    /// 只能在 shouldBegin 阶段确立优先级）。
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer is UITapGestureRecognizer else { return true }
        guard let controller = pageController,
              let host = controller.viewControllers?.first as? CurlPageHost,
              let textView = host.bodyTextView() else { return true }
        let local = textView.convert(gestureRecognizer.location(in: controller.view), from: controller.view)
        return PageImageHitTest.hit(at: local, in: textView) == nil
    }
}

/// 单页宿主：把 SwiftUI 的 PageUnitView 装进 UIPageViewController 需要的 UIViewController。
///
/// 背景不透明：pageCurl 会对 child 做投影，透明背景会让系统阴影打在空矩形上
/// 形成异常黑边；页面内容自带 ThemeBackgroundView，同色叠加无视觉差异。
///
/// 点按不在本视图挂手势——统一由 Coordinator 挂在 UIPageViewController.view 上，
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
                                onChromeTap: { [weak self] in
                                    // 页眉页脚的 SwiftUI tap：不再交给空闭包，
                                    // 转成"中间区域"动作（唤出/隐藏工具栏）。
                                    guard let self else { return }
                                    self.onTapAction(CGPoint(x: self.view.bounds.midX,
                                                             y: self.view.bounds.midY))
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
