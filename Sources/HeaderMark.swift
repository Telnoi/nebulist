import SwiftUI

/// The small constellation on the right of the window's top bar: one star per workflow step, joined by
/// thin lines, faint on the left and brighter to the right, followed by the version number.
/// The star of the step in view grows (within 2 s) and drifts gently; the lines attached to it follow.
/// Moving to another step settles that star back and glides the highlight along the chain to the new one,
/// passing the steps in between. Drawn in code so it stays sharp at any scale.
struct HeaderMark: View {
    /// Index of the workflow step in view (0 = first step).
    var step: Int
    @Environment(\.colorScheme) private var scheme

    /// Where the highlight glides from and to, and when it set off.
    @State private var from: Double = 0
    @State private var to: Int = 0
    @State private var start = Date.distantPast
    @State private var duration: Double = 1
    /// When the last shooting star set off (after a long run), and its path.
    @State private var meteorStart = Date.distantPast
    @State private var meteorPath: (CGPoint, CGPoint) = (.zero, .zero)
    @AppStorage("shootingStar") private var shootingStar = true
    private static let meteorDuration = 1.1

    /// x, y (in a 200 × 28 box), radius, colour index (0 blue, 1 violet, 2 cyan, 3 white): one per step.
    static let dots: [(CGFloat, CGFloat, CGFloat, Int)] = [
        (6, 18, 1.1, 0), (20, 9, 1.5, 1), (33, 20, 1.1, 0), (47, 7, 1.8, 2),
        (60, 16, 1.2, 1), (73, 22, 1.0, 0), (87, 11, 1.7, 3), (101, 19, 1.2, 2),
        (115, 6, 1.4, 1), (129, 15, 1.1, 0), (143, 21, 2.1, 3), (158, 10, 1.3, 2),
        (173, 18, 1.5, 1), (190, 8, 1.1, 3)
    ]
    /// Extra links between stars that are not neighbours in the chain (never the first star, which hangs
    /// on its one line only).
    static let links: [(Int, Int)] = [(1, 3), (4, 6), (6, 8), (9, 11), (10, 12)]

    private var palette: [Color] {
        scheme == .dark
            ? [Color(red: 0.60, green: 0.72, blue: 1.00), Color(red: 0.73, green: 0.65, blue: 1.00),
               Color(red: 0.50, green: 0.85, blue: 1.00), Color(red: 0.91, green: 0.94, blue: 1.00)]
            : [Color(red: 0.29, green: 0.36, blue: 0.77), Color(red: 0.48, green: 0.36, blue: 0.84),
               Color(red: 0.16, green: 0.56, blue: 0.79), Color(red: 0.29, green: 0.36, blue: 0.77)]
    }
    private var lineColour: Color {
        scheme == .dark ? Color(red: 0.60, green: 0.72, blue: 1.00) : Color(red: 0.35, green: 0.44, blue: 0.84)
    }

    private var clampedStep: Int { Self.clamp(step) }
    private static func clamp(_ s: Int) -> Int { min(max(s, 0), dots.count - 1) }

