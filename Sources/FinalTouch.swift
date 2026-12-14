import SwiftUI

// RGB adjustments ported from PhotoCraft v0.24.6, crates/compose/src/adjust.
// See THIRD_PARTY_NOTICES.md for the MIT licence and table attribution.
struct FinalTouchParams: Codable, Equatable {
    var temperature = 0.0, tint = 0.0, vibrance = 0.0, saturation = 0.0
    var legacyVibrance = false
    var eightBit = false
    var brightness = 0.0, contrast = 0.0
    var legacyBrightness = false
    var shadows = SIMD3<Double>.zero
    var midtones = SIMD3<Double>.zero
    var highlights = SIMD3<Double>.zero
    var preserve = true
    var balanceActive: Bool { shadows != .zero || midtones != .zero || highlights != .zero }
    var summary: String {
        var labels = [String]()
        if temperature != 0 || tint != 0 || vibrance != 0 || saturation != 0 { labels.append(LS("Vibrance")) }
        if brightness != 0 || contrast != 0 { labels.append(LS("Brightness/Contrast")) }
        if balanceActive { labels.append(LS("Color Balance")) }
        return labels.joined(separator: " · ")
    }
}

struct FinalTouch {
    typealias RGB = SIMD3<Float>
    static func unit(_ x: Float) -> Float { min(1, max(0, x)) }

    // Response cubes have red varying fastest. The last interval ends at 255, not 256.
    struct Cube {
        let n: Int
        let colors: [RGB]

        func sample(_ c: RGB) -> RGB {
            let step = Float(256 / (n - 1))
            func coordinate(_ v: Float) -> Float {
                let x = unit(v) * 255
                let last = Float(n - 2) * step
                return x <= last ? x / step : Float(n - 2) + (x - last) / (255 - last)
            }
            let pos = RGB(coordinate(c.x), coordinate(c.y), coordinate(c.z))
            let low = SIMD3<Int>(min(n-2, Int(pos.x)), min(n-2, Int(pos.y)), min(n-2, Int(pos.z)))
            let start = (low.z * n + low.y) * n + low.x
            let f = pos - RGB(low)
            var a = 0, b = 1, d = 2
            if f[a] < f[b] { swap(&a, &b) }
            if f[b] < f[d] { swap(&b, &d) }
            if f[a] < f[b] { swap(&a, &b) }
            let strides = SIMD3<Int>(1,n,n*n)
            let end = start + 1 + n + n*n
            let first = colors[start] * (1-f[a]) + colors[start+strides[a]] * (f[a]-f[b])
            let last = colors[end-strides[d]] * (f[b]-f[d]) + colors[end] * f[d]
            return first + last
        }
    }

    struct Response {
        let level: Float
        let cube: Cube
    }

    static let responses: [[Response]] = {
        guard let url = Bundle.main.url(forResource: "FinalTouch", withExtension: "rgb"),
              let data = try? Data(contentsOf: url) else { return [] }
        let white = [1,5,10,25,40,50,60,75,90,100]
        let positive = [1,2,3,5,7,10,15,20,25,30,40,50,60,70,80,90,100]
        let negative = [1,3,10,25,50,75,90,100]
        var offset = 0
        var result = [[Response]]()
        for (index, levels) in [white,white,white,white,positive,negative,positive,negative].enumerated() {
            var run = [Response]()
            for level in levels {
                let n = index >= 4 || [25,50,100].contains(level) ? 33 : 17
                let end = offset + 3*n*n*n
                guard end <= data.count else { return [] }
                var colors = [RGB]()
                colors.reserveCapacity(n*n*n)
                for i in stride(from: offset, to: end, by: 3) {
                    colors.append(RGB(Float(data[i]), Float(data[i+1]), Float(data[i+2])) / 255)
                }
                run.append(Response(level: Float(level), cube: Cube(n: n, colors: colors)))
                offset = end
            }
            result.append(run)
        }
        return result
    }()

