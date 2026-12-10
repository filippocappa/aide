import SwiftUI

/// The weather over the whole screen for a few seconds when a weather reply comes in (2026-12-10: the card alone
/// felt small): rain streaking down the glass, snow drifting, a storm's flashes, the sun's rays, clouds or fog
/// crossing, a clear night's stars, and frost creeping in from the corners on a frosty day; then it fades and stays
/// out of the way (never takes a touch).
struct WeatherScreen: View {
    enum Kind { case rain, snow, storm, sun, clouds, fog, night }

    let kind: Kind
    var frost = false
    let start: Date
    /// Seconds it plays, the fades included.
    static let length = 6.5

    /// What a reply's weather plays: rain or snow when some is coming, else by the day's sky (or now's, for today).
    static func kind(for weather: DigestWeather) -> Kind {
        let symbol = weather.now?.symbol ?? weather.symbol
        let day = weather.symbol
        if symbol.contains("bolt") || day.contains("bolt") { return .storm }
        if symbol.contains("snow") || weather.rain?.snow == true { return .snow }
        if symbol.contains("rain") || symbol.contains("drizzle") || symbol.contains("sleet") || weather.rain != nil {
            return .rain
        }
        if symbol.contains("fog") || day.contains("fog") { return .fog }
        if symbol == "sun.max" || symbol == "cloud.sun" { return .sun }
        if symbol == "moon.stars" || symbol == "moon" || symbol == "cloud.moon" { return .night }
        return .clouds
    }

