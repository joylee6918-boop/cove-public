import SwiftUI

/// Paper, two printing inks, and the scallop printed on an unused Cove sheet.
/// The artwork is drawn at display size; no bitmap, timer, or blur pass.
struct CoveAtelierInks {
    let dark: Bool
    init(_ scheme: ColorScheme) { dark = scheme == .dark }
    private func rgb(_ r: Int, _ g: Int, _ b: Int) -> Color { Color(red: Double(r)/255, green: Double(g)/255, blue: Double(b)/255) }
    var desk: Color { dark ? rgb(35,34,34) : rgb(246,242,232) }
    var paper: Color { dark ? rgb(48,45,43) : rgb(255,252,243) }
    var ink: Color { dark ? rgb(246,237,217) : rgb(44,58,53) }
    var quiet: Color { dark ? rgb(193,183,167) : rgb(91,101,90) }
    var blue: Color { dark ? rgb(146,182,201) : rgb(46,88,112) }
    var coral: Color { dark ? rgb(210,144,126) : rgb(196,112,88) }
    var rule: Color { ink.opacity(dark ? 0.22 : 0.18) }
}

struct CoveAtelierType: View {
    let text: String
    var body: some View {
        Text(text).font(.system(.caption2, design: .monospaced).weight(.medium)).tracking(1.4)
    }
}

struct CovePrintPlate: View {
    let inks: CoveAtelierInks
    let shell: Bool
    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height, inset: CGFloat = 12
            guard w > 50, h > 45 else { return }
            for (x, dx) in [(inset, CGFloat(1)), (w-inset, CGFloat(-1))] {
                for (y, dy) in [(inset, CGFloat(1)), (h-inset, CGFloat(-1))] {
                    var mark = Path(); mark.move(to: .init(x:x+dx*7,y:y)); mark.addLine(to:.init(x:x,y:y)); mark.addLine(to:.init(x:x,y:y+dy*7))
                    ctx.stroke(mark, with:.color(inks.quiet.opacity(0.55)), lineWidth:0.8)
                }
            }
            guard shell else { return }
            let s = min(w*0.46, h*0.91)
            // Two lightly misregistered impressions, like a shell on a specimen card.
            var c = ctx
            c.translateBy(x: w - s*0.56 - 15, y: h*0.53)
            c.rotate(by: .degrees(9)); c.scaleBy(x: s/100, y:s/100)
            let hinge = CGPoint(x:0,y:33)
            func rim(_ t: CGFloat, scale: CGFloat = 1) -> CGPoint {
                let a = (-71 + 142*t)*CGFloat.pi/180
                let radius = (58 + 4*sin(.pi*t) + 2.8*abs(sin(.pi*t*11))) * scale
                return .init(x:hinge.x + radius*sin(a)*0.83, y:hinge.y - radius*cos(a))
            }
            var silhouette = Path(); silhouette.move(to: .init(x:-9,y:33))
            silhouette.addQuadCurve(to:rim(0), control:.init(x:-31,y:23))
            for i in 1...132 { silhouette.addLine(to:rim(CGFloat(i)/132)) }
            silhouette.addQuadCurve(to:.init(x:9,y:33), control:.init(x:27,y:24)); silhouette.closeSubpath()
            var shadow=c; shadow.translateBy(x:2.2,y:1.8); shadow.fill(silhouette,with:.color(inks.coral.opacity(0.25)))
            c.fill(silhouette,with:.color(inks.coral.opacity(inks.dark ? 0.3 : 0.17)))
            c.stroke(silhouette,with:.color(inks.blue.opacity(0.86)),lineWidth:0.85)
            for i in 0...33 {
                let t=CGFloat(i)/33, edge=rim(t); var rib=Path()
                rib.move(to:.init(x:(t-0.5)*10,y:30)); rib.addQuadCurve(to:edge, control:.init(x:edge.x*0.57,y:edge.y*0.4+20))
                c.stroke(rib,with:.color(inks.blue.opacity(i.isMultiple(of:3) ? 0.86 : 0.33)),lineWidth:i.isMultiple(of:3) ? 0.85 : 0.45)
            }
            for k in 1...8 {
                var band=Path(); let d=0.25+CGFloat(k)*0.085
                for i in 0...88 { let p=rim(CGFloat(i)/88,scale:d); if i==0 { band.move(to:p) } else { band.addLine(to:p) } }
                c.stroke(band,with:.color(inks.blue.opacity(0.22)),lineWidth:0.4)
            }
        }.accessibilityHidden(true).allowsHitTesting(false)
    }
}
