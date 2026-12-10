// Pebble in 3D (2026-12-10): stills for judging a 3D Pebble, rendered with SceneKit, the engine the app would use live.
//
//     swift brand/source/pebble3d.swift <out dir> [look …]
//
// The body is a superellipsoid fitted to the 2D stadium (160 x 136 on the 256 grid, brand/source/pebble.py), the eyes
// the same shapes as the 2D ones, set into the front as dark glossy inlays. Looks: clay (matte sand, soft like
// Muse's), ceramic (glossy sand), stone (polished slate, a river pebble).

import AppKit
import SceneKit

let args = CommandLine.arguments.dropFirst()
let outDir = URL(fileURLWithPath: args.first ?? ".")
let looks = args.count > 1 ? Array(args.dropFirst()) : ["clay", "ceramic", "stone"]
let faces = ["calm", "awake", "happy", "thinking"]

func hex(_ v: Int) -> NSColor {
    NSColor(srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
}

// MARK: Body

/// sign(t)·|t|^e
func spow(_ t: Double, _ e: Double) -> Double { t < 0 ? -pow(-t, e) : pow(t, e) }

/// A superellipsoid: half-widths a (x), b (y), c (z, depth); e1 rounds top to bottom, e2 around. A little flatter
/// underneath, so it sits. Returns the geometry and a function giving the front surface's depth at (x, y).
func body(a: Double, b: Double, c: Double, e1: Double, e2: Double) -> SCNGeometry {
    let nu = 140, nv = 220
    var points: [SCNVector3] = []
    var uvs: [CGPoint] = []
    for i in 0...nu {
        let u = -Double.pi / 2 + Double.pi * Double(i) / Double(nu)
        for j in 0...nv {
            let v = -Double.pi + 2 * Double.pi * Double(j) / Double(nv)
            var x = a * spow(cos(u), e1) * spow(cos(v), e2)
            var y = b * spow(sin(u), e1)
            var z = c * spow(cos(u), e1) * spow(sin(v), e2)
            if y < 0 { y *= 0.92; x *= 1 - 0.04 * (-y / b); z *= 1 - 0.04 * (-y / b) }  // a softer, wider seat
            points.append(SCNVector3(x, y, z))
            uvs.append(CGPoint(x: 1 - Double(j) / Double(nv), y: 1 - Double(i) / Double(nu)))  // SceneKit reads u mirrored here
        }
    }
    var indices: [Int32] = []
    let row = nv + 1
    for i in 0..<nu {
        for j in 0..<nv {
            let p = Int32(i * row + j), q = Int32((i + 1) * row + j)
            indices += [p, q, p + 1, p + 1, q, q + 1]
        }
    }
    // Normals: the faces' around each point, averaged (seams joined by position).
    var normals = [SIMD3<Double>](repeating: .zero, count: points.count)
    func s(_ v: SCNVector3) -> SIMD3<Double> { SIMD3(Double(v.x), Double(v.y), Double(v.z)) }
    for t in stride(from: 0, to: indices.count, by: 3) {
        let (i0, i1, i2) = (Int(indices[t]), Int(indices[t + 1]), Int(indices[t + 2]))
        let n = simd_cross(s(points[i1]) - s(points[i0]), s(points[i2]) - s(points[i0]))
        normals[i0] += n; normals[i1] += n; normals[i2] += n
    }
    for i in 0...nu {  // the seam at v = ±π: one normal for both copies
        let l = i * row, r = i * row + nv
        let n = normals[l] + normals[r]
        normals[l] = n; normals[r] = n
    }
    let top = normals[nu * row..<(nu + 1) * row].reduce(SIMD3<Double>.zero, +)
    let bottom = normals[0..<row].reduce(SIMD3<Double>.zero, +)
    for j in 0...nv { normals[nu * row + j] = top; normals[j] = bottom }
    let ns = normals.map { n -> SCNVector3 in
        let l = simd_length(n); return l > 0 ? SCNVector3(-n.x / l, -n.y / l, -n.z / l) : SCNVector3(0, 1, 0)
    }
    // The winding faces inwards; flip it, and the normals with it.
    var flipped: [Int32] = []
    for t in stride(from: 0, to: indices.count, by: 3) { flipped += [indices[t], indices[t + 2], indices[t + 1]] }
    let geo = SCNGeometry(sources: [SCNGeometrySource(vertices: points), SCNGeometrySource(normals: ns.map { SCNVector3(-$0.x, -$0.y, -$0.z) }),
                                    SCNGeometrySource(textureCoordinates: uvs)],
                          elements: [SCNGeometryElement(indices: flipped, primitiveType: .triangles)])
    return geo
}

/// Depth of the body's front at (x, y) for those parameters: where an eye's inlay meets it.
func frontZ(x: Double, y: Double, a: Double, b: Double, c: Double, e1: Double, e2: Double) -> Double {
    // |x/a|^(2/e2) + |z/c|^(2/e2) = (1 - |y/b|^(2/e1))^(e2/e1)
    let side = pow(max(0, 1 - pow(abs(y / b), 2 / e1)), e2 / e1)
    let rest = max(0, side - pow(abs(x / a), 2 / e2))
    return c * pow(rest, e2 / 2)
}

/// Where a front point (x, y) is in the body's texture (0…1, y down), the inverse of the parametrisation.
func frontUV(x: Double, y: Double, a: Double, b: Double, e1: Double, e2: Double) -> CGPoint {
    let u = asin(spow(max(-1, min(1, y / b)), 1 / e1))
    let ring = pow(cos(u), e1)
    let cv = spow(max(-1, min(1, x / (a * ring))), 1 / e2)
    let v = acos(cv)  // 0…π: the front (z > 0) is sin v > 0
    return CGPoint(x: (v + Double.pi) / (2 * Double.pi), y: 1 - (u + Double.pi / 2) / Double.pi)
}

// MARK: Eyes (the 2D shapes, in grid units, centre 128,128, y down)

func arcEye(_ cx: CGFloat, _ cy: CGFloat, from a0: CGFloat, to a1: CGFloat) -> NSBezierPath {
    let arc = CGMutablePath()
    arc.addArc(center: CGPoint(x: cx, y: cy), radius: 15, startAngle: a0 * .pi / 180, endAngle: a1 * .pi / 180, clockwise: false)
    return NSBezierPath(cgPath: arc.copy(strokingWithWidth: 11, lineCap: .round, lineJoin: .round, miterLimit: 1))
}

func dotEye(_ cx: CGFloat, _ cy: CGFloat, _ r: CGFloat = 10) -> NSBezierPath {
    NSBezierPath(ovalIn: NSRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r))
}

