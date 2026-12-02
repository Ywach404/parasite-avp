// Builds the three app icon layers and the icon preview from two pieces of
// art the author keeps outside the repository: the apple silhouette shared
// by the author's other visionOS apps, and the "PE" mark. Run through
// tools/icon/make-icon.sh, which compiles this and passes both paths.
//
// visionOS lifts the three layers apart when the icon is looked at:
//   Back    opaque: near black, lit from behind the apple by the mark's
//           own teal, darkening to the corners
//   Middle  the apple and leaf, white, a little cooler toward the base;
//           the silhouette's own outline, at its own size and place, with
//           the mark's teal glow painted on round where the letters sit
//   Front   the PE mark, opalescent (a pale pearl drifting through pink,
//           gold, mint and blue), crisp, on the apple's body (the leaf
//           left out of the centre), a little left of it to clear the
//           bite; its teal glow is painted onto the apple beneath it
// Middle and Front carry no soft alpha beyond an antialiased edge.
// Everything but the two inputs is drawn here, so a rerun writes the same
// pixels.
//
// Outputs, relative to the repository root:
//   visionos/Assets.xcassets/AppIcon.solidimagestack/*/Content.imageset/
//                          Back, Middle, Front, 1024 each
//   media/icon.png         the three flattened and cropped round, as the
//                          Home View shows them, 1024 with a transparent
//                          corner: the icon wherever it is shown off the
//                          headset
//   .hostbuild/icon/       the round icon at 1024, 128 and 64 px, to check
//                          it still reads at the size the Home View draws it

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let N = 1024
let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

/// The glow's colour: the mark art's own teal, deepened so it reads on the
/// white apple.
let glowColour: [Float] = [0.08, 0.3, 0.28]
/// How far the glow spreads from the letters, pixels of the 1024 icon, and
/// how strong it is at their edge.
let glowRadius = 10
let glowStrength: Float = 2.4
/// The widest and tallest the mark may be, pixels of the 1024 icon: small
/// enough that, centred on the body, the E's long top stroke and its glow
/// stay clear of the bite.
let markBox = (w: Float(262), h: Float(230))
/// The mark's centre from the body's centre: a little left, so the E's long
/// top stroke and its glow stay clear of the bite.
let markShift = (x: Float(-16), y: Float(0))

// MARK: images

/// Premultiplied RGBA in 0...1, rows top down.
struct Img {
    let w: Int, h: Int
    var p: [Float]
    init(_ w: Int, _ h: Int) { self.w = w; self.h = h; p = [Float](repeating: 0, count: w * h * 4) }
}

/// Deterministic noise for dithering.
struct SplitMix {
    var s: UInt64
    init(seed: UInt64) { s = seed }
    mutating func next() -> UInt64 {
        s &+= 0x9E3779B97F4A7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

func context(_ w: Int, _ h: Int) -> CGContext {
    let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.interpolationQuality = .high
    return c
}

func img(from ctx: CGContext) -> Img {
    let w = ctx.width, h = ctx.height
    let src = ctx.data!.bindMemory(to: UInt8.self, capacity: ctx.bytesPerRow * h)
    var im = Img(w, h)
    for y in 0..<h { for x in 0..<(w * 4) { im.p[y * w * 4 + x] = Float(src[y * ctx.bytesPerRow + x]) / 255 } }
    return im
}

func loadCG(_ path: String) -> CGImage {
    guard let s = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let cg = CGImageSourceCreateImageAtIndex(s, 0, nil) else {
        FileHandle.standardError.write("cannot read \(path)\n".data(using: .utf8)!); exit(1)
    }
    return cg
}

/// The image drawn into a w by h canvas at `rect` (top-down coordinates).
func draw(_ cg: CGImage, _ w: Int, _ h: Int, _ rect: CGRect) -> Img {
    let ctx = context(w, h)
    ctx.draw(cg, in: CGRect(x: rect.minX, y: CGFloat(h) - rect.maxY, width: rect.width, height: rect.height))
    return img(from: ctx)
}

/// Straight alpha 8 bit image, dithered so the gradients do not band.
func toCG(_ im: Img, opaque: Bool = false) -> CGImage {
    var b = [UInt8](repeating: 0, count: im.w * im.h * 4)
    var rng = SplitMix(seed: 0x9E)
    for i in 0..<(im.w * im.h) {
        let a = max(0, min(1, im.p[i * 4 + 3]))
        for c in 0..<3 {
            let v: Float = opaque ? im.p[i * 4 + c] : (a > 0 ? im.p[i * 4 + c] / a : 0)
            let d = Float(rng.next() & 0xffff) / 65535 - 0.5
            b[i * 4 + c] = UInt8(max(0, min(255, v * 255 + 0.5 + d)))
        }
        b[i * 4 + 3] = opaque ? 255 : UInt8(a * 255 + 0.5)
    }
    let info = CGBitmapInfo(rawValue: (opaque ? CGImageAlphaInfo.noneSkipLast : CGImageAlphaInfo.last).rawValue)
    return CGImage(width: im.w, height: im.h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: im.w * 4,
                   space: srgb, bitmapInfo: info, provider: CGDataProvider(data: Data(b) as CFData)!,
                   decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
}

func write(_ cg: CGImage, _ path: String) {
    try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                             withIntermediateDirectories: true)
    let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL,
                                            UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(d, cg, nil)
    guard CGImageDestinationFinalize(d) else { fatalError("cannot write \(path)") }
    print("  \(path)")
}

func save(_ im: Img, _ path: String, opaque: Bool = false) { write(toCG(im, opaque: opaque), path) }

/// `top` over `bottom`, both premultiplied.
func over(_ top: Img, _ bottom: Img) -> Img {
    var o = bottom
    for i in 0..<(top.w * top.h) {
        let a = top.p[i * 4 + 3]
        for c in 0..<4 { o.p[i * 4 + c] = top.p[i * 4 + c] + bottom.p[i * 4 + c] * (1 - a) }
    }
    return o
}

/// The Home View shows the icon as a circle; this is that crop.
func circleCrop(_ im: Img) -> Img {
    var o = im
    let r = Float(im.w) / 2
    for y in 0..<im.h { for x in 0..<im.w {
        let d = hypotf(Float(x) + 0.5 - r, Float(y) + 0.5 - r)
        let k = max(0, min(1, r - d + 0.5))
        for c in 0..<4 { o.p[(y * im.w + x) * 4 + c] *= k }
    } }
    return o
}

func scaled(_ cg: CGImage, _ size: Int) -> CGImage {
    let ctx = context(size, size)
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: size, height: size))
    return ctx.makeImage()!
}

