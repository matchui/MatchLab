import SwiftUI

/// Main Match Lab iPad workspace: infinite warm cream dotted-grid canvas supporting
/// multiple screen boards side by side. Each board pairs a clearly bounded Sketch
/// canvas on the left with a clearly framed live Match UI iPhone preview on the right.
struct MatchLabCanvasView: View {
    @Bindable var store: MatchLabStore

    @State private var zoomScale: CGFloat = 1.0
    @State private var steadyZoom: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var steadyPan: CGSize = .zero
    @State private var dotPhase: Int = 0
    @State private var showColorPopover = false

    private let palette: [UInt32] = [0x262626, 0xDA6D57, 0x2E6F4E, 0x3D6BA8]

    var body: some View {
        ZStack {
            // Dotted grid background (tracks pan & zoom)
            DottedGridBackground(offset: panOffset, scale: zoomScale)
                .ignoresSafeArea()

            // Multi-screen stage
            GeometryReader { geo in
                let singleBoardWidth: CGFloat = 740
                let stageHeight: CGFloat = 745
                let autoFit = min(
                    (geo.size.width - 72) / singleBoardWidth,
                    (geo.size.height - 148) / stageHeight,
                    1.02
                )

                HStack(alignment: .center, spacing: 68) {
                    ForEach(store.boards) { board in
                        screenBoardPair(board)
                    }

                    // "+ New Screen" card right on the canvas
                    addScreenCard
                }
                .fixedSize()
                .scaleEffect(max(0.35, min(2.5, autoFit * zoomScale)))
                .offset(panOffset)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 4)
                        .onChanged { value in
                            panOffset = CGSize(
                                width: steadyPan.width + value.translation.width,
                                height: steadyPan.height + value.translation.height
                            )
                        }
                        .onEnded { _ in
                            steadyPan = panOffset
                        }
                )
                .simultaneousGesture(
                    MagnifyGesture()
                        .onChanged { value in
                            zoomScale = max(0.35, min(2.5, steadyZoom * value.magnification))
                        }
                        .onEnded { _ in
                            steadyZoom = zoomScale
                        }
                )
            }

