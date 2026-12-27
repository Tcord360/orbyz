import MetalKit
import SwiftUI

/// A sphere of glowing dots, drawn on the GPU.
final class OrbRenderer: NSObject, MTKViewDelegate {
    static let particles = 20000
    struct Uniforms { var time: Float, energy: Float, pixels: Float, count: Float, mono: Float, weight: Float }

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    /// 0 is calm, 1 is lively. Eased every frame, so changes never jump.
    var targetEnergy: Float = 0.3
    /// While someone talks: how loud, asked for every frame so SwiftUI has nothing to redraw.
    var live: (() -> Double)?
    /// Black and white, bolder dots and a set number of them: used for the logo.
    var mono: Float = 0, weight: Float = 1, fixedCount: Int?
    private var energy: Float = 0, time: Float = 0
    private var last = CACurrentMediaTime()

    override init() { fatalError("use make()") }
    private init(_ d: MTLDevice, _ q: MTLCommandQueue, _ p: MTLRenderPipelineState) { device = d; queue = q; pipeline = p }

    static func make() -> OrbRenderer? {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue(),
              let lib = try? d.makeLibrary(source: shader, options: nil) else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = lib.makeFunction(name: "orbVertex")
        desc.fragmentFunction = lib.makeFunction(name: "orbFragment")
        let c = desc.colorAttachments[0]!
        c.pixelFormat = .bgra8Unorm
        c.isBlendingEnabled = true // light adds up where dots overlap
        c.sourceRGBBlendFactor = .one; c.destinationRGBBlendFactor = .one
        c.sourceAlphaBlendFactor = .one; c.destinationAlphaBlendFactor = .one
        guard let p = try? d.makeRenderPipelineState(descriptor: desc) else { return nil }
        return OrbRenderer(d, q, p)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    func draw(in view: MTKView) {
        let now = CACurrentMediaTime(), dt = Float(min(now - last, 0.05))
        last = now
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable, let cb = queue.makeCommandBuffer() else { return }
        if let live { targetEnergy = Float(0.35 + live() * 0.65) }
        step(dt)
        // Slow drifting looks the same at 30 pictures a second and costs half. Lively moments get 60.
        let lively = max(targetEnergy, energy) > 0.5 && view.bounds.width > 150 && !ProcessInfo.processInfo.isLowPowerModeEnabled
        let rate = lively ? 60 : 30
        if view.preferredFramesPerSecond != rate { view.preferredFramesPerSecond = rate }
        encode(cb, pass, pixels: Float(view.drawableSize.width))
        cb.present(drawable); cb.commit()
    }

    func step(_ dt: Float) {
        energy += (targetEnergy - energy) * (1 - exp(-dt * 4))
        time += dt * (0.35 + energy * 0.9)
    }

    func encode(_ cb: MTLCommandBuffer, _ pass: MTLRenderPassDescriptor, pixels: Float) {
        let n = fixedCount ?? Int(min(Float(Self.particles), max(1200, pixels * pixels * 0.045)))
        var u = Uniforms(time: time, energy: energy, pixels: pixels, count: Float(n), mono: mono, weight: weight)
        guard let e = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        e.setRenderPipelineState(pipeline)
        e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        e.drawPrimitives(type: .point, vertexStart: 0, vertexCount: n)
        e.endEncoding()
    }

    /// One still frame, for tests. Also returns the average GPU time in milliseconds.
    func still(size: Int, at seconds: Float, energy e: Float) -> (CGImage, Double)? {
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: size, height: size, mipmapped: false)
        td.usage = .renderTarget; td.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: td) else { return nil }
        targetEnergy = e; energy = e; time = seconds
        var gpu = 0.0
        for _ in 0..<30 {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = tex; pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            guard let cb = queue.makeCommandBuffer() else { return nil }
            encode(cb, pass, pixels: Float(size)); cb.commit(); cb.waitUntilCompleted()
            gpu += cb.gpuEndTime - cb.gpuStartTime
        }
        var bytes = [UInt8](repeating: 0, count: size * size * 4)
        tex.getBytes(&bytes, bytesPerRow: size * 4, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        let ctx = CGContext(data: &bytes, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info)
        return ctx?.makeImage().map { ($0, gpu / 30 * 1000) }
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct U { float time, energy, pixels, count, mono, weight; };
    struct V { float4 pos [[position]]; float size [[point_size]]; float3 color; float alpha; };

    static float hash(float n) { return fract(sin(n * 12.9898) * 43758.5453); }
    static float hash3(float3 p) { p = fract(p * 0.3183099 + 0.1); p *= 17.0; return fract(p.x * p.y * p.z * (p.x + p.y + p.z)); }
    static float noise(float3 x) {
        float3 i = floor(x), f = fract(x); f = f * f * (3 - 2 * f);
        return mix(mix(mix(hash3(i), hash3(i + float3(1,0,0)), f.x), mix(hash3(i + float3(0,1,0)), hash3(i + float3(1,1,0)), f.x), f.y),
                   mix(mix(hash3(i + float3(0,0,1)), hash3(i + float3(1,0,1)), f.x), mix(hash3(i + float3(0,1,1)), hash3(i + float3(1,1,1)), f.x), f.y), f.z);
    }

    vertex V orbVertex(uint id [[vertex_id]], constant U &u [[buffer(0)]]) {
        // Even spread of dots over a sphere.
        float i = float(id) + 0.5, y = 1 - 2 * i / u.count, r = sqrt(max(0.0, 1 - y * y)), a = i * 2.39996323;
        float3 p = float3(cos(a) * r, y, sin(a) * r);
        float s = u.time * 0.22, c = cos(s), d = sin(s);
        p = float3(p.x * c + p.z * d, p.y, p.z * c - p.x * d);
        float tilt = 0.45; p = float3(p.x, p.y * cos(tilt) - p.z * sin(tilt), p.y * sin(tilt) + p.z * cos(tilt));

        // Folds that travel over the surface: broad waves plus sharp ridges.
        float3 q = p * 2.1 + float3(0, u.time * 0.35, u.time * 0.2);
        float broad = noise(q) - 0.5;
        float ridge = 1 - abs(2 * noise(q * 2.0 + 7.3) - 1);
        ridge = ridge * ridge * ridge;
        float amp = 0.10 + 0.13 * u.energy;
        float h1 = hash(float(id)), h2 = hash(float(id) + 91.7);
        // A few dots drift off the edge like spray.
        float spray = pow(h1, 9.0) * (0.13 + 0.16 * u.energy) * (0.6 + 0.4 * sin(u.time * 1.7 + h2 * 6.283));
        float radius = 0.74 * (1 + amp * broad + amp * 0.55 * ridge + spray);
        float3 w = p * radius;

        float rim = 1 - abs(p.z);
        float edge = pow(rim, 3.2);
        float t = clamp(0.5 - w.y / 1.5, 0.0, 1.0); // 0 at the top, 1 at the bottom
        float3 blue = float3(0.42, 0.58, 1.0), violet = float3(0.52, 0.32, 0.85), pink = float3(1.0, 0.42, 0.60), orange = float3(1.0, 0.56, 0.27);
        float3 col = t < 0.33 ? mix(blue, violet, smoothstep(0.05, 0.33, t))
                   : t < 0.62 ? mix(violet, pink, smoothstep(0.33, 0.58, t)) : mix(pink, orange, smoothstep(0.62, 0.92, t));
        col = mix(col, float3(1, 0.93, 0.92), edge * h2 * 0.55);

        float bright = 0.19 + 0.26 * ridge + 0.85 * edge;
        bright *= p.z < 0 ? 0.55 : 1.0;
        bright *= 0.85 + 0.35 * u.energy;
        bright *= 1 + 1.3 * (1 - smoothstep(140.0, 420.0, u.pixels)); // small orbs have fewer dots, so each shines more
        float size = u.pixels / 600 * (1.9 + 1.0 * h2);
        if (h1 > 0.9985 && p.z > 0.25) { // stars inside
            col = float3(0.85, 0.93, 1); size *= 1.9;
            bright = 0.55 + 0.45 * sin(u.time * 2.5 + h2 * 40);
        }
        col = mix(col, float3(1), u.mono);
        size *= u.weight;
        V o;
        float persp = 1 / (1 - w.z * 0.12);
        o.pos = float4(w.xy * persp, 0, 1);
        o.size = max(1.3, size);
        o.color = col; o.alpha = clamp(bright, 0.0, 1.0);
        return o;
    }

    fragment float4 orbFragment(V in [[stage_in]], float2 pc [[point_coord]]) {
        float m = 1 - smoothstep(0.25, 0.5, length(pc - 0.5));
        float a = in.alpha * m;
        return float4(in.color * a, a);
    }
    """
}

struct OrbView: NSViewRepresentable {
    var energy: Double
    var running = true
    var live: (() -> Double)?

    final class Holder { let renderer = OrbRenderer.make() }
    func makeCoordinator() -> Holder { Holder() }

    func makeNSView(context: Context) -> MTKView {
        let v = MTKView(frame: .zero, device: context.coordinator.renderer?.device)
        v.colorPixelFormat = .bgra8Unorm
        v.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        v.layer?.isOpaque = false
        v.preferredFramesPerSecond = 60
        v.delegate = context.coordinator.renderer
        v.setAccessibilityElement(false)
        return v
    }

    func updateNSView(_ v: MTKView, context: Context) {
        context.coordinator.renderer?.targetEnergy = Float(energy)
        context.coordinator.renderer?.live = live
        v.isPaused = !running // costs nothing while hidden
    }
}