/// The bounding box of the pixels more than half covered.
func bounds(_ im: Img) -> (x0: Int, y0: Int, x1: Int, y1: Int) {
    var x0 = im.w, y0 = im.h, x1 = -1, y1 = -1
    for y in 0..<im.h { for x in 0..<im.w where im.p[(y * im.w + x) * 4 + 3] > 0.5 {
        x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
    } }
    return (x0, y0, x1, y1)
}

func mix(_ a: [Float], _ b: [Float], _ t: Float) -> [Float] { zip(a, b).map { $0 + ($1 - $0) * t } }

/// HSV, each in 0...1, to RGB.
func hsv(_ h: Float, _ s: Float, _ v: Float) -> [Float] {
    let k: (Float) -> Float = { n in
        let t = (n + h * 6).truncatingRemainder(dividingBy: 6)
        return v - v * s * max(0, min(min(t, 4 - t), 1))
    }
    return [k(5), k(3), k(1)]
}

/// Three box passes, close enough to a gaussian of the same spread.
func blur(_ a: [Float], _ w: Int, _ h: Int, radius r: Int) -> [Float] {
    var cur = a, tmp = a
    let n = Float(2 * r + 1)
    for _ in 0..<3 {
        for y in 0..<h {
            var sum: Float = 0
            for x in -r...r { sum += cur[y * w + max(0, min(w - 1, x))] }
            for x in 0..<w {
                tmp[y * w + x] = sum / n
                sum += cur[y * w + min(w - 1, x + r + 1)] - cur[y * w + max(0, x - r)]
            }
        }
        for x in 0..<w {
            var sum: Float = 0
            for y in -r...r { sum += tmp[max(0, min(h - 1, y)) * w + x] }
            for y in 0..<h {
                cur[y * w + x] = sum / n
                sum += tmp[min(h - 1, y + r + 1) * w + x] - tmp[max(0, y - r) * w + x]
            }
        }
    }
    return cur
}

// MARK: layers

let args = CommandLine.arguments
guard args.count == 3 else {
    FileHandle.standardError.write("usage: make-icon APPLE.png MARK.png\n".data(using: .utf8)!); exit(2)
}
let appleCG = loadCG(args[1])
let markCG = loadCG(args[2])

// Middle: the silhouette's coverage, filled white.
let silhouette = draw(appleCG, N, N, CGRect(x: 0, y: 0, width: N, height: N))
let apple = bounds(silhouette)
let top: [Float] = [0.985, 0.99, 0.985], base: [Float] = [0.86, 0.9, 0.89]
var middle = Img(N, N)
for y in 0..<N {
    let t = max(0, min(1, Float(y - apple.y0) / Float(max(1, apple.y1 - apple.y0))))
    let colour = mix(top, base, t * t)
    for x in 0..<N {
        let i = (y * N + x) * 4
        let a = silhouette.p[i + 3]
        for c in 0..<3 { middle.p[i + c] = colour[c] * a }
        middle.p[i + 3] = a
    }
}

// The apple's body: below the leaf, which is the topmost run of rows
// separated from the body by an empty row.
var bodyTop = apple.y0
var seenLeaf = false
for y in apple.y0...apple.y1 {
    var any = false
    for x in apple.x0...apple.x1 where silhouette.p[(y * N + x) * 4 + 3] > 0.5 { any = true; break }
    if any && !seenLeaf { seenLeaf = true }
    if !any && seenLeaf { bodyTop = y; break }
}
for y in bodyTop...apple.y1 {
    var any = false
    for x in apple.x0...apple.x1 where silhouette.p[(y * N + x) * 4 + 3] > 0.5 { any = true; break }
    if any { bodyTop = y; break }
}
let bodyCentre = (x: Float(apple.x0 + apple.x1) / 2, y: Float(bodyTop + apple.y1) / 2)

