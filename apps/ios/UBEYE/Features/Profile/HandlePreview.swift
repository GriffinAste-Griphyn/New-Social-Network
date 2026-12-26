import AVKit
import SwiftUI

struct HandlePreview: View {
    let service: HandleService
    let library: HandleLibrary
    let close: () -> Void
    @State private var selected: HandleEntry?
    @State private var reply: HandleReply?
    @State private var source: HandleReply.Source?
    @State private var failure = ""
    @State private var fullAsk = false
    private var question: String { selected?.title ?? library.shared.first?.title ?? "" }

    var body: some View {
        VStack(spacing: 0) {
            HandleBar(title: "Preview", back: close) {
                Button("Ask") { fullAsk = true }.padding(.trailing, 12)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Ask @\(library.handle)").font(.subheadline.weight(.medium)).foregroundStyle(
                        Color.ubeyeMuted)
                    Text(question).font(.title.weight(.semibold)).tracking(-0.6)
                        .fixedSize(horizontal: false, vertical: true).padding(.top, 12)
                    Divider().padding(.vertical, 28)
                    if let reply {
                        answer(reply)
                    } else if !failure.isEmpty {
                        Text(failure)
                    } else {
                        ProgressView("Checking shared answers…")
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 24).padding(.top, 42)
            }.scrollBounceBehavior(.basedOnSize)
            if library.shared.count > 1 {
                Menu {
                    ForEach(library.shared) { item in
                        Button(item.title) {
                            reply = nil
                            failure = ""
                            selected = item
                        }
                        .disabled(item.title == question)
                    }
                } label: {
                    HStack(spacing: 8) {
                        Text("Preview another answer")
                        Image(systemName: "chevron.down").font(.caption)
                    }.frame(minHeight: 48)
                }.font(.body.weight(.medium)).padding(.bottom, 20)
            }
        }
        .task(id: question) {
            do {
                let result = try await service.preview(handle: library.handle, question: question)
                try Task.checkCancellation()
                reply = result
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
        .sheet(item: $source) { item in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text("@\(library.handle)").foregroundStyle(Color.ubeyeMuted)
                        Spacer()
                        Button("Done") { source = nil }
                    }
                    Text(item.title).font(.title.bold())
                    Text(item.body).font(.title3).lineSpacing(4).textSelection(.enabled)
                    if let link = item.link, let url = URL(string: link), url.scheme == "https" {
                        Link(link, destination: url).foregroundStyle(Color.ubeyeRed)
                    }
                    if let clip = item.clip, let url = URL(string: clip.videoUrl), url.scheme == "https" {
                        VideoPlayer(player: AVPlayer(url: url)).frame(height: 310)
                    }
                }.padding(24)
            }.presentationDragIndicator(.visible)
        }
        .fullScreenCover(isPresented: $fullAsk) { HandleWebWorkspace(asking: AskTarget(handle: library.handle, creatorID: "self")) }
    }

    @ViewBuilder private func answer(_ result: HandleReply) -> some View {
        if result.sources.isEmpty {
            Text(result.mode == "changed" ? "Sources changed. Reopen the preview." : "No matching shared answer yet.")
        } else {
            Label(result.mode == "search" ? "Keyword results" : "AI reply", systemImage: "text.bubble")
                .font(.subheadline).foregroundStyle(Color.ubeyeMuted)
            Text(
                result.sentences.map { sentence in
                    sentence.text + (result.sources.count > 1 ? sentence.citations.map { " [\($0+1)]" }.joined() : "")
                }.joined(separator: " ")
            ).font(.title3).lineSpacing(4).padding(.top, 12)
            ForEach(Array(result.sources.enumerated()), id: \.element.id) { index, item in
                Button {
                    source = item
                } label: {
                    HStack(spacing: 15) {
                        Capsule().fill(Color.ubeyeRed).frame(width: 2)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(
                                (result.sources.count > 1 ? "Source \(index+1)" : "Source") + " · @\(library.handle)"
                            )
                            .font(.footnote).foregroundStyle(Color.ubeyeMuted)
                            Text(item.title).font(.body.weight(.medium)).lineLimit(2)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.right").font(.footnote).foregroundStyle(Color.ubeyeMuted)
                    }.fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading).contentShape(
                        Rectangle())
                }.padding(.top, 26).accessibilityHint("Read the original answer")
            }
        }
    }
}
