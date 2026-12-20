import AppKit
import PortlyCore
import SwiftUI

// MARK: - Beside the controls

/// A small ring beside a terminal's floating buttons while something travels
/// between this Mac and the host for the project on screen: files dropped on
/// it on their way there, or what one of its agents asked to show on its way
/// here. Gone when nothing moves; the list itself is in the menu.
///
/// Its own view, observing the transfers itself, so progress redraws this
/// ring and nothing around it.
struct TransfersIndicator: View {
    let scope: TransferScope

    @ObservedObject private var transfers = HostTransfers.shared
    @State private var hovering = false

    var body: some View {
        let active = transfers.active(in: scope)
        ZStack {
            if !active.isEmpty {
                Button {
                    let scope = self.scope
                    ControlsPopover.toggle(id: "transfers") { HostTransfersPopover(scope: scope) }
                } label: {
                    ControlDisc(hovering: hovering) {
                        TransferRing(fraction: transfers.overallFraction(in: scope))
                            .frame(width: 11, height: 11)
                    }
                }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
                .help(active.count == 1 ? "1 transfer with the host under way" : "\(active.count) transfers with the host under way")
                .accessibilityLabel("Transfers with the host")
                .accessibilityValue(percent(active) ?? "In progress")
                .transition(.opacity.combined(with: .scale(scale: 0.6)))
            }
        }
        .animation(Motion.state, value: active.isEmpty)
    }

    private func percent(_ active: [HostTransfer]) -> String? {
        guard !active.isEmpty, let fraction = transfers.overallFraction(in: scope) else { return nil }
        return "\(Int((fraction * 100).rounded(.down))) %"
    }
}

/// A ring that fills with a fraction, or turns while there is none to show.
private struct TransferRing: View {
    let fraction: Double?
    @State private var turning = false

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.2), lineWidth: 1.75)
            if let fraction {
                Circle()
                    .trim(from: 0, to: max(0.03, fraction))
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.75, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(Motion.state, value: fraction)
            } else {
                Circle()
                    .trim(from: 0, to: 0.3)
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.75, lineCap: .round))
                    .rotationEffect(.degrees(turning ? 360 : 0))
                    .animation(.linear(duration: 0.9).repeatForever(autoreverses: false), value: turning)
                    .onAppear { turning = true }
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - The list

/// What travelled for one project, and what its agents showed: files sent to
/// its folder, things brought from it, each to find again. Another project's
/// business is in that project's own list.
struct HostTransfersPopover: View {
    let scope: TransferScope

    @ObservedObject private var transfers = HostTransfers.shared
    @ObservedObject private var supervisor = Supervisor.shared

    /// The project's name, or what the free terminal's list is about.
    private var scopeName: String {
        switch scope {
        case .project(let id): return supervisor.projects.first { $0.id == id }?.name ?? "This project"
        case .unfiled: return "Outside projects"
        }
    }

    var body: some View {
        let items = transfers.items(in: scope)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                NucleoIconView(.upload, size: 14)
                    .foregroundStyle(Color.accentColor)
                Text("Transfers")
                    .font(PortlyTypography.bodyMedium)
                Text(scopeName)
                    .font(PortlyTypography.body)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if items.contains(where: \.state.isFinished) {
                    Button("Clear") { transfers.clearFinished(in: scope) }
                        .buttonStyle(.plain)
                        .font(PortlyTypography.caption)
                        .foregroundStyle(.secondary)
                        .help("Forget the transfers that have ended")
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 40)

            Divider()

            if items.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Nothing in transit")
                        .font(PortlyTypography.bodyMedium)
                    Text(scope == .unfiled
                        ? "What an agent in a free terminal asks to show you comes through here."
                        : "Drop files or folders on this project: they go to its root on the host while you keep working, and show here on their way. What its agents ask to show you comes through here too.")
                        .font(PortlyTypography.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(items) { transfer in
                            HostTransferRow(transfer: transfer) { transfers.cancel(transfer.id) }
                            if transfer.id != items.last?.id { Divider().padding(.leading, 14) }
                        }
                    }
                }
                .frame(maxHeight: 220)
            }

            Divider()

            ShownByAgentsSection(scope: scope)
        }
        .frame(width: 340)
    }
}

// MARK: - What agents showed

