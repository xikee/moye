import AppKit

func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
            green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

// 使用与插画坐标一致的从上到下的坐标系；每个尺寸独立栅格化。
final class Drawing {
    let context: CGContext
    let outline = color(0x392723)

    init(_ context: CGContext) {
        self.context = context
        context.setLineCap(.round)
        context.setLineJoin(.round)
    }

    func shape(_ build: (CGMutablePath) -> Void) -> CGPath {
        let path = CGMutablePath()
        build(path)
        path.closeSubpath()
        return path
    }

    func fill(_ path: CGPath, _ fill: CGColor, border: CGFloat = 0) {
        context.addPath(path)
        context.setFillColor(fill)
        if border > 0 {
            context.setStrokeColor(outline)
            context.setLineWidth(border)
        }
        context.drawPath(using: border > 0 ? .fillStroke : .fill)
    }

    func shade(_ path: CGPath, top: UInt32, bottom: UInt32, from y1: CGFloat, to y2: CGFloat) {
        context.saveGState()
        context.addPath(path)
        context.clip()
        let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                  colors: [color(top), color(bottom)] as CFArray, locations: [0, 1])!
        context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: y1), end: CGPoint(x: 0, y: y2),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        context.restoreGState()
    }

    func stroke(_ path: CGPath, _ ink: CGColor, width: CGFloat) {
        context.addPath(path)
        context.setStrokeColor(ink)
        context.setLineWidth(width)
        context.strokePath()
    }

    func line(_ ink: CGColor, width: CGFloat, _ build: (CGMutablePath) -> Void) {
        let path = CGMutablePath()
        build(path)
        stroke(path, ink, width: width)
    }

    func oval(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGPath {
        CGPath(ellipseIn: CGRect(x: x, y: y, width: w, height: h), transform: nil)
    }

    func rounded(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ radius: CGFloat) -> CGPath {
        CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    func sparkle(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ ink: CGColor) {
        let pinch = radius * 0.18
        fill(shape { p in
            p.m(x, y - radius); p.q(x + pinch, y - pinch, x + radius, y)
            p.q(x + pinch, y + pinch, x, y + radius)
            p.q(x - pinch, y + pinch, x - radius, y)
            p.q(x - pinch, y - pinch, x, y - radius)
        }, ink)
    }
}

private extension CGMutablePath {
    func m(_ x: CGFloat, _ y: CGFloat) { move(to: CGPoint(x: x, y: y)) }
    func l(_ x: CGFloat, _ y: CGFloat) { addLine(to: CGPoint(x: x, y: y)) }
    func q(_ cx: CGFloat, _ cy: CGFloat, _ x: CGFloat, _ y: CGFloat) {
        addQuadCurve(to: CGPoint(x: x, y: y), control: CGPoint(x: cx, y: cy))
    }
    func c(_ a: CGFloat, _ b: CGFloat, _ d: CGFloat, _ e: CGFloat, _ x: CGFloat, _ y: CGFloat) {
        addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: a, y: b), control2: CGPoint(x: d, y: e))
    }
}

