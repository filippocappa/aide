import SwiftUI

/// Places found on Google Maps under a reply (docs/API.md, Chat, attachments, `places`; 2026-12-10): a row of cards
/// to swipe through, each its photo, name, what it is and its price, the rating and how far, open or closed with
/// today's hours, and Book (a restaurant: asks Aide in this chat, so it's an errand with Confirm), Map and Call.
struct PlacesCarousel: View {
    let places: [PlaceCard]

    var body: some View {
        if places.count == 1, let place = places.first {
            PlaceTile(place: place, wide: true)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(places) { PlaceTile(place: $0, wide: false) }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollClipDisabled()
        }
    }
}

private struct PlaceTile: View {
    let place: PlaceCard
    let wide: Bool
    @EnvironmentObject private var chat: ChatViewModel
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PlacePhoto(name: place.photo)
                .frame(height: wide ? 170 : 140)
                .frame(maxWidth: .infinity)
                .clipped()
                .overlay(alignment: .topTrailing) {
                    if let distance = place.distance {
                        Text(Self.far(distance))
                            .font(.caption.weight(.semibold)).monospacedDigit()
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(8)
                    }
                }
            VStack(alignment: .leading, spacing: 5) {
                Text(place.name).font(.headline).lineLimit(1)
                Text(line).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                if let hours = hoursLine {
                    hours.font(.caption).lineLimit(1)
                }
                HStack(spacing: 8) {
                    if bookable {
                        Button { Task { await chat.send(bookRequest) } } label: {
                            Label("Book", systemImage: "fork.knife")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(PlaceButton(prominent: true))
                    }
                    if let url = place.url.flatMap(URL.init(string:)) {
                        Button { openURL(url) } label: {
                            Label("Map", systemImage: "map.fill").frame(maxWidth: bookable ? nil : .infinity)
                        }
                        .buttonStyle(PlaceButton(prominent: !bookable))
                    }
                    if let phone = place.phone, let url = URL(string: "tel:" + phone.filter { $0.isNumber || $0 == "+" }) {
                        Button { openURL(url) } label: { Image(systemName: "phone.fill") }
                            .buttonStyle(PlaceButton(prominent: false))
                            .accessibilityLabel("Call \(place.name)")
                    } else if let site = place.website.flatMap(URL.init(string:)) {
                        Button { openURL(site) } label: { Image(systemName: "safari.fill") }
                            .buttonStyle(PlaceButton(prominent: false))
                            .accessibilityLabel("\(place.name)'s website")
                    }
                }
                .padding(.top, 6)
            }
            .padding(12)
        }
        .frame(width: wide ? nil : 264)
        .frame(maxWidth: wide ? .infinity : nil, alignment: .leading)
        .background(Theme.chip, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    /// "★ 4.6 (1,240) · Italian restaurant · €€"
    private var line: String {
        var parts: [String] = []
        if let rating = place.rating {
            parts.append("★ " + rating.formatted(.number.precision(.fractionLength(1)))
                         + (place.ratings.map { " (\($0.formatted()))" } ?? ""))
        }
        if let kind = place.kind { parts.append(kind) }
        if let price = place.price { parts.append(price) }
        return parts.isEmpty ? (place.address ?? "") : parts.joined(separator: " · ")
    }

    /// "Open · 12:00 – 15:00, 19:00 – 23:00", green or red.
    private var hoursLine: Text? {
        guard place.openNow != nil || place.today != nil else { return nil }
        var t = Text("")
        if let open = place.openNow {
            t = Text(open ? "Open" : "Closed").foregroundStyle(open ? Color.green : Color.red).fontWeight(.semibold)
            if place.today != nil { t = t + Text(" · ").foregroundStyle(.secondary) }
        }
        if let today = place.today { t = t + Text(today).foregroundStyle(.secondary) }
        return t
    }

    /// Somewhere to eat or drink, where a table can be booked.
    private var bookable: Bool {
        let kind = (place.kind ?? "").lowercased()
        return ["restaurant", "ristorante", "trattoria", "osteria", "pizzeria", "bistro", "sushi", "steak", "brunch",
                "bar", "pub", "cafe", "café", "diner", "grill", "tavern", "food"].contains { kind.contains($0) }
    }

    private var bookRequest: String {
        "Book a table at \(place.name)" + (place.address.map { ", \($0)" } ?? "")
    }

    private static func far(_ metres: Int) -> String {
        metres < 1000 ? "\(Int((Double(metres) / 10).rounded()) * 10) m"
            : (Double(metres) / 1000).formatted(.number.precision(.fractionLength(1))) + " km"
    }
}

/// A place's photo, through the server; a plate on a tint when there's none.
private struct PlacePhoto: View {
    let name: String?
    @EnvironmentObject private var env: AppEnvironment
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Theme.card
            if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "fork.knife").font(.title2).foregroundStyle(.tertiary)
            }
        }
        .task(id: name) {
            guard let name, image == nil, let data = try? await env.api.placePhoto(name) else { return }
            image = UIImage(data: data)
        }
        .accessibilityHidden(true)
    }
}

private struct PlaceButton: ButtonStyle {
    let prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .labelStyle(.titleAndIcon)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .foregroundStyle(prominent ? Theme.userBubbleText : Color.primary)
            .background(prominent ? AnyShapeStyle(Theme.userBubble) : AnyShapeStyle(Theme.card), in: Capsule())
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule())
    }
}
