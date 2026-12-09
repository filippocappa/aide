import SwiftUI

/// Things Aide keeps in mind between chats. Added here or by asking in chat ("remember that…"). Shared items
/// are for every agent; the others belong to one specialist.
struct MemoryView: View {
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var chat: ChatViewModel
    @State private var items: [MemoryItem] = []
    @State private var adding = false
    @State private var error: String?
    @State private var loaded = false

    /// Edit shows a delete button by each line (a long press deletes one too).
    @State private var editing = false

    var body: some View {
        DocumentPage(about: "What the team keeps in mind about you between chats. Add to it here, or say \"remember that…\" in a chat.") {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.footnote).padding(.top, 8)
            }
            if items.isEmpty && loaded {
                Text("Nothing yet. Tap + to add something, like \"I'm vegetarian\" or \"My dentist is Dr. Rossi\".")
                    .foregroundStyle(.secondary)
                    .padding(.top, 16)
            }
            let shared = items.filter { $0.agent == nil }
            if !shared.isEmpty {
                DocHeading(title: specialists.isEmpty ? "Facts" : "Everyone",
                           note: specialists.isEmpty ? "Aide reads these at the start of every chat."
                               : "Every agent reads these at the start of a chat.")
                lines(shared)
            }
            ForEach(owners, id: \.self) { id in
                let agent = chat.agent(id)
                DocHeading(title: agent.name, note: "Only \(agent.name) reads these.") {
                    AgentMark(agent: agent, size: 20)
                }
                lines(items.filter { $0.agent == id })
            }
        }
        .animation(.snappy(duration: 0.2), value: editing)
        .animation(.snappy(duration: 0.2), value: items.map(\.id))
        .navigationTitle("Memory")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button(editing ? "Done" : "Edit", systemImage: editing ? "checkmark" : "pencil") { editing.toggle() }
                    .disabled(items.isEmpty)
                Button("Add", systemImage: "plus") { adding = true }
            }
        }
        .sheet(isPresented: $adding) {
            NewMemorySheet(agents: specialists) { text, owner in await add(text, owner: owner) }
        }
        .task { await load() }
    }

    private func lines(_ list: [MemoryItem]) -> some View {
        ForEach(list) { item in
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                DocBullet(text: item.text)
                if editing {
                    Button { Task { await remove(item) } } label: {
                        Image(systemName: "minus.circle.fill").foregroundStyle(.red).font(.title3)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Forget this")
                    .transition(.scale.combined(with: .opacity))
                }
            }
            #if os(iOS)
            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 12, style: .continuous))
            #endif
            .contextMenu {
                Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.text }
                Button("Forget", systemImage: "trash", role: .destructive) { Task { await remove(item) } }
            }
        }
    }

    private var specialists: [Agent] { chat.agents.filter { !$0.orchestrator } }

    /// Agents with items of their own, in the agents' order (unknown ones last).
    private var owners: [String] {
        let ids = Set(items.compactMap(\.agent))
        return chat.agents.map(\.id).filter(ids.contains) + ids.subtracting(chat.agents.map(\.id)).sorted()
    }

    private func rows(_ list: [MemoryItem]) -> some View {
        ForEach(list) { Text($0.text) }
            .onDelete { offsets in
                let doomed = offsets.map { list[$0] }
                Task { for item in doomed { await remove(item) } }
            }
    }

    private func load() async {
        do { items = try await env.api.memory(); error = nil } catch { self.error = describe(error) }
        loaded = true
    }

    private func describe(_ error: Error) -> String {
        if case APIError.server(404, _) = error { return "The server doesn't support Memory yet. Update the server first." }
        return error.localizedDescription
    }

    /// False when it didn't save, so the sheet stays open with the text.
    private func add(_ text: String, owner: String?) async -> Bool {
        do {
            items.insert(try await env.api.addMemory(text, agent: owner), at: 0)
            error = nil
            return true
        } catch {
            self.error = describe(error)
            return false
        }
    }

    private func remove(_ item: MemoryItem) async {
        do {
            try await env.api.deleteMemory(item.id)
            items.removeAll { $0.id == item.id }
        } catch { self.error = describe(error) }
    }
}

/// Something new to remember, and who reads it: everyone, or one specialist.
private struct NewMemorySheet: View {
    let agents: [Agent]
    let save: (String, String?) async -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    /// nil is everyone.
    @State private var owner: String?
    @State private var saving = false
    @FocusState private var focused: Bool

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Something Aide should remember", text: $text, axis: .vertical)
                        .lineLimit(3...8)
                        .focused($focused)
                }
                if !agents.isEmpty {
                    Section {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                chip("Everyone", tint: Theme.accent, selected: owner == nil) {
                                    Image(systemName: "person.2.fill").font(.caption)
                                } action: { owner = nil }
                                ForEach(agents) { agent in
                                    chip(agent.name, tint: agent.tint, selected: owner == agent.id) {
                                        AgentMark(agent: agent, size: 16)
                                    } action: { owner = agent.id }
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                        }
                        .listRowInsets(EdgeInsets())
                    } header: {
                        Text("Who reads it")
                    } footer: {
                        Text(owner == nil ? "Every agent reads it at the start of a chat."
                             : "Only \(agents.first { $0.id == owner }?.name ?? "this agent") reads it. Aide sees it too.")
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.grouped)
            .navigationTitle("New memory")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        Task {
                            saving = true
                            if await save(trimmed, owner) { dismiss() }
                            saving = false
                        }
                    }
                    .disabled(saving || trimmed.isEmpty)
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium, .large])
    }

    private func chip<Icon: View>(_ title: String, tint: Color, selected: Bool, @ViewBuilder icon: () -> Icon,
                                  action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                icon()
                Text(title).font(.subheadline.weight(selected ? .semibold : .regular))
            }
            .foregroundStyle(selected ? tint : .primary)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(selected ? tint.opacity(0.15) : Theme.chip, in: Capsule())
            .overlay(Capsule().strokeBorder(selected ? tint.opacity(0.5) : .clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .animation(.snappy(duration: 0.15), value: selected)
    }
}
