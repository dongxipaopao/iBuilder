import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// Placeholder layered tvOS icon catalog, compiled by actool in CI into
// ios-app/HyperCore/TVIconTemplate.bin. The tvOS home screen only reads the
// layered icon stack from Assets.car (CFBundlePrimaryIcon names the stack,
// "App Icon - Small"); loose PNGs render as the white placeholder tile.
// At export time TVIconCar.swift rewrites every layer/shelf/flattened
// rendition's pixels with the game's cover, so the placeholder art itself
// never reaches a TV. It is a busy gradient/checker so no rendition is
// optimised away or encoded as a solid colour by actool.
let root = URL(fileURLWithPath: "build/TVIconTemplate.xcassets", isDirectory: true)
let fm = FileManager.default
let info: [String: Any] = ["author": "xcode", "version": 1]
func json(_ directory: URL, _ value: [String: Any]) throws {
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
        .write(to: directory.appendingPathComponent("Contents.json"))
}

func png(_ url: URL, width: Int, height: Int) throws {
    let space = CGColorSpaceCreateDeviceRGB()
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: width * 4, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let cell = max(8, width / 40)
    for y in stride(from: 0, to: height, by: cell) {
        for x in stride(from: 0, to: width, by: cell) {
            let on = ((x / cell) + (y / cell)) % 2 == 0
            context.setFillColor(CGColor(red: on ? 0.15 : 0.55,
                                         green: CGFloat(x) / CGFloat(max(width, 1)) * 0.7,
                                         blue: CGFloat(y) / CGFloat(max(height, 1)) * 0.7 + 0.2,
                                         alpha: 1))
            context.fill(CGRect(x: x, y: y, width: cell, height: cell))
        }
    }
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
}

func stack(_ name: String, width: Int, height: Int, scales: [Int]) throws {
    let directory = root.appendingPathComponent("App Icon & Top Shelf Image.brandassets/\(name).imagestack")
    try json(directory, ["info": info, "layers": [["filename": "Front.imagestacklayer"], ["filename": "Back.imagestacklayer"]]])
    for layer in ["Front", "Back"] {
        let directory = directory.appendingPathComponent("\(layer).imagestacklayer")
        try json(directory, ["info": info])
        let images = directory.appendingPathComponent("Content.imageset")
        try json(images, ["info": info, "images": scales.map { ["idiom": "tv", "scale": "\($0)x", "filename": "Layer@\($0)x.png"] }])
        for scale in scales {
            try png(images.appendingPathComponent("Layer@\(scale)x.png"), width: width * scale, height: height * scale)
        }
    }
}

let shelfVariants = [
    (name: "Top Shelf Image.imageset", role: "top-shelf-image", width: 1920),
    (name: "Top Shelf Image Wide.imageset", role: "top-shelf-image-wide", width: 2320),
]
let shelfHeight = 720

try? fm.removeItem(at: root)
try json(root, ["info": info])
let brand = root.appendingPathComponent("App Icon & Top Shelf Image.brandassets")
try json(brand, ["info": info, "assets": [
    ["idiom": "tv", "size": "400x240", "filename": "App Icon - Small.imagestack", "role": "primary-app-icon"],
    ["idiom": "tv", "size": "1280x768", "filename": "App Icon - Large.imagestack", "role": "primary-app-icon"],
] + shelfVariants.map { ["idiom": "tv", "size": "\($0.width)x\(shelfHeight)", "filename": $0.name, "role": $0.role] }])
try stack("App Icon - Small", width: 400, height: 240, scales: [1, 2])
try stack("App Icon - Large", width: 1280, height: 768, scales: [1])
for variant in shelfVariants {
    let shelf = brand.appendingPathComponent(variant.name)
    try json(shelf, ["info": info, "images": [1, 2].map { ["idiom": "tv", "scale": "\($0)x", "filename": "Shelf@\($0)x.png"] }])
    for scale in [1, 2] {
        try png(shelf.appendingPathComponent("Shelf@\(scale)x.png"), width: variant.width * scale, height: shelfHeight * scale)
    }
}
print("TV icon template catalog written to \(root.path)")
