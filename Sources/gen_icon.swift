import Cocoa

let args = CommandLine.arguments
let iconsetPath = args.count > 1 ? args[1] : "build/AppIcon.iconset"
let fm = FileManager.default
try? fm.removeItem(atPath: iconsetPath)
try fm.createDirectory(atPath: iconsetPath, withIntermediateDirectories: true)

func renderIcon(size: Int, filename: String) {
    let s = CGFloat(size)
    let image = NSImage(size: NSSize(width: s, height: s))
    image.lockFocus()

    let rect = NSRect(x: 0, y: 0, width: s, height: s)
    let inset = s * 0.08
    let bgRect = rect.insetBy(dx: inset, dy: inset)
    let radius = bgRect.width * 0.22
    let path = NSBezierPath(roundedRect: bgRect, xRadius: radius, yRadius: radius)

    let gradient = NSGradient(
        starting: NSColor(calibratedRed: 0.02, green: 0.72, blue: 0.42, alpha: 1.0),
        ending: NSColor(calibratedRed: 0.01, green: 0.50, blue: 0.34, alpha: 1.0)
    )!
    gradient.draw(in: path, angle: -90)

    if let sym = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: nil) {
        let cfg = NSImage.SymbolConfiguration(pointSize: s * 0.46, weight: .bold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        if let colored = sym.withSymbolConfiguration(cfg) {
            let symSize = colored.size
            let drawRect = NSRect(
                x: (s - symSize.width) / 2,
                y: (s - symSize.height) / 2,
                width: symSize.width,
                height: symSize.height
            )
            colored.draw(in: drawRect)
        }
    }

    image.unlockFocus()

    if let tiff = image.tiffRepresentation,
       let rep = NSBitmapImageRep(data: tiff),
       let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: "\(iconsetPath)/\(filename)"))
    }
}

let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png"),
]

for (sz, name) in sizes {
    renderIcon(size: sz, filename: name)
}
print("Iconset generated at \(iconsetPath)")