    static func stage(_ c: RGB, _ axis: Int, _ value: Double) -> RGB {
        guard value != 0, !responses.isEmpty else { return c }
        let run = responses[axis * 2 + (value < 0 ? 1 : 0)]
        let amount = min(100, Float(abs(value)))
        guard let i = run.firstIndex(where: { $0.level >= amount }) else { return c }
        let high = run[i].cube.sample(c)
        if amount == run[i].level { return high }
        let low = i == 0 ? c : run[i-1].cube.sample(c)
        let level: Float = i == 0 ? 0 : run[i-1].level
        return low + (high-low) * ((amount-level)/(run[i].level-level))
    }

    let p: FinalTouchParams
    let modern: Bool
    let cube: Cube?
    let tone: [Float]
    let balance: [Balance]

    init(_ params: FinalTouchParams, eightBit: Bool = false) {
        p = params
        let measured = eightBit && !params.legacyVibrance && ((params.vibrance != 0) != (params.saturation != 0))
        modern = measured
        if measured || params.temperature != 0 || params.tint != 0 {
            var colors = [RGB]()
            colors.reserveCapacity(35937)
            func level(_ i: Int) -> Float { Float(min(i*8,255))/255 }
            for b in 0...32 {
                for g in 0...32 {
                    for r in 0...32 {
                        var c = RGB(level(r),level(g),level(b))
                        c = Self.stage(c, 0, params.temperature)
                        c = Self.stage(c, 1, params.tint)
                        if measured {
                            c = Self.stage(c, 2, params.vibrance)
                            c = Self.stage(c, 3, params.saturation)
                        }
                        colors.append(c)
                    }
                }
            }
            cube = Cube(n: 33, colors: colors)
        } else { cube = nil }
        tone = Self.toneTable(params)
        balance = params.balanceActive ? (0..<3).map { Balance(params, $0) } : []
    }

    static func vibrance(_ rgb: RGB, _ params: FinalTouchParams) -> RGB {
        let v = Float(params.vibrance / 100), s = Float(params.saturation / 100)
        guard v != 0 || s != 0 else { return rgb }
        func decode(_ x: Float) -> Float { x <= 0.04045 ? x/12.92 : powf((x+0.055)/1.055, 2.4) }
        func encode(_ x: Float) -> Float {
            let y = unit(x)
            return y <= 0.0031308 ? 12.92*y : 1.055*powf(y,1/2.4)-0.055
        }
        var c = RGB(decode(rgb.x),decode(rgb.y),decode(rgb.z))
        let hi = c.max(), lo = c.min(), delta = hi-lo
        if v != 0 && hi > 0 && delta > 1e-9 {
            let t = 1-lo/hi
            let shape = t*(1-t)*(2-t+t*t)*hi*max(0,1-hi)
            let sat: Float, peak: Float
            if v < 0 {
                sat = t*(1+v/4)*(1+v-v*t*(1+t)/2)
                peak = hi+v*shape
            } else {
                var hue: Float
                if hi == c.x { hue = (c.y-c.z)/delta }
                else if hi == c.y { hue = 2+(c.z-c.x)/delta }
                else { hue = 4+(c.x-c.y)/delta }
                hue = hue < 0 ? (hue+6)*60 : hue*60
                let weight = hue < 45 ? unit((45-hue)/15) : unit((hue-300)/60)
                let amount = v*(1-weight)+0.64*powf(v,1.6)*weight
                let gain = (0.5001*amount+0.0887*amount*amount)*powf(t,0.4374)*powf(1-t,0.7573)
                let boost = gain*expf((-0.8113+0.5154*amount+2.8026*(1-t))*max(0,1-hi))
                sat = min(1,t*(1+boost))
                peak = hi+v*shape/4
            }
            let floor = peak*(1-sat)
            c = floor + (c-lo)*((peak-floor)/delta)
        }
        if s != 0 {
            let gray = 0.288*c.x+0.712*c.y
            c = gray + (1+s)*(c-gray)
        }
        return RGB(encode(c.x),encode(c.y),encode(c.z))
    }