/// Each eye's outline in grid units (y down), for a face.
func eyes(_ face: String) -> [NSBezierPath] {
    let y: CGFloat = 124, dx: CGFloat = 28
    return [128 - dx, 128 + dx].map { cx in
        switch face {
        case "awake": dotEye(cx, y)
        case "thinking": dotEye(cx + 8, y - 10, 9)
        case "happy": arcEye(cx, y + 6, from: 200, to: 340)
        default: arcEye(cx, y, from: 20, to: 160)
        }
    }
}

// MARK: Scene

struct Look {
    let body: NSColor
    let roughness: Double
    let clearcoat: Double
    let eye: NSColor
    let background: NSColor
    let blush: Bool
}

let LOOKS: [String: Look] = [
    "clay": Look(body: hex(0xECE2D0), roughness: 0.78, clearcoat: 0, eye: hex(0x2A302E), background: hex(0x161617), blush: true),
    "ceramic": Look(body: hex(0xEFE8DA), roughness: 0.32, clearcoat: 0.6, eye: hex(0x222826), background: hex(0x161617), blush: false),
    "stone": Look(body: hex(0x3C4A47), roughness: 0.42, clearcoat: 0.35, eye: hex(0xECE5D8), background: hex(0xECE5D8), blush: false),
]

/// An equirectangular studio: a bright soft box above and in front, a dim floor.
func studio() -> NSImage {
    let w = 1024, h = 512
    let image = NSImage(size: NSSize(width: w, height: h))
    image.lockFocus()
    NSGradient(colors: [hex(0x1A1A1C), hex(0x5A5A60), hex(0xF4F2EE)], atLocations: [0, 0.45, 1], colorSpace: .sRGB)!
        .draw(in: NSRect(x: 0, y: 0, width: w, height: h), angle: 90)
    NSColor.white.setFill()
    NSBezierPath(roundedRect: NSRect(x: 380, y: 330, width: 260, height: 120), xRadius: 40, yRadius: 40).fill()
    NSColor(white: 1, alpha: 0.6).setFill()
    NSBezierPath(roundedRect: NSRect(x: 820, y: 280, width: 140, height: 90), xRadius: 30, yRadius: 30).fill()
    image.unlockFocus()
    return image
}

