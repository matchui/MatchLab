import SwiftUI

/// Live iPhone mockup for a single screen board, always shown with a clear device
/// frame alongside its sketch canvas. Renders OnlyTrails' real `MatchScreenView`.
struct PhonePreviewView: View {
    @Bindable var store: MatchLabStore
    let boardId: UUID
    @State private var glowPulse = false

    private let cornerRadius: CGFloat = 44

    private var board: LabScreenBoard? {
        store.board(for: boardId)
    }

    private var isActive: Bool {
        store.activeBoardId == boardId
    }

    private var isGeneratingHere: Bool {
        store.isGenerating && store.generatingBoardId == boardId
    }

    private var isAnnotatingHere: Bool {
        store.activeAnnotationBoardId == boardId
    }

    private var canAnnotate: Bool {
        store.activeTool != .move && board?.screen != nil
    }

    var body: some View {
        ZStack {
            // Ambient coral-peach generation aura
            if isGeneratingHere {
                RoundedRectangle(cornerRadius: cornerRadius + 6, style: .continuous)
                    .fill(MatchLabStore.coral.opacity(glowPulse ? 0.26 : 0.12))
                    .blur(radius: glowPulse ? 28 : 18)
                    .scaleEffect(glowPulse ? 1.03 : 1.0)
                    .animation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true), value: glowPulse)
                    .onAppear { glowPulse = true }
                    .onDisappear { glowPulse = false }
            }

            // Clean iPhone surface with full-bleed MatchScreen.bg backdrop + Liquid Glass floating footer
            ZStack {
                MatchBackdropView(bg: board?.screen?.bg, dark: store.darkPreview)

                VStack(spacing: 0) {
                    statusBar

                    // Live Match UI content
                    Group {
                        if let screen = board?.screen {
                            let ctx = MatchContext(
                                onTap: { action, arg in
                                    store.recordTap(action: action, arg: arg, on: boardId)
                                },
                                slot: { (slot: MatchSlot) in
                                    MatchLabSlotPlaceholder(slot: slot)
                                }
                            )
                            let floatFoot = (screen.footFloat ?? false) || (screen.bg != nil)
                            ZStack(alignment: .bottom) {
                                ScrollView(.vertical, showsIndicators: false) {
                                    MatchScreenView(screen: screen, context: ctx, spacing: OTSpace.md)
                                        .padding(.horizontal, 16)
                                        .padding(.top, 10)
                                        .padding(.bottom, (floatFoot && !screen.foot.isEmpty) ? 92 : 16)
                                }
                                if !screen.foot.isEmpty {
                                    if floatFoot {
                                        OTGlassEffectContainer(spacing: 10) {
                                            MatchNodesView(nodes: screen.foot, context: ctx, spacing: 10)
                                        }
                                        .padding(.horizontal, 16)
                                        .padding(.bottom, 12)
                                    } else {
                                        MatchNodesView(nodes: screen.foot, context: ctx, spacing: 10)
                                            .padding(.horizontal, 16)
                                            .padding(.bottom, 10)
                                    }
                                }
                            }
                            .matchColors(store.cockpitTheme ? .cockpit : .page)
                        } else {
                            Spacer()
                            if isGeneratingHere {
                                Circle()
                                    .stroke(MatchLabStore.coral.opacity(0.32), lineWidth: 2)
                                    .frame(width: 88, height: 88)
                                    .blur(radius: 4)
                                    .scaleEffect(glowPulse ? 1.15 : 0.9)
                            } else {
                                VStack(spacing: 8) {
                                    Image(systemName: "iphone")
                                        .font(.system(size: 24, weight: .light))
                                        .foregroundStyle((store.darkPreview ? Color.white : Color.black).opacity(0.16))
                                    Text("Live Preview")
                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        .foregroundStyle((store.darkPreview ? Color.white : Color.black).opacity(0.22))
                                }
                            }
                            Spacer()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    // Bottom home indicator
                    Capsule()
                        .fill((store.darkPreview ? Color.white : Color.black).opacity(0.22))
                        .frame(width: 118, height: 4.5)
                        .padding(.bottom, 8)
                }
            }
            .frame(width: MatchLabStore.frameSize.width, height: MatchLabStore.frameSize.height)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        isGeneratingHere
                            ? MatchLabStore.coral.opacity(0.65)
                            : (isActive ? Color.black.opacity(store.darkPreview ? 0.45 : 0.18) : Color.black.opacity(store.darkPreview ? 0.35 : 0.11)),
                        lineWidth: isGeneratingHere ? 2 : 1.4
                    )
            )
            .shadow(color: Color.black.opacity(0.08), radius: 22, x: 0, y: 10)
            .environment(\.colorScheme, store.darkPreview ? .dark : .light)

