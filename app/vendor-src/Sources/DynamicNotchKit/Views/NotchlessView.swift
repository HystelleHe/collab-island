//
//  NotchlessView.swift
//  DynamicNotchKit
//
//  Created by Kai Azim on 2024-04-06.
//

import SwiftUI

struct NotchlessView<Expanded, CompactLeading, CompactTrailing>: View where Expanded: View, CompactLeading: View, CompactTrailing: View {
    @ObservedObject private var dynamicNotch: DynamicNotch<Expanded, CompactLeading, CompactTrailing>
    @State private var windowHeight: CGFloat = 0

    init(dynamicNotch: DynamicNotch<Expanded, CompactLeading, CompactTrailing>) {
        self.dynamicNotch = dynamicNotch
    }

    var body: some View {
        FloatingCard(content: dynamicNotch.expandedContent, cornerRadius: dynamicNotch.floatingCornerRadius)
            .background(NotchHoverArea(checksOnLayout: true, onHover: dynamicNotch.updateHoverState))
            .padding(20)
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { newHeight in
                // This makes sure that the floating window FULLY slides off before disappearing
                windowHeight = newHeight
            }
            .offset(y: dynamicNotch.state == .expanded ? dynamicNotch.notchSize.height : -windowHeight)
    }
}

/// 无刘海卡片的外观，可用于按内容定尺寸的独立面板。
public struct FloatingCard<Content: View>: View {
    let content: Content
    let cornerRadius: CGFloat
    let squareTop: Bool    // 贴着屏幕顶边时使用直角，顶边与屏幕边缘连成一体。

    public init(content: Content, cornerRadius: CGFloat = 20, squareTop: Bool = false) {
        self.content = content
        self.cornerRadius = cornerRadius
        self.squareTop = squareTop
    }

    public var body: some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: squareTop ? 0 : cornerRadius, bottomLeadingRadius: cornerRadius,
                                           bottomTrailingRadius: cornerRadius, topTrailingRadius: squareTop ? 0 : cornerRadius, style: .continuous)
        content
            .padding(15)
            .fixedSize()
            .foregroundStyle(.white)
            .environment(\.colorScheme, .dark)
            .background(.black, in: shape)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(.white.opacity(0.14), lineWidth: 1)
                    .mask { Rectangle().padding(.top, squareTop ? 1 : 0) }
                    .allowsHitTesting(false)
            }
    }
}

private extension DynamicNotch {
    var floatingCornerRadius: CGFloat {
        if case let .floating(radius) = style { return radius }
        return 20
    }
}

#if DEBUG
extension DynamicNotch {
    // 预览复用实际悬浮卡片的布局和配色，无需真实外接屏或鼠标追踪。
    public var floatingPreview: some View {
        FloatingCard(content: expandedContent, cornerRadius: floatingCornerRadius)
            .environment(\.notchStyle, .floating(cornerRadius: floatingCornerRadius))
    }
}
#endif
