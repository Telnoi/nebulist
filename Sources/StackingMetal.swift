import Foundation
import Metal

/// The mean and single-pass sigma paths stream tiles through two shared Metal buffers.
final class StackingMetal {
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let device: MTLDevice

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        let options = MTLCompileOptions()
        options.fastMathEnabled = false
        guard let library = try? device.makeLibrary(source: Self.source, options: options),
              let function = library.makeFunction(name:"integrate"),
              let pipeline = try? device.makeComputePipelineState(function:function) else { return nil }
        self.device = device; self.queue = queue; self.pipeline = pipeline
    }

    private struct Config {
        let frames: UInt32
        let capacity: UInt32
        let count: UInt32
        let sigma: UInt32
        let low: Float
        let high: Float
    }
    private struct Slot {
        let samples: MTLBuffer
        let result: MTLBuffer
        var command: MTLCommandBuffer?
        var start: Int = 0
        var count: Int = 0
    }

    func run(sources: [UnsafePointer<Float>], weights: [Float], pixels: Int, plane: Int, drizzle: Bool, separateSupport: Bool = false,
             options: StackOptions, output: UnsafeMutablePointer<Float>,
             completedRange: ((Int, Int) -> Void)? = nil, progress: (Double)->Void) throws -> Bool {
        let n = sources.count
        let capacity = min(65536,max(32,8_000_000/(2*n)),pixels)
        var slots = [Slot]()
        for _ in 0..<2 {
            guard let input = device.makeBuffer(length:capacity*n*8,options:.storageModeShared),
                  let result = device.makeBuffer(length:capacity*5*4,options:.storageModeShared) else { return false }
            slots.append(Slot(samples:input,result:result,command:nil))
        }
        var completed = 0
        func collect(_ i: Int) throws {
            guard let command = slots[i].command else { return }
            command.waitUntilCompleted()
            if let error = command.error { throw error }
            let tile = slots[i]
            let src = tile.result.contents().assumingMemoryBound(to:Float.self)
            for c in 0..<5 {
                (output+c*pixels+tile.start).update(from:src+c*capacity,count:tile.count)
            }
            slots[i].command = nil
            completed += tile.count
            completedRange?(tile.start, tile.count)
            progress(Double(completed)/Double(pixels))
        }
        defer {
            for slot in slots { slot.command?.waitUntilCompleted() }
        }
        for (index,start) in stride(from:0,to:pixels,by:capacity).enumerated() {
            try Task.checkCancellation()
            let i = index % 2, count = min(capacity,pixels-start)
            try collect(i)
            let input = slots[i].samples.contents().assumingMemoryBound(to:SIMD2<Float>.self)
            DispatchQueue.concurrentPerform(iterations:min(n,8)) { worker in
                for frame in stride(from:worker,to:n,by:min(n,8)) {
                    let source = sources[frame], weight = weights[frame]
                    for j in 0..<count {
                        let p = start+j, v = source[p]
                        let w = weight*(drizzle ? source[pixels + (separateSupport ? p : p % plane)] : 1)
                        input[frame*capacity+j] = v.isFinite && w > 0 ? SIMD2(v,w) : .zero
                    }
                }
            }
            guard let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else { return false }
            var config = Config(frames:UInt32(n),capacity:UInt32(capacity),count:UInt32(count),
                                sigma:options.rejection == .sigma ? 1 : 0,low:Float(options.low),high:Float(options.high))
            encoder.setComputePipelineState(pipeline)
            encoder.setBuffer(slots[i].samples,offset:0,index:0)
            encoder.setBuffer(slots[i].result,offset:0,index:1)
            encoder.setBytes(&config,length:MemoryLayout<Config>.stride,index:2)
            let threads = min(128,pipeline.maxTotalThreadsPerThreadgroup)
            encoder.dispatchThreads(MTLSize(width:count,height:1,depth:1),threadsPerThreadgroup:MTLSize(width:threads,height:1,depth:1))
            encoder.endEncoding()
            command.commit()
            slots[i].command = command
            slots[i].start = start
            slots[i].count = count
        }
        try collect(0); try collect(1)
        return true
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct Config { uint frames, capacity, count, sigma; float low, high; };
    kernel void integrate(const device float2* samples [[buffer(0)]], device float* out [[buffer(1)]],
                          constant Config& p [[buffer(2)]], uint x [[thread_position_in_grid]]) {
        if (x >= p.count) return;
        float mean = 0, m2 = 0;
        uint n = 0;
        if (p.sigma != 0) {
            for (uint f = 0; f < p.frames; f++) {
                float2 s = samples[f*p.capacity+x];
                if (s.y <= 0) continue;
                n++;
                float d = s.x-mean;
                mean += d/float(n);
                m2 += d*(s.x-mean);
            }
        }
        float lowLimit = -INFINITY, highLimit = INFINITY;
        if (n >= 5) {
            float spread = max(sqrt(max(0.0f,m2/float(n-1))),max(1e-10f,abs(mean)*1e-6f));
            lowLimit = mean-p.low*spread; highLimit = mean+p.high*spread;
        }
        float sum = 0, weight = 0, coverage = 0, low = 0, high = 0;
        float2 nearest = 0;
        float distance = INFINITY;
        for (uint f = 0; f < p.frames; f++) {
            float2 s = samples[f*p.capacity+x];
            if (s.y <= 0) continue;
            float d = abs(s.x-(lowLimit+highLimit)*0.5f);
            if (d < distance) { nearest = s; distance = d; }
            if (s.x < lowLimit) low++;
            else if (s.x > highLimit) high++;
            else { sum += s.x*s.y; weight += s.y; coverage++; }
        }
        if (weight == 0 && nearest.y > 0) {
            sum = nearest.x*nearest.y; weight = nearest.y; coverage = 1; low = 0; high = 0;
        }
        out[x] = weight > 0 ? sum/weight : 0;
        out[p.capacity+x] = low;
        out[2*p.capacity+x] = high;
        out[3*p.capacity+x] = coverage;
        out[4*p.capacity+x] = weight;
    }
    """
}