            // Direct markup annotation overlay (draw on top of rendered screen to request changes)
            if canAnnotate || !(board?.annotationStrokes.isEmpty ?? true) {
                Canvas { ctx, _ in
                    if let strokes = board?.annotationStrokes {
                        for stroke in strokes {
                            drawAnnotation(stroke: stroke, in: &ctx)
                        }
                    }
                    if isAnnotatingHere, let active = store.activeAnnotationStroke {
                        drawAnnotation(stroke: active, in: &ctx)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .onChanged { value in
                            if store.activeTool == .eraser {
                                store.continueAnnotation(to: value.location, on: boardId)
                            } else if store.activeTool == .pen {
                                if store.activeAnnotationStroke == nil {
                                    store.beginAnnotation(at: value.startLocation, on: boardId)
                                }
                                store.continueAnnotation(to: value.location, on: boardId)
                            }
                        }
                        .onEnded { _ in
                            store.endAnnotation(on: boardId)
                        }
                )
                .allowsHitTesting(canAnnotate)
            }

            // Interactive tap feedback toast
            if let tap = board?.lastTapBanner {
                VStack {
                    Spacer()
                    Text("Tap: \(tap)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.75), in: Capsule())
                        .padding(.bottom, 26)
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
                .allowsHitTesting(false)
            }
        }
        .frame(width: MatchLabStore.frameSize.width, height: MatchLabStore.frameSize.height)
        .onTapGesture {
            store.selectBoard(boardId)
        }
    }

    private func drawAnnotation(stroke: SketchStroke, in ctx: inout GraphicsContext) {
        guard stroke.points.count >= 2 else { return }
        var path = Path()
        path.move(to: stroke.points[0])
        for i in 1..<stroke.points.count {
            let prev = stroke.points[i - 1]
            let curr = stroke.points[i]
            let mid = CGPoint(x: (prev.x + curr.x) * 0.5, y: (prev.y + curr.y) * 0.5)
            path.addQuadCurve(to: mid, control: prev)
        }
        if let last = stroke.points.last {
            path.addLine(to: last)
        }
        ctx.stroke(
            path,
            with: .color(Color(rgbHex: stroke.colorHex).opacity(0.92)),
            style: StrokeStyle(lineWidth: stroke.lineWidth, lineCap: .round, lineJoin: .round)
        )
    }

    private var statusBar: some View {
        HStack {
            Text("9:41")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(store.darkPreview ? .white : .black)
                .frame(width: 54, alignment: .leading)

            Spacer()

            Capsule()
                .fill(Color.black)
                .frame(width: 96, height: 26)

            Spacer()

            HStack(spacing: 5) {
                Image(systemName: "cellularbars")
                Image(systemName: "wifi")
                Image(systemName: "battery.100")
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(store.darkPreview ? .white : .black)
            .frame(width: 54, alignment: .trailing)
        }
        .padding(.horizontal, 22)
        .padding(.top, 12)
        .padding(.bottom, 6)
    }
}

private struct MatchLabSlotPlaceholder: View {
    let slot: MatchSlot
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "square.dashed")
                .font(.system(size: 16))
            Text("slot: \(slot.name)")
                .font(.system(size: 11, design: .monospaced))
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, minHeight: 56)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
