import SwiftUI

/// The weather over the whole screen for a few seconds when a weather reply comes in (2026-12-10: the card alone
/// felt small): rain streaking down the glass, snow drifting, a storm's flashes, or the sun's warm light from the
/// top; then it fades and stays out of the way (never takes a touch). Nothing for a cloudy or foggy day.
struct WeatherScreen: View {
    enum Kind { case rain, snow, storm, sun, night }

    let kind: Kind
    let start: Date
    /// Seconds it plays, the fades included.
    static let length = 6.5

    /// What a reply's weather plays: rain or snow when some is coming, else by the sky.
    static func kind(for weather: DigestWeather) -> Kind? {
        let symbol = weather.now?.symbol ?? weather.symbol
        if symbol.contains("bolt") { return .storm }
        if symbol.contains("snow") || weather.rain?.snow == true { return .snow }
        if symbol.contains("rain") || symbol.contains("drizzle") || symbol.contains("sleet") || weather.rain != nil {
            return .rain
        }
        if symbol == "sun.max" || symbol == "cloud.sun" { return .sun }
        if symbol == "moon.stars" || symbol == "moon" || symbol == "cloud.moon" { return .night }
        return nil
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60)) { context in
            let t = context.date.timeIntervalSince(start)
            let fade = min(1, max(0, t / 0.7)) * min(1, max(0, (Self.length - t) / 1.6))
            Canvas { ctx, size in
                switch kind {
                case .rain: dim(&ctx, size, 0.16); rain(&ctx, size, t, heavy: false)
                case .storm: dim(&ctx, size, 0.24); rain(&ctx, size, t, heavy: true); flash(&ctx, size, t)
                case .snow: dim(&ctx, size, 0.08); snow(&ctx, size, t)
                case .sun: sun(&ctx, size, t)
                case .night: stars(&ctx, size, t)
                }
            }
            .opacity(fade)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The same "random" number for a seed each time, 0..<1.
    private static func r(_ seed: Int) -> Double {
        let x = sin(Double(seed) * 12.9898 + 78.233) * 43758.5453
        return x - x.rounded(.down)
    }

    /// The light going down a little, a grey-blue veil from the top.
    private func dim(_ ctx: inout GraphicsContext, _ size: CGSize, _ a: Double) {
        ctx.fill(Path(CGRect(origin: .zero, size: size)),
                 with: .linearGradient(Gradient(colors: [Color(red: 0.12, green: 0.16, blue: 0.24).opacity(a * 1.6),
                                                         Color(red: 0.12, green: 0.16, blue: 0.24).opacity(a * 0.5)]),
                                       startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
    }

    /// Streaks in three depths: far ones thin, faint and slower, near ones long, bright and fast, all slanting.
    private func rain(_ ctx: inout GraphicsContext, _ size: CGSize, _ t: Double, heavy: Bool) {
        let n = Int(size.width * size.height / (heavy ? 1600 : 2400))
        for i in 0..<n {
            let depth = Self.r(i + 50)                       // 0 far … 1 near
            let speed = 700 + depth * 900 + Self.r(i + 60) * 200
            let len = 14 + depth * 34
            let span = size.height + len + 40
            let y = (Self.r(i + 70) * span + t * speed).truncatingRemainder(dividingBy: span) - len - 20
            let x = Self.r(i + 80) * (size.width + 120) - 60 + y * 0.16
            var p = Path()
            p.move(to: CGPoint(x: x, y: y))
            p.addLine(to: CGPoint(x: x + len * 0.16, y: y + len))
            ctx.stroke(p, with: .linearGradient(Gradient(colors: [.white.opacity(0), .white.opacity(0.18 + depth * 0.4)]),
                                                startPoint: CGPoint(x: x, y: y),
                                                endPoint: CGPoint(x: x + len * 0.16, y: y + len)),
                       style: StrokeStyle(lineWidth: 0.7 + depth * 1.1, lineCap: .round))
        }
    }

    /// Flakes in depths too: near ones bigger, softer and quicker, each swaying on its own.
    private func snow(_ ctx: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        let n = Int(size.width * size.height / 2600)
        for i in 0..<n {
            let depth = Self.r(i + 150)
            let speed = 40 + depth * 90
            let d = 2 + depth * 6
            let span = size.height + d + 20
            let y = (Self.r(i + 160) * span + t * speed).truncatingRemainder(dividingBy: span) - d - 10
            let x = Self.r(i + 170) * size.width + sin(t * (0.6 + Self.r(i + 180)) + Double(i)) * (10 + depth * 16)
            let rect = CGRect(x: x, y: y, width: d, height: d)
            if depth > 0.75 {
                ctx.drawLayer { layer in
                    layer.addFilter(.blur(radius: 1.5))
                    layer.fill(Path(ellipseIn: rect), with: .color(.white.opacity(0.75)))
                }
            } else {
                ctx.fill(Path(ellipseIn: rect), with: .color(.white.opacity(0.4 + depth * 0.5)))
            }
        }
    }

    /// Two flashes, the second weaker, early in the show.
    private func flash(_ ctx: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        func pulse(_ at: Double, _ peak: Double) -> Double {
            let d = t - at
            return d < 0 ? 0 : d < 0.07 ? peak : d < 0.14 ? peak * 0.3 : d < 0.22 ? peak * 0.7 : max(0, peak * 0.7 * (1 - (d - 0.22) / 0.4))
        }
        let a = pulse(1.1, 0.45) + pulse(3.4, 0.3)
        if a > 0 { ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white.opacity(a))) }
    }

    /// Warm light pouring from the top right, breathing, with motes of dust turning in it.
    private func sun(_ ctx: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        let warm = Color(red: 1, green: 0.84, blue: 0.5)
        let c = CGPoint(x: size.width * 0.9, y: -size.height * 0.04)
        let r = size.height * 0.75 * (1 + 0.05 * sin(t * 1.2))
        ctx.fill(Path(CGRect(origin: .zero, size: size)),
                 with: .radialGradient(Gradient(colors: [warm.opacity(0.42), warm.opacity(0.12), warm.opacity(0)]),
                                       center: c, startRadius: 0, endRadius: r))
        for i in 0..<28 {
            let x = Self.r(i + 250) * size.width * 0.9 + sin(t * 0.4 + Double(i)) * 14
            let y = Self.r(i + 260) * size.height * 0.6 - t * (6 + Self.r(i + 270) * 10)
            let d = 1.5 + Self.r(i + 280) * 2.5
            let a = 0.25 + 0.35 * (0.5 + 0.5 * sin(t * 2 + Double(i)))
            ctx.fill(Path(ellipseIn: CGRect(x: x, y: y, width: d, height: d)), with: .color(warm.opacity(a)))
        }
    }

    /// A clear night: stars coming out over the top of the screen, twinkling.
    private func stars(_ ctx: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        for i in 0..<60 {
            let x = Self.r(i + 350) * size.width, y = Self.r(i + 360) * size.height * 0.45
            let d = 1 + Self.r(i + 370) * 2
            let on = min(1, max(0, (t - Self.r(i + 380) * 1.5) / 0.8))
            let twinkle = 0.35 + 0.65 * (0.5 + 0.5 * sin(t * (1 + Self.r(i + 390) * 2) + Double(i)))
            ctx.fill(Path(ellipseIn: CGRect(x: x, y: y, width: d, height: d)),
                     with: .color(.white.opacity(on * twinkle * 0.85)))
        }
    }
}