    var body: some View {
        HStack(spacing: 10) {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { tl in
                constellation(at: tl.date)
            }
            .frame(width: 200, height: 28)
            Text(Credits.shortVersion)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(LS("Nebulist version {0}, step {1} of {2}", Credits.shortVersion, clampedStep + 1, Self.dots.count))
        .help(LS("Nebulist {0}", Credits.shortVersion))
        .onAppear {
            from = Double(clampedStep); to = clampedStep; start = .distantPast
        }
        .onReceive(NotificationCenter.default.publisher(for: .nebulistLongRunDone).receive(on: RunLoop.main)) { _ in
            // one at a time: a process that ends right after another (or an Apply after its preview) adds none
            guard shootingStar, Date().timeIntervalSince(meteorStart) > Self.meteorDuration + 0.8 else { return }
            // from somewhere along the top towards the lower left, a little different each time
            let x0 = CGFloat.random(in: 120...195), drop = CGFloat.random(in: 14...20)
            meteorPath = (CGPoint(x: x0, y: 3), CGPoint(x: x0 - 70, y: 3 + drop))
            meteorStart = Date()
        }
        .onChange(of: step) { newStep in
            // the new step from the change itself: `self.step` can still hold the previous one here,
            // which sent the highlight back to the step just left
            let now = Date()
            from = focus(at: now)            // carry on from wherever the glide is now
            to = Self.clamp(newStep)
            start = now
            // one step: about 1.2 s; further jumps glide a little longer, never more than 2 s
            duration = min(2.0, 1.2 + 0.12 * abs(Double(to) - from))
        }
    }

    /// Where the highlight is along the chain (a star index, fractional while gliding).
    private func focus(at date: Date) -> Double {
        // never show another star than the step in view once a glide is over (e.g. after the toolbar
        // was rebuilt and missed a change)
        if to != clampedStep && date.timeIntervalSince(start) >= duration { return Double(clampedStep) }
        let t = min(1, max(0, date.timeIntervalSince(start) / max(0.01, duration)))
        let e = t * t * (3 - 2 * t)          // ease in and out
        return from + (Double(to) - from) * e
    }

    private func constellation(at date: Date) -> some View {
        let f = focus(at: date)
        let time = date.timeIntervalSinceReferenceDate
        let dark = scheme == .dark
        let pal = palette, lc = lineColour
        return Canvas { ctx, size in
            let sx = size.width / 200, sy = size.height / 28
            let n = Self.dots.count
            // how strongly each star is highlighted (1 at the focus, fading to 0 one star away)
            let weight: [Double] = (0..<n).map { (i: Int) -> Double in
                let w = max(0, 1 - abs(f - Double(i)))
                return w * w * (3 - 2 * w)
            }
            // highlighted stars drift gently; their lines follow because they end at the star
            let pts: [CGPoint] = (0..<n).map { (i: Int) -> CGPoint in
                let d = Self.dots[i]
                let w = weight[i]
                let dx = w * 1.3 * sin(time * 2.1 + Double(i) * 0.9)
                let dy = w * 1.1 * cos(time * 1.7 + Double(i) * 1.3)
                return CGPoint(x: (d.0 + CGFloat(dx)) * sx, y: (d.1 + CGFloat(dy)) * sy)
            }
            func fade(_ x: CGFloat) -> Double { 0.45 + 0.55 * Double(x / size.width) }

            // chain: each segment brightens with the stars at its ends
            for i in 0..<(n - 1) {
                var seg = Path(); seg.move(to: pts[i]); seg.addLine(to: pts[i + 1])
                let lift = max(weight[i], weight[i + 1])
                ctx.stroke(seg, with: .color(lc.opacity((dark ? 0.55 : 0.5) + 0.35 * lift)), lineWidth: 0.6 + 0.3 * lift)
            }
            for (a, b) in Self.links {
                var seg = Path(); seg.move(to: pts[a]); seg.addLine(to: pts[b])
                let lift = max(weight[a], weight[b])
                ctx.stroke(seg, with: .color(lc.opacity((dark ? 0.3 : 0.25) + 0.3 * lift)), lineWidth: 0.6)
            }
            for (i, d) in Self.dots.enumerated() {
                let w = weight[i]
                // up to 2.4× as large, breathing a little while highlighted
                let pulse = 1 + 0.06 * sin(time * 2.6) * w
                let r = (d.2 + (3.1 - d.2) * CGFloat(w)) * CGFloat(pulse)
                let c = pal[d.3]
                if w > 0.01 {
                    let h = r * 2.2
                    ctx.fill(Path(ellipseIn: CGRect(x: pts[i].x - h, y: pts[i].y - h, width: 2 * h, height: 2 * h)),
                             with: .color(c.opacity(0.18 * w)))
                }
                let rect = CGRect(x: pts[i].x - r, y: pts[i].y - r, width: 2 * r, height: 2 * r)
                let o = fade(pts[i].x) + (1 - fade(pts[i].x)) * w
                ctx.fill(Path(ellipseIn: rect), with: .color(c.opacity(o)))
            }

            // a shooting star after a long run: a short bright head with a fading tail, once
            let mt = date.timeIntervalSince(meteorStart) / Self.meteorDuration
            if mt >= 0 && mt < 1 {
                let e = 1 - pow(1 - mt, 2)                 // fast, then slowing
                let (a, b) = meteorPath
                let head = CGPoint(x: (a.x + (b.x - a.x) * CGFloat(e)) * sx, y: (a.y + (b.y - a.y) * CGFloat(e)) * sy)
                let tailT = max(0, e - 0.35)
                let tail = CGPoint(x: (a.x + (b.x - a.x) * CGFloat(tailT)) * sx, y: (a.y + (b.y - a.y) * CGFloat(tailT)) * sy)
                let alpha = sin(mt * .pi)                  // fades in and out
                var streak = Path(); streak.move(to: tail); streak.addLine(to: head)
                ctx.stroke(streak, with: .linearGradient(Gradient(colors: [lc.opacity(0), lc.opacity(0.9 * alpha)]),
                                                         startPoint: tail, endPoint: head), lineWidth: 1.1)
                ctx.fill(Path(ellipseIn: CGRect(x: head.x - 1.3, y: head.y - 1.3, width: 2.6, height: 2.6)),
                         with: .color(Color.white.opacity(alpha)))
            }
        }
    }
}
