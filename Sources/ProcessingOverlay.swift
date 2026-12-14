import SwiftUI

/// The same processing treatment on each image canvas, independent of its zoom and layout.
private struct ProcessingOverlay: View {
    @ObservedObject private var jobs = Jobs.shared
    let active: Bool
    let detail: String?
    let progress: Double?
    let checksCancellation: Bool
    @State private var visible = false

    private var cancellable: Bool { checksCancellation && jobs.hasCancellableWork }

    var body: some View {
        Color.clear
            .overlay {
                if active && (visible || cancellable) {
                    Rectangle().fill(Color(white: 0.36).opacity(0.15))
                    VStack(spacing: 10) {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                            Text(LS("Processing…")).font(.headline)
                        }
                        if let detail {
                            Text(detail).font(.caption).foregroundStyle(.white.opacity(0.85))
                                .lineLimit(2).multilineTextAlignment(.center)
                        }
                        if let progress, progress.isFinite {
                            HStack(spacing: 8) {
                                ProgressView(value: min(1, max(0, progress))).frame(width: 108)
                                    .tint(.white.opacity(0.9))
                                Text("\(Int((min(1, max(0, progress)) * 100).rounded()))%")
                                    .font(.caption.monospacedDigit())
                            }
                        }
                        if cancellable {
                            HStack(spacing: 6) {
                                Text("Esc").font(.caption.monospaced().weight(.medium))
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                                Text(LS("to cancel")).font(.caption)
                            }
                            .foregroundStyle(.white.opacity(0.88))
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 16)
                    .frame(minWidth: 140)
                    .background(Color(white: 0.20).opacity(0.15), in: RoundedRectangle(cornerRadius: 14))
                    .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.16)) }
                    .shadow(color: .black.opacity(0.10), radius: 16, y: 6)
                    .environment(\.colorScheme, .dark)
                    .accessibilityElement(children: .combine)
                    .padding(12)
                }
            }
            .task(id: active) {
                visible = false
                guard active else { return }
                // A fast slider render should not flash a full-image overlay.
                try? await Task.sleep(nanoseconds: 160_000_000)
                if !Task.isCancelled { visible = true }
            }
            .allowsHitTesting(false)
    }
}

extension View {
    func processingOverlay(_ active: Bool, detail: String? = nil, progress: Double? = nil,
                           cancellableJob: Bool = false) -> some View {
        overlay {
            ProcessingOverlay(active: active, detail: detail, progress: progress,
                              checksCancellation: cancellableJob)
        }
    }
}