    static func hermite(_ t: Float, _ low: Float, _ high: Float, _ left: Float, _ right: Float) -> Float {
        let square = t*t, cube = square*t
        let ends = (2*cube-3*square+1)*low + (3*square-2*cube)*high
        return ends + (cube-2*square+t)*left + (cube-square)*right
    }

    static func raised(_ x: Float, _ b: Float) -> Float {
        let knee: Float = 126/255
        let slope = powf(1.375,b/50), end = 1/(1+0.084*b)
        let pivot = knee/slope, span = 1-pivot
        let alpha = slope*span/(1-knee), beta = end*span/(1-knee)
        let t = unit((x-pivot)/span)
        let y: Float
        if x <= pivot { y = min(knee,slope*x) }
        else if alpha*alpha+beta*beta <= 9 { y = hermite(t,knee,1,span*slope,span*end) }
        else { y = 1-(1-knee)*powf(1-t,alpha) }
        guard b > 109.5 else { return unit(y) }
        let x1: Float = 52/255, x2: Float = 168/255, d: Float = 0.4/255
        func tail(_ u: Float) -> Float { 1-d*(expf((1-u)/0.131)-1) }
        let target: Float
        if x <= x1 { target = 2.585*x }
        else if x >= x2 { target = tail(x) }
        else {
            let m = d/0.131*expf((1-x2)/0.131)
            target = hermite((x-x1)/(x2-x1),2.585*x1,tail(x2),(x2-x1)*2.585,(x2-x1)*m)
        }
        let held = min(y,target)
        return unit(held + (b-109.5)/40.5*(target-held))
    }

    static func toneTable(_ p: FinalTouchParams) -> [Float] {
        let b = Float(p.brightness), contrast = Float(p.contrast)
        guard b != 0 || contrast != 0 else { return [] }
        let inverse = b < 0 && !p.legacyBrightness ? (0..<16384).map { raised(Float($0)/16383,-b) } : []
        var j = 0
        var table = [Float]()
        for i in 0..<4096 {
            var x = Float(i)/4095
            if p.legacyBrightness {
                let pivot: Float = 128/255
                let k = min(99,contrast)/100
                if k >= 0 { x = (x+b/255-pivot)/(1-k)+pivot }
                else { x = (x-pivot)*(1+k)+pivot+b/255 }
            } else {
                if b > 0 { x = raised(x,b) }
                if b < 0 {
                    while j+2 < inverse.count && inverse[j+1] < x { j += 1 }
                    let width = inverse[j+1]-inverse[j]
                    x = (Float(j)+(width > 0 ? unit((x-inverse[j])/width) : 0))/16383
                }
                let k = contrast/128
                let half = hermite(2*min(x,1-x),0,0.5,(1-k)/2,(1+k)/2)
                x = x <= 0.5 ? half : 1-half
            }
            table.append(unit(x))
        }
        return table
    }

    struct Balance {
        let black: Float, white: Float, exponent: Float, knee: Float, slope: Float
        init(_ p: FinalTouchParams, _ channel: Int) {
            let s = p.shadows, m = p.midtones, h = p.highlights
            let mid: Double
            if p.preserve {
                black = Float(s.max()-s[channel])/255
                white = 1-Float(h[channel]-h.min())/255
                mid = m[channel]-(m.max()+m.min())/2
            } else {
                black = Float(max(0,-s[channel]))/255
                white = 1-Float(max(0,h[channel]))/255
                mid = m[channel]+(s[channel]+h[channel])/2
            }
            let gamma = exp2f(Float(mid)/100)
            exponent = 1/gamma
            slope = exp2f(gamma)
            knee = gamma > 1 ? min(1,2*powf(slope,1/(exponent-1))) : 0
        }

