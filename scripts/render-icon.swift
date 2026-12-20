import AppKit

let folder = URL(fileURLWithPath: "Apps/Assets.xcassets/AppIcon.appiconset")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
var images = [[String: String]]()

func draw(_ pixels: Int, mac: Bool) throws -> String {
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: mac ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    if mac {
        context.translateBy(x: 86, y: 86)
        context.scaleBy(x: 0.832, y: 0.832)
        context.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 1024, height: 1024),
                               cornerWidth: 228, cornerHeight: 228, transform: nil))
        context.clip()
    }
    func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor {
        CGColor(red: r / 255, green: g / 255, blue: b / 255, alpha: 1)
    }
    let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [color(118, 108, 255), color(57, 65, 210), color(24, 24, 101)] as CFArray,
                              locations: [0, 0.54, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: 256, y: 1024), end: CGPoint(x: 768, y: 0),
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    func fold(_ color: CGColor, _ coords: [(Int, Int)]) {
        context.setFillColor(color)
        context.addLines(between: coords.map { CGPoint(x: $0.0, y: $0.1) })
        context.closePath()
        context.fillPath()
    }
    fold(color(166, 184, 255), [(228, 218), (228, 716), (404, 604), (404, 320)])
    fold(color(105, 248, 220), [(228, 356), (485, 604), (708, 604), (474, 374)])
    fold(color(72, 101, 198), [(228, 356), (404, 457), (474, 374)])
    fold(color(255, 255, 255), [(228, 716), (821, 814), (641, 626), (404, 604)])
    fold(color(210, 229, 255), [(228, 716), (404, 604), (641, 626)])
    let image = NSBitmapImageRep(cgImage: context.makeImage()!)
    let name = (mac ? "mac-" : "ios-") + String(pixels) + ".png"
    try image.representation(using: .png, properties: [:])!.write(to: folder.appending(path: name))
    return name
}

for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        images.append(["size": "\(size)x\(size)", "scale": "\(scale)x", "idiom": "mac",
                       "filename": try draw(size * scale, mac: true)])
    }
}
images.append(["size": "1024x1024", "platform": "ios", "idiom": "universal", "filename": try draw(1024, mac: false)])
let data = try JSONSerialization.data(withJSONObject: ["images": images, "info": ["version": 1, "author": "xcode"]],
                                      options: [.prettyPrinted, .sortedKeys])
try data.write(to: folder.appending(path: "Contents.json"))