    static func frosty(_ weather: DigestWeather) -> Bool { weather.flags?.contains("frost") == true }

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
                case .clouds: clouds(&ctx, size, t)
                case .fog: fog(&ctx, size, t)
                case .night: stars(&ctx, size, t)
                }
                if frost { self.frost(&ctx, size, t) }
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

    /// The sun up past the top right corner: its glow breathing and rays fanning down across the screen, slowly
    /// turning and shimmering, with motes of dust drifting in them.
    private func sun(_ ctx: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        let warm = Color(red: 1, green: 0.85, blue: 0.52)
        let c = CGPoint(x: size.width * 0.95, y: -size.height * 0.05)
        let reach = size.height * 1.15
        ctx.fill(Path(CGRect(origin: .zero, size: size)),
                 with: .radialGradient(Gradient(colors: [warm.opacity(0.5), warm.opacity(0.14), warm.opacity(0)]),
                                       center: c, startRadius: 0, endRadius: size.height * 0.7 * (1 + 0.05 * sin(t * 1.2))))
        ctx.drawLayer { layer in
            layer.addFilter(.blur(radius: 6))
            let turn = sin(t * 0.35) * 0.05
            for i in 0..<9 {
                // fanning from straight down (π/2) to straight left (π), each ray its own width and shimmer
                let angle = .pi / 2 + (Double(i) + 0.5) / 9 * (.pi / 2) + turn + Self.r(i + 600) * 0.05
                let width = 0.035 + Self.r(i + 610) * 0.05
                let a = 0.1 + 0.12 * (0.5 + 0.5 * sin(t * (0.9 + Self.r(i + 620)) + Double(i) * 1.7))
                var ray = Path()
                ray.move(to: c)
                ray.addLine(to: CGPoint(x: c.x + cos(angle - width) * reach, y: c.y + sin(angle - width) * reach))
                ray.addLine(to: CGPoint(x: c.x + cos(angle + width) * reach, y: c.y + sin(angle + width) * reach))
                ray.closeSubpath()
                layer.fill(ray, with: .radialGradient(Gradient(colors: [warm.opacity(a * 2.2), warm.opacity(a), warm.opacity(0)]),
                                                      center: c, startRadius: 0, endRadius: reach))
            }
        }
        for i in 0..<30 {
            let x = Self.r(i + 250) * size.width * 0.95 + sin(t * 0.4 + Double(i)) * 14
            let y = Self.r(i + 260) * size.height * 0.7 - t * (6 + Self.r(i + 270) * 10)
            let d = 1.5 + Self.r(i + 280) * 2.5
            let a = 0.25 + 0.4 * (0.5 + 0.5 * sin(t * 2 + Double(i)))
            ctx.fill(Path(ellipseIn: CGRect(x: x, y: y, width: d, height: d)), with: .color(warm.opacity(a)))
        }
    }

    /// Big soft clouds sailing across the upper screen, a nearer, quicker layer under a far one.
    private func clouds(_ ctx: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        dim(&ctx, size, 0.06)
        ctx.drawLayer { layer in
            layer.addFilter(.blur(radius: 22))
            for i in 0..<6 {
                let near = i >= 3
                let w = size.width * (near ? 0.9 : 0.65) * (0.8 + Self.r(i + 700) * 0.4), h = w * 0.36
                let speed = near ? 34.0 : 18.0
                let span = size.width + w
                let x = (Self.r(i + 710) * span + t * speed).truncatingRemainder(dividingBy: span) - w
                let y = size.height * (near ? 0.1 + Self.r(i + 720) * 0.3 : Self.r(i + 720) * 0.22) - h * 0.3
                let tone = Color(white: near ? 0.92 : 0.8).opacity(near ? 0.3 : 0.22)
                for puff in 0..<3 {
                    let pw = w * (puff == 1 ? 0.62 : 0.46), ph = h * (puff == 1 ? 1.35 : 1)
                    let px = x + Double(puff) * w * 0.27, py = y + (puff == 1 ? -h * 0.3 : 0)
                    layer.fill(Path(ellipseIn: CGRect(x: px, y: py, width: pw, height: ph)), with: .color(tone))
                }
            }
        }
    }

    /// Fog: a pale veil and wide banks of mist drifting sideways at different heights and speeds, thickest low.
    private func fog(_ ctx: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        ctx.fill(Path(CGRect(origin: .zero, size: size)),
                 with: .linearGradient(Gradient(colors: [Color(white: 0.85).opacity(0.06), Color(white: 0.85).opacity(0.2)]),
                                       startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
        ctx.drawLayer { layer in
            layer.addFilter(.blur(radius: 30))
            for i in 0..<7 {
                let w = size.width * (1.1 + Self.r(i + 800) * 0.6), h = size.height * (0.1 + Self.r(i + 810) * 0.08)
                let dir: Double = i % 2 == 0 ? 1 : -1
                let speed = (14 + Self.r(i + 820) * 16) * dir
                let span = size.width + w
                var x = (Self.r(i + 830) * span + t * speed).truncatingRemainder(dividingBy: span)
                if x < 0 { x += span }
                let y = size.height * (0.15 + Double(i) / 7 * 0.8) + sin(t * 0.5 + Double(i)) * 8
                layer.fill(Path(ellipseIn: CGRect(x: x - w, y: y - h / 2, width: w, height: h)),
                           with: .color(Color(white: 0.9).opacity(0.18 + Double(i) / 7 * 0.16)))
            }
        }
    }

    /// Frost as on a cold window (2026-12-10: the crystal stars looked like snowflakes, not frost): an icy haze
    /// creeping in from the edges, thickest in the corners and uneven along them, with a fine rime of glints in it.
    private func frost(_ ctx: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        let grow = min(1, t / 2.4)
        let ice = Color(red: 0.84, green: 0.93, blue: 1)
        ctx.drawLayer { layer in
            layer.addFilter(.blur(radius: 18))
            // corners
            for c in [CGPoint.zero, CGPoint(x: size.width, y: 0), CGPoint(x: 0, y: size.height),
                      CGPoint(x: size.width, y: size.height)] {
                let r = size.width * (0.3 + 0.28 * grow)
                layer.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)),
                           with: .radialGradient(Gradient(colors: [ice.opacity(0.5 * grow), ice.opacity(0.16 * grow),
                                                                   ice.opacity(0)]),
                                                 center: c, startRadius: 0, endRadius: r))
            }
            // patches along the edges, each its own depth, so the rim is uneven like real frost
            for i in 0..<16 {
                let along = Self.r(i + 940), side = i % 4
                let depth = size.width * (0.06 + 0.1 * Self.r(i + 950)) * grow
                let p = side == 0 ? CGPoint(x: along * size.width, y: 0)
                    : side == 1 ? CGPoint(x: along * size.width, y: size.height)
                    : side == 2 ? CGPoint(x: 0, y: along * size.height) : CGPoint(x: size.width, y: along * size.height)
                layer.fill(Path(ellipseIn: CGRect(x: p.x - depth * 1.6, y: p.y - depth, width: depth * 3.2, height: depth * 2)),
                           with: .color(ice.opacity(0.22 * grow)))
            }
        }
        // rime: tiny glints near the edges, twinkling
        for i in 0..<120 {
            let along = Self.r(i + 900), off = pow(Self.r(i + 910), 2.4) * size.width * 0.2 * grow
            let side = i % 4
            let p = side == 0 ? CGPoint(x: along * size.width, y: off)
                : side == 1 ? CGPoint(x: along * size.width, y: size.height - off)
                : side == 2 ? CGPoint(x: off, y: along * size.height) : CGPoint(x: size.width - off, y: along * size.height)
            let d = 0.8 + Self.r(i + 920) * 1.4
            let glint = 0.2 + 0.6 * pow(0.5 + 0.5 * sin(t * (1.5 + Self.r(i + 930) * 2) + Double(i) * 1.3), 3)
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - d / 2, y: p.y - d / 2, width: d, height: d)),
                     with: .color(.white.opacity(glint * grow)))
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

extension WeatherScreen.Kind {
    /// What Pebble holds up in the chat's header while this plays (`PebbleProps`).
    var prop: String {
        switch self {
        case .rain: "umbrella"
        case .storm: "raincloud"
        case .snow: "snowcloud"
        case .sun: "sun"
        case .night: "moon"
        case .clouds, .fog: "cloud"
        }
    }
}
