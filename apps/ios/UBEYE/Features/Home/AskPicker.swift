import SwiftUI

extension APIClient {
    // Keep only stable creator IDs on this device. Never persist questions or suggested topics.
    var recentAskCreatorIDs: [String] {
        guard let accountScope else { return [] }
        return UserDefaults.standard.stringArray(forKey: "ubeye.ask.ids.\(accountScope)") ?? []
    }

    func rememberAskCreator(_ id: String) {
        guard let accountScope else { return }
        let recent = [id] + recentAskCreatorIDs.filter { $0 != id }.prefix(1)
        UserDefaults.standard.set(recent, forKey: "ubeye.ask.ids.\(accountScope)")
    }
}

private struct AskPerson: Decodable, Identifiable {
    let handle: String
    let name: String
    let avatar: URL?
    let question: String
    let creatorId: String
    let suggestionRef: String
    var id: String { creatorId }
    var target: AskTarget { AskTarget(handle: handle, creatorID: creatorId) }
}

private struct AskDirectory: Decodable {
    let recent: [AskPerson]
    let suggestions: [AskPerson]
}

struct AskPicker: View {
    private enum Destination: Identifiable {
        case mine, ask(AskTarget, suggestion: String?), profile(AskTarget)

        var id: String {
            switch self {
            case .mine: return "mine"
            case .ask(let person, _): return "ask-" + person.creatorID
            case .profile(let person): return "profile-" + person.creatorID
            }
        }
    }

    private struct Search: Encodable {
        let query: String
        let recentIds: [String]
    }

    @EnvironmentObject private var api: APIClient
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var query = ""
    @State private var directory: AskDirectory?
    @State private var failed = false
    @State private var retry = 0
    @State private var destination: Destination?
    @FocusState private var searching: Bool

    private var term: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).drop(while: { $0 == "@" }).lowercased()
    }

    var body: some View {
        VStack(spacing: 12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .top) {
                            Text("Who do you want to ask?")
                                .font(UBEYETypography.title)
                                .accessibilityAddTraits(.isHeader)
                                .padding(.top, 8)
                            Spacer(minLength: 0)
                            Button { dismiss() } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 14))
                                    .foregroundStyle(Color.ubeyeMuted)
                                    .frame(width: 28, height: 28)
                                    .background(Color.ubeyeSubtle, in: Circle())
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel("Close")
                        }
                        Text("AI answers using sources each person approves.")
                            .font(UBEYETypography.secondary)
                            .foregroundStyle(Color.ubeyeMuted)
                    }

                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").accessibilityHidden(true)
                        TextField("Search by name or @handle", text: $query,
                                  prompt: Text(typeSize.isAccessibilitySize ? "Search" : "Search by name or @handle")
                                      .foregroundColor(.ubeyeMuted))
                            .foregroundStyle(Color.ubeyeInk)
                            .focused($searching)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .submitLabel(.search)
                        if !query.isEmpty {
                            Button { query = "" } label: {
                                Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                            }
                            .accessibilityLabel("Clear search")
                        }
                    }
                    .foregroundStyle(Color.ubeyeMuted)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(Color.ubeyeSubtle, in: RoundedRectangle(cornerRadius: 14))

                    if failed {
                        Text("Couldn’t load handles.").foregroundStyle(Color.ubeyeMuted)
                        Button("Try again") { retry += 1 }
                            .frame(minHeight: 44).foregroundStyle(Color.ubeyeRed)
                    } else if let directory {
                        if directory.recent.isEmpty && directory.suggestions.isEmpty {
                            Text(term.isEmpty ? "No handles have shared answers yet." : "No matching handles with approved sources.")
                                .foregroundStyle(Color.ubeyeMuted)
                        }
                        section("Recently visited", people: directory.recent)
                        section(term.isEmpty ? "Suggested" : "Results", people: directory.suggestions)
                    } else {
                        ProgressView("Finding handles…").frame(maxWidth: .infinity)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)

            if !searching {
                Button { destination = .mine } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "sparkles").font(.title2).foregroundStyle(Color.ubeyeRed)
                        labels("My Handle", detail: "Choose what your AI can answer.")
                        Image(systemName: "chevron.right").font(.footnote).foregroundStyle(Color.ubeyeMuted)
                    }
                    .padding(12)
                    .background(Color.ubeyeSubtle, in: RoundedRectangle(cornerRadius: 14))
                }
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 18)
        .padding(.top, 24)
        .padding(.bottom, 8)
        .ubeyeScreen()
        .presentationDragIndicator(.visible)
        .presentationDetents(typeSize.isAccessibilitySize || searching ? [.large] : [.height(560), .large])
        .task(id: "\(retry):\(term)") { await load(term) }
        .fullScreenCover(item: $destination, onDismiss: { retry += 1 }) { target in
            switch target {
            case .mine: HandleWorkspace()
            case .ask(let person, let suggestion):
                HandleWebWorkspace(asking: person, suggestionRef: suggestion)
            case .profile(let person):
                AskPublicProfile(target: person, returningToAsk: false)
            }
        }
    }

    @ViewBuilder
    private func section(_ title: String, people: [AskPerson]) -> some View {
        if !people.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(UBEYETypography.rowTitle).accessibilityAddTraits(.isHeader)
                ForEach(people) { person in
                    HStack(alignment: .top, spacing: 12) {
                        Button {
                            searching = false
                            destination = .profile(person.target)
                        } label: {
                            RemoteAvatar(url: person.avatar, size: 44, name: person.name)
                        }
                        .accessibilityLabel("View @\(person.handle)’s profile")
                        VStack(alignment: .leading, spacing: 0) {
                            Button {
                                searching = false
                                destination = .ask(person.target, suggestion: nil)
                            } label: {
                                Text("@\(person.handle)")
                                    .font(UBEYETypography.rowTitle)
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel("Ask @\(person.handle)")
                            Button {
                                searching = false
                                destination = .ask(person.target, suggestion: person.suggestionRef)
                            } label: {
                                HStack(spacing: 10) {
                                    Text(person.question)
                                        .font(UBEYETypography.secondary)
                                        .foregroundStyle(Color.ubeyeMuted)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Image(systemName: "arrow.up.right").accessibilityHidden(true)
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .accessibilityHint("Send this question to @\(person.handle)’s AI")
                        }
                        .multilineTextAlignment(.leading)
                    }
                    .padding(.vertical, 6)
                    if person.id != people.last?.id {
                        Divider().padding(.leading, 56)
                    }
                }
            }
        }
    }

    private func labels(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(UBEYETypography.rowTitle)
            Text(detail).font(UBEYETypography.secondary).foregroundStyle(Color.ubeyeMuted)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func load(_ text: String) async {
        guard !Task.isCancelled else { return }
        directory = nil
        failed = false
        do {
            if !text.isEmpty { try await Task.sleep(for: .milliseconds(250)) }
            let body = Search(query: text, recentIds: text.isEmpty ? api.recentAskCreatorIDs : [])
            let result: AskDirectory = try await api.post("/api/mobile/handles", body: body)
            guard !Task.isCancelled, term == text else { return }
            directory = result
        } catch {
            guard !Task.isCancelled, term == text else { return }
            failed = true
        }
    }
}