/// The face in grid units (y down, 4 px a unit): colour with alpha, and the eyes alone as a mask.
func faceImages(look: Look, face: String) -> (colour: [UInt8], mask: [UInt8], size: Int) {
    let n = 1024, k: CGFloat = 4
    func context() -> CGContext {
        let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.translateBy(x: 0, y: CGFloat(n)); ctx.scaleBy(x: k, y: -k)  // grid units, y down
        return ctx
    }
    let colour = context(), mask = context()
    if look.blush {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let pink = CGGradient(colorsSpace: space, colors: [CGColor(srgbRed: 0.96, green: 0.58, blue: 0.55, alpha: 0.5),
                                                           CGColor(srgbRed: 0.96, green: 0.58, blue: 0.55, alpha: 0)] as CFArray,
                              locations: [0, 1])!
        for cx in [128.0 - 52, 128.0 + 52] {
            colour.saveGState()
            colour.translateBy(x: cx, y: 142); colour.scaleBy(x: 1.5, y: 1)
            colour.drawRadialGradient(pink, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 10, options: [])
            colour.restoreGState()
        }
    }
    for path in eyes(face) {
        for (ctx, color) in [(colour, look.eye.cgColor), (mask, CGColor(gray: 1, alpha: 1))] {
            ctx.addPath(path.cgPath); ctx.setFillColor(color); ctx.fillPath()
        }
    }
    func bytes(_ ctx: CGContext) -> [UInt8] {
        Array(UnsafeBufferPointer(start: ctx.data!.assumingMemoryBound(to: UInt8.self), count: n * n * 4))
    }
    return (bytes(colour), bytes(mask), n)
}

/// The body's colour and roughness textures, with the face projected onto its front.
func skins(look: Look, face: String, a: Double, b: Double, c: Double, e1: Double, e2: Double) -> (NSImage, NSImage) {
    let (W, H) = (4096, 2048)
    let (fc, fm, n) = faceImages(look: look, face: face)
    let base = look.body.usingColorSpace(.sRGB)!
    let bc = [base.redComponent, base.greenComponent, base.blueComponent].map { Double($0) * 255 }
    var colour = [UInt8](repeating: 255, count: W * H * 4)
    var rough = [UInt8](repeating: UInt8(look.roughness * 255), count: W * H)
    for i in 0..<(W * H) { colour[i * 4] = UInt8(bc[0]); colour[i * 4 + 1] = UInt8(bc[1]); colour[i * 4 + 2] = UInt8(bc[2]) }
    for ty in 0..<H {
        let u = -Double.pi / 2 + Double.pi * (1 - (Double(ty) + 0.5) / Double(H))
        var y = b * spow(sin(u), e1)
        let shrink = y < 0 ? 1 - 0.04 * (-y / b) : 1
        if y < 0 { y *= 0.92 }
        let gy = 128 - y
        guard gy > 90, gy < 170 else { continue }
        for tx in (W / 2)..<W {
            let v = -Double.pi + 2 * Double.pi * (Double(tx) + 0.5) / Double(W)
            let x = a * spow(cos(u), e1) * spow(cos(v), e2) * shrink
            let gx = 128 + x
            let px = Int(gx * 4), py = Int(gy * 4)
            guard px >= 0, px < n, py >= 0, py < n else { continue }
            let f = (py * n + px) * 4
            let alpha = Double(fc[f + 3]) / 255
            guard alpha > 0 else { continue }
            let t = (ty * W + tx) * 4
            for ch in 0..<3 {  // premultiplied over the body
                colour[t + ch] = UInt8(min(255, Double(fc[f + ch]) + bc[ch] * (1 - alpha)))
            }
            let eye = Double(fm[f + 3]) / 255
            rough[ty * W + tx] = UInt8((look.roughness * (1 - eye) + 0.14 * eye) * 255)
        }
    }
    func image(_ data: [UInt8], channels: Int) -> NSImage {
        let space = channels == 4 ? CGColorSpace(name: CGColorSpace.sRGB)! : CGColorSpaceCreateDeviceGray()
        let info = channels == 4 ? CGImageAlphaInfo.noneSkipLast.rawValue : CGImageAlphaInfo.none.rawValue
        let provider = CGDataProvider(data: Data(data) as CFData)!
        let cg = CGImage(width: W, height: H, bitsPerComponent: 8, bitsPerPixel: 8 * channels, bytesPerRow: W * channels,
                         space: space, bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil,
                         shouldInterpolate: true, intent: .defaultIntent)!
        return NSImage(cgImage: cg, size: NSSize(width: W, height: H))
    }
    return (image(colour, channels: 4), image(rough, channels: 1))
}

