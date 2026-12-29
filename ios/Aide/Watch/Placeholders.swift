import SwiftUI

/// While something is being read: its shape, breathing in grey, so nothing jumps in later where there was a hole.
struct PlaceholderBlock: View {
    let height: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color.white.opacity(0.14))
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .breathing(true)
            .accessibilityLabel("Loading")
    }
}

/// A reminder's or habit's row: its circle, its name, a line under it.
struct PlaceholderRow: View {
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "circle")
                .font(.title3)
                .foregroundStyle(.tertiary)
            VStack(alignment: .leading, spacing: 1) {
                Text("What it's called")
                    .font(.footnote)
                Text("When it's due")
                    .font(.caption2)
            }
            .placeholder(true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading")
    }
}

extension View {
    /// The text's own shape in grey while it loads, breathing.
    func placeholder(_ loading: Bool) -> some View {
        redacted(reason: loading ? .placeholder : [])
            .breathing(loading)
    }

    @ViewBuilder fileprivate func breathing(_ on: Bool) -> some View {
        if on {
            phaseAnimator([1, 0.45]) { $0.opacity($1) } animation: { _ in .easeInOut(duration: 0.8) }
        } else {
            self
        }
    }
}
