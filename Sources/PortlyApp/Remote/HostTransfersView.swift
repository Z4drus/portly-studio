import AppKit
import SwiftUI

// MARK: - In the toolbar

/// What travels between this Mac and the host, as one ring in the toolbar:
/// it fills while files dropped on a project go there, or while something an
/// agent asked to show comes here. A click lists them.
///
/// Its own view, observing the transfers itself, so progress redraws this
/// button and not the toolbar that holds it.
struct HostTransfersToolbarButton: View {
    @ObservedObject private var transfers = HostTransfers.shared

    var body: some View {
        Button {
            ToolbarPopover.toggle(id: "transfers") { HostTransfersPopover() }
        } label: {
            HStack(spacing: 6) {
                ZStack {
                    if transfers.active.isEmpty {
                        NucleoIconView(.upload, size: 14)
                            .transition(.opacity)
                    } else {
                        TransferRing(fraction: transfers.overallFraction)
                            .frame(width: 15, height: 15)
                            .transition(.opacity)
                    }
                }
                .frame(width: 16, height: 16)
                if let percent {
                    Text(percent)
                        .font(PortlyTypography.metric)
                        .monospacedDigit()
                        .transition(.opacity)
                }
            }
            .animation(Motion.state, value: transfers.active.isEmpty)
        }
        .help(help)
        .accessibilityLabel("Transfers with the host")
        .accessibilityValue(percent ?? (transfers.active.isEmpty ? "Nothing in transit" : "In progress"))
    }

    private var percent: String? {
        guard !transfers.active.isEmpty, let fraction = transfers.overallFraction else { return nil }
        return "\(Int((fraction * 100).rounded(.down))) %"
    }

    private var help: String {
        switch transfers.active.count {
        case 0: return "Files sent to and brought from the host. Drop files on a project to send them to its root."
        case 1: return "1 transfer with the host under way"
        default: return "\(transfers.active.count) transfers with the host under way"
        }
    }
}

/// A ring that fills with a fraction, or turns while there is none to show.
private struct TransferRing: View {
    let fraction: Double?
    @State private var turning = false

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.primary.opacity(0.18), lineWidth: 2)
            if let fraction {
                Circle()
                    .trim(from: 0, to: max(0.03, fraction))
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(Motion.state, value: fraction)
            } else {
                Circle()
                    .trim(from: 0, to: 0.3)
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(turning ? 360 : 0))
                    .animation(.linear(duration: 0.9).repeatForever(autoreverses: false), value: turning)
                    .onAppear { turning = true }
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - The list

struct HostTransfersPopover: View {
    @ObservedObject private var transfers = HostTransfers.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                NucleoIconView(.upload, size: 14)
                    .foregroundStyle(Color.accentColor)
                Text("Transfers")
                    .font(PortlyTypography.bodyMedium)
                Spacer(minLength: 8)
                if transfers.items.contains(where: \.state.isFinished) {
                    Button("Clear") { transfers.clearFinished() }
                        .buttonStyle(.plain)
                        .font(PortlyTypography.caption)
                        .foregroundStyle(.secondary)
                        .help("Forget the transfers that have ended")
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 40)

            Divider()

            if transfers.items.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Nothing in transit")
                        .font(PortlyTypography.bodyMedium)
                    Text("Drop files or folders on a project: they go to its root on the host while you keep working, and show here on their way. What an agent there asks to show you comes through here too.")
                        .font(PortlyTypography.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(transfers.items) { transfer in
                            HostTransferRow(transfer: transfer) { transfers.cancel(transfer.id) }
                            if transfer.id != transfers.items.last?.id { Divider().padding(.leading, 14) }
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
        }
        .frame(width: 340)
    }
}

private struct HostTransferRow: View {
    let transfer: HostTransfer
    let onCancel: () -> Void

    private static let sizes: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                NucleoIconView(transfer.direction == .toHost ? .upload : .download, size: 12)
                    .foregroundStyle(tint)
                Text(transfer.title)
                    .font(PortlyTypography.bodyMedium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                if !transfer.state.isFinished {
                    Button(action: onCancel) {
                        NucleoIconView(.xmark, size: 9)
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Stop this transfer")
                    .accessibilityLabel("Stop sending \(transfer.title)")
                }
            }
            if !transfer.state.isFinished {
                ProgressView(value: transfer.fraction)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            }
            Text(status)
                .font(PortlyTypography.metadata)
                .foregroundStyle(isProblem ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                .lineLimit(2)
                .monospacedDigit()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }

    private var isProblem: Bool {
        if case .failed = transfer.state { return true }
        return false
    }

    private var tint: Color {
        switch transfer.state {
        case .failed: return .orange
        case .done: return .green
        default: return .accentColor
        }
    }

    private var status: String {
        let way = transfer.direction == .toHost ? "to \(transfer.destination)" : "to \(transfer.destination), from the host"
        switch transfer.state {
        case .preparing:
            return "Measuring · \(way)"
        case .running:
            let moved = Self.sizes.string(fromByteCount: min(transfer.moved, transfer.total))
            let total = Self.sizes.string(fromByteCount: transfer.total)
            return "\(moved) of \(total) · \(way)"
        case .done:
            return "\(Self.sizes.string(fromByteCount: transfer.total)) · \(way)"
        case .failed(let reason):
            return reason
        case .cancelled:
            return "Stopped · \(way)"
        }
    }
}

// MARK: - What the host showed

/// A line at the foot of the window when the host had this Mac open or keep
/// something: it must never happen without a word.
struct HostNoticeOverlay: ViewModifier {
    @ObservedObject private var center = RemoteShowCenter.shared

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let notice = center.notice {
                    HostNoticeToast(notice: notice) { center.dismissNotice() }
                        .padding(.bottom, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(Motion.banner, value: center.notice)
    }
}

private struct HostNoticeToast: View {
    let notice: HostNotice
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            NucleoIconView(notice.isProblem ? .warning : .download, size: 16)
                .foregroundStyle(notice.isProblem ? Color.orange : RemoteTint.color)
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.headline)
                    .font(PortlyTypography.bodyMedium)
                Text(notice.detail)
                    .font(PortlyTypography.metadata)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: 420, alignment: .leading)

            if !notice.files.isEmpty {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting(notice.files)
                    onDismiss()
                } label: {
                    NucleoLabel("Show in Finder", icon: .folder, size: 12)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Button(action: onDismiss) {
                NucleoIconView(.xmark, size: 11)
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        }
        .shadow(color: .black.opacity(0.18), radius: 16, y: 6)
        .accessibilityElement(children: .contain)
    }
}

extension View {
    /// Says, at the foot of this view, what the host had this Mac show. Only
    /// the remote variant has a host.
    @ViewBuilder
    func hostNotices() -> some View {
        if Workplace.isRemote {
            modifier(HostNoticeOverlay())
        } else {
            self
        }
    }
}
