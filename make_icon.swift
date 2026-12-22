import AppKit

let iconset = "/tmp/PhotoPrep.iconset"
try? FileManager.default.removeItem(atPath: iconset)
try FileManager.default.createDirectory(atPath: iconset, withIntermediateDirectories: true)

func renderIcon(px: Int) -> Data {
    let s = CGFloat(px)
    let img = NSImage(size: NSSize(width: s, height: s))
    img.lockFocus()
    let rect = NSRect(x: s * 0.06, y: s * 0.06, width: s * 0.88, height: s * 0.88)
    let path = NSBezierPath(roundedRect: rect, xRadius: s * 0.2, yRadius: s * 0.2)
    let grad = NSGradient(starting: NSColor(calibratedRed: 0.16, green: 0.50, blue: 0.96, alpha: 1),
                          ending: NSColor(calibratedRed: 0.36, green: 0.25, blue: 0.90, alpha: 1))!
    grad.draw(in: path, angle: -45)

    NSColor.white.setStroke()
    let frameRect = NSRect(x: s * 0.27, y: s * 0.27, width: s * 0.46, height: s * 0.46)
    let framePath = NSBezierPath(roundedRect: frameRect, xRadius: s * 0.06, yRadius: s * 0.06)
    framePath.lineWidth = max(2, s * 0.055)
    framePath.stroke()

    NSColor(calibratedRed: 1.0, green: 0.88, blue: 0.32, alpha: 1).setFill()
    let dot = NSBezierPath(ovalIn: NSRect(x: s * 0.56, y: s * 0.56, width: s * 0.18, height: s * 0.18))
    dot.fill()
    img.unlockFocus()

    let tiff = img.tiffRepresentation!
    let rep = NSBitmapImageRep(data: tiff)!
    return rep.representation(using: .png, properties: [:])!
}

for sz in [16, 32, 128, 256, 512] {
    try renderIcon(px: sz).write(to: URL(fileURLWithPath: "\(iconset)/icon_\(sz)x\(sz).png"))
    try renderIcon(px: sz * 2).write(to: URL(fileURLWithPath: "\(iconset)/icon_\(sz)x\(sz)@2x.png"))
}
