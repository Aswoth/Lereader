import SwiftUI

struct ReaderPagedView: View {
    @ObservedObject var vm: ReaderViewModel
    let availableSize: CGSize
    /// 安全区高度：页面背景与翻页动画覆盖整屏，正文仍按安全区内的区域排版。
    let contentInsets: EdgeInsets
    let onNoteRequest: (NSRange, String) -> Void
    let onPurifyRequest: (String) -> Void
    let onSelectionMenuRequest: (String, NSRange, CGRect?, Bool) -> Void
    let onSelectionMenuDismiss: () -> Void

    @State private var progress: Double = 0
    @State private var direction: PageTurnDirection = .forward
    @State private var isTurning = false
    @State private var dragActive = false
    @State private var incomingSnapshot: PageSnapshot?
    @State private var selectingText = false

    private let turnDuration: Double = 0.34

    var body: some View {
        ZStack {
            if let snapshot = vm.currentSnapshot {
                PageTransitionEngine(type: vm.settings.transitionType,
                                     progress: progress,
                                     direction: direction,
                                     size: availableSize,
                                     current: AnyView(pageUnit(snapshot)),
                                     incoming: AnyView(incomingView))
            } else if vm.isLoading {
                ProgressView()
                    .tint(vm.theme.secondaryColor)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "text.book.closed")
                        .font(.system(size: 30, weight: .light))
                    Text("这一章暂时没有可显示的内容")
                        .font(.system(size: 14))
                }
                .foregroundStyle(vm.theme.secondaryColor)
            }
        }
        .frame(width: availableSize.width, height: availableSize.height)
        .contentShape(Rectangle())
        .gesture(dragGesture, including: selectingText ? .none : .all)
        .onChange(of: vm.currentChapter) { _, _ in selectingText = false }
        .onChange(of: vm.currentPage) { _, _ in selectingText = false }
    }

    private var incomingView: some View {
        Group {
            if let incomingSnapshot { pageUnit(incomingSnapshot) }
            else { vm.theme.hasBackgroundImage ? Color.clear : vm.theme.background }
        }
    }

    private func pageUnit(_ snapshot: PageSnapshot) -> some View {
        PageUnitView(snapshot: snapshot,
                     settings: vm.settings,
                     theme: vm.theme,
                     bookTitle: vm.book.title,
                     author: vm.book.author,
                     pageSize: vm.pageSize,
                     containerSize: availableSize,
                     contentInsets: contentInsets,
                     headerHeight: vm.headerHeight,
                     footerHeight: vm.footerHeight,
                     onTap: handleTap,
                     onNote: { range in
                         let text = (snapshot.attributed.string as NSString).substring(with: range)
                         onNoteRequest(range, text)
                     },
                     onPurify: { text in
                         onPurifyRequest(text)
                     },
                     onMenuRequest: { text, range, anchor in
                         onSelectionMenuRequest(text, range, anchor, true)
                     },
                     onMenuDismiss: onSelectionMenuDismiss,
                     onSelectionChanged: { active in
                         if active != selectingText { selectingText = active }
                         if !active { onSelectionMenuDismiss() }
                     },
                     onChromeTap: toggleChrome)
            .id("\(snapshot.chapterIndex)-\(snapshot.pageIndex)")
    }

    // MARK: - 手势

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 16)
            .onChanged { value in
                guard !isTurning,
                      !selectingText,
                      vm.settings.transitionType != .none else { return }
                let dx = value.translation.width
                let dy = value.translation.height
                guard abs(dx) > 6 else { return }
                // 优先判定为横向翻页，避免拖动选择手柄时误触发翻页。
                guard abs(dx) > abs(dy) * 1.2 else { return }
                let dir: PageTurnDirection = dx < 0 ? .forward : .backward

                if !dragActive {
                    guard beginTurn(dir) else { return }
                    dragActive = true
                }
                guard dir == direction else { return }
                progress = min(1, abs(dx) / max(availableSize.width, 1))
            }
            .onEnded { value in
                guard dragActive, !isTurning else { return }
                let predicted = value.predictedEndTranslation.width
                let shouldComplete = progress > 0.26 || abs(predicted) > availableSize.width * 0.42
                if shouldComplete {
                    finishTurn()
                } else {
                    cancelTurn()
                }
            }
    }

    @discardableResult
    private func beginTurn(_ dir: PageTurnDirection) -> Bool {
        guard !isTurning else { return false }
        direction = dir
        incomingSnapshot = dir == .forward ? vm.nextSnapshot : vm.previousSnapshot
        guard vm.settings.transitionType != .none, incomingSnapshot != nil else {
            Task { await vm.turnPage(forward: dir == .forward) }
            return false
        }
        return true
    }

    private func finishTurn() {
        guard !isTurning else { return }
        isTurning = true
        withAnimation(.easeOut(duration: turnDuration)) { progress = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + turnDuration + 0.02) {
            let dir = direction
            Task {
                await vm.turnPage(forward: dir == .forward)
                progress = 0
                incomingSnapshot = nil
                isTurning = false
                dragActive = false
            }
        }
    }

    private func cancelTurn() {
        withAnimation(.easeOut(duration: 0.22)) { progress = 0 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
            incomingSnapshot = nil
            dragActive = false
        }
    }

    private func animateTurn(_ dir: PageTurnDirection) {
        guard !isTurning, !dragActive else { return }
        direction = dir
        incomingSnapshot = dir == .forward ? vm.nextSnapshot : vm.previousSnapshot
        if vm.settings.transitionType == .none || incomingSnapshot == nil {
            Task {
                await vm.turnPage(forward: dir == .forward)
                vm.showChrome = false
            }
            return
        }
        isTurning = true
        withAnimation(.easeInOut(duration: turnDuration)) { progress = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + turnDuration + 0.02) {
            Task {
                await vm.turnPage(forward: dir == .forward)
                progress = 0
                incomingSnapshot = nil
                isTurning = false
            }
        }
    }

    private func handleTap(_ point: CGPoint, size: CGSize) {
        guard !selectingText else { return }
        if vm.showChrome {
            toggleChrome()
            return
        }
        let ratio = point.x / max(size.width, 1)
        if vm.settings.oneHandMode {
            // 单手模式：左右区域都翻到下一页，仅中间区域显隐菜单。
            if ratio < 0.30 || ratio > 0.70 {
                animateTurn(.forward)
            } else {
                toggleChrome()
            }
            return
        }
        if ratio < 0.28 {
            animateTurn(.backward)
        } else if ratio > 0.72 {
            animateTurn(.forward)
        } else {
            toggleChrome()
        }
    }

    private func toggleChrome() {
        withAnimation(.easeInOut(duration: 0.2)) {
            vm.showChrome.toggle()
        }
    }
}
