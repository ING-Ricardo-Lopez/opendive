import CoreGraphics
import DiveKit
import Foundation
import ImageIO

// Measures the local, per-step image work OpenDive does around each action, old path vs new,
// on a real screenshot scaled to the capture size (1440 px wide). Screen capture itself needs
// Screen Recording permission and is timed in the app log (`captureMs`).
// Usage: swift run -c release dive-bench <screenshot.png> [iterations]
let args = Array(CommandLine.arguments.dropFirst())
guard let path = args.first, let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
      let full = CGImageSourceCreateImageAtIndex(src, 0, nil) else { print("usage: dive-bench <png> [n]"); exit(1) }
guard let n = Int(args.dropFirst().first ?? "30"), n > 0 else {
    print("iterations must be a positive integer")
    exit(1)
}

let w = min(1440, full.width), h = max(1, full.height * w / full.width)
let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
ctx.draw(full, in: CGRect(x: 0, y: 0, width: w, height: h))
let image = ctx.makeImage()!
let bounds = CGRect(x: 0, y: 0, width: 1512, height: 982)
let region = FrameDiff.region(around: 500, 500, radius: 350)

func clock(_ body: () -> Void) -> Double {
    var xs: [Double] = []
    for _ in 0..<n { let s = ProcessInfo.processInfo.systemUptime; body(); xs.append(ProcessInfo.processInfo.systemUptime - s) }
    return xs.sorted()[n / 2] * 1000
}

// One settle wait on a static screen: two samples and one compare, then the last frame is sent.
let old = clock {
    let a = Frame(jpeg: ScreenCapture.encodeJPEG(image)!, pixelSize: .zero, bounds: bounds, displayID: 1)
    let b = Frame(jpeg: ScreenCapture.encodeJPEG(image)!, pixelSize: .zero, bounds: bounds, displayID: 1)
    _ = FrameDiff.change(a, b, region: region)
}
let new = clock {
    let a = Frame(image: image, bounds: bounds, displayID: 1)
    let b = Frame(image: image, bounds: bounds, displayID: 1)
    _ = FrameDiff.change(a, b, region: region)
    _ = b.jpeg
}
// Target check before a click: one sample compared against the frame the model saw.
let seen = Frame(image: image, bounds: bounds, displayID: 1); _ = seen.jpeg
let seenOld = Frame(jpeg: seen.jpeg, pixelSize: .zero, bounds: bounds, displayID: 1)
let tcOld = clock {
    let f = Frame(jpeg: ScreenCapture.encodeJPEG(image)!, pixelSize: .zero, bounds: bounds, displayID: 1)
    _ = FrameDiff.change(seenOld, f, region: FrameDiff.region(around: 500, 500, radius: 36))
}
let tcNew = clock {
    let f = Frame(image: image, bounds: bounds, displayID: 1)
    _ = FrameDiff.change(seen, f, region: FrameDiff.region(around: 500, 500, radius: 36))
}
print(String(format: "image %dx%d, jpeg %d KB", w, h, seen.jpeg.count / 1024))
print(String(format: "settle image work:  old %.1f ms  new %.1f ms", old, new))
print(String(format: "click target check: old %.1f ms  new %.1f ms", tcOld, tcNew))

// Same JPEG and context, with and without JSON serialization of base64.
let context = String(repeating: "Check the new screenshot for effects before acting.\n", count: 12)
let jpeg = seen.jpeg
let packetOld = clock {
    let parts: [[String: Any]] = [["inlineData": ["mimeType": "image/jpeg", "data": jpeg.base64EncodedString()]], ["text": context]]
    _ = try! JSONSerialization.data(withJSONObject: ["clientContent": ["turns": [["role": "user", "parts": parts]], "turnComplete": true]])
}
let packetNew = clock {
    _ = try! GeminiLive.framePacket(jpeg, text: context, turnComplete: true)
}
print(String(format: "screenshot packet: old %.3f ms  new %.3f ms  %.1fx", packetOld, packetNew, packetOld / packetNew))
