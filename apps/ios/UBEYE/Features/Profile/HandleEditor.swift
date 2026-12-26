import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct HandleEditor: View {
    let original: HandleEntry?
    let close: () -> Void
    let service: HandleService
    let finished: (HandleLibrary, Bool?) -> Void
    @State private var busy = false
    @State private var failure = ""
    private enum Sheet: String, Identifiable {
        case recording, upload
        var id: String { rawValue }
    }
    @State private var sheet: Sheet?
    @State private var dictated = false
    static let disclosure =
        "Sharing makes your title, text and any linked source available to UBEYE users and OpenAI via Vercel. Ask can combine shared answers, respond in your voice and cite you. Private drafts are excluded from future replies."
    static let keys = ["do", "know", "recommend"]
    static let categories = ["What I do", "What I know", "What I recommend"]
    static func label(_ key: String) -> String {
        keys.firstIndex(of: key).map { categories[$0] } ?? key
    }
    @State private var note: HandleEntry
    @State private var panel: Action?
    @FocusState private var focus: Field?
    private enum Field { case question, answer, link }
    private enum Action: String, Identifiable {
        case discard, share, withdraw, delete, details
        var id: String { rawValue }
        var title: String {
            switch self {
            case .discard: "Discard changes?"
            case .share: "Share on your Handle?"
            case .withdraw: "Make this answer private?"
            case .delete: "Delete this answer?"
            case .details: "How sharing works"
            }
        }
        var message: String {
            switch self {
            case .discard: "Your edits won’t be saved."
            case .delete: "This permanently removes the answer from your Handle."
            case .share, .details: HandleEditor.disclosure
            case .withdraw:
                "This saves your edits privately and removes this answer from future replies. Earlier replies won’t change."
            }
        }
    }
    init(
        original: HandleEntry?, category: String? = nil, service: HandleService, close: @escaping () -> Void,
        finished: @escaping (HandleLibrary, Bool?) -> Void
    ) {
        self.original = original
        self.close = close
        self.service = service
        self.finished = finished
        let key = category ?? Self.keys.randomElement()!
        let title = HandlePrompts.questions(key).randomElement()!
        _note = State(initialValue: original ?? .draft(title: title, category: key))
    }
    private var changed: Bool {
        if let original { return note != original }
        return note.hasNewContent
    }
    private var valid: Bool { note.valid }

    private func save(_ value: HandleEntry?) {
        guard !busy else { return }
        var command: [String: Any]
        if let value {
            if !value.approved, let original, original.approved, !changed {
                command = original.identity
                command["action"] = "withdraw"
            } else {
                command = value.payload
            }
        } else if let original {
            command = original.identity
            command["action"] = "delete"
        } else {
            return
        }
        busy = true
        failure = ""
        Task { @MainActor in
            defer { busy = false }
            do {
                let updated = try await service.library(command)
                finished(updated, value?.approved)
            } catch { failure = error.localizedDescription }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HandleBar(
                title: note.isInterview
                    ? (original == nil ? "New answer" : "Edit answer")
                    : (original == nil ? "New note" : "Edit entry"),
                back: { if changed { panel = .discard } else { close() } }
            ) {
                if focus != nil {
                    Button("Done") { focus = nil }.padding(.trailing, 12)
                } else {
                    Menu {
                        Button(note.isInterview ? "Edit question" : "Edit title", systemImage: "pencil") { focus = .question }
                        Button("Add by voice", systemImage: "mic") { sheet = .recording }
                        Button("How sharing works", systemImage: "info.circle") { panel = .details }
                        if original != nil {
                            Button("Delete answer", systemImage: "trash", role: .destructive) { panel = .delete }
                        }
                    } label: {
                        Image(systemName: "ellipsis").font(.headline).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Answer options")
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    categoryRow
                    TextField(titlePlaceholder, text: $note.title, axis: .vertical)
                        .font(.largeTitle.weight(.semibold)).tracking(-0.9)
                        .fixedSize(horizontal: false, vertical: true).focused($focus, equals: .question)
                        .accessibilityLabel(note.isInterview ? "Question" : "Title").padding(.top, 4)
                    if note.title.utf16.count > 100 {
                        Text("Use up to 100 characters.").font(.caption).foregroundStyle(Color.ubeyeRed)
                    }
                    if note.link != nil {
                        TextField("Source link", text: Binding(get: { note.link ?? "" }, set: { note.link = $0 }))
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled().focused(
                                $focus, equals: .link
                            )
                            .padding(.top, 15)
                    }
                    if note.kind == "video" {
                        Label("Linked profile video", systemImage: "video").font(.footnote).padding(.top, 12)
                    }
                    TextField(text: $note.body, axis: .vertical) {
                        Text(note.isInterview ? "Type your answer…" : "Write what you’d like to share…").foregroundStyle(Color.ubeyeMuted)
                    }
                    .font(.title3).fixedSize(horizontal: false, vertical: true)
                    .focused($focus, equals: .answer).accessibilityLabel(note.isInterview ? "Answer" : "Text").padding(.top, 22)
                    if note.body.utf16.count > 1800 {
                        Text("\(note.body.utf16.count) / 2,000").font(.footnote).foregroundStyle(
                            note.body.utf16.count > 2000 ? Color.ubeyeRed : .ubeyeMuted)
                    }
                    if !note.body.isEmpty && focus == nil {
                        Button {
                            focus = .answer
                        } label: {
                            Label(
                                (note.kind == "voice" || dictated) ? "Edit voice note" : "Edit text",
                                systemImage: (note.kind == "voice" || dictated) ? "waveform" : "pencil"
                            )
                            .font(.subheadline).foregroundStyle(Color.ubeyeMuted).frame(minHeight: 44)
                        }.padding(.top, 12)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 24).padding(.top, 25)
            }.scrollBounceBehavior(.basedOnSize).scrollDismissesKeyboard(.interactively)
            if focus == nil {
                if note.body.isEmpty && original == nil {
                    VStack(spacing: 6) {
                        Button {
                            sheet = .recording
                        } label: {
                            Label(note.isInterview ? "Answer by voice" : "Record a voice note", systemImage: "mic.fill").handleAction()
                        }
                        if note.canRotate {
                            Button("Try another question") { note.nextQuestion() }.frame(minHeight: 44)
                        }
                        if !changed {
                            Button { sheet = .upload } label: {
                                Label("Upload a file", systemImage: "arrow.up.doc")
                                    .foregroundStyle(Color.ubeyeMuted).frame(minHeight: 44)
                            }
                        }
                    }.padding(.horizontal, 24).padding(.bottom, 10)
                } else {
                    actions
                }
            }
        }
        .disabled(busy)
        .overlay { if busy { ProgressView().padding().background(.regularMaterial, in: Capsule()) } }
        .sheet(item: $sheet) { destination in
            switch destination {
            case .recording:
                HandleVoiceSheet(service: service) { text in
                    note.body += (note.body.isEmpty ? "" : " ") + text
                    dictated = true
                }.presentationDetents([.medium, .large])
            case .upload:
                HandleUploadSheet(service: service) { draft in
                    note.kind = "file"
                    note.title = draft.title
                    note.body = draft.body
                    dictated = false
                }.presentationDetents([.medium, .large])
            }
        }
        .alert(
            "Couldn’t save changes", isPresented: Binding(get: { !failure.isEmpty }, set: { if !$0 { failure = "" } })
        ) {
            Button("OK") {}
        } message: {
            Text(failure)
        }
        .alert(
            panel?.title ?? "",
            isPresented: Binding(get: { panel != nil }, set: { if !$0 { panel = nil } }),
            presenting: panel
        ) { action in
            switch action {
            case .discard: Button("Discard changes", role: .destructive) { close() }
            case .delete: Button("Delete", role: .destructive) { save(nil) }
            case .share:
                Button("Share answer") {
                    var result = note
                    result.approved = true
                    save(result)
                }
            case .withdraw:
                Button("Make private") {
                    var result = note
                    result.approved = false
                    save(result)
                }
            case .details: Button("Done") {}
            }
            if action != .details { Button("Cancel", role: .cancel) {} }
        } message: { action in
            Text(action.message)
        }
    }

    private var titlePlaceholder: String {
        if note.isInterview { return "Write a question" }
        if note.kind != "note" { return "Title" }
        return note.displayTitle.isEmpty ? "Title (optional)" : note.displayTitle
    }

    private var categoryRow: some View {
        HStack(spacing: 12) {
            Menu {
                Picker("Category", selection: Binding(get: { note.category }, set: { note.selectCategory($0) })) {
                    ForEach(Self.keys, id: \.self) { Text(Self.label($0)).tag($0) }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(Self.label(note.category))
                    Image(systemName: "chevron.down").font(.caption.weight(.medium))
                }.frame(minHeight: 44)
            }.accessibilityLabel("Category, \(Self.label(note.category))")
            Spacer(minLength: 0)
            if original == nil && (note.isInterview || (note.kind == "note" && note.title.isEmpty)) {
                Button(note.isInterview ? "No prompt" : "Use a prompt") {
                    focus = nil
                    note.togglePrompt()
                }.frame(minHeight: 44).foregroundStyle(Color.ubeyeInk)
            }
        }.font(.subheadline).foregroundStyle(Color.ubeyeMuted)
    }

    private var actions: some View {
        VStack(spacing: 6) {
            Button {
                panel = .details
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: note.approved ? "globe" : "lock")
                    Text(note.approved ? "Shared with people and AI" : "Private until you share")
                    Image(systemName: "info.circle").font(.footnote)
                }.font(.subheadline).foregroundStyle(Color.ubeyeMuted).frame(minHeight: 44)
            }
            Button {
                if note.approved && !changed { close() } else { panel = .share }
            } label: {
                Text(note.approved ? (changed ? "Save changes" : "Done") : "Share on my Handle")
                    .handleAction()
            }.disabled(!valid).opacity(valid ? 1 : 0.4)
            Button {
                if note.approved { panel = .withdraw } else { save(note) }
            } label: {
                Text(note.approved ? "Make private" : "Save privately").frame(minHeight: 48)
            }.disabled(!valid).opacity(valid ? 1 : 0.45)
        }.padding(.horizontal, 24).padding(.bottom, 10)
    }
}

