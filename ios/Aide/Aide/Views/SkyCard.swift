import SwiftUI

/// The weather under a reply (docs/API.md, Chat, attachments, `weather`; 2026-12-10): the day on its own sky, the
/// colour of what it's doing (clear blue, cloud grey, rain slate, night navy), now or the day's high and low in
/// large type, what's worth knowing, the hours across, and, asked about now, the week with each day's range on a
/// bar against the week's. The reply's one line (what it means for the user) is said in the card, not in a bubble
/// over it (`note`; one object, not two: 2026-12-10).
struct SkyCard: View {
    let weather: DigestWeather
    var note: String? = nil

    /// A reply short enough to go in the card instead of a bubble.
    static func holds(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !t.isEmpty && t.count <= 160
    }

    private var symbol: String { weather.now?.symbol ?? weather.symbol }
    private var day: Date? { weather.date.flatMap(Wire.day) }
    private var isToday: Bool { day.map(Calendar.current.isDateInToday) ?? (weather.now != nil) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let note, !note.isEmpty {
                Label { RichText(text: note, isError: false).font(.subheadline.weight(.medium)) } icon: {
                    Image(systemName: weather.rain?.snow == true ? "snowflake"
                          : weather.rain != nil ? "umbrella.fill" : "sparkle")
                }
                .font(.subheadline.weight(.medium))
                .labelStyle(SkyLabel())
            } else if weather.flags?.isEmpty == false || weather.now == nil {
                Label { Text(Self.sentence(weather.summary)) } icon: {
                    Image(systemName: weather.rain?.snow == true ? "snowflake"
                          : weather.rain != nil ? "umbrella.fill" : "info.circle.fill")
                }
                .font(.subheadline.weight(.medium))
                .labelStyle(SkyLabel())
            }
            if let hours = weather.hours, hours.count > 1 {
                Rectangle().fill(.white.opacity(0.22)).frame(height: 0.5)
                hourStrip(hours)
            }
            if let days = weather.days, !days.isEmpty {
                Rectangle().fill(.white.opacity(0.22)).frame(height: 0.5)
                week(days)
            }
        }
        .padding(16)
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { SkyBackdrop(symbol: symbol) }
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .combine)
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    if weather.place == "where you are" { Image(systemName: "location.fill").font(.caption2) }
                    Text(title).font(.subheadline.weight(.semibold))
                }
                .opacity(0.9)
                if let now = weather.now {
                    Text("\(now.temp)°").font(.system(size: 56, weight: .thin)).monospacedDigit()
                } else {
                    Text("\(weather.high)°").font(.system(size: 56, weight: .thin)).monospacedDigit()
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                Image(systemName: SkyCard.filled(symbol))
                    .symbolRenderingMode(.multicolor)
                    .font(.system(size: 34))
                    .padding(.bottom, 2)
                Text(weather.now?.words ?? weather.words).font(.subheadline.weight(.medium))
                Text("H:\(weather.high)°  L:\(weather.low)°").font(.subheadline).monospacedDigit().opacity(0.85)
                if let now = weather.now, let feels = now.feels, abs(feels - now.temp) >= 2 {
                    Text("Feels \(feels)°").font(.caption).opacity(0.75)
                }
            }
        }
    }

    /// "Turin · Now", "Turin · Tomorrow", "Turin · Thursday 12".
    private var title: String {
        let place = weather.place.flatMap { $0.isEmpty || $0 == "where you are" ? nil : $0 }
        let when: String
        if isToday { when = weather.now != nil ? "Now" : "Today" }
        else if let day, Calendar.current.isDateInTomorrow(day) { when = "Tomorrow" }
        else if let day { when = day.formatted(.dateTime.weekday(.wide).day()) }
        else { when = "" }
        return [place ?? (weather.place == "where you are" ? "Here" : nil), when.isEmpty ? nil : when]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private func hourStrip(_ hours: [DigestWeather.Hour]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 20) {
                ForEach(hours) { hour in
                    VStack(spacing: 7) {
                        Text(Self.hourLabel(hour.at))
                            .font(.caption.weight(.semibold)).opacity(0.85)
                        Image(systemName: SkyCard.filled(hour.symbol)).symbolRenderingMode(.multicolor)
                            .font(.title3).frame(height: 24)
                        Text("\(hour.temp)°").font(.subheadline.weight(.medium)).monospacedDigit()
                        Text(hour.rainChance >= 30 ? "\(hour.rainChance)%" : " ")
                            .font(.caption2.weight(.bold)).foregroundStyle(Color(red: 0.55, green: 0.85, blue: 1))
                    }
                    .frame(minWidth: 30)
                }
            }
        }
        .scrollClipDisabled()
    }

    private func week(_ days: [DigestWeather.WeekDay]) -> some View {
        let lo = days.map(\.low).min() ?? 0, hi = days.map(\.high).max() ?? 1
        return VStack(spacing: 10) {
            ForEach(days) { d in
                HStack(spacing: 10) {
                    Text(Wire.day(d.date)?.formatted(.dateTime.weekday(.abbreviated)) ?? d.date)
                        .font(.subheadline.weight(.medium))
                        .frame(width: 42, alignment: .leading)
                    VStack(spacing: 0) {
                        Image(systemName: SkyCard.filled(d.symbol)).symbolRenderingMode(.multicolor)
                        if let rain = d.rainChance, rain >= 30 {
                            Text("\(rain)%").font(.caption2.weight(.bold))
                                .foregroundStyle(Color(red: 0.55, green: 0.85, blue: 1))
                        }
                    }
                    .frame(width: 34)
                    Text("\(d.low)°").font(.subheadline).monospacedDigit().opacity(0.7)
                        .frame(width: 32, alignment: .trailing)
                    RangeBar(low: d.low, high: d.high, weekLow: lo, weekHigh: hi)
                    Text("\(d.high)°").font(.subheadline.weight(.medium)).monospacedDigit()
                        .frame(width: 32, alignment: .trailing)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(Wire.day(d.date)?.formatted(.dateTime.weekday(.wide)) ?? d.date): \(d.words), \(d.low) to \(d.high) degrees")
            }
        }
    }

    /// "Now" for the hour we're in (at night today's hours start at 07:00), else "14".
    private static func hourLabel(_ at: String) -> String {
        guard let date = Wire.parse(at) else { return "" }
        let now = Date()
        return date <= now && now < date.addingTimeInterval(3600) ? "Now"
            : date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)))
    }

    /// "8–14°, rain from 17:00 (70%)" with a capital and a full stop.
    private static func sentence(_ s: String) -> String {
        (s.first.map { String($0).uppercased() + s.dropFirst() } ?? s) + "."
    }

    static func filled(_ symbol: String) -> String { WeatherCard.icon(symbol) }

    /// The sky behind the card, from what the weather is doing.
    static func sky(_ symbol: String) -> LinearGradient {
        let (top, bottom): (Color, Color) =
            if symbol.contains("moon") { (rgb(0x0E1B38), rgb(0x2A3C66)) }
            else if symbol.contains("bolt") { (rgb(0x262D3D), rgb(0x4B5468)) }
            else if symbol.contains("snow") || symbol.contains("sleet") { (rgb(0x6F86A3), rgb(0xA9BACF)) }
            else if symbol.contains("rain") || symbol.contains("drizzle") { (rgb(0x37465A), rgb(0x627488)) }
            else if symbol == "cloud" || symbol.contains("fog") { (rgb(0x5B6B80), rgb(0x8C9AAB)) }
            else if symbol == "cloud.sun" { (rgb(0x3C73AD), rgb(0x7FA9D3)) }
            else { (rgb(0x2F7CD0), rgb(0x67B0EE)) }
        return LinearGradient(colors: [top, bottom], startPoint: .top, endPoint: .bottom)
    }

    private static func rgb(_ hex: UInt32) -> Color {
        Color(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// A day's low to high on the week's scale, cool to warm, as in a weather app.
private struct RangeBar: View {
    let low: Int, high: Int, weekLow: Int, weekHigh: Int

    var body: some View {
        GeometryReader { geo in
            let span = max(Double(weekHigh - weekLow), 1)
            let a = Double(low - weekLow) / span, b = Double(high - weekLow) / span
            Capsule().fill(.white.opacity(0.2))
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(LinearGradient(colors: [Self.tone(low), Self.tone(high)], startPoint: .leading,
                                             endPoint: .trailing))
                        .frame(width: max(geo.size.width * (b - a), 5))
                        .offset(x: geo.size.width * a)
                }
        }
        .frame(height: 5)
    }

    /// Cold blue, mild green, warm yellow, hot orange.
    private static func tone(_ t: Int) -> Color {
        switch t {
        case ..<5: Color(red: 0.45, green: 0.75, blue: 1)
        case ..<13: Color(red: 0.4, green: 0.85, blue: 0.75)
        case ..<21: Color(red: 0.75, green: 0.9, blue: 0.4)
        case ..<28: Color(red: 1, green: 0.8, blue: 0.3)
        default: Color(red: 1, green: 0.55, blue: 0.25)
        }
    }
}

/// An icon beside its text, the icon at the text's first line.
private struct SkyLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            configuration.icon
            configuration.title.fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The sky behind a weather card, alive (2026-12-10: the flat gradient was plain): stars that twinkle and a moon's
/// glow at night, the sun's glow on a clear day, soft clouds drifting across, rain falling in streaks, snow
/// drifting down, a flash now and then in a storm. Still with Reduce Motion.
struct SkyBackdrop: View {
    let symbol: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var night: Bool { symbol.contains("moon") }
    private var clouds: Int {
        if symbol == "sun.max" || symbol == "moon.stars" { 0 }
        else if symbol == "cloud.sun" || symbol == "cloud.moon" { 2 }
        else { 4 }
    }
    private var rain: Bool { symbol.contains("rain") || symbol.contains("drizzle") || symbol.contains("sleet") }
    private var snow: Bool { symbol.contains("snow") || symbol.contains("sleet") }
    private var storm: Bool { symbol.contains("bolt") }

    var body: some View {
        ZStack {
            SkyCard.sky(symbol)
            TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { context in
                let t = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
                Canvas { ctx, size in
                    if night { stars(&ctx, size, t) }
                    glow(&ctx, size, t)
                    if clouds > 0 { drift(&ctx, size, t) }
                    if rain && !snow { fall(&ctx, size, t) }
                    if snow { flakes(&ctx, size, t) }
                    if storm { flash(&ctx, size, t) }
                }
            }
        }
    }

    /// The same "random" number for a seed each time, 0..<1.
    private static func r(_ seed: Int) -> Double {
        let x = sin(Double(seed) * 12.9898 + 78.233) * 43758.5453
        return x - x.rounded(.down)
    }

    private func stars(_ ctx: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        for i in 0..<46 {
            let x = Self.r(i) * size.width, y = Self.r(i + 100) * size.height * 0.75
            let d = 0.8 + Self.r(i + 200) * 1.6
            let twinkle = 0.35 + 0.65 * (0.5 + 0.5 * sin(t * (0.6 + Self.r(i + 300) * 1.6) + Self.r(i + 400) * 6.3))
            ctx.fill(Path(ellipseIn: CGRect(x: x, y: y, width: d, height: d)), with: .color(.white.opacity(twinkle * 0.8)))
        }
    }

    /// The sun's or the moon's light, top right, breathing slowly.
    private func glow(_ ctx: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        guard !rain, !snow, !storm, symbol != "cloud", !symbol.contains("fog") else { return }
        let c = CGPoint(x: size.width * 0.86, y: size.height * 0.02)
        let r = max(size.width, 220) * (night ? 0.42 : 0.62) * (1 + 0.04 * sin(t * 0.5))
        let tint: Color = night ? Color(red: 0.75, green: 0.82, blue: 1) : Color(red: 1, green: 0.92, blue: 0.6)
        ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)),
                 with: .radialGradient(Gradient(colors: [tint.opacity(night ? 0.28 : 0.5), tint.opacity(0)]),
                                       center: c, startRadius: 0, endRadius: r))
    }

    /// Soft clouds, each a few round puffs blurred together, crossing slowly and coming round again.
    private func drift(_ ctx: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        let dark = rain || storm
        ctx.drawLayer { layer in
            layer.addFilter(.blur(radius: 14))
            for i in 0..<clouds {
                let w = size.width * (0.5 + Self.r(i + 500) * 0.35), h = w * 0.32
                let speed = 6 + Self.r(i + 600) * 8 // points a second
                let span = size.width + w
                let x = (Self.r(i + 700) * span + t * speed).truncatingRemainder(dividingBy: span) - w
                let y = size.height * (0.02 + Double(i) * 0.09) + Self.r(i + 800) * 30
                let tone = Color.white.opacity(dark ? 0.12 : night ? 0.1 : 0.22)
                for puff in 0..<3 {
                    let pw = w * (0.45 + Double(puff == 1 ? 1 : 0) * 0.2), ph = h * (puff == 1 ? 1.3 : 1)
                    let px = x + Double(puff) * w * 0.27, py = y + (puff == 1 ? -h * 0.25 : 0)
                    layer.fill(Path(ellipseIn: CGRect(x: px, y: py, width: pw, height: ph)), with: .color(tone))
                }
            }
        }
    }

    private func fall(_ ctx: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        for i in 0..<60 {
            let speed = 260 + Self.r(i + 900) * 160
            let len = 10 + Self.r(i + 1000) * 10
            let span = size.height + len
            let y = (Self.r(i + 1100) * span + t * speed).truncatingRemainder(dividingBy: span) - len
            let x = Self.r(i + 1200) * (size.width + 40) - 20 + y * 0.12
            var p = Path()
            p.move(to: CGPoint(x: x, y: y))
            p.addLine(to: CGPoint(x: x + len * 0.12, y: y + len))
            ctx.stroke(p, with: .color(.white.opacity(0.18 + Self.r(i + 1300) * 0.17)), lineWidth: 1)
        }
    }

    private func flakes(_ ctx: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        for i in 0..<50 {
            let speed = 18 + Self.r(i + 1400) * 22
            let d = 2 + Self.r(i + 1500) * 3
            let span = size.height + d
            let y = (Self.r(i + 1600) * span + t * speed).truncatingRemainder(dividingBy: span) - d
            let x = Self.r(i + 1700) * size.width + sin(t * 0.8 + Double(i)) * 8
            ctx.fill(Path(ellipseIn: CGRect(x: x, y: y, width: d, height: d)),
                     with: .color(.white.opacity(0.55 + Self.r(i + 1800) * 0.35)))
        }
    }

    /// A flash every ~7 s, quick and bright, then gone.
    private func flash(_ ctx: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        let c = t.truncatingRemainder(dividingBy: 7)
        let a = c < 0.08 ? 0.35 : c < 0.16 ? 0.1 : c < 0.22 ? 0.25 : 0
        if a > 0 { ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white.opacity(a))) }
    }
}
