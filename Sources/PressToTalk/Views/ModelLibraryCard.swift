import SwiftUI

/// Settings' speech models: one light card, a row per model — a short line on
/// what it is, and one action. The model in use carries a check.
struct ModelLibraryCard: View {
    @ObservedObject var localTranscription: LocalTranscriptionService

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                SectionHeader(title: "Speech model", icon: "waveform")
                Spacer()
                Text("On this Mac · audio never leaves it")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.textTertiary)
            }

            SpeechModelList(localTranscription: localTranscription, models: localTranscription.libraryModels)
        }
    }
}

/// The rows, in one card.
struct SpeechModelList: View {
    @ObservedObject var localTranscription: LocalTranscriptionService
    let models: [String]
    @State private var pendingDeletion: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                ForEach(Array(models.enumerated()), id: \.element) { index, model in
                    if index > 0 {
                        Rectangle().fill(Theme.divider).frame(height: 1).padding(.leading, 62)
                    }
                    SpeechModelRow(
                        localTranscription: localTranscription,
                        model: model,
                        onDelete: { pendingDeletion = model }
                    )
                }
            }
            .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.cardBorder, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .shadow(color: .black.opacity(0.03), radius: 10, y: 3)

            if let error = localTranscription.lastError {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundColor(Theme.accentRed)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
        .alert("Delete this model?", isPresented: Binding(
            get: { pendingDeletion != nil },
            set: { if !$0 { pendingDeletion = nil } }
        )) {
            Button("Cancel", role: .cancel) { pendingDeletion = nil }
            Button("Delete", role: .destructive) {
                if let model = pendingDeletion {
                    do {
                        try localTranscription.deleteModel(model)
                    } catch {
                        localTranscription.lastError = "Couldn't delete: \(error.localizedDescription)"
                    }
                }
                pendingDeletion = nil
            }
        } message: {
            if let model = pendingDeletion {
                Text("\(localTranscription.modelDisplayName[model] ?? model) will be removed from this Mac. You can download it again at any time.")
            }
        }
    }
}

private struct SpeechModelRow: View {
    @ObservedObject var localTranscription: LocalTranscriptionService
    let model: String
    let onDelete: () -> Void
    @State private var hovering = false

    private var info: SpeechModelInfo { localTranscription.info(model) }
    private var isInstalled: Bool { localTranscription.isModelDownloaded(model) }
    private var isActive: Bool { localTranscription.selectedModel == model && isInstalled && !isBusy }
    private var isBusy: Bool { localTranscription.busyModel == model }
    private var isRecommended: Bool { model == LocalTranscriptionService.recommendedModel }
    private var canPick: Bool { !isActive && localTranscription.busyModel == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                SpeechModelIcon(model: model, dimmed: !isInstalled && !isBusy)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(info.name)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(Theme.textPrimary)
                        if isRecommended {
                            Text("Recommended")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundColor(Theme.accentGreen)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Theme.accentGreen.opacity(0.1)))
                        }
                    }
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundColor(Theme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 8)

                trailing
            }

            if isBusy && localTranscription.isDownloading && !localTranscription.isPreparing {
                ThinProgressBar(value: localTranscription.downloadProgress)
                    .padding(.leading, 48)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(hovering && canPick && isInstalled ? Theme.subtleFill : Color.clear)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { if canPick && isInstalled { localTranscription.startLoading(model) } }
        .contextMenu {
            if isInstalled { Button("Delete from this Mac", role: .destructive, action: onDelete) }
        }
        .animation(.easeOut(duration: 0.15), value: hovering)
        .animation(.easeOut(duration: 0.2), value: isBusy)
    }

    /// Size and one line on what the model is good at.
    private var subtitle: String {
        if isBusy {
            if localTranscription.isModelLoading { return "Loading…" }
            if localTranscription.isPreparing { return "Getting it ready for this Mac…" }
            if localTranscription.isDownloading {
                return "Downloading · \(Int((localTranscription.downloadProgress * 100).rounded()))% of \(info.size)"
            }
            return "Loading…"
        }
        return [info.note, info.size].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @ViewBuilder
    private var trailing: some View {
        if isBusy {
            HStack(spacing: 10) {
                if !localTranscription.isDownloading || localTranscription.isPreparing {
                    Spinner(size: 13, color: Theme.textTertiary, lineWidth: 1.5)
                }
                Button(action: { localTranscription.cancelLoading() }) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(Theme.textTertiary)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Theme.subtleFill))
                }
                .buttonStyle(.plain)
                .help("Cancel")
            }
        } else if isActive {
            HStack(spacing: 8) {
                if hovering { deleteButton }
                Label("In use", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(Theme.accentGreen)
            }
        } else if isInstalled {
            HStack(spacing: 8) {
                if hovering { deleteButton }
                Text("Use")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(hovering ? Theme.accentBlue : Theme.textTertiary)
            }
        } else {
            Button(action: { localTranscription.startLoading(model) }) {
                Text("Download")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Theme.accentBlue)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Theme.accentBlue.opacity(0.1)))
            }
            .buttonStyle(.plain)
            .disabled(localTranscription.busyModel != nil)
            .opacity(localTranscription.busyModel != nil ? 0.4 : 1)
        }
    }

    private var deleteButton: some View {
        Button(action: onDelete) {
            Image(systemName: "trash")
                .font(.system(size: 11))
                .foregroundColor(Theme.textTertiary)
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.plain)
        .help("Delete from this Mac")
        .transition(.opacity)
    }
}