private struct HandleUploadSheet: View {
    let service: HandleService
    let review: (HandleImport.Text) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var browsing = false
    @State private var selection: PhotosPickerItem?
    @State private var url: URL?
    @State private var file: HandleImport?
    @State private var sending = false
    @State private var failure = ""

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Text("Upload a file").font(.title2.weight(.medium))
                if !failure.isEmpty { Text(failure).foregroundStyle(Color.ubeyeRed) }
                if let file {
                    Text(file.name).font(.headline).lineLimit(2)
                    Text(file.mime == "text/plain"
                        ? "Text is read on this device. Review it before saving or sharing."
                        : "This sends the file to OpenAI via Vercel to prepare a draft. Only the text you choose to keep is saved. Check it before sharing."
                    ).font(.subheadline)
                    Button { sending = true } label: {
                        Text(sending ? "Preparing draft…" : file.mime == "text/plain" ? "Review text" : "Send to OpenAI and draft")
                            .handleAction()
                    }.disabled(sending)
                } else if selection != nil || url != nil {
                    ProgressView("Opening file…")
                } else {
                    Text("Choose a PDF, TXT, JPEG, PNG, WebP or short audio or video file up to 4 MB. Videos use speech only.")
                        .font(.subheadline).foregroundStyle(Color.ubeyeMuted)
                    Button { browsing = true } label: {
                        Label("Choose from Files", systemImage: "folder").handleAction()
                    }
                    PhotosPicker(selection: $selection, matching: .any(of: [.images, .videos]), preferredItemEncoding: .compatible) {
                        Label("Photo Library", systemImage: "photo.on.rectangle").frame(minHeight: 44)
                    }
                }
                Button("Cancel") { dismiss() }.frame(minHeight: 44)
            }.multilineTextAlignment(.center).padding(24)
        }
        .fileImporter(isPresented: $browsing, allowedContentTypes: HandleImport.types) { result in
            do { url = try result.get() } catch { failure = error.localizedDescription }
        }
        .task(id: url) {
            guard let url else { return }
            await load { try await HandleImport.open(url) }
        }
        .task(id: selection) {
            guard let selection else { return }
            await load {
                guard let file = try await selection.loadTransferable(type: HandleImport.self) else {
                    throw HandleFailure(error: "Choose a supported photo or video.")
                }
                return file
            }
        }
        .task(id: sending) {
            guard sending, let file else { return }
            failure = ""
            do {
                let draft = try await service.importDraft(file)
                try Task.checkCancellation()
                review(draft)
                dismiss()
            } catch {
                if !Task.isCancelled {
                    failure = error.localizedDescription
                    sending = false
                }
            }
        }
    }

    private func load(_ read: () async throws -> HandleImport) async {
        failure = ""
        do {
            let value = try await read()
            try Task.checkCancellation()
            file = value
        } catch {
            guard !Task.isCancelled else { return }
            failure = error.localizedDescription
            selection = nil
            url = nil
        }
    }
}

extension HandleImport: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { try await open($0.file) }
        FileRepresentation(importedContentType: .movie) { try await open($0.file) }
    }
}