/// The last things the project's agents showed, on this Mac or on a phone
/// that follows the same sessions, read from the journal `portly-show` keeps
/// on the host. A click opens one here, as if the agent had just asked.
///
/// The host is asked when the list comes up and when it is refreshed: it is
/// also what says whether a file is still there and a server still up.
private struct ShownByAgentsSection: View {
    let scope: TransferScope

    @ObservedObject private var center = RemoteShowCenter.shared

    var body: some View {
        let history = center.histories[scope.key]
        ShownByAgentsList(
            history: history,
            failure: center.historyFailures[scope.key],
            isLoading: center.loadingHistories.contains(scope.key),
            showsOrigin: scope == .unfiled,
            onRefresh: { Task { await center.loadHistory(scope: scope) } },
            onShow: { center.showAgain($0, hostNow: history?.now ?? $0.createdAt) }
        )
        .task { await center.loadHistory(scope: scope) }
    }
}

/// The section itself, given what to draw.
struct ShownByAgentsList: View {
    /// Nil until the host answered once.
    let history: ShowHistory.Listing?
    let failure: RemoteFailure?
    let isLoading: Bool
    /// Whether each entry says which folder it came from: worth a word
    /// outside a project, a repetition inside one.
    var showsOrigin = true
    let onRefresh: () -> Void
    let onShow: (ShownEntry) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("SHOWN BY AGENTS")
                    .font(PortlyTypography.label)
                    .foregroundStyle(.tertiary)
                    .kerning(0.6)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.7)
                        .frame(width: 22, height: 22)
                } else {
                    Button(action: onRefresh) {
                        NucleoIconView(.restart, size: 11)
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Ask the host again")
                    .accessibilityLabel("Refresh what agents showed")
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 10)
            .frame(height: 32)

            if let failure {
                note(failure.hostUnreachable ? "The host is unreachable: \(failure.message)" : failure.message, isProblem: true)
            }
            if let history {
                if history.entries.isEmpty {
                    note("Nothing yet. What an agent shows from here with portly-show, on this Mac or on your phone, is listed to open again.")
                } else {
                    ScrollView {
                        VStack(spacing: 1) {
                            ForEach(history.entries) { entry in
                                ShownEntryRow(entry: entry, hostNow: history.now, showsOrigin: showsOrigin) { onShow(entry) }
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.bottom, 6)
                    }
                    .frame(maxHeight: 300)
                }
            } else if failure == nil {
                note("Asking the host…")
            }
        }
    }

    private func note(_ text: String, isProblem: Bool = false) -> some View {
        Text(text)
            .font(PortlyTypography.caption)
            .foregroundStyle(isProblem ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
    }
}

/// One thing that was shown: what, from which project's folder, when, and on
/// which device. What is no longer on the host cannot be picked.
private struct ShownEntryRow: View {
    let entry: ShownEntry
    let hostNow: TimeInterval
    var showsOrigin = true
    let action: () -> Void

    @State private var hovering = false

    private var canBeShown: Bool { !entry.availableItems.isEmpty }

    private var icon: AppIcon {
        guard entry.items.count == 1, let item = entry.items.first else { return .files }
        switch item.kind {
        case "url": return .network
        case "folder": return .folder
        default: return .file
        }
    }

    private var facts: String {
        ((showsOrigin ? [entry.origin] : []) + [entry.age(hostNow: hostNow), entry.wasShownOnPhone ? "On the phone" : "Here"])
            .joined(separator: " · ")
    }

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 9) {
                NucleoIconView(icon, size: 12)
                    .foregroundStyle(canBeShown ? Color.accentColor : Color.secondary)
                    .frame(width: 14, height: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title)
                        .font(PortlyTypography.bodyMedium)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(facts)
                        .font(PortlyTypography.metadata)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                    if let missing = entry.missing {
                        Text(missing)
                            .font(PortlyTypography.metadata)
                            .foregroundStyle(Color.orange)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color.primary.opacity(hovering && canBeShown ? 0.06 : 0),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .opacity(canBeShown ? 1 : 0.55)
        }
        .buttonStyle(.plain)
        .disabled(!canBeShown)
        .onHover { hovering = $0 }
        .animation(Motion.hover, value: hovering)
        .help(canBeShown ? "Open it on this Mac" : (entry.missing ?? "It cannot be shown any more"))
        .accessibilityLabel([entry.title, facts, entry.missing].compactMap { $0 }.joined(separator: ", "))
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