func render(look name: String, face: String, to url: URL) {
    guard let look = LOOKS[name] else { return }
    let scene = SCNScene()
    scene.background.contents = look.background
    scene.lightingEnvironment.contents = studio()
    scene.lightingEnvironment.intensity = 1.4

    // Grid units, centred: x 48…208, y 62…198 in 2D → a = 80, b = 68; depth c = 58.
    let (a, b, c, e1, e2) = (80.0, 68.0, 60.0, 0.86, 0.74)
    let pebble = SCNNode(geometry: body(a: a, b: b, c: c, e1: e1, e2: e2))
    let m = SCNMaterial()
    m.lightingModel = .physicallyBased
    m.diffuse.contents = look.body
    m.roughness.contents = look.roughness
    m.metalness.contents = 0.0
    m.clearCoat.contents = look.clearcoat
    m.clearCoatRoughness.contents = 0.15
    pebble.geometry!.materials = [m]
    scene.rootNode.addChildNode(pebble)

    // The face (eyes and blush) drawn flat in grid units, then projected onto the front, as a glaze: the colour, and
    // a roughness map that makes the eyes glossy.
    let (diffuse, rough) = skins(look: look, face: face, a: a, b: b, c: c, e1: e1, e2: e2)
    m.diffuse.contents = diffuse
    m.roughness.contents = rough

    // A slight three-quarter turn and a look down at it, as a figure on a table.
    pebble.eulerAngles = SCNVector3(0.06, -0.2 + (ProcessInfo.processInfo.environment["TURN"].flatMap(Double.init) ?? 0), 0)

    let key = SCNNode()
    key.light = SCNLight()
    key.light!.type = .directional
    key.light!.intensity = 900
    key.light!.color = NSColor(white: 1, alpha: 1)
    key.eulerAngles = SCNVector3(-0.7, -0.5, 0)
    scene.rootNode.addChildNode(key)
    let rim = SCNNode()
    rim.light = SCNLight()
    rim.light!.type = .directional
    rim.light!.intensity = 260
    rim.eulerAngles = SCNVector3(-0.3, 2.6, 0)
    scene.rootNode.addChildNode(rim)

    let camera = SCNNode()
    camera.camera = SCNCamera()
    camera.camera!.fieldOfView = 24
    camera.camera!.wantsHDR = true
    camera.camera!.wantsExposureAdaptation = false
    camera.camera!.exposureOffset = name == "stone" ? 0.1 : -0.25
    camera.camera!.zFar = 4000
    camera.position = SCNVector3(0, 34, 520)
    camera.look(at: SCNVector3(0, -4, 0))
    scene.rootNode.addChildNode(camera)

    let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
    renderer.scene = scene
    renderer.pointOfView = camera
    let image = renderer.snapshot(atTime: 0, with: CGSize(width: 900, height: 900), antialiasingMode: .multisampling4X)
    guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else { return }
    try? png.write(to: url)
}

try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
for look in looks {
    for face in faces {
        render(look: look, face: face, to: outDir.appendingPathComponent("\(look)-\(face).png"))
    }
}
print("wrote \(looks.count * faces.count) stills to \(outDir.path)")
