// 앱 아이콘(AppIcon.icns)을 코드로 그린다: 강아지 얼굴.
// 사용법: swift scripts/make-icon.swift  → Resources/AppIcon.icns, Resources/AppIcon.png 생성
import AppKit

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let outDir = root.appendingPathComponent("Resources")
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AIWorkIcon.iconset")

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
            green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
}

/// 중심과 반지름으로 타원
func oval(_ cx: CGFloat, _ cy: CGFloat, _ rx: CGFloat, _ ry: CGFloat) -> NSBezierPath {
    NSBezierPath(ovalIn: NSRect(x: cx - rx, y: cy - ry, width: rx * 2, height: ry * 2))
}

/// 회전한 타원 (귀)
func rotatedOval(_ cx: CGFloat, _ cy: CGFloat, _ rx: CGFloat, _ ry: CGFloat, degrees: CGFloat) -> NSBezierPath {
    let p = oval(0, 0, rx, ry)
    var t = AffineTransform(translationByX: cx, byY: cy)
    t.rotate(byDegrees: degrees)
    p.transform(using: t)
    return p
}

func draw(size s: CGFloat) {
    let k = s / 1024
    func P(_ v: CGFloat) -> CGFloat { v * k }

    // 배경: macOS 아이콘 격자 (824pt 둥근 사각형, 여백 100)
    let bg = NSRect(x: P(100), y: P(100), width: P(824), height: P(824))
    let bgPath = NSBezierPath(roundedRect: bg, xRadius: P(185), yRadius: P(185))
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
    shadow.shadowBlurRadius = P(18)
    shadow.shadowOffset = NSSize(width: 0, height: -P(8))
    shadow.set()
    color(0x7EC8F2).setFill()
    bgPath.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: color(0x9AD8FA), ending: color(0x4FA3E0))!.draw(in: bgPath, angle: -90)

    let cx = P(512)

    // 귀 (뒤)
    let earColor = color(0x8A5A34)
    earColor.setFill()
    rotatedOval(cx - P(225), P(540), P(95), P(185), degrees: -18).fill()
    rotatedOval(cx + P(225), P(540), P(95), P(185), degrees: 18).fill()

    // 머리
    let head = oval(cx, P(500), P(255), P(240))
    NSGradient(starting: color(0xF2C38B), ending: color(0xDDA061))!.draw(in: head, angle: -90)

    // 이마 무늬
    color(0xFFF3E2).setFill()
    oval(cx, P(610), P(48), P(90)).fill()

    // 주둥이
    color(0xFFF3E2).setFill()
    oval(cx, P(395), P(150), P(115)).fill()

    // 눈
    for dx in [-P(105), P(105)] {
        color(0x2B1D14).setFill()
        oval(cx + dx, P(520), P(34), P(40)).fill()
        NSColor.white.setFill()
        oval(cx + dx + P(11), P(535), P(11), P(12)).fill()
    }

    // 볼 홍조
    color(0xF28C8C, 0.45).setFill()
    oval(cx - P(185), P(420), P(38), P(24)).fill()
    oval(cx + P(185), P(420), P(38), P(24)).fill()

    // 혀
    let tongue = NSBezierPath(roundedRect: NSRect(x: cx - P(38), y: P(275), width: P(76), height: P(95)),
                              xRadius: P(38), yRadius: P(38))
    color(0xF2707A).setFill()
    tongue.fill()
    color(0xD9505C).setStroke()
    let mid = NSBezierPath()
    mid.move(to: NSPoint(x: cx, y: P(345)))
    mid.line(to: NSPoint(x: cx, y: P(300)))
    mid.lineWidth = P(5)
    mid.lineCapStyle = .round
    mid.stroke()

    // 입 (w 모양)
    let mouth = NSBezierPath()
    mouth.move(to: NSPoint(x: cx - P(70), y: P(375)))
    mouth.curve(to: NSPoint(x: cx, y: P(375)),
                controlPoint1: NSPoint(x: cx - P(55), y: P(335)), controlPoint2: NSPoint(x: cx - P(10), y: P(335)))
    mouth.curve(to: NSPoint(x: cx + P(70), y: P(375)),
                controlPoint1: NSPoint(x: cx + P(10), y: P(335)), controlPoint2: NSPoint(x: cx + P(55), y: P(335)))
    mouth.move(to: NSPoint(x: cx, y: P(375)))
    mouth.line(to: NSPoint(x: cx, y: P(410)))
    mouth.lineWidth = P(10)
    mouth.lineCapStyle = .round
    mouth.lineJoinStyle = .round
    color(0x2B1D14).setStroke()
    mouth.stroke()

    // 코
    let nose = NSBezierPath()
    nose.move(to: NSPoint(x: cx - P(48), y: P(455)))
    nose.curve(to: NSPoint(x: cx + P(48), y: P(455)),
               controlPoint1: NSPoint(x: cx - P(30), y: P(475)), controlPoint2: NSPoint(x: cx + P(30), y: P(475)))
    nose.curve(to: NSPoint(x: cx, y: P(405)),
               controlPoint1: NSPoint(x: cx + P(50), y: P(430)), controlPoint2: NSPoint(x: cx + P(20), y: P(405)))
    nose.curve(to: NSPoint(x: cx - P(48), y: P(455)),
               controlPoint1: NSPoint(x: cx - P(20), y: P(405)), controlPoint2: NSPoint(x: cx - P(50), y: P(430)))
    nose.close()
    color(0x2B1D14).setFill()
    nose.fill()
    NSColor.white.withAlphaComponent(0.55).setFill()
    oval(cx - P(15), P(452), P(14), P(7)).fill()
}

func png(size: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: size, height: size)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw(size: CGFloat(size))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
try? fm.removeItem(at: iconset)
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
try fm.createDirectory(at: outDir, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try png(size: base).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try png(size: base * 2).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
try png(size: 1024).write(to: outDir.appendingPathComponent("AppIcon.png"))

let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
task.arguments = ["-c", "icns", iconset.path, "-o", outDir.appendingPathComponent("AppIcon.icns").path]
try task.run()
task.waitUntilExit()
print(task.terminationStatus == 0 ? "완료: Resources/AppIcon.icns" : "iconutil 실패")
