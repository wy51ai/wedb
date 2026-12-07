import AppKit

let out = CommandLine.arguments[1]

func render(_ size: Int) -> Data {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let inset = s * 0.1
    let rect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let path = NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.225, yRadius: rect.width * 0.225)
    NSGradient(starting: NSColor(srgbRed: 0.16, green: 0.42, blue: 0.86, alpha: 1),
               ending: NSColor(srgbRed: 0.10, green: 0.70, blue: 0.62, alpha: 1))!.draw(in: path, angle: -60)

    // Stacked database cylinder
    let w = rect.width * 0.52
    let x = rect.midX - w / 2
    let diskH = rect.height * 0.12
    let gap = rect.height * 0.15
    NSColor.white.withAlphaComponent(0.95).setFill()
    NSColor.white.setStroke()
    for i in 0..<3 {
        let y = rect.minY + rect.height * 0.2 + CGFloat(i) * gap
        let body = NSBezierPath()
        body.appendOval(in: NSRect(x: x, y: y, width: w, height: diskH))
        body.append(NSBezierPath(rect: NSRect(x: x, y: y + diskH / 2, width: w, height: gap * 0.78)))
        body.fill()
        NSColor(srgbRed: 0.13, green: 0.5, blue: 0.8, alpha: 0.35).setFill()
        NSBezierPath(ovalIn: NSRect(x: x, y: y + gap * 0.78, width: w, height: diskH)).fill()
        NSColor.white.withAlphaComponent(0.95).setFill()
    }
    let top = rect.minY + rect.height * 0.2 + 2 * gap + gap * 0.78
    NSColor.white.setFill()
    NSBezierPath(ovalIn: NSRect(x: x, y: top, width: w, height: diskH)).fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    try! render(base).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base).png"))
    try! render(base * 2).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base)@2x.png"))
}