            // Floating Chrome Overlay
            VStack {
                HStack(alignment: .center) {
                    topLeftToolbar
                    Spacer()
                    if let err = store.lastError {
                        errorPill(err)
                    }
                    Spacer()
                    topRightToolbar
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)

                Spacer()

                HStack(alignment: .bottom) {
                    bottomLeftStatusPill
                    Spacer()
                    if store.isListening {
                        liveVoicePill
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else if store.showPromptBar {
                        floatingPromptBar
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    Spacer()
                    HStack(spacing: 8) {
                        addScreenPill
                        debugButtonPill
                        micButtonPill
                        templatesMenuPill
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
            }

            // Live Agent Debug Console floating on the right edge
            if store.showDebugPanel {
                HStack {
                    Spacer()
                    AgentDebugOverlayView(store: store)
                        .padding(.trailing, 20)
                        .padding(.vertical, 72)
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .sheet(isPresented: $store.showInspectorSheet) {
            HistoryAndInspectorSheet(store: store)
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 220_000_000)
                if store.isGenerating {
                    dotPhase = (dotPhase + 1) % 4
                }
            }
        }
    }

    // MARK: - One Screen Board Pair (Left Sketch + Connecting Dots + Right Live Phone)

    private func screenBoardPair(_ board: LabScreenBoard) -> some View {
        let isActive = store.activeBoardId == board.id
        let isGeneratingHere = store.isGenerating && store.generatingBoardId == board.id

        return HStack(alignment: .top, spacing: 0) {
            // Left: Sketch frame with clear boundary
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(isActive ? MatchLabStore.coral : Color.black.opacity(0.2))
                        .frame(width: 6, height: 6)
                    Text("Sketch")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.black.opacity(isActive ? 0.72 : 0.42))
                    Spacer()
                    if !board.strokes.isEmpty {
                        Button {
                            store.clearBoard(board.id)
                        } label: {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Color.black.opacity(0.38))
                        }
                        .help("Clear this sketch")
                    }
                }
                .padding(.horizontal, 10)
                .frame(width: MatchLabStore.frameSize.width)

                SketchCanvasView(store: store, boardId: board.id)
            }

            // Middle: 4 connecting dots
            connectingDots(active: isGeneratingHere)
                .padding(.top, 28 + MatchLabStore.frameSize.height / 2)
                .padding(.horizontal, 14)

            // Right: Live iPhone frame already present
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(board.name)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.black.opacity(isActive ? 0.72 : 0.42))
                    Spacer()
                    if store.boards.count > 1 {
                        Button {
                            store.deleteBoard(board.id)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(Color.black.opacity(0.32))
                        }
                        .help("Remove screen")
                    }
                }
                .padding(.horizontal, 10)
                .frame(width: MatchLabStore.frameSize.width)

                PhonePreviewView(store: store, boardId: board.id)
            }
        }
    }

    private var addScreenCard: some View {
        Button {
            store.addScreen()
        } label: {
            VStack(spacing: 12) {
                Image(systemName: "plus")
                    .font(.system(size: 26, weight: .light))
                Text("Add Screen")
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
            }
            .foregroundStyle(Color.black.opacity(0.42))
            .frame(width: 148, height: 220)
            .background(Color.white.opacity(0.55), in: RoundedRectangle(cornerRadius: 32, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 32, style: .continuous)
                    .strokeBorder(Color.black.opacity(0.16), style: StrokeStyle(lineWidth: 1.2, dash: [6, 5]))
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 4 Connecting Dots

    private func connectingDots(active isGen: Bool) -> some View {
        HStack(spacing: 5) {
            ForEach(0..<4, id: \.self) { idx in
                let lit = isGen && idx == dotPhase
                Circle()
                    .fill(
                        isGen
                            ? MatchLabStore.coral.opacity(lit ? 1.0 : 0.42)
                            : Color.black.opacity(0.28)
                    )
                    .frame(width: lit ? 4.8 : 3.6, height: lit ? 4.8 : 3.6)
                    .animation(.easeInOut(duration: 0.18), value: dotPhase)
            }
        }
    }

    // MARK: - Top-Left Floating Pill (5 icons matching video)

    private var topLeftToolbar: some View {
        HStack(spacing: 4) {
            // 1. Coral sparkle (Auto-Generate toggle)
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    store.autoGenerate.toggle()
                }
            } label: {
                Image(systemName: "sparkles")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(store.autoGenerate ? MatchLabStore.coral : Color.black.opacity(0.45))
                    .frame(width: 34, height: 34)
                    .background(
                        Circle().fill(store.autoGenerate ? MatchLabStore.coralSoft : Color.clear)
                    )
            }
            .help("Auto-generate from sketch")

            // 2. Draw mode (pen)
            toolbarIconButton(
                systemName: "pencil.tip",
                selected: store.activeTool == .pen || store.activeTool == .eraser
            ) {
                store.activeTool = .pen
            }

            // 3. Move mode (touch to pan, pinch to zoom)
            toolbarIconButton(
                systemName: "hand.raised",
                selected: store.activeTool == .move
            ) {
                store.activeTool = .move
            }

            // 4. Undo stroke
            toolbarIconButton(
                systemName: "arrow.uturn.backward",
                disabled: !store.canUndoActive
            ) {
                store.undo()
            }

            // 5. Prompt / Chat toggle
            toolbarIconButton(
                systemName: "bubble.left.and.text.bubble.right",
                selected: store.showPromptBar
            ) {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    store.showPromptBar.toggle()
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.96), in: Capsule())
        .shadow(color: Color.black.opacity(0.07), radius: 12, x: 0, y: 4)
        .overlay(Capsule().strokeBorder(Color.black.opacity(0.05), lineWidth: 0.5))
    }

    // MARK: - Top-Right Floating Pill (4 icons matching video)

    private var topRightToolbar: some View {
        HStack(spacing: 6) {
            // 1. Pen tool
            toolbarIconButton(
                systemName: "pencil",
                selected: store.activeTool == .pen
            ) {
                store.activeTool = .pen
            }

            // 2. Eraser tool
            toolbarIconButton(
                systemName: "eraser",
                selected: store.activeTool == .eraser
            ) {
                store.activeTool = .eraser
            }

            // 3. Ink swatch + preview theme popover
            Button {
                showColorPopover.toggle()
            } label: {
                Circle()
                    .fill(Color(rgbHex: store.strokeColorHex))
                    .frame(width: 22, height: 22)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.15), lineWidth: 1))
                    .frame(width: 34, height: 34)
            }
            .popover(isPresented: $showColorPopover) {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Ink")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 12) {
                        ForEach(palette, id: \.self) { hex in
                            Button {
                                store.strokeColorHex = hex
                                store.activeTool = .pen
                            } label: {
                                Circle()
                                    .fill(Color(rgbHex: hex))
                                    .frame(width: 26, height: 26)
                                    .overlay(
                                        Circle()
                                            .strokeBorder(Color.white, lineWidth: store.strokeColorHex == hex ? 2.5 : 0)
                                            .padding(2)
                                    )
                            }
                        }
                    }

                    Divider()

                    Toggle("Dark Preview", isOn: $store.darkPreview)
                    Toggle("Cockpit Palette", isOn: $store.cockpitTheme)

                    Divider()

                    Button(role: .destructive) {
                        showColorPopover = false
                        store.clearBoard()
                    } label: {
                        Label("Clear Active Screen", systemImage: "trash")
                    }
                }
                .padding(16)
                .frame(width: 220)
            }

            // 4. Solid coral-red action circle (Generate active screen now)
            Button {
                Task { await store.generateFromSketch(extraPrompt: nil) }
            } label: {
                ZStack {
                    Circle()
                        .fill(MatchLabStore.coral)
                        .frame(width: 32, height: 32)
                    if store.isGenerating {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(0.72)
                    } else {
                        Image(systemName: "sparkles")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
            }
            .disabled(store.isGenerating)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.96), in: Capsule())
        .shadow(color: Color.black.opacity(0.07), radius: 12, x: 0, y: 4)
        .overlay(Capsule().strokeBorder(Color.black.opacity(0.05), lineWidth: 0.5))
    }

    // MARK: - Bottom-Left Status Pill (`Screen1.match`)

    private var bottomLeftStatusPill: some View {
        Button {
            store.showInspectorSheet = true
        } label: {
            HStack(spacing: 7) {
                Image(systemName: store.currentScreen != nil ? "doc.plaintext" : "clock.arrow.circlepath")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.black.opacity(0.55))
                Text(store.currentScreenName)
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.black.opacity(0.75))
                if store.boards.count > 1 {
                    Text("\(store.activeBoardIndex + 1)/\(store.boards.count)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.black.opacity(0.4))
                }
                if store.isGenerating {
                    Circle()
                        .fill(MatchLabStore.coral)
                        .frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color.white.opacity(0.96), in: Capsule())
            .shadow(color: Color.black.opacity(0.06), radius: 10, x: 0, y: 3)
            .overlay(Capsule().strokeBorder(Color.black.opacity(0.05), lineWidth: 0.5))
        }
    }

    // MARK: - Floating Prompt & Voice Bars

    private var floatingPromptBar: some View {
        HStack(spacing: 10) {
            TextField("Prompt for \(store.currentScreenName)…", text: $store.promptDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .submitLabel(.send)
                .onSubmit { store.submitPromptBar() }

            Button {
                store.submitPromptBar()
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(
                        store.promptDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? Color.black.opacity(0.2)
                            : MatchLabStore.coral
                    )
            }
            .disabled(store.isGenerating || store.promptDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .frame(maxWidth: 440)
        .background(Color.white.opacity(0.98), in: Capsule())
        .shadow(color: Color.black.opacity(0.09), radius: 16, x: 0, y: 6)
        .overlay(Capsule().strokeBorder(Color.black.opacity(0.06), lineWidth: 0.5))
    }

    private var liveVoicePill: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(MatchLabStore.coral)
                .frame(width: 9, height: 9)
            Text(store.liveTranscript.isEmpty ? "Listening via Appy Scribe…" : store.liveTranscript)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color.black.opacity(0.82))
                .lineLimit(2)
            Spacer(minLength: 6)
            Button {
                store.toggleVoiceDictation()
            } label: {
                Text("Send")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(MatchLabStore.coral, in: Capsule())
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .frame(maxWidth: 460)
        .background(Color.white.opacity(0.98), in: Capsule())
        .shadow(color: MatchLabStore.coral.opacity(0.18), radius: 16, x: 0, y: 6)
        .overlay(Capsule().strokeBorder(MatchLabStore.coral.opacity(0.35), lineWidth: 1))
    }

    private var addScreenPill: some View {
        Button {
            store.addScreen()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.black.opacity(0.72))
                .frame(width: 38, height: 38)
                .background(Color.white.opacity(0.96), in: Circle())
                .shadow(color: Color.black.opacity(0.07), radius: 10, x: 0, y: 3)
                .overlay(Circle().strokeBorder(Color.black.opacity(0.05), lineWidth: 0.5))
        }
        .help("Add new screen")
    }

    private var debugButtonPill: some View {
        Button {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                store.showDebugPanel.toggle()
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "terminal")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(store.showDebugPanel ? .white : Color.black.opacity(0.68))
                    .frame(width: 38, height: 38)
                    .background(
                        Circle().fill(store.showDebugPanel ? Color(red: 0.12, green: 0.13, blue: 0.15) : Color.white.opacity(0.96))
                    )
                    .shadow(color: Color.black.opacity(0.07), radius: 10, x: 0, y: 3)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.05), lineWidth: 0.5))

                if store.isGenerating {
                    Circle()
                        .fill(MatchLabStore.coral)
                        .frame(width: 8, height: 8)
                        .offset(x: -2, y: 2)
                }
            }
        }
        .help("Toggle live Agent Debug view")
    }

    private var micButtonPill: some View {
        Button {
            store.toggleVoiceDictation()
        } label: {
            Image(systemName: store.isListening ? "stop.fill" : "mic.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(store.isListening ? .white : MatchLabStore.coral)
                .frame(width: 38, height: 38)
                .background(
                    Circle().fill(store.isListening ? MatchLabStore.coral : Color.white.opacity(0.96))
                )
                .shadow(color: Color.black.opacity(0.07), radius: 10, x: 0, y: 3)
                .overlay(Circle().strokeBorder(Color.black.opacity(0.05), lineWidth: 0.5))
        }
        .help("Speak UI instructions (Appy Scribe)")
    }

    private var templatesMenuPill: some View {
        Menu {
            ForEach(StarterTemplate.all) { template in
                Button(template.title) {
                    store.loadStarterTemplate(template)
                }
            }
            Divider()
            Button("Reset View (100%)") {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                    zoomScale = 1.0
                    steadyZoom = 1.0
                    panOffset = .zero
                    steadyPan = .zero
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 13, weight: .medium))
                Text("Templates")
                    .font(.system(size: 13, weight: .medium))
            }
            .foregroundStyle(Color.black.opacity(0.68))
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color.white.opacity(0.96), in: Capsule())
            .shadow(color: Color.black.opacity(0.06), radius: 10, x: 0, y: 3)
            .overlay(Capsule().strokeBorder(Color.black.opacity(0.05), lineWidth: 0.5))
        }
    }

    private func errorPill(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(MatchLabStore.coral)
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
            Button {
                store.lastError = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
            }
        }
        .foregroundStyle(Color.black.opacity(0.8))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.96), in: Capsule())
        .shadow(color: Color.black.opacity(0.07), radius: 10, x: 0, y: 3)
        .frame(maxWidth: 360)
    }

    private func toolbarIconButton(
        systemName: String,
        selected: Bool = false,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(
                    disabled
                        ? Color.black.opacity(0.22)
                        : (selected ? Color.black : Color.black.opacity(0.62))
                )
                .frame(width: 34, height: 34)
                .background(
                    Circle().fill(selected ? Color.black.opacity(0.07) : Color.clear)
                )
        }
        .disabled(disabled)
    }
}

private struct DottedGridBackground: View {
    var offset: CGSize = .zero
    var scale: CGFloat = 1.0

    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(MatchLabStore.canvasBG))
            let spacing = max(12, min(40, 20 * scale))
            let dotRadius: CGFloat = 1.1
            let startX = (offset.width.truncatingRemainder(dividingBy: spacing) + spacing).truncatingRemainder(dividingBy: spacing)
            let startY = (offset.height.truncatingRemainder(dividingBy: spacing) + spacing).truncatingRemainder(dividingBy: spacing)
            var y = startY
            while y < size.height {
                var x = startX
                while x < size.width {
                    let rect = CGRect(x: x - dotRadius, y: y - dotRadius, width: dotRadius * 2, height: dotRadius * 2)
                    ctx.fill(Path(ellipseIn: rect), with: .color(MatchLabStore.dotColor))
                    x += spacing
                }
                y += spacing
            }
        }
    }
}