// Front: the mark trimmed to its own ink, fitted into markBox, centred on
// the body, its colour deepened.
let markFull = draw(markCG, markCG.width, markCG.height,
                    CGRect(x: 0, y: 0, width: markCG.width, height: markCG.height))
let ink = bounds(markFull)
let inkW = Float(ink.x1 - ink.x0 + 1), inkH = Float(ink.y1 - ink.y0 + 1)
let fit = min(markBox.w / inkW, markBox.h / inkH)
let drawW = Float(markCG.width) * fit, drawH = Float(markCG.height) * fit
let inkCentre = (x: (Float(ink.x0 + ink.x1) / 2 + 0.5) * fit, y: (Float(ink.y0 + ink.y1) / 2 + 0.5) * fit)
var front = draw(markCG, N, N, CGRect(x: CGFloat(bodyCentre.x + markShift.x - inkCentre.x),
                                       y: CGFloat(bodyCentre.y + markShift.y - inkCentre.y),
                                       width: CGFloat(drawW), height: CGFloat(drawH)))
// The letters opalescent and crisp: a pale pearl whose tint drifts through
// pink, gold, mint and blue across the mark, in slow diagonal bands bent by
// a gentle wave, with a brighter sheen along one diagonal.
let markInk = bounds(front)
for y in 0..<N { for x in 0..<N {
    let i = (y * N + x) * 4
    let a = front.p[i + 3]
    guard a > 0 else { continue }
    let u = Float(x - markInk.x0) / Float(max(1, markInk.x1 - markInk.x0))
    let v = Float(y - markInk.y0) / Float(max(1, markInk.y1 - markInk.y0))
    let wave = 0.08 * sinf(v * 9 + u * 4) + 0.05 * sinf(u * 13 - v * 5)
    let hue = (0.92 + 0.85 * (u * 0.75 + v * 0.45) + wave).truncatingRemainder(dividingBy: 1)
    let sheen = expf(-powf((u - v * 0.6 - 0.3) * 4.5, 2))
    let pearl = hsv(hue, 0.26 - 0.14 * sheen, 0.95 + 0.05 * sheen)
    for c in 0..<3 { front.p[i + c] = pearl[c] * a }
} }

// The glow round the letters, painted onto the apple (Middle), never as
// soft alpha on Front: visionOS shades under a lifted layer's soft pixels
// and they turn to a cloud on hover.
var coverage = [Float](repeating: 0, count: N * N)
for i in 0..<(N * N) { coverage[i] = front.p[i * 4 + 3] }
let halo = blur(coverage, N, N, radius: glowRadius)
for i in 0..<(N * N) {
    let a = middle.p[i * 4 + 3]
    guard a > 0 else { continue }
    let k = min(1, halo[i] * glowStrength)
    for c in 0..<3 { middle.p[i * 4 + c] = middle.p[i * 4 + c] * (1 - k) + glowColour[c] * a * k }
}

// Back: near black, a teal glow behind the apple's body, darker corners.
let glow: [Float] = [0.07, 0.2, 0.19], dark: [Float] = [0.012, 0.022, 0.024]
var back = Img(N, N)
let reach = Float(N) * 0.62
for y in 0..<N { for x in 0..<N {
    let d = hypotf(Float(x) + 0.5 - bodyCentre.x, Float(y) + 0.5 - bodyCentre.y) / reach
    let t = max(0, min(1, d))
    let colour = mix(glow, dark, t * t * (3 - 2 * t))
    let i = (y * N + x) * 4
    for c in 0..<3 { back.p[i + c] = colour[c] }
    back.p[i + 3] = 1
} }

// MARK: output

let stack = "visionos/Assets.xcassets/AppIcon.solidimagestack"
save(back, "\(stack)/Back.solidimagestacklayer/Content.imageset/Back.png", opaque: true)
save(middle, "\(stack)/Middle.solidimagestacklayer/Content.imageset/Middle.png")
save(front, "\(stack)/Front.solidimagestacklayer/Content.imageset/Front.png")
let flat = over(front, over(middle, back))
// Everywhere the icon is shown outside the headset (the README, the ports
// index), it is the round one, as the Home View shows it.
let round = toCG(circleCrop(flat))
write(round, "media/icon.png")
write(round, ".hostbuild/icon/round-1024.png")
write(scaled(round, 128), ".hostbuild/icon/round-128.png")
write(scaled(round, 64), ".hostbuild/icon/round-64.png")
let mark = bounds(front)
print("apple \(apple.x0),\(apple.y0)..\(apple.x1),\(apple.y1), body from \(bodyTop), centre \(bodyCentre.x),\(bodyCentre.y)")
print("mark \(mark.x0),\(mark.y0)..\(mark.x1),\(mark.y1) (\(mark.x1 - mark.x0 + 1) by \(mark.y1 - mark.y0 + 1))")
