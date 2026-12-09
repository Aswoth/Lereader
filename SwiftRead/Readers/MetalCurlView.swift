import Metal
import MetalKit
import UIKit

/// 圆柱卷曲的覆盖层：平时隐藏，只在翻页时盖在活页面上面。
///
/// 平时活页面（CurlPageHost）直接显示，选文、点按、插图预览都在它上面；
/// 翻页开始时把前后页的贴图交给它，用 Metal 画圆柱卷曲，盖住下面的活页，
/// 落定后隐藏，露出已经换好的新活页。动画期间它盖住全屏，
/// 选文与点按不会误触到底下的活页面。
/// MTKView 只在手势 / 动画变化时才画一帧（isPaused + 按需 draw），不常驻刷新。
final class MetalCurlView: UIView, MTKViewDelegate {
    enum TurnDirection {
        case forward
        case backward
    }

    private let renderer: MetalPageCurlRenderer?
    private let mtkView = MTKView()
    /// 画布底色：下一页贴图是整页不透明的，正常画不到它；主题色兜底。
    var clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

    private var frontTexture: MTLTexture?
    private var underTexture: MTLTexture?
    private var direction: TurnDirection = .forward
    private var cylinderPosition = CGPoint.zero
    private var cylinderDirection = CGVector(dx: 0, dy: 1)

    private var displayLink: CADisplayLink?
    private var linkProxy: DisplayLinkProxy?
    private var animation: (from: CGPoint, to: CGPoint, start: CFTimeInterval,
                            duration: TimeInterval, completion: () -> Void)?

    var isAvailable: Bool { renderer != nil }

    /// 当前圆柱半径（只读，供容器算拖动映射与完成位置）。
    var radius: CGFloat { MetalPageCurlRenderer.curlRadius(forWidth: bounds.width) }

    init(renderer: MetalPageCurlRenderer?) {
        self.renderer = renderer
        super.init(frame: .zero)
        isHidden = true
        mtkView.device = renderer?.device
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.depthStencilPixelFormat = .depth32Float
        mtkView.isPaused = true
        mtkView.enableSetNeedsDisplay = false
        mtkView.framebufferOnly = true
        mtkView.isOpaque = true
        mtkView.delegate = self
        addSubview(mtkView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        stopAnimation()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        mtkView.frame = bounds
    }

    // MARK: - 翻页接口

    /// 开始一次翻页：前页贴图是正在翻走的那页，下页贴图是露出来的那页。
    /// 起始圆柱位置由调用方给（点按从平坦开始，拖动从手指位置开始）。
    func beginTurn(front: MTLTexture, under: MTLTexture, direction: TurnDirection,
                   startPosition: CGPoint, startDirection: CGVector) {
        guard renderer != nil else { return }
        stopAnimation()
        frontTexture = front
        underTexture = under
        self.direction = direction
        cylinderPosition = startPosition
        cylinderDirection = startDirection
        isHidden = false
        redraw()
    }

    /// 拖动中更新圆柱：位置与方向都由手指来，立即重画一帧。
    func updateCylinder(position: CGPoint, direction: CGVector) {
        cylinderPosition = position
        cylinderDirection = direction
        redraw()
    }

    /// 播到翻完：圆柱 x 从当前扫到完全翻过去的位置（前进 -πR，后退 W+πR）。
    /// 点按翻页默认 0.38 秒；拖动完成时调用方按剩余进度给更短的时长。
    func animateToEnd(duration: TimeInterval = 0.38, completion: @escaping () -> Void) {
        let r = radius
        let targetX: CGFloat = direction == .forward ? -CGFloat.pi * r : bounds.width + CGFloat.pi * r
        animateCylinderX(to: targetX, duration: duration, completion: completion)
    }

    /// 播回起点：圆柱 x 回到平坦位置（前进 W，后退 0），取消回弹默认 0.25 秒。
    func animateToStart(duration: TimeInterval = 0.25, completion: @escaping () -> Void) {
        let startX: CGFloat = direction == .forward ? bounds.width : 0
        animateCylinderX(to: startX, duration: duration, completion: completion)
    }

    /// 隐藏覆盖层并释放贴图与动画。落定后调用，露出下面的活页面。
    func hide() {
        stopAnimation()
        isHidden = true
        frontTexture = nil
        underTexture = nil
    }

    // MARK: - MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        // 网格按尺寸缓存，尺寸变了渲染器下次绘制时重建，这里不用做事。
    }

    func draw(in view: MTKView) {
        guard let renderer, let front = frontTexture, let under = underTexture else { return }
        let cylinder = MetalPageCurlRenderer.Cylinder(position: cylinderPosition,
                                                      direction: cylinderDirection,
                                                      radius: radius)
        renderer.render(front: front, under: under, cylinder: cylinder,
                        size: bounds.size, clearColor: clearColor, into: view)
    }

    // MARK: - 动画

    private func animateCylinderX(to targetX: CGFloat, duration: TimeInterval,
                                  completion: @escaping () -> Void) {
        stopAnimation()
        let from = cylinderPosition
        let to = CGPoint(x: targetX, y: from.y)
        guard duration > 0, abs(from.x - to.x) > 0.5 else {
            cylinderPosition = to
            redraw()
            completion()
            return
        }
        animation = (from: from, to: to, start: CACurrentMediaTime(),
                     duration: duration, completion: completion)
        let proxy = DisplayLinkProxy(owner: self)
        linkProxy = proxy
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    fileprivate func animationTick(_ link: CADisplayLink) {
        guard let anim = animation else {
            stopAnimation()
            return
        }
        let elapsed = CACurrentMediaTime() - anim.start
        let t = min(max(elapsed / anim.duration, 0), 1)
        let eased = 1 - pow(1 - t, 3) // easeOutCubic：起步快、落定前缓下来
        cylinderPosition = CGPoint(x: anim.from.x + (anim.to.x - anim.from.x) * CGFloat(eased),
                                   y: anim.from.y + (anim.to.y - anim.from.y) * CGFloat(eased))
        redraw()
        if t >= 1 {
            let completion = anim.completion
            stopAnimation()
            completion()
        }
    }

    private func stopAnimation() {
        displayLink?.invalidate()
        displayLink = nil
        linkProxy = nil
        animation = nil
    }

    private func redraw() {
        guard !isHidden, bounds.width > 0, bounds.height > 0 else { return }
        mtkView.draw()
    }
}

/// CADisplayLink 的弱引用中转：CADisplayLink 强持有 target，视图强持有
/// CADisplayLink，直接用视图当 target 会循环引用泄漏。
/// 继承 NSObject，保证 selector 一定能被 Objective-C 运行时调用。
private final class DisplayLinkProxy: NSObject {
    weak var owner: MetalCurlView?

    init(owner: MetalCurlView) {
        self.owner = owner
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.animationTick(link)
    }
}
