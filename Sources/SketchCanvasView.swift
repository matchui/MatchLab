import SwiftUI

/// Hand-drawn wireframe canvas for a single screen board, with a clear
/// phone-proportioned boundary, smooth charcoal strokes, and trailing stylus shadow.
struct SketchCanvasView: View {
    @Bindable var store: MatchLabStore
    let boardId: UUID

    private let cornerRadius: CGFloat = 44

    private var board: LabScreenBoard? {
        store.board(for: boardId)
    }

    private var isActive: Bool {
        store.activeBoardId == boardId
    }

    private var isDrawingHere: Bool {
        store.activeStrokeBoardId == boardId
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Clear paper surface + phone-proportioned boundary
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.white.opacity(0.62))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(
                            isActive
                                ? MatchLabStore.coral.opacity(0.45)
                                : Color.black.opacity(0.18),
                            style: StrokeStyle(lineWidth: isActive ? 1.6 : 1.2, dash: [6, 5])
                        )
                )

            Canvas { ctx, _ in
                if let strokes = board?.strokes {
                    for stroke in strokes {
                        draw(stroke: stroke, in: &ctx)
                    }
                }
                if isDrawingHere, let active = store.activeStroke {
                    draw(stroke: active, in: &ctx)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        if store.activeTool == .eraser {
                            store.continueStroke(to: value.location, on: boardId)
                        } else if store.activeTool == .pen {
                            if store.activeStroke == nil {
                                store.beginStroke(at: value.startLocation, on: boardId)
                            }
                            store.continueStroke(to: value.location, on: boardId)
                        }
                    }
                    .onEnded { _ in
                        store.endStroke(on: boardId)
                    }
            )
            .allowsHitTesting(store.activeTool != .move)

            // Soft angled stylus shadow trailing the active pen tip
            if isDrawingHere, let tip = store.activeStylusPoint, store.activeTool == .pen {
                StylusShadowShape()
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.black.opacity(0.14),
                                Color.black.opacity(0.05),
                                Color.clear
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 92, height: 64)
                    .blur(radius: 6)
                    .offset(x: tip.x + 2, y: tip.y + 2)
                    .allowsHitTesting(false)
            }

            // Subtle hint when this board's sketch is empty
            if (board?.strokes.isEmpty ?? true) && !isDrawingHere {
                VStack(spacing: 10) {
                    Image(systemName: "pencil.and.scribble")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(Color.black.opacity(0.22))
                    Text("Sketch UI here")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.black.opacity(0.26))
                }
                .frame(width: MatchLabStore.frameSize.width, height: MatchLabStore.frameSize.height)
                .allowsHitTesting(false)
            }
        }
        .frame(width: MatchLabStore.frameSize.width, height: MatchLabStore.frameSize.height)
        .onTapGesture {
            store.selectBoard(boardId)
        }
    }

    private func draw(stroke: SketchStroke, in ctx: inout GraphicsContext) {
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
            with: .color(Color(rgbHex: stroke.colorHex).opacity(0.88)),
            style: StrokeStyle(lineWidth: stroke.lineWidth, lineCap: .round, lineJoin: .round)
        )
    }
}

private struct StylusShadowShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: 0, y: 0))
        p.addLine(to: CGPoint(x: rect.width * 0.85, y: rect.height * 0.62))
        p.addQuadCurve(
            to: CGPoint(x: rect.width * 0.58, y: rect.height * 0.95),
            control: CGPoint(x: rect.width * 0.92, y: rect.height * 0.88)
        )
        p.closeSubpath()
        return p
    }
}
