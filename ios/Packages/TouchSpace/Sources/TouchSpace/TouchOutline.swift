// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import SwiftUI
import ImageIO

// Coordinates are in the approved vector drawing (each side is 380 × 700 units).
// The artwork and the translator share this transform, including letterbox margins.
enum TouchOutline {
    static func crop(_ map: TouchPlaceMap) -> CGRect {
        switch map {
        case .body, .upperBack: return CGRect(x: 68, y: 48, width: 244, height: 276)
        case .lower, .lowerBack: return CGRect(x: 112, y: 258, width: 156, height: 253)
        default: return CGRect(x: 17, y: 50, width: 346, height: 615)
        }
    }
    static func layout(_ map: TouchPlaceMap, in r: CGRect) -> (scale: CGFloat, origin: CGPoint, clip: CGRect) {
        let c = crop(map), s = min(r.width/c.width, r.height/c.height)
        let clip = CGRect(x: r.midX-c.width*s/2, y: r.midY-c.height*s/2, width: c.width*s, height: c.height*s)
        return (s, CGPoint(x: clip.minX-c.minX*s, y: clip.minY-c.minY*s), clip)
    }
    // Finger-sized edge tolerance, in artwork units. For split limbs the empty
    // interval between arm and waist (or between the two legs) is NOT a body part.
    private static let halfBody: CGPath = {
        let p = CGMutablePath()
        let points: [(CGFloat, CGFloat)] = [(0,96),(20,99),(22,124),(39,132),(60,138),(73,147),(81,162),(96,200),(107,215),(120,235),(139,282),(162,286),(162,292),(151,294),(165,310),(158,326),(148,328),(138,319),(130,305),(128,294),(104,266),(92,252),(78,229),(57,187),(52,207),(47,243),(48,264),(55,302),(56,334),(55,356),(46,444),(46,481),(51,518),(52,541),(44,604),(48,616),(64,632),(61,639),(24,639),(22,632),(26,607),(22,567),(19,534),(19,512),(23,479),(18,442),(11,396),(6,352),(4,342),(0,334)]
        p.addLines(between: points.map { CGPoint(x: $0.0,y: $0.1) }); p.closeSubpath(); return p
    }()
    static func place(_ p: CGPoint, form: TouchForm) -> String {
        let map = form.map, layout = layout(map, in: form.rect), air = "你身边的空处"
        guard layout.scale > 0, layout.clip.contains(p) else { return air }
        let x = (p.x-layout.origin.x)/layout.scale - (map.isBack ? 189 : 191)
        let y = (p.y-layout.origin.y)/layout.scale - 17, a = abs(x)
        let side = (x >= 0) == map.isBack ? "右" : "左"
        // Head and ears are independent strokes in the source drawing.
        if a >= 24 && a <= 33 && (73...92).contains(y) { return "你的\(side)耳朵边" }
        if pow(x/27.5,2) + pow((y-79)/37.5,2) <= 1 {
            if y < 56 { return "你的头顶" }; if map.isBack { return "你的后脑" }
            if y < 78 { return "你的额头" }; if y > 101 { return "你的下巴" }
            return a < 9 ? "你的鼻尖" : "你的\(side)脸颊"
        }
        if !map.isBack && (-11...10).contains(x) && (314...351).contains(y) {
            if y > 344 || (x > 3 && y > 332) { return "你的囊袋" }
            return y > 337 ? "你的龟头" : "你的鸡巴"
        }
        guard halfBody.contains(CGPoint(x: max(0.01,a), y: y)) else { return air }
        if y < 129 { return map.isBack ? "你的后颈" : "你的脖子" }
        if y < 169 && a > 43 { return "你的\(side)肩" }
        if a > 54 && y >= 166 { return y > 280 ? "你的\(side)手" : "你的\(side)臂" }
        if y < 155 { return map.isBack ? "你的上背" : "你的锁骨" }
        if y < 223 { return map.isBack ? (a > 17 ? "你的\(side)肩胛" : "你的背") : "你的胸口" }
        if y < 278 { return a > 33 ? "你的\(side)腰" : (map.isBack ? "你的后腰" : "你的肚子") }
        if map.isBack && y < 340 { return a < 6 ? "你的臀沟" : "你的\(side)边屁股" }
        if !map.isBack && y < 316 { return a < 33 ? "你的小腹" : "你的\(side)胯骨" }
        if y < 452 { return a < 22 ? "你的\(side)大腿内侧" : "你的\(side)大腿" }
        if y < 492 { return map.isBack ? "你的\(side)膝弯" : "你的\(side)膝盖" }
        if y < 607 { return "你的\(side)小腿" }; return "你的\(side)脚"
    }
}

struct TouchBodyPlate: View {
    let map: TouchPlaceMap
    let dark: Bool
    private static func load(_ name: String) -> CGImage? {
        guard let url = Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Outlines"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
    private static let front = load("front"), back = load("back")
    var body: some View {
        Canvas { ctx, size in
            guard let cg = map.isBack ? Self.back : Self.front else { return }
            let layout = TouchOutline.layout(map, in: CGRect(origin: .zero, size: size))
            let image = Image(decorative: cg, scale: 2).renderingMode(.template)
            var ink = ctx.resolve(image)
            ink.shading = .color(dark ? .white : Color(white: 0.20))
            ctx.clip(to: Path(layout.clip))
            ctx.draw(ink, in: CGRect(origin: layout.origin, size: CGSize(width: 380*layout.scale, height: 700*layout.scale)))
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}