        func apply(_ value: Float) -> Float {
            if value >= white { return 1 }
            if value <= black { return 0 }
            let u = (value-black)/(white-black)
            guard u < knee else { return powf(u,exponent) }
            let y = powf(knee,exponent)
            return FinalTouch.unit(FinalTouch.hermite(u/knee,0,y,knee*slope,exponent*y))
        }
    }

    func pixel(_ input: RGB) -> RGB {
        var c = cube?.sample(input) ?? input
        if !modern { c = Self.vibrance(c,p) }
        for i in 0..<3 {
            if !tone.isEmpty {
                let x = Self.unit(c[i])*4095
                let j = min(4094,Int(x))
                c[i] = tone[j]+(x-Float(j))*(tone[j+1]-tone[j])
            }
            if !balance.isEmpty { c[i] = balance[i].apply(c[i]) }
        }
        return c
    }

    static func apply(_ image: AstroImage, _ params: FinalTouchParams) -> AstroImage {
        guard !params.summary.isEmpty else { return image }
        let engine = FinalTouch(params, eightBit: params.eightBit)
        let n = image.planeSize, rgb = image.channels >= 3
        var output = image
        output.pixels.withUnsafeMutableBufferPointer { buffer in
            guard let ptr = buffer.baseAddress else { return }
            Par.ranges(n) { range in
                for i in range {
                    let red = ptr[i]
                    let input = rgb ? RGB(red,ptr[n+i],ptr[2*n+i]) : RGB(repeating: red)
                    guard input.x.isFinite && input.y.isFinite && input.z.isFinite else { continue }
                    let color = engine.pixel(input)
                    ptr[i] = color.x
                    if rgb {
                        ptr[n+i] = color.y
                        ptr[2*n+i] = color.z
                    }
                }
            }
        }
        return output
    }
}

extension FinalTouch {
    static func whiteBalance(_ pixel: RGB, _ params: FinalTouchParams) -> (Double, Double) {
        var best = (Double.infinity, Int.max)
        var result = (0.0, 0.0)
        let modern = params.eightBit && !params.legacyVibrance && ((params.vibrance != 0) != (params.saturation != 0))
        for temperature in -100...100 {
            let warm = stage(pixel, 0, Double(temperature))
            for tint in -100...100 {
                let tinted = stage(warm, 1, Double(tint))
                let c = modern ? stage(stage(tinted, 2, params.vibrance), 3, params.saturation) : vibrance(tinted, params)
                let key = (Double(((c.max()-c.min())*255000).rounded()), abs(temperature)+abs(tint))
                if key < best {
                    best = key
                    result = (Double(temperature), Double(tint))
                }
            }
        }
        return result
    }
}

struct FinalTouchDialog: View {
    @EnvironmentObject var proc: Processor
    @State private var params = FinalTouchParams()
    @State private var base: AstroImage?
    @State private var before: CGImage?
    @State private var after: CGImage?
    @State private var applying = false
    @State private var computing = false
    @State private var picking = false
    @State private var revision = -1

    private func slider(_ label: String, _ binding: Binding<Double>, _ range: ClosedRange<Double> = -100...100) -> some View {
        ValueRow(label: label, value: Binding(get: { binding.wrappedValue }, set: { binding.wrappedValue = $0.rounded() }),
                 range: range, digits: 0, labelWidth: 105)
    }

    @ViewBuilder private func balance(_ name: String, _ values: Binding<SIMD3<Double>>) -> some View {
        Text(LS(name)).font(.subheadline.bold()).foregroundStyle(.secondary)
        slider("Cyan · Red", values.x)
        slider("Magenta · Green", values.y)
        slider("Yellow · Blue", values.z)
    }

