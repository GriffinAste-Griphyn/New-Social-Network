import AVFoundation
import SwiftUI

struct HandleVoiceSheet: View {
    let service: HandleService
    let append: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
    @State private var recorder: AVAudioRecorder?
    @State private var player: AVAudioPlayer?
    @State private var seconds = 0
    @State private var ready = false
    @State private var sending = false
    @State private var failure = ""

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Text(ready ? "Review recording" : "Voice answer").font(.title2.weight(.medium))
                if !failure.isEmpty { Text(failure).foregroundStyle(Color.ubeyeRed) }
                if ready {
                    Button {
                        player?.stop()
                        player = try? AVAudioPlayer(contentsOf: url)
                        if player?.play() != true { failure = "Couldn’t play this recording." }
                    } label: {
                        Label("Play recording", systemImage: "play.fill")
                    }
                    Text(
                        "Transcribing sends this audio to OpenAI via Vercel. UBEYE saves only the text you choose to keep."
                    ).font(.subheadline)
                    Button {
                        sending = true
                    } label: {
                        Text(sending ? "Transcribing…" : "Transcribe").handleAction()
                    }.disabled(sending)
                } else if recorder != nil {
                    Text(String(format: "%d:%02d / 2:00", seconds / 60, seconds % 60)).monospacedDigit()
                    Button {
                        stop()
                    } label: {
                        Label("Stop", systemImage: "stop.fill").handleAction()
                    }
                } else if failure.isEmpty {
                    ProgressView()
                }
                Button(ready ? "Discard recording" : "Cancel") { dismiss() }.frame(minHeight: 44)
            }.multilineTextAlignment(.center).padding(28)
        }
        .task {
            guard await AVAudioApplication.requestRecordPermission() else {
                failure = "Allow microphone access in Settings to record an answer."
                return
            }
            guard !Task.isCancelled else { return }
            do {
                guard AppAudioSession.configureForVideoRecording() else { throw URLError(.cannotCreateFile) }
                let device = try AVAudioRecorder(
                    url: url,
                    settings: [
                        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1,
                        AVEncoderBitRateKey: 96000,
                    ])
                guard device.record(forDuration: 120) else { throw URLError(.cannotCreateFile) }
                recorder = device
                while !Task.isCancelled && recorder != nil {
                    try await Task.sleep(for: .milliseconds(250))
                    if !device.isRecording {
                        stop()
                        break
                    }
                    seconds = Int(device.currentTime)
                }
            } catch {
                if !Task.isCancelled { failure = "Couldn’t start recording. Try again." }
                AppAudioSession.configureForVideoPlayback()
            }
        }
        .task(id: sending) {
            guard sending else { return }
            player?.stop()
            do {
                let text = try await service.transcribe(Data(contentsOf: url))
                try Task.checkCancellation()
                append(text)
                dismiss()
            } catch {
                if !Task.isCancelled {
                    failure = error.localizedDescription
                    sending = false
                }
            }
        }
        .onChange(of: phase) { _, new in
            if new == .background {
                stop()
                player?.stop()
            }
        }
        .onDisappear {
            stop()
            player?.stop()
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func stop() {
        guard let recorder else { return }
        recorder.stop()
        self.recorder = nil
        ready = true
        AppAudioSession.configureForVideoPlayback()
    }
}
