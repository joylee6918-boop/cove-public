// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import SwiftUI

extension TouchPlaceMap {
    var isBack: Bool { self == .back || self == .upperBack || self == .lowerBack }
    var side: Self { self == .screen ? .screen : (isBack ? .back : .front) }
    var zoom: Int {
        switch self { case .body, .upperBack: 1; case .lower, .lowerBack: 2; default: 0 }
    }
    func atZoom(_ level: Int) -> Self {
        if self == .screen { return .screen }
        return (isBack ? [Self.back, .upperBack, .lowerBack] : [.front, .body, .lower])[level]
    }
}

@MainActor final class TouchGuideCursor: ObservableObject {
    @Published var point: CGPoint?
    private var fingers: [AnyHashable: CGPoint] = [:]
    func update(_ key: AnyHashable, _ p: CGPoint) { fingers[key] = p; point = p }
    func end(_ key: AnyHashable) { fingers[key] = nil; point = fingers.values.first }
    func clear() { fingers.removeAll(); point = nil }
}

struct TouchFingerLegend: View {
    @ObservedObject var cursor: TouchGuideCursor
    let map: TouchPlaceMap
    var body: some View {
        GeometryReader { geo in
            if let p = cursor.point, geo.size.width > 0, geo.size.height > 0 {
                let label = TouchSummary.place(p, TouchForm(rect: CGRect(origin: .zero, size: geo.size), map: map))
                Circle().fill(RadialGradient(colors: [.orange.opacity(0.48), .orange.opacity(0)], center: .center, startRadius: 3, endRadius: 42))
                    .frame(width: 84, height: 84).position(p)
                Text(label).font(.callout.weight(.medium)).fixedSize()
                    .padding(.horizontal, 10).padding(.vertical, 5).background(.regularMaterial, in: Capsule())
                    .position(x: min(max(62, p.x), max(62, geo.size.width-62)), y: p.y < 54 ? p.y+40 : p.y-38)
            }
        }
        .allowsHitTesting(false)
    }
}

struct TouchReceipt: View {
    @ObservedObject var space: TouchSpace
    @ObservedObject var store: TouchStore
    var body: some View {
        VStack(spacing: 5) {
            Text(space.live ? "实时开启 · 触摸会自动发送" : store.hasPending ? "待发送 · \(store.pendingCount) 笔" : "手动模式 · 摸完先预览，不会直接发送")
                .font(.caption.weight(.medium))
            if !space.live && store.hasPending {
                ScrollView { Text(store.preview).font(.subheadline).accessibilityIdentifier("touch.preview") }
                    .frame(height: 38)
                HStack(spacing: 28) {
                    Button("清除重摸") { space.discard() }
                    Button("带回聊天") { space.close() }.fontWeight(.semibold)
                }.buttonStyle(.bordered)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}
