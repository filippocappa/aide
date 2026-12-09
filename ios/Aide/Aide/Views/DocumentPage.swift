import SwiftUI

/// A page that reads like a document (2026-12-09, after Muse's MEMORY.md and SOUL.md): an italic grey line on what
/// the page is, then headings and bullets as text on the page, no cards. Memory and Instructions use it; other pages
/// that are mostly read can adopt it one at a time.
struct DocumentPage<Content: View>: View {
    let about: String
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(about)
                    .font(.subheadline.italic())
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 8)
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 22)
            .padding(.top, 8)
            .padding(.bottom, 40)
            .pageColumn()
        }
        .background(Theme.background)
    }
}

/// A heading in a document page, with an optional mark before it (an agent's Pebble) and a note under it.
struct DocHeading<Mark: View>: View {
    let title: String
    var note: String?
    @ViewBuilder var mark: Mark

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                mark
                Text(title).font(.title3.weight(.bold))
            }
            if let note {
                Text(note).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.top, 22)
        .padding(.bottom, 8)
        .accessibilityAddTraits(.isHeader)
    }
}

extension DocHeading where Mark == EmptyView {
    init(title: String, note: String? = nil) {
        self.init(title: title, note: note) { EmptyView() }
    }
}

/// A bullet in a document page.
struct DocBullet: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("•").foregroundStyle(.secondary)
            Text(text.markdown)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.body)
        .padding(.vertical, 4)
    }
}

/// Plain text with light markdown (lines starting "#" are headings, "- " or "* " bullets), laid out as a document.
struct DocText: View {
    let text: String

    private enum Block: Hashable { case heading(String), bullet(String), paragraph(String) }

    private var blocks: [Block] {
        var out: [Block] = []
        var paragraph: [String] = []
        func flush() {
            if !paragraph.isEmpty { out.append(.paragraph(paragraph.joined(separator: " "))); paragraph = [] }
        }
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { flush(); continue }
            if line.hasPrefix("#") {
                flush()
                out.append(.heading(line.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                flush()
                out.append(.bullet(String(line.dropFirst(2))))
            } else {
                paragraph.append(line)
            }
        }
        flush()
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let title): DocHeading(title: title)
                case .bullet(let line): DocBullet(text: line)
                case .paragraph(let line):
                    Text(line.markdown)
                        .font(.body)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .textSelection(.enabled)
    }
}
