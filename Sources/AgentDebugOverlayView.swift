import SwiftUI

/// Live floating Agent Debug Console overlay on the right side of the iPad canvas.
/// Shows real-time streaming reasoning, assistant text, tool calls with expandable
/// JSON arguments/outputs, Fireworks HTTP telemetry, JS logs, and Appy Scribe events.
struct AgentDebugOverlayView: View {
    @Bindable var store: MatchLabStore
    @State private var expandedIds: Set<UUID> = []

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Color.white.opacity(0.12))

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 12) {
                    if !store.streamedThinking.isEmpty {
                        streamCard(
                            title: "REASONING",
                            icon: "brain",
                            accent: Color(red: 0.72, green: 0.62, blue: 0.98),
                            text: store.streamedThinking
                        )
                    }

                    if !store.streamedText.isEmpty {
                        streamCard(
                            title: "ASSISTANT",
                            icon: "text.bubble",
                            accent: Color(red: 0.45, green: 0.85, blue: 0.65),
                            text: store.streamedText
                        )
                    }

                    if store.logs.isEmpty {
                        Text("Waiting for agent activity…\nSketch a shape or tap the mic to watch live tool calls, reasoning, and HTTP streams.")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.45))
                            .padding(.top, 12)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(store.logs) { item in
                                logRow(item)
                            }
                        }
                    }
                }
                .padding(14)
            }
        }
        .frame(width: 390)
        .frame(maxHeight: 560)
        .background(Color(red: 0.09, green: 0.095, blue: 0.11).opacity(0.95), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.28), radius: 24, x: 0, y: 12)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(store.isGenerating ? MatchLabStore.coral : (store.isBooted ? Color.green : Color.orange))
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 1) {
                Text("AGENT DEBUG")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                Text("\(store.agentStatus) • \(store.config.modelId)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.55))
                    .lineLimit(1)
            }

            Spacer()

            Button {
                store.copyDebugLogs()
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.75))
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.08), in: Circle())
            }
            .help("Copy logs")

            Button {
                store.clearDebugLogs()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.75))
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.08), in: Circle())
            }
            .help("Clear logs")

            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    store.showDebugPanel = false
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.8))
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.12), in: Circle())
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private func streamCard(title: String, icon: String, accent: Color, text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .bold))
                Text(title)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
            }
            .foregroundStyle(accent)

            Text(text)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.9))
                .textSelection(.enabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(accent.opacity(0.28), lineWidth: 0.75)
        )
    }

    private func logRow(_ item: AgentLogItem) -> some View {
        let isExpanded = expandedIds.contains(item.id)
        let hasDetail = !(item.detail?.isEmpty ?? true)

        return VStack(alignment: .leading, spacing: 4) {
            Button {
                if hasDetail {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        if isExpanded { expandedIds.remove(item.id) }
                        else { expandedIds.insert(item.id) }
                    }
                }
            } label: {
                HStack(alignment: .top, spacing: 6) {
                    Text(item.kind.uppercased())
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(badgeColor(for: item.kind))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(badgeColor(for: item.kind).opacity(0.15), in: RoundedRectangle(cornerRadius: 4))

                    Text(item.text)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.88))
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if hasDetail {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.45))
                            .padding(.top, 2)
                    }
                }
            }
            .buttonStyle(.plain)

            if isExpanded, let detail = item.detail {
                Text(detail)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.72))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }

    private func badgeColor(for kind: String) -> Color {
        switch kind {
        case "tool": return Color(red: 0.42, green: 0.78, blue: 0.98)
        case "http": return Color(red: 0.68, green: 0.72, blue: 0.80)
        case "screen": return Color(red: 0.45, green: 0.88, blue: 0.60)
        case "voice": return Color(red: 0.98, green: 0.65, blue: 0.35)
        case "error": return Color(red: 0.98, green: 0.40, blue: 0.40)
        case "retry": return Color.yellow
        default: return Color.white.opacity(0.65)
        }
    }
}
