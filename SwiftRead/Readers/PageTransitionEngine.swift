import SwiftUI

enum PageTurnDirection {
    case forward
    case backward
}

/// 翻页动画引擎：所有过渡效果集中在此，便于扩展新的动画。
struct PageTransitionEngine: View {
    let type: PageTransitionType
    let progress: Double
    let direction: PageTurnDirection
    let size: CGSize
    let current: AnyView
    let incoming: AnyView

    private var p: CGFloat { CGFloat(min(max(progress, 0), 1)) }
    private var width: CGFloat { max(size.width, 1) }

    var body: some View {
        ZStack {
            switch type {
            case .none:
                current
            case .fade:
                ZStack {
                    incoming.opacity(p)
                    current.opacity(1 - p)
                }
            case .slide:
                ZStack {
                    incoming.offset(x: slideIncomingOffset)
                        .shadow(color: .black.opacity(0.12 * p), radius: 6, x: direction == .forward ? -2 : 2)
                    current.offset(x: slideCurrentOffset)
                }
            case .cover:
                cover
            case .curl:
                curl
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    private var slideIncomingOffset: CGFloat {
        direction == .forward ? width * (1 - p) : -width * (1 - p)
    }

    private var slideCurrentOffset: CGFloat {
        direction == .forward ? -width * p : width * p
    }

    private var cover: some View {
        ZStack {
            if direction == .forward {
                current
                incoming
                    .offset(x: width * (1 - p))
                    .shadow(color: .black.opacity(0.25 * p), radius: 10, x: -6)
            } else {
                incoming
                current
                    .offset(x: width * p)
                    .shadow(color: .black.opacity(0.2 * p), radius: 8, x: 6)
            }
        }
    }

    private var curl: some View {
        let angle = direction == .forward ? -95 * Double(p) : -95 * Double(1 - p)
        let turner = direction == .forward ? current : incoming
        let under = direction == .forward ? incoming : current
        let fold = direction == .forward ? p : (1 - p)

        return ZStack {
            under
            turner
                .rotation3DEffect(.degrees(angle),
                                  axis: (x: 0, y: 1, z: 0),
                                  anchor: .leading,
                                  perspective: 0.34)
                .overlay(
                    LinearGradient(colors: [.black.opacity(0.38 * Double(fold)),
                                            .black.opacity(0.06),
                                            .white.opacity(0.05 * Double(fold))],
                                   startPoint: .leading,
                                   endPoint: .trailing)
                        .allowsHitTesting(false)
                )
                .shadow(color: .black.opacity(0.3 * Double(fold)), radius: 12, x: 6)
        }
    }
}