/// A soft tinted tile: a bolt for Parakeet, a waveform for Whisper.
struct SpeechModelIcon: View {
    let model: String
    var dimmed = false

    var body: some View {
        let parakeet = model == LocalTranscriptionService.parakeetModel
        let tint = parakeet ? Theme.accentGreen : Theme.accentBlue
        RoundedRectangle(cornerRadius: 9)
            .fill(tint.opacity(dimmed ? 0.06 : 0.11))
            .frame(width: 36, height: 36)
            .overlay(
                Image(systemName: parakeet ? "bolt.fill" : "waveform")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(tint.opacity(dimmed ? 0.5 : 1))
            )
    }
}

/// First launch: the recommended model downloading by itself, in one quiet
/// card. If it fails or is cancelled, one button tries again.
struct ModelSetupBanner: View {
    @ObservedObject var localService = LocalTranscriptionService.shared

    private var model: String { LocalTranscriptionService.recommendedModel }
    private var busy: Bool { localService.busyModel != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                SpeechModelIcon(model: localService.busyModel ?? model)

                VStack(alignment: .leading, spacing: 3) {
                    Text(busy ? "Setting up dictation" : "Dictation needs a speech model")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(Theme.textPrimary)
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundColor(Theme.textSecondary)
                }

                Spacer()

                if busy {
                    Button("Cancel") { localService.cancelLoading() }
                        .buttonStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundColor(Theme.textTertiary)
                } else {
                    Button(action: { localService.startLoading(model) }) {
                        Text("Download")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(Theme.accentBlue))
                    }
                    .buttonStyle(.plain)
                }
            }

            if busy {
                ThinProgressBar(value: localService.isPreparing ? 1 : localService.downloadProgress)
            }

            if let error = localService.lastError, !busy {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundColor(Theme.accentRed)
            }
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 16).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Theme.cardBorder, lineWidth: 1))
        .shadow(color: .black.opacity(0.04), radius: 12, y: 4)
    }

    private var detail: String {
        let name = localService.modelDisplayName[localService.busyModel ?? model] ?? model
        let size = localService.info(localService.busyModel ?? model).size
        if busy {
            if localService.isPreparing { return "\(name) is downloaded — getting it ready for this Mac…" }
            return "Downloading \(name) · \(Int((localService.downloadProgress * 100).rounded()))% of \(size)"
        }
        return "\(name), \(size). It runs on this Mac; the audio never leaves it."
    }
}

/// A slim rounded bar; lighter than the system progress view.
struct ThinProgressBar: View {
    let value: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.subtleFillStrong)
                Capsule()
                    .fill(Theme.accentBlue)
                    .frame(width: max(4, geo.size.width * min(max(value, 0), 1)))
            }
        }
        .frame(height: 4)
        .animation(.easeOut(duration: 0.25), value: value)
    }
}
