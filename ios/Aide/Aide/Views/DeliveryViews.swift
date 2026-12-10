import SwiftUI

/// Parcels on their way, found in the mail (#55, docs/API.md "Mail finds"): a row each, on Today and in a chat card.
struct DeliveryRow: View {
    let delivery: Delivery
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            if let link = delivery.url.flatMap(URL.init(string:)) { openURL(link) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: delivery.symbol)
                    .foregroundStyle(tint)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(delivery.title).foregroundStyle(.primary).lineLimit(1)
                    Text(subtitle).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                if delivery.url != nil {
                    Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(delivery.url == nil)
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        var parts = [delivery.statusText]
        if let merchant = delivery.merchant, !delivery.title.localizedCaseInsensitiveContains(merchant) {
            parts.insert(merchant, at: 0)
        }
        if let carrier = delivery.carrier, !delivery.isDone { parts.append(carrier) }
        let line = parts.joined(separator: " · ")
        if let note = delivery.note, delivery.status == "ready_for_pickup" || delivery.status == "problem" {
            return "\(line)\n\(note)"
        }
        return line
    }

    private var tint: Color {
        switch delivery.status {
        case "problem": return .orange
        case "delivered": return .green
        case "cancelled": return .secondary
        default: return Theme.accent
        }
    }
}

/// The chat's card: the parcels the reply talks about.
struct DeliveriesCard: View {
    let deliveries: [Delivery]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(deliveries) { DeliveryRow(delivery: $0) }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.chip, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

/// Today's "On the way": parcels the mail told of, swiped away once they're here.
struct DeliveriesSection: View {
    @EnvironmentObject private var env: AppEnvironment
    @Binding var deliveries: [Delivery]

    var body: some View {
        if !deliveries.isEmpty {
            Section {
                ForEach(deliveries) { d in
                    DeliveryRow(delivery: d)
                        .swipeActions(edge: .trailing) {
                            if !d.isDone {
                                Button { Task { await change(d, DeliveryPatch(status: "delivered")) } } label: {
                                    Label("Got it", systemImage: "checkmark")
                                }
                                .tint(.green)
                            }
                            Button { Task { await change(d, DeliveryPatch(hidden: true)) } } label: {
                                Label("Hide", systemImage: "eye.slash")
                            }
                        }
                        .contextMenu {
                            if !d.isDone {
                                Button { Task { await change(d, DeliveryPatch(status: "delivered")) } } label: {
                                    Label("Got it", systemImage: "checkmark")
                                }
                            }
                            Button { Task { await change(d, DeliveryPatch(hidden: true)) } } label: {
                                Label("Hide", systemImage: "eye.slash")
                            }
                        }
                }
            } header: { Text("On the way") }
            .listRowBackground(Theme.row)
        }
    }

    private func change(_ d: Delivery, _ patch: DeliveryPatch) async {
        guard let changed = try? await env.api.updateDelivery(d.id, patch) else { return }
        withAnimation {
            if patch.hidden == true { deliveries.removeAll { $0.id == d.id } }
            else if let i = deliveries.firstIndex(where: { $0.id == d.id }) { deliveries[i] = changed }
        }
    }
}
