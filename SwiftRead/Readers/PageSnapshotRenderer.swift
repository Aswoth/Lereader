import SwiftUI
import UIKit

/// 把一页排版好的内容离线渲染成图片，供系统卷曲直接卷贴图。
///
/// 爱阅记丝滑的原因就是这个：翻页动画全程只动预先截好的页面贴图，不碰活的
/// UITextView、不重新排版。系统卷曲（UIPageViewController.pageCurl）卷贴图
/// 时由 GPU 一次成型，手指拖动不再掉帧。
///
/// 贴图只负责动画：翻页落定后 `PageCurlContainerView` 会把可见页换回活的
/// `CurlPageHost`，选文、点按、插图预览都在活页面上，贴图页不参与交互。
/// 渲染与 `CurlPageHost.install()` 用同一个 `PageUnitView`，贴图与活页
/// 像素一致，落定换页时看不出跳变。
enum PageSnapshotRenderer {
    /// 在主线程把一页渲染成图。尺寸必须与阅读容器一致，否则卷曲时贴图与活页错位。
    /// 必须标 @MainActor：读的是 ReaderViewModel 的 @MainActor 隔离属性，
    /// 调用方（数据源、代理、预渲染）本来就都在主线程。
    @MainActor
    static func render(snapshot: PageSnapshot,
                       vm: ReaderViewModel,
                       size: CGSize,
                       contentInsets: EdgeInsets) -> UIImage {
        let unit = PageUnitView(snapshot: snapshot,
                                settings: vm.settings,
                                theme: vm.theme,
                                bookTitle: vm.book.title,
                                author: vm.book.author,
                                pageSize: vm.pageSize,
                                containerSize: size,
                                contentInsets: contentInsets,
                                headerHeight: vm.headerHeight,
                                footerHeight: vm.footerHeight,
                                onTap: { _, _ in },
                                onNote: { _ in },
                                onPurify: { _ in },
                                onMenuRequest: { _, _, _ in },
                                onMenuDismiss: { },
                                onSelectionChanged: { _ in },
                                onChromeTap: { },
                                onImageTap: nil)
        let hosting = UIHostingController(rootView: AnyView(unit))
        hosting.view.backgroundColor = UIColor(vm.theme.background)
        hosting.view.frame = CGRect(origin: .zero, size: size)
        hosting.view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = UIScreen.main.scale
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { _ in
            hosting.view.drawHierarchy(in: hosting.view.bounds, afterScreenUpdates: true)
        }
    }
}