    @ViewBuilder private var controls: some View {
        SectionTitle("Vibrance")
        Group {
            slider("Temperature", $params.temperature)
            slider("Tint", $params.tint)
            slider("Vibrance", $params.vibrance)
            slider("Saturation", $params.saturation)
            Button { picking.toggle() } label: {
                Label(picking ? LS("Click a neutral point…") : LS("White balance"), systemImage: "eyedropper")
            }
            IToggle("8-bit vibrance response", isOn: $params.eightBit,
                    info: "Use PhotoCraft’s measured RGB/8 response when only Vibrance or Saturation is active. The default matches RGB/16. Processing keeps floating-point precision.")
            IToggle("Use Legacy", isOn: $params.legacyVibrance,
                    info: "Use the linear-light vibrance and saturation algorithm. RGB/16 already uses this method.")
                .disabled(!params.eightBit)
        }.disabled(base?.channels != 3)
        SectionTitle("Brightness/Contrast")
        slider("Brightness", $params.brightness, params.legacyBrightness ? -100...100 : -150...150)
        slider("Contrast", $params.contrast, params.legacyBrightness ? -100...100 : -50...100)
        IToggle("Use Legacy", isOn: $params.legacyBrightness,
                info: "Switch to linear brightness and contrast around middle gray.")
            .onChange(of: params.legacyBrightness) { legacy in
                if legacy { params.brightness = min(100, max(-100, params.brightness)) }
                if !legacy { params.contrast = max(-50,params.contrast) }
            }
        SectionTitle("Color Balance")
        Group {
            balance("Shadows", $params.shadows)
            balance("Midtones", $params.midtones)
            balance("Highlights", $params.highlights)
            IToggle("Preserve Luminosity", isOn: $params.preserve,
                    info: "Balance the channel corrections relative to each other to reduce changes in brightness.")
        }.disabled(base?.channels != 3)
    }

    var body: some View {
        ToolDialogFrame(title: "Finaltouch", subtitle: LS("Vibrance → Brightness/Contrast → Color Balance"),
                        before: before, after: after, computing: computing, tool: .finalTouch, applying: applying,
                        onUndo: { perform { await proc.undo(.finalTouch) } },
                        onRedo: { perform { await proc.redo(.finalTouch) } },
                        onReset: { params = FinalTouchParams(); picking = false },
                        onApply: {
                            let current = params
                            guard !current.summary.isEmpty, revision == proc.revision else { return }
                            perform { _ = await proc.apply(.finalTouch(current)) }
                        }) {
            EmptyView()
        } controls: { controls }
        .picking(picking, cancel: { picking = false }) { point in
            picking = false
            guard let base, base.channels == 3 else { return }
            let x = min(base.width-1, Int(point.x * CGFloat(base.width)))
            let y = min(base.height-1, Int(point.y * CGFloat(base.height)))
            let i = y * base.width + x, n = base.planeSize
            let pixel = SIMD3(base.pixels[i],base.pixels[n+i],base.pixels[2*n+i])
            let current = params
            let source = revision
            Task {
                let pair = await Task.detached { FinalTouch.whiteBalance(pixel, current) }.value
                guard revision == source, params == current else { return }
                params.temperature = pair.0
                params.tint = pair.1
            }
        }
        .task(id: proc.revision) {
            let source = proc.revision
            let image = await proc.dialogImage()
            let bitmap = await renderPlain(image)
            guard !Task.isCancelled, source == proc.revision else { return }
            base = image
            before = bitmap
            after = bitmap
            revision = source
        }
        .task(id: RevKey(params: params, rev: revision)) {
            computing = false
            guard let base, !params.summary.isEmpty else { after = before; return }
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled else { return }
            computing = true
            let current = params
            let bitmap = await Task.detached { Preview.render(FinalTouch.apply(base,current), display: .none) }.value
            guard !Task.isCancelled else { return }
            after = bitmap
            computing = false
        }
    }

    private func perform(_ action: @escaping () async -> Void) {
        applying = true
        picking = false
        Task {
            await action()
            params = FinalTouchParams()
            applying = false
        }
    }
}
