import UIKit
import Metal
import QuartzCore

final class MetalLiveInkView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metal: CAMetalLayer { layer as! CAMetalLayer }
    private struct Vertex {
        var xyuv: SIMD4<Float>
        var shape: SIMD4<Float>
    }
    private struct Uniforms {
        var transform = SIMD4<Float>()
        var color = SIMD4<Float>()
        var style = SIMD4<Float>()
    }
    private static let resources: (MTLDevice,MTLCommandQueue,MTLRenderPipelineState)? = {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        var library = device.makeDefaultLibrary()
        if library?.makeFunction(name:"inkVertex") == nil {
            library = try? device.makeLibrary(source:source,options:nil)
        }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library?.makeFunction(name:"inkVertex")
        d.fragmentFunction = library?.makeFunction(name:"inkFragment")
        guard d.vertexFunction != nil, d.fragmentFunction != nil else { return nil }
        let target = d.colorAttachments[0]!
        target.pixelFormat = .bgra8Unorm
        // Union coverage within this stroke, then apply opacity once to the layer.
        target.isBlendingEnabled = true
        target.rgbBlendOperation = .max
        target.alphaBlendOperation = .max
        target.destinationRGBBlendFactor = .one
        target.destinationAlphaBlendFactor = .one
        guard let pipeline = try? device.makeRenderPipelineState(descriptor:d) else { return nil }
        return (device,queue,pipeline)
    }()
    private var stream = InkStream()
    private var committedBuffer: MTLBuffer?
    private var count = 0
    private var tail = [Vertex]()
    private var availableTails = [MTLBuffer]()
    private var uniforms = Uniforms()
    private var link: CADisplayLink?
    var fallback: (() -> Void)?

    func stopScheduling() {
        link?.invalidate()
        link = nil
    }

    func clear() {
        stopScheduling()
        isHidden = true
        committedBuffer = nil
        count = 0
        stream = InkStream()
        tail.removeAll(keepingCapacity:true)
    }

    private static func strip(_ points:[InkPoint], _ widths:[Double], padding:Double, into out:inout [Vertex]) {
        for i in 0..<max(1,points.count-1) {
            let j = min(i+1,points.count-1)
            let a = points[i], b = points[j]
            let len = hypot(b.x-a.x,b.y-a.y)
            let c = len > 0 ? (b.x-a.x)/len : 1
            let s = len > 0 ? (b.y-a.y)/len : 0
            let r = max(widths[i],widths[j])*0.5 + padding
            let shape = SIMD4<Float>(Float(len),Float(widths[i]/2),Float(widths[j]/2),0)
            func vertex(_ x:Double,_ y:Double) -> Vertex {
                Vertex(xyuv:SIMD4(Float(a.x+c*x-s*y),Float(a.y+s*x+c*y),Float(x),Float(y)),shape:shape)
            }
            let first = vertex(-r,-r), last = vertex(len+r,r)
            // Degenerate triangles separate adjacent round-ended segments.
            out.append(first)
            out.append(first)
            out.append(vertex(-r,r))
            out.append(vertex(len+r,-r))
            out.append(last)
            out.append(last)
        }
    }

    func update(_ stroke:InkStroke, predictions:[InkPoint], area:CGRect, density:CGFloat,
                origin:CGPoint, sx:CGFloat, sy:CGFloat) -> Bool {
        guard let (device,_,_) = Self.resources, !area.isEmpty,
              max(area.width,area.height)*density <= 4096 else { return false }
        if metal.device == nil {
            metal.device = device
            metal.isOpaque = false
            metal.maximumDrawableCount = 2
            metal.presentsWithTransaction = true
            metal.framebufferOnly = true
            metal.pixelFormat = .bgra8Unorm
            metal.colorspace = CGColorSpace(name:CGColorSpace.sRGB)
        }
        frame = area
        let size = CGSize(width:ceil(area.width*density),height:ceil(area.height*density))
        if metal.drawableSize != size { metal.drawableSize = size }
        let color = UIColor(cgColor:stream.color(stroke))
        var r:CGFloat = 0, g:CGFloat = 0, b:CGFloat = 0, a:CGFloat = 0
        guard color.getRed(&r,green:&g,blue:&b,alpha:&a) else { return false }
        alpha = a
        uniforms.color = SIMD4(Float(r),Float(g),Float(b),1)
        uniforms.style.x = stroke.tool == .inkFeather ? 1 : 0
        uniforms.transform = SIMD4(Float(2*sx/area.width),Float(-2*sy/area.height),
                                    Float(2*(origin.x-area.minX)/area.width-1),
                                    Float(1-2*(origin.y-area.minY)/area.height))
        let padding = Double(1.5/(density*min(sx,sy)))
        var added = [Vertex]()
        tail.removeAll(keepingCapacity:true)
        stream.mesh(stroke,predictions:predictions,append:{ points,widths in
            Self.strip(points,widths,padding:padding,into:&added)
        },tail:{ points,widths in
            Self.strip(points,widths,padding:padding,into:&self.tail)
        })
        if !added.isEmpty {
            let bytes = count * MemoryLayout<Vertex>.stride
            let needed = bytes + added.count * MemoryLayout<Vertex>.stride
            if needed > (committedBuffer?.length ?? 0) {
                guard let next = device.makeBuffer(length:max(65536,needed*2),options:.storageModeShared) else { return false }
                if let old = committedBuffer { memcpy(next.contents(),old.contents(),bytes) }
                committedBuffer = next
            }
            added.withUnsafeBytes { raw in
                committedBuffer!.contents().advanced(by:bytes).copyMemory(from:raw.baseAddress!,byteCount:raw.count)
            }
            count += added.count
        }
        if link == nil {
            let tick = CADisplayLink(target:self,selector:#selector(presentFrame))
            let hz = Float(window?.screen.maximumFramesPerSecond ?? 60)
            tick.preferredFrameRateRange = CAFrameRateRange(minimum:min(60,hz),maximum:hz,preferred:hz)
            tick.add(to:.main,forMode:.common)
            link = tick
        }
        return true
    }

    @objc private func presentFrame() {
        link?.invalidate()
        link = nil
        guard let (device,queue,pipeline) = Self.resources, !tail.isEmpty,
              let command = queue.makeCommandBuffer(), let drawable = metal.nextDrawable() else {
            clear()
            fallback?()
            return
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0,0,0,0)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor:pass) else {
            clear()
            fallback?()
            return
        }
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&uniforms,length:MemoryLayout<Uniforms>.stride,index:1)
        encoder.setFragmentBytes(&uniforms,length:MemoryLayout<Uniforms>.stride,index:1)
        if let committedBuffer {
            encoder.setVertexBuffer(committedBuffer,offset:0,index:0)
            encoder.drawPrimitives(type:.triangleStrip,vertexStart:0,vertexCount:count)
        }
        // A submitted buffer is immutable until the GPU finishes consuming it.
        let bytes = tail.count * MemoryLayout<Vertex>.stride
        if bytes < 4096 {
            tail.withUnsafeBytes { encoder.setVertexBytes($0.baseAddress!, length: bytes, index: 0) }
        } else {
            let slot = availableTails.firstIndex { $0.length >= bytes }
            guard let buffer = slot.map({ availableTails.remove(at: $0) }) ??
                    device.makeBuffer(length: max(32768,bytes), options: .storageModeShared) else {
                encoder.endEncoding()
                clear()
                fallback?()
                return
            }
            tail.withUnsafeBytes { buffer.contents().copyMemory(from: $0.baseAddress!, byteCount: bytes) }
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            command.addCompletedHandler { [weak self] _ in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.availableTails.count < 3 else { return }
                    self.availableTails.append(buffer)
                }
            }
        }
        encoder.drawPrimitives(type:.triangleStrip,vertexStart:0,vertexCount:tail.count)
        encoder.endEncoding()
        // Pair the first visible drawable and layer visibility atomically.
        command.commit()
        command.waitUntilScheduled()
        drawable.present()
        isHidden = false
    }

    private static let source = """
#include <metal_stdlib>
using namespace metal;
struct InkVertex { float4 xyuv; float4 shape; };
struct Uniforms { float4 transform; float4 color; float4 style; };
struct Raster { float4 position [[position]]; float2 uv; float4 shape; float2 page; };
vertex Raster inkVertex(uint i [[vertex_id]], device const InkVertex *v [[buffer(0)]],
                        constant Uniforms &u [[buffer(1)]]) {
    float2 p = v[i].xyuv.xy;
    return {float4(p*u.transform.xy + u.transform.zw, 0, 1), v[i].xyuv.zw, v[i].shape, p};
}
fragment float4 inkFragment(Raster in [[stage_in]], constant Uniforms &u [[buffer(1)]]) {
    float x = clamp(in.uv.x, 0.0f, in.shape.x);
    float radius = mix(in.shape.y,in.shape.z,x/max(in.shape.x,0.0001f));
    float d = length(in.uv-float2(x,0))-radius;
    float a = saturate(0.5f-d/max(fwidth(d),0.00001f));
    if (u.style.x > 0.5f) {
        float2 cell = floor(in.page*float2(3,7));
        float grain = fract(sin(dot(cell,float2(12.9898f,78.233f)))*43758.54f);
        a *= 1.0f-0.13f*grain;
    }
    return float4(u.color.rgb*a,a);
}
"""
}