func drawIcon(in context: CGContext) {
    let d = Drawing(context)
    let cream = color(0xffead5)
    let blush = color(0xee997d)
    let tile = d.rounded(64, 64, 896, 896, 198)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: color(0x392723, alpha: 0.26))
    d.fill(tile, color(0xedac8a))
    context.restoreGState()
    d.shade(tile, top: 0xfff4df, bottom: 0xe9a580, from: 64, to: 960)
    d.stroke(d.rounded(76, 76, 872, 872, 188), color(0xfff8ef, alpha: 0.66), width: 5)
    d.fill(d.oval(200, 164, 624, 624), color(0xfff5e6, alpha: 0.56))
    d.fill(d.oval(273, 822, 478, 54), color(0x8c4935, alpha: 0.16))
    d.sparkle(792, 250, 39, color(0xb85643))
    d.sparkle(835, 321, 21, color(0xfff6e2))
    d.sparkle(217, 629, 28, color(0xfff6e2))
    d.fill(d.oval(814, 692, 15, 15), color(0xbc5c46))

    // 墨灵的身形和宽袖放在头发、手与笔记本后面。
    d.fill(d.shape { p in
        p.m(401, 658); p.c(348, 667, 305, 708, 307, 764)
        p.c(309, 818, 385, 848, 512, 848)
        p.c(639, 848, 715, 818, 717, 764)
        p.c(719, 708, 676, 667, 623, 658)
    }, cream, border: 18)
    d.fill(d.shape { p in
        p.m(400, 638); p.c(432, 614, 602, 613, 624, 638)
        p.l(641, 737); p.q(513, 781, 383, 737)
    }, color(0xd77f60), border: 14)

    // 头顶的墨滴形发梢和左右外翻发尾构成主要剪影。
    let silhouette = d.shape { p in
        p.m(233, 515); p.c(220, 429, 245, 330, 321, 273)
        p.c(377, 231, 458, 221, 496, 232)
        p.c(532, 216, 548, 189, 552, 156)
        p.c(606, 168, 628, 211, 607, 241)
        p.c(711, 261, 792, 348, 791, 463)
        p.c(789, 526, 798, 573, 828, 615)
        p.q(798, 638, 757, 631); p.q(776, 657, 755, 680)
        p.c(704, 728, 644, 699, 590, 712)
        p.c(503, 734, 369, 709, 295, 694)
        p.q(249, 678, 258, 645); p.q(218, 655, 195, 626)
        p.c(225, 596, 240, 550, 233, 515)
    }
    d.shade(silhouette, top: 0x82564a, bottom: 0x49302c, from: 165, to: 710)
    d.stroke(silhouette, d.outline, width: 19)

    let face = d.shape { p in
        p.m(312, 438); p.c(320, 362, 411, 329, 510, 329)
        p.c(614, 329, 705, 373, 714, 451)
        p.c(742, 438, 766, 460, 759, 500)
        p.c(755, 524, 744, 547, 719, 554)
        p.c(695, 645, 611, 711, 512, 711)
        p.c(410, 711, 326, 650, 302, 555)
        p.c(280, 546, 264, 525, 263, 498)
        p.c(260, 461, 283, 438, 312, 453)
    }
    d.shade(face, top: 0xffeed9, bottom: 0xffc9aa, from: 363, to: 711)
    d.stroke(face, d.outline, width: 15)
    d.fill(d.oval(337, 567, 78, 36), color(0xe88975, alpha: 0.49))
    d.fill(d.oval(609, 567, 78, 36), color(0xe88975, alpha: 0.49))

    // 夸张的眼睛和双高光保留二次元表情，让小尺寸也能读出眼神。
    for x: CGFloat in [376, 565] {
        let eye = d.oval(x, 473, 82, 106)
        d.shade(eye, top: 0x382523, bottom: 0xa85b43, from: 480, to: 578)
        d.stroke(eye, d.outline, width: 9)
        d.fill(d.oval(x + 13, 487, 32, 35), color(0xfffaf1))
        d.fill(d.oval(x + 49, 538, 17, 17), color(0xffe7d0))
    }
    d.line(d.outline, width: 10) { p in
        p.m(376, 500); p.q(365, 499, 360, 491)
        p.m(647, 500); p.q(658, 499, 663, 491)
        p.m(490, 598); p.q(512, 621, 534, 598)
    }

    let fringe = d.shape { p in
        p.m(295, 552); p.c(264, 474, 272, 394, 331, 334)
        p.c(405, 250, 552, 243, 657, 304)
        p.c(749, 358, 768, 447, 722, 538)
        p.c(718, 479, 687, 449, 649, 428)
        p.q(604, 410, 583, 365)
        p.c(559, 418, 506, 466, 459, 465)
        p.q(473, 434, 475, 404)
        p.c(434, 449, 388, 474, 337, 475)
        p.q(319, 510, 295, 552)
    }
    d.shade(fringe, top: 0x986858, bottom: 0x5a3932, from: 270, to: 540)
    d.stroke(fringe, d.outline, width: 17)
    d.fill(d.shape { p in
        p.m(327, 405); p.c(363, 329, 452, 287, 531, 302)
        p.c(455, 322, 403, 377, 355, 398); p.q(340, 404, 327, 405)
    }, color(0xe1a488, alpha: 0.66))
    d.line(blush, width: 13) { p in
        p.m(641, 357); p.l(681, 391)
        p.m(626, 375); p.l(665, 409)
    }

    // 陶土色笔记本上画 Markdown 标题符号，不依赖字体。
    d.fill(d.rounded(357, 677, 310, 176, 41), cream, border: 16)
    let cover = d.rounded(357, 655, 310, 173, 37)
    d.shade(cover, top: 0xe08161, bottom: 0xb6513d, from: 655, to: 828)
    d.stroke(cover, d.outline, width: 16)
    d.line(color(0x903e32), width: 8) { p in p.m(394, 675); p.l(394, 806) }
    d.line(color(0xffedd9), width: 13) { p in
        p.m(502, 695); p.l(483, 782)
        p.m(542, 695); p.l(523, 782)
        p.m(473, 724); p.l(555, 724)
        p.m(465, 753); p.l(547, 753)
    }
    d.fill(d.oval(320, 701, 92, 67), cream, border: 14)
    d.fill(d.oval(612, 701, 92, 67), cream, border: 14)
}

let directory = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("AppIcon.iconset")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
let space = CGColorSpace(name: CGColorSpace.sRGB)!
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let factor = CGFloat(pixels) / 1024
        context.translateBy(x: 0, y: CGFloat(pixels))
        context.scaleBy(x: factor, y: -factor)
        drawIcon(in: context)
        let bitmap = NSBitmapImageRep(cgImage: context.makeImage()!)
        let suffix = scale == 2 ? "@2x" : ""
        try bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
    }
}
