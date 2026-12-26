import SwiftUI

struct HandleLibraryView: View {
    let service: HandleService
    let close: () -> Void
    @State private var library: HandleLibrary?
    @State private var shared = true
    @State private var category = "All categories"
    @State private var loading = false
    @State private var failure = ""
    @State private var tools = false
    @State private var privacy = false
    @State private var notice = ""
    @State private var path: [Route] = []
    private enum Route: Hashable {
        case add
        case edit(String)
        case preview
    }

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                HStack {
                    Button(action: close) {
                        Image(systemName: "xmark").frame(width: 44, height: 44)
                    }.accessibilityLabel("Close").padding(.leading, -12)
                    Text("My Handle").font(.headline)
                    Spacer()
                    if let library, !library.shared.isEmpty {
                        Button("Preview") { path.append(.preview) }
                            .font(.body.weight(.medium)).frame(minHeight: 44).disabled(loading)
                    }
                    Menu {
                        Button("Import or manage sources", systemImage: "square.and.arrow.down") { tools = true }
                        Picker("Category", selection: $category) {
                            ForEach(["All categories"] + HandleEditor.categories, id: \.self) { Text($0) }
                        }
                        Button("Refresh", systemImage: "arrow.clockwise") { Task { await reload() } }
                        Button("How sharing works", systemImage: "info.circle") { privacy = true }
                    } label: {
                        Image(systemName: "ellipsis").font(.headline).frame(width: 44, height: 44)
                    }.accessibilityLabel("More options").padding(.trailing, -12).disabled(loading)
                }.padding(.horizontal, 24)
                if let library {
                    content(library).disabled(loading)
                } else if failure.isEmpty {
                    Spacer()
                    ProgressView()
                    Spacer()
                } else {
                    Spacer()
                    Text(failure).multilineTextAlignment(.center).padding()
                    Button("Try again") { Task { await reload() } }.foregroundStyle(Color.ubeyeRed)
                    Spacer()
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Route.self) { route in
                Group {
                    switch route {
                    case .add: editor(nil)
                    case .edit(let id):
                        if let entry = library?.items.first(where: { $0.id == id }) { editor(entry) }
                    case .preview:
                        if let library {
                            HandlePreview(service: service, library: library, close: { path.removeAll() })
                        }
                    }
                }.toolbar(.hidden, for: .navigationBar)
            }
        }
        .task { await reload() }
        .buttonStyle(.plain).foregroundStyle(Color.ubeyeInk).tint(.ubeyeRed)
        .background(Color.white).preferredColorScheme(.light)
        .fullScreenCover(isPresented: $tools, onDismiss: { Task { await reload() } }) {
            HandleWebWorkspace(asking: nil)
        }
        .alert("How sharing works", isPresented: $privacy) {
            Button("Done") {}
        } message: {
            Text(HandleEditor.disclosure)
        }
        .overlay(alignment: .bottom) {
            if !notice.isEmpty && path.isEmpty {
                Text(notice).font(.subheadline).foregroundStyle(.white).padding(.horizontal, 18).padding(
                    .vertical, 10
                )
                .background(Color.ubeyeInk, in: Capsule()).padding(.bottom, 88).allowsHitTesting(false)
                .task(id: notice) {
                    try? await Task.sleep(for: .seconds(2))
                    if !Task.isCancelled { notice = "" }
                }
            }
        }
    }

    private func content(_ library: HandleLibrary) -> some View {
        let rows = library.items.filter {
            $0.approved == shared && (category == "All categories" || HandleEditor.label($0.category) == category)
        }
        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("@\(library.handle)").font(.largeTitle.weight(.semibold)).tracking(-1.1)
                        .minimumScaleFactor(0.6).lineLimit(1).padding(.top, 30)
                    Text("People can read the answers you share. Ask can cite them and link back to you.")
                        .lineSpacing(3).foregroundStyle(Color.ubeyeMuted).padding(.top, 9)
                    HStack(spacing: 26) {
                        tab("Shared", true, library.shared.count)
                        tab("Private", false, library.items.count - library.shared.count)
                        Spacer()
                    }.padding(.top, 25).background(alignment: .bottom) { Divider() }
                    if category != "All categories" {
                        Button {
                            category = "All categories"
                        } label: {
                            Label(category, systemImage: "xmark.circle").font(.subheadline).frame(minHeight: 44)
                        }
                    }
                    if !failure.isEmpty {
                        Text(failure).foregroundStyle(Color.ubeyeRed).padding(.top)
                    }
                    if rows.isEmpty {
                        Text(shared ? "No shared answers here yet." : "No private drafts here.").foregroundStyle(
                            Color.ubeyeMuted
                        ).padding(.top, 30)
                    }
                    ForEach(rows) { entry in
                        Button {
                            path.append(.edit(entry.id))
                        } label: {
                            HStack(spacing: 16) {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(entry.title).font(.body.weight(.medium)).tracking(-0.25)
                                    Text(entry.body).font(.subheadline).lineSpacing(2).foregroundStyle(
                                        Color.ubeyeMuted
                                    ).lineLimit(2)
                                }.frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
                                Image(systemName: "chevron.right").font(.footnote.weight(.medium)).foregroundStyle(
                                    .tertiary)
                            }.padding(.vertical, 21).contentShape(Rectangle())
                        }
                        if entry.id != rows.last?.id { Divider() }
                    }
                }.padding(.horizontal, 24)
            }.refreshable { await reload() }
            Button {
                path.append(.add)
            } label: {
                Label("Add an answer", systemImage: "plus").handleAction()
            }.padding(.horizontal, 24).padding(.bottom, 16).padding(.top, 10)
        }
    }

    private func tab(_ title: String, _ state: Bool, _ count: Int) -> some View {
        Button {
            shared = state
        } label: {
            HStack(spacing: 6) {
                Text(title).font(.body.weight(shared == state ? .semibold : .regular))
                Text("\(count)").font(.subheadline).foregroundStyle(Color.ubeyeMuted)
            }.foregroundStyle(shared == state ? Color.ubeyeInk : Color.ubeyeMuted)
                .frame(minHeight: 47).overlay(alignment: .bottom) {
                    if state == shared { Capsule().fill(Color.ubeyeRed).frame(height: 2) }
                }
        }.accessibilityAddTraits(shared == state ? .isSelected : [])
    }

    private func reload() async {
        guard !loading, path.isEmpty else { return }
        loading = true
        defer { loading = false }
        failure = ""
        do { library = try await service.library() } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    private func editor(_ original: HandleEntry?) -> some View {
        HandleEditor(
            original: original, category: HandleEditor.keys.first { HandleEditor.label($0) == category },
            service: service, close: { path.removeAll() }
        ) { updated, status in
            library = updated
            category = "All categories"
            if let status { shared = status }
            notice = status.map { $0 ? "Shared on your Handle" : "Saved privately" } ?? "Answer deleted"
            path.removeAll()
            UBEYEFeedback.success()
        }
    }
}

extension View {
    func handleAction() -> some View {
        self.font(.body.weight(.semibold)).foregroundStyle(.white)
            .frame(maxWidth: .infinity).frame(minHeight: 56).background(Color.ubeyeRed, in: Capsule())
    }
}

struct HandleBar<Trailing: View>: View {
    let title: String
    let back: () -> Void
    @ViewBuilder var trailing: () -> Trailing
    var body: some View {
        HStack(spacing: 0) {
            Button(action: back) {
                Image(systemName: "chevron.left").font(.title3.weight(.medium)).frame(width: 44, height: 44)
            }.accessibilityLabel("Back")
            Spacer()
            trailing()
        }.overlay { Text(title).font(.headline) }.padding(.horizontal, 10).frame(minHeight: 44)
    }
}
