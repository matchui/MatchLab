import Foundation
import Observation
import SwiftUI
import UIKit

enum LabTool: String, Equatable {
    case pen
    case eraser
    case move
}

struct SketchStroke: Identifiable, Equatable {
    let id = UUID()
    var points: [CGPoint]
    var colorHex: UInt32
    var lineWidth: CGFloat
}

struct ScreenSnapshot: Identifiable, Equatable {
    let id = UUID()
    let timestamp: Date
    let name: String
    let summary: String
    let json: String
}

struct AgentLogItem: Identifiable, Equatable {
    let id = UUID()
    let timestamp: Date
    let kind: String
    let text: String
    var detail: String? = nil
}

struct LabScreenBoard: Identifiable, Equatable {
    let id: UUID
    var name: String
    var strokes: [SketchStroke] = []
    var redoStack: [SketchStroke] = []
    var annotationStrokes: [SketchStroke] = []
    var screen: MatchScreen? = nil
    var screenJSON: String = ""
    var history: [ScreenSnapshot] = []
    var lastTapBanner: String? = nil

    init(id: UUID = UUID(), name: String) {
        self.id = id
        self.name = name
    }
}

@MainActor
@Observable
final class MatchLabStore {
    // Design tokens matching the concept video
    static let canvasBG = Color(red: 0.980, green: 0.973, blue: 0.953)       // #FAF8F3 warm cream
    static let dotColor = Color(red: 0.835, green: 0.820, blue: 0.785)       // subtle dotted grid
    static let coral = Color(red: 0.855, green: 0.427, blue: 0.341)          // #DA6D57 terracotta coral
    static let coralSoft = Color(red: 0.985, green: 0.918, blue: 0.902)      // soft pink active pill highlight
    static let charcoalHex: UInt32 = 0x262626
    static let frameSize = CGSize(width: 340, height: 690)

    // Tool & canvas state
    var activeTool: LabTool = .pen
    var autoGenerate: Bool = true
    var strokeColorHex: UInt32 = 0x262626
    var strokeWidth: CGFloat = 2.6
    var darkPreview: Bool = false
    var cockpitTheme: Bool = false

    // Multi-screen boards
    var boards: [LabScreenBoard]
    var activeBoardId: UUID
    var generatingBoardId: UUID? = nil

    // Active stroke tracking (for the board currently being drawn on)
    var activeStrokeBoardId: UUID?
    var activeStroke: SketchStroke?
    var activeStylusPoint: CGPoint?

    // Active annotation stroke tracking (drawing directly on top of rendered phone preview)
    var activeAnnotationBoardId: UUID?
    var activeAnnotationStroke: SketchStroke?
    var activeAnnotationStylusPoint: CGPoint?

    // Prompt, debug & inspector sheets
    var showPromptBar: Bool = false
    var promptDraft: String = ""
    var showInspectorSheet: Bool = false
    var showDebugPanel: Bool = false

    // Voice-to-text (Appy Scribe Live)
    var isListening: Bool = false
    var liveTranscript: String = ""
    private var scribeClient: AppyScribeClient?

    // Agent & Fireworks state
    var config: LabConfig = LabConfig.load()
    var isBooted: Bool = false
    var isGenerating: Bool = false
    var agentStatus: String = "Ready"
    var streamedText: String = ""
    var streamedThinking: String = ""
    var logs: [AgentLogItem] = []
    var lastError: String?

    private var bridge: AgentBridge?
    private var autoGenTask: Task<Void, Never>?
    private var tapBannerTasks: [UUID: Task<Void, Never>] = [:]
    private var nextScreenNumber = 2

    init() {
        let first = LabScreenBoard(name: "Screen1.match")
        self.boards = [first]
        self.activeBoardId = first.id
        Task { await bootAgent() }
    }

    // MARK: - Active Board Convenience Accessors

    var activeBoardIndex: Int {
        boards.firstIndex(where: { $0.id == activeBoardId }) ?? 0
    }

    var activeBoard: LabScreenBoard {
        boards[activeBoardIndex]
    }

    var currentScreenName: String { activeBoard.name }
    var currentScreen: MatchScreen? { activeBoard.screen }
    var currentScreenJSON: String { activeBoard.screenJSON }
    var history: [ScreenSnapshot] { activeBoard.history }
    var canUndoActive: Bool { !activeBoard.annotationStrokes.isEmpty || !activeBoard.strokes.isEmpty }

    func board(for id: UUID) -> LabScreenBoard? {
        boards.first(where: { $0.id == id })
    }

    func index(for id: UUID) -> Int? {
        boards.firstIndex(where: { $0.id == id })
    }

    func selectBoard(_ id: UUID) {
        guard boards.contains(where: { $0.id == id }) else { return }
        activeBoardId = id
    }

    @discardableResult
    func addScreen(named customName: String? = nil) -> LabScreenBoard {
        let name: String
        if let custom = customName?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            name = custom
        } else {
            name = "Screen\(nextScreenNumber).match"
            nextScreenNumber += 1
        }
        let board = LabScreenBoard(name: name)
        withAnimation(.spring(response: 0.42, dampingFraction: 0.84)) {
            boards.append(board)
            activeBoardId = board.id
        }
        return board
    }

    func deleteBoard(_ id: UUID) {
        guard boards.count > 1, let idx = index(for: id) else { return }
        withAnimation(.easeInOut(duration: 0.25)) {
            boards.remove(at: idx)
            if activeBoardId == id {
                activeBoardId = boards[max(0, idx - 1)].id
            }
        }
    }

    // MARK: - Agent Lifecycle

    func bootAgent() async {
        guard !isBooted else { return }
        let callbacks = AgentBridge.ToolCallbacks(
            renderScreen: { [weak self] json, name, newName, createNew, summary in
                guard let self else { return (false, "Store deallocated", "Screen1.match", false) }
                return await self.applyRenderedScreen(json: json, name: name, newName: newName, createNew: createNew, summary: summary)
            },
            getScreen: { [weak self] name in
                guard let self else { return ("Screen1.match", nil) }
                return await MainActor.run {
                    let target: LabScreenBoard
                    if let name, !name.isEmpty,
                       let found = self.boards.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                        target = found
                    } else {
                        target = self.board(for: self.generatingBoardId ?? self.activeBoardId) ?? self.activeBoard
                    }
                    return (target.name, target.screenJSON.isEmpty ? nil : target.screenJSON)
                }
            },
            createScreen: { [weak self] name in
                guard let self else { return name ?? "Screen2.match" }
                return await MainActor.run {
                    let created = self.addScreen(named: name)
                    self.generatingBoardId = created.id
                    return created.name
                }
            },
            removeScreen: { [weak self] name in
                guard let self else { return (false, "Store deallocated") }
                return await MainActor.run {
                    self.removeScreen(named: name)
                }
            },
            listScreens: { [weak self] in
                guard let self else { return [] }
                return await MainActor.run {
                    self.boards.map { b in
                        [
                            "name": b.name,
                            "active": b.id == self.activeBoardId,
                            "hasScreen": b.screen != nil,
                            "summary": b.history.first?.summary ?? ""
                        ]
                    }
                }
            }
        )

        let bridge = AgentBridge(callbacks: callbacks) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleAgentEvent(event)
            }
        }
        self.bridge = bridge

        do {
            agentStatus = "Booting harness…"
            try await bridge.boot()
            if !config.apiKey.isEmpty {
                try await bridge.start(config: config)
                try await bridge.openConversation()
                isBooted = true
                agentStatus = "Ready (\(config.modelId))"
            } else {
                isBooted = true
                agentStatus = "Set Fireworks API key in Settings"
            }
        } catch {
            lastError = error.localizedDescription
            agentStatus = "Boot error"
            appendLog(kind: "error", text: error.localizedDescription)
        }
    }

    func updateConfig(_ newConfig: LabConfig) async {
        config = newConfig
        config.save()
        lastError = nil
        guard let bridge else { return }
        do {
            try await bridge.start(config: config)
            try await bridge.openConversation()
            agentStatus = "Ready (\(config.modelId))"
        } catch {
            lastError = error.localizedDescription
            agentStatus = "Config error"
        }
    }

    // MARK: - Sketching Actions (Per-Board)

    func beginStroke(at point: CGPoint, on boardId: UUID) {
        guard activeTool == .pen else { return }
        activeBoardId = boardId
        autoGenTask?.cancel()
        activeStrokeBoardId = boardId
        activeStylusPoint = point
        activeStroke = SketchStroke(points: [point], colorHex: strokeColorHex, lineWidth: strokeWidth)
    }

    func continueStroke(to point: CGPoint, on boardId: UUID) {
        if activeTool == .eraser {
            activeBoardId = boardId
            eraseNear(point, on: boardId)
            return
        }
        guard activeTool == .pen else { return }
        activeBoardId = boardId
        activeStrokeBoardId = boardId
        activeStylusPoint = point
        if activeStroke == nil {
            activeStroke = SketchStroke(points: [point], colorHex: strokeColorHex, lineWidth: strokeWidth)
        } else {
            activeStroke?.points.append(point)
        }
    }

    func endStroke(on boardId: UUID) {
        activeStylusPoint = nil
        if let stroke = activeStroke, stroke.points.count >= 2, let idx = index(for: boardId) {
            boards[idx].strokes.append(stroke)
            boards[idx].redoStack.removeAll()
            if autoGenerate {
                scheduleAutoGenerate(for: boardId)
            }
        }
        activeStroke = nil
        activeStrokeBoardId = nil
    }

    private func eraseNear(_ point: CGPoint, on boardId: UUID) {
        guard let idx = index(for: boardId) else { return }
        let radius: CGFloat = 20
        let before = boards[idx].strokes.count
        boards[idx].strokes.removeAll { stroke in
            stroke.points.contains { p in
                hypot(p.x - point.x, p.y - point.y) <= radius
            }
        }
        if boards[idx].strokes.count != before, autoGenerate, !boards[idx].strokes.isEmpty {
            scheduleAutoGenerate(for: boardId)
        }
    }

    func undo() {
        let idx = activeBoardIndex
        if !boards[idx].annotationStrokes.isEmpty {
            _ = boards[idx].annotationStrokes.popLast()
            return
        }
        guard let last = boards[idx].strokes.popLast() else { return }
        boards[idx].redoStack.append(last)
    }

    // MARK: - Direct Screen Markup Annotations (on top of rendered iPhone preview)

    func beginAnnotation(at point: CGPoint, on boardId: UUID) {
        guard activeTool == .pen else { return }
        activeBoardId = boardId
        autoGenTask?.cancel()
        activeAnnotationBoardId = boardId
        activeAnnotationStylusPoint = point
        let color: UInt32 = (strokeColorHex == Self.charcoalHex) ? 0xDA6D57 : strokeColorHex
        activeAnnotationStroke = SketchStroke(points: [point], colorHex: color, lineWidth: 3.0)
    }

    func continueAnnotation(to point: CGPoint, on boardId: UUID) {
        if activeTool == .eraser {
            activeBoardId = boardId
            eraseAnnotationNear(point, on: boardId)
            return
        }
        guard activeTool == .pen else { return }
        activeBoardId = boardId
        activeAnnotationBoardId = boardId
        activeAnnotationStylusPoint = point
        if activeAnnotationStroke == nil {
            let color: UInt32 = (strokeColorHex == Self.charcoalHex) ? 0xDA6D57 : strokeColorHex
            activeAnnotationStroke = SketchStroke(points: [point], colorHex: color, lineWidth: 3.0)
        } else {
            activeAnnotationStroke?.points.append(point)
        }
    }

    func endAnnotation(on boardId: UUID) {
        activeAnnotationStylusPoint = nil
        if let stroke = activeAnnotationStroke, stroke.points.count >= 2, let idx = index(for: boardId) {
            boards[idx].annotationStrokes.append(stroke)
            if autoGenerate {
                scheduleAutoGenerate(for: boardId)
            }
        }
        activeAnnotationStroke = nil
        activeAnnotationBoardId = nil
    }

    private func eraseAnnotationNear(_ point: CGPoint, on boardId: UUID) {
        guard let idx = index(for: boardId) else { return }
        let radius: CGFloat = 22
        boards[idx].annotationStrokes.removeAll { stroke in
            stroke.points.contains { p in hypot(p.x - point.x, p.y - point.y) <= radius }
        }
    }

    func redo() {
        let idx = activeBoardIndex
        guard let next = boards[idx].redoStack.popLast() else { return }
        boards[idx].strokes.append(next)
    }

    func clearBoard(_ boardId: UUID? = nil) {
        let targetId = boardId ?? activeBoardId
        guard let idx = index(for: targetId) else { return }
        autoGenTask?.cancel()
        boards[idx].strokes.removeAll()
        boards[idx].redoStack.removeAll()
        boards[idx].annotationStrokes.removeAll()
        withAnimation(.easeInOut(duration: 0.25)) {
            boards[idx].screen = nil
            boards[idx].screenJSON = ""
        }
    }

    private func scheduleAutoGenerate(for boardId: UUID) {
        autoGenTask?.cancel()
        autoGenTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_300_000_000)
            guard !Task.isCancelled else { return }
            await self?.generateFromSketch(extraPrompt: nil, boardId: boardId)
        }
    }

    // MARK: - Generation

    func generateFromSketch(extraPrompt: String?, boardId: UUID? = nil) async {
        guard !isGenerating else { return }
        guard let bridge else { return }
        guard !config.apiKey.isEmpty else {
            lastError = "Please set your Fireworks API key in the Inspector -> Agent tab."
            showInspectorSheet = true
            return
        }

        let targetId = boardId ?? activeBoardId
        guard let board = self.board(for: targetId) else { return }
        activeBoardId = targetId
        generatingBoardId = targetId
        isGenerating = true
        lastError = nil
        streamedText = ""
        streamedThinking = ""
        agentStatus = "Generating \(board.name)…"

        let hasAnnotations = !board.annotationStrokes.isEmpty && board.screen != nil
        let png: Data? = hasAnnotations
            ? renderAnnotatedPreviewPNG(for: targetId)
            : (board.strokes.isEmpty ? nil : renderSketchPNG(for: targetId))
        let workspaceSummary = boards.map { b in
            let state = b.screen != nil ? "rendered" : "blank"
            let activeTag = (b.id == targetId) ? ", ACTIVE" : ""
            let lastSum = b.history.first?.summary.isEmpty == false ? " — \(b.history.first!.summary)" : ""
            return "- \(b.name) (\(state)\(activeTag))\(lastSum)"
        }.joined(separator: "\n")

        let existingContext = board.screenJSON.isEmpty
            ? "Active screen \(board.name) is currently blank."
            : "Active screen \(board.name) current JSON:\n\(board.screenJSON)"

        let userMessage: String
        if hasAnnotations {
            let extraNote = extraPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
            let instruction = (extraNote?.isEmpty == false) ? " Additional user note: \(extraNote!)." : ""
            userMessage = "Canvas screens:\n\(workspaceSummary)\n\n\(existingContext)\n\nThe attached image shows the CURRENT rendered iPhone screen (\(board.name)) with the user's hand-drawn markup annotations directly on top of it.\(instruction) Apply those changes via `render_match_screen`."
        } else if let extra = extraPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !extra.isEmpty {
            userMessage = png != nil
                ? "Canvas screens:\n\(workspaceSummary)\n\n\(existingContext)\n\nHere is my updated wireframe sketch on \(board.name). User instruction: \(extra). Use `render_match_screen` (pass a new `name` or `createNew: true` if I asked to add a new screen instead of replacing \(board.name))."
                : "Canvas screens:\n\(workspaceSummary)\n\n\(existingContext)\n\nUser instruction: \(extra). Use `render_match_screen` (pass a new `name` like `Screen\(nextScreenNumber).match` or `createNew: true` if I asked to add another screen instead of replacing \(board.name))."
        } else {
            userMessage = board.screen == nil
                ? "Canvas screens:\n\(workspaceSummary)\n\nTranslate this hand-drawn mobile wireframe sketch on \(board.name) into a clean Match UI v1 screen using generic primitives and call `render_match_screen` with name `\(board.name)`."
                : "Canvas screens:\n\(workspaceSummary)\n\n\(existingContext)\n\nI updated my wireframe sketch on \(board.name). Update \(board.name) via `render_match_screen` while keeping earlier elements intact."
        }

        let logLabel = hasAnnotations
            ? "[\(board.name)] Screen markup (\(board.annotationStrokes.count) strokes)"
            : "[\(board.name)] \(extraPrompt ?? "Sketch update (\(board.strokes.count) strokes)")"
        appendLog(kind: "user", text: logLabel)

        do {
            try await bridge.submit(prompt: userMessage, sketchPNGData: png)
            agentStatus = "Done"
        } catch {
            lastError = error.localizedDescription
            agentStatus = "Error"
            appendLog(kind: "error", text: error.localizedDescription)
        }
        isGenerating = false
        generatingBoardId = nil
    }

    func submitPromptBar() {
        let text = promptDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        promptDraft = ""
        Task { await generateFromSketch(extraPrompt: text) }
    }

    // MARK: - Voice-to-Text (Appy Scribe Live)

    func toggleVoiceDictation() {
        if isListening {
            Task { await stopVoiceDictation() }
        } else {
            Task { await startVoiceDictation() }
        }
    }

    func startVoiceDictation() async {
        guard !isListening else { return }
        guard !config.scribeUrl.isEmpty else {
            lastError = "Set Appy Scribe URL in Inspector -> Agent & API."
            return
        }
        lastError = nil
        liveTranscript = ""

        let client = AppyScribeClient()
        client.onTranscriptUpdate = { [weak self] text in
            Task { @MainActor [weak self] in
                self?.liveTranscript = text
            }
        }
        client.onError = { [weak self] message in
            Task { @MainActor [weak self] in
                self?.lastError = "Scribe: \(message)"
                self?.isListening = false
                self?.appendLog(kind: "error", text: "Scribe: \(message)")
            }
        }
        self.scribeClient = client

        do {
            try await client.start(urlString: config.scribeUrl, token: config.scribeToken)
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                isListening = true
            }
            appendLog(kind: "voice", text: "Listening via Appy Scribe for \(activeBoard.name)…")
        } catch {
            self.scribeClient = nil
            lastError = "Scribe: \(error.localizedDescription)"
            appendLog(kind: "error", text: "Scribe start failed: \(error.localizedDescription)")
        }
    }

    func stopVoiceDictation() async {
        guard isListening, let client = scribeClient else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
            isListening = false
        }
        let spoken = await client.stop()
        self.scribeClient = nil
        let finalText = spoken.isEmpty ? liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines) : spoken
        liveTranscript = ""
        guard !finalText.isEmpty else { return }
        appendLog(kind: "voice", text: "\"\(finalText)\"")
        await generateFromSketch(extraPrompt: finalText)
    }

    // MARK: - Screen Rendering & Validation

    func removeScreen(named name: String) -> (ok: Bool, message: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let idx = boards.firstIndex(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            return (false, "No screen board named '\(trimmed)' on the canvas.")
        }
        let target = boards[idx]
        if boards.count == 1 {
            clearBoard(target.id)
            appendLog(kind: "screen", text: "Cleared \(target.name) (last remaining board)")
            return (true, "Cleared \(target.name) (it was the only board on the canvas).")
        }
        deleteBoard(target.id)
        appendLog(kind: "screen", text: "- Removed \(target.name)")
        return (true, "Removed \(target.name) from the canvas.")
    }

    func applyRenderedScreen(json: String, name: String?, newName: String? = nil, createNew: Bool = false, summary: String?) -> (ok: Bool, error: String?, name: String, created: Bool) {
        let requestedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rawData = json.data(using: .utf8) else {
            return (false, "Invalid UTF-8 JSON", requestedName ?? currentScreenName, false)
        }
        let normalizedData: Data
        if var dict = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any] {
            if dict["v"] == nil { dict["v"] = MatchScreen.version }
            if dict["peek"] == nil { dict["peek"] = [] }
            if dict["body"] == nil { dict["body"] = [] }
            if dict["foot"] == nil { dict["foot"] = [] }
            normalizedData = (try? JSONSerialization.data(withJSONObject: dict)) ?? rawData
        } else {
            normalizedData = rawData
        }
        do {
            let decoded = try JSONDecoder().decode(MatchScreen.self, from: normalizedData)
            let pretty = prettyJSON(normalizedData) ?? json

            // Resolve which board to update, or create a new one if requested / unknown name.
            var created = false
            let idx: Int
            if createNew {
                let newBoard = addScreen(named: requestedName)
                idx = index(for: newBoard.id) ?? activeBoardIndex
                created = true
            } else if let req = requestedName, !req.isEmpty {
                if let existingIdx = boards.firstIndex(where: { $0.name.caseInsensitiveCompare(req) == .orderedSame }) {
                    idx = existingIdx
                } else {
                    let newBoard = addScreen(named: req)
                    idx = index(for: newBoard.id) ?? activeBoardIndex
                    created = true
                }
            } else {
                idx = index(for: generatingBoardId ?? activeBoardId) ?? activeBoardIndex
            }

            if let renamed = newName?.trimmingCharacters(in: .whitespacesAndNewlines), !renamed.isEmpty {
                boards[idx].name = renamed
            }
            let targetName = boards[idx].name
            withAnimation(.spring(response: 0.45, dampingFraction: 0.84)) {
                boards[idx].screen = decoded
                boards[idx].screenJSON = pretty
                boards[idx].annotationStrokes.removeAll()
                activeBoardId = boards[idx].id
            }
            let snap = ScreenSnapshot(
                timestamp: Date(),
                name: targetName,
                summary: summary ?? "Updated screen",
                json: pretty
            )
            boards[idx].history.insert(snap, at: 0)
            appendLog(kind: "screen", text: "\(created ? "+ " : "")\(targetName): \(snap.summary)")
            return (true, nil, targetName, created)
        } catch {
            let msg = "MatchScreen decode failed: \(describeDecodingError(error))"
            appendLog(kind: "error", text: msg, detail: prettyJSON(normalizedData) ?? json)
            return (false, msg, requestedName ?? currentScreenName, false)
        }
    }

    private func describeDecodingError(_ error: Error) -> String {
        guard let dec = error as? DecodingError else { return error.localizedDescription }
        func pathStr(_ path: [CodingKey]) -> String {
            path.isEmpty ? "<root>" : path.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }.joined(separator: ".")
        }
        switch dec {
        case .keyNotFound(let key, let ctx):
            return "Missing key '\(key.stringValue)' at \(pathStr(ctx.codingPath))"
        case .typeMismatch(let type, let ctx):
            return "Type mismatch (expected \(type)) at \(pathStr(ctx.codingPath)): \(ctx.debugDescription)"
        case .valueNotFound(let type, let ctx):
            return "Null/missing value (expected \(type)) at \(pathStr(ctx.codingPath))"
        case .dataCorrupted(let ctx):
            return "Invalid data at \(pathStr(ctx.codingPath)): \(ctx.debugDescription)"
        @unknown default:
            return dec.localizedDescription
        }
    }

    func restoreSnapshot(_ snapshot: ScreenSnapshot) {
        _ = applyRenderedScreen(json: snapshot.json, name: snapshot.name, summary: "Restored snapshot")
    }

    func loadStarterTemplate(_ template: StarterTemplate) {
        _ = applyRenderedScreen(json: template.json, name: activeBoard.name, summary: "Loaded template: \(template.title)")
    }

    func recordTap(action: String, arg: String, on boardId: UUID) {
        guard let idx = index(for: boardId) else { return }
        activeBoardId = boardId
        let label = arg.isEmpty ? action : "\(action) (\(arg))"
        withAnimation(.easeOut(duration: 0.2)) {
            boards[idx].lastTapBanner = label
        }
        tapBannerTasks[boardId]?.cancel()
        tapBannerTasks[boardId] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled else { return }
            if let self, let i = self.index(for: boardId) {
                withAnimation(.easeIn(duration: 0.25)) {
                    self.boards[i].lastTapBanner = nil
                }
            }
        }
    }

    // MARK: - Sketch PNG Export (for Fireworks Vision)

    func renderAnnotatedPreviewPNG(for boardId: UUID) -> Data? {
        guard let board = self.board(for: boardId), let screen = board.screen else { return nil }
        let size = Self.frameSize
        let snapshotView = VStack(spacing: 0) {
            Color.clear.frame(height: 44)
            let ctx = MatchContext(onTap: { _, _ in }, slot: { (_: MatchSlot) in EmptyView() })
            VStack(spacing: 0) {
                MatchScreenView(screen: screen, context: ctx, spacing: OTSpace.md)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 12)
                Spacer(minLength: 0)
                if !screen.foot.isEmpty {
                    MatchNodesView(nodes: screen.foot, context: ctx, spacing: 10)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 18)
                }
            }
            .matchColors(cockpitTheme ? .cockpit : .page)
        }
        .frame(width: size.width, height: size.height)
        .background(darkPreview ? Color(red: 0.08, green: 0.08, blue: 0.09) : Color.white)
        .environment(\.colorScheme, darkPreview ? .dark : .light)

        let swiftUIRenderer = ImageRenderer(content: snapshotView)
        swiftUIRenderer.scale = 1.5
        let baseImage = swiftUIRenderer.uiImage

        let renderer = UIGraphicsImageRenderer(size: size)
        let combined = renderer.image { ctx in
            if let baseImage {
                baseImage.draw(in: CGRect(origin: .zero, size: size))
            } else {
                UIColor.white.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
            }

            for stroke in board.annotationStrokes where stroke.points.count >= 2 {
                let path = UIBezierPath()
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                path.lineWidth = stroke.lineWidth
                path.move(to: stroke.points[0])
                for i in 1..<stroke.points.count {
                    path.addLine(to: stroke.points[i])
                }
                UIColor(rgbHex: stroke.colorHex).setStroke()
                path.stroke()
            }
        }
        return combined.pngData()
    }

    func renderSketchPNG(for boardId: UUID) -> Data? {
        guard let board = self.board(for: boardId) else { return nil }
        let size = Self.frameSize
        let renderer = UIGraphicsImageRenderer(size: size)
        let img = renderer.image { ctx in
            UIColor(red: 0.985, green: 0.980, blue: 0.965, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))

            UIColor(white: 0.85, alpha: 0.6).setStroke()
            let border = UIBezierPath(roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: 8, dy: 8), cornerRadius: 36)
            border.lineWidth = 1
            border.stroke()

            for stroke in board.strokes where stroke.points.count >= 2 {
                let path = UIBezierPath()
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                path.lineWidth = stroke.lineWidth
                path.move(to: stroke.points[0])
                for i in 1..<stroke.points.count {
                    path.addLine(to: stroke.points[i])
                }
                UIColor(rgbHex: stroke.colorHex).setStroke()
                path.stroke()
            }
        }
        return img.pngData()
    }

    // MARK: - Private Helpers

    private func handleAgentEvent(_ event: [String: Any]) {
        guard let kind = event["kind"] as? String else { return }
        switch kind {
        case "text":
            let delta = event["text"] as? String ?? ""
            if (event["start"] as? Bool) == true { streamedText = delta }
            else { streamedText += delta }
        case "thinking":
            let delta = event["text"] as? String ?? ""
            if (event["start"] as? Bool) == true { streamedThinking = delta }
            else { streamedThinking += delta }
        case "tool_start":
            let name = event["name"] as? String ?? "tool"
            agentStatus = "Running \(name)…"
            var detail: String? = nil
            if let args = event["args"],
               JSONSerialization.isValidJSONObject(args),
               let data = try? JSONSerialization.data(withJSONObject: args, options: [.prettyPrinted, .sortedKeys]),
               let str = String(data: data, encoding: .utf8) {
                detail = str
            }
            appendLog(kind: "tool", text: "-> \(name)", detail: detail)
        case "tool_end":
            let name = event["name"] as? String ?? "tool"
            let ok = event["ok"] as? Bool ?? true
            let output = event["text"] as? String
            appendLog(kind: ok ? "tool" : "error", text: "\(ok ? "OK" : "FAIL") \(name)", detail: output)
        case "http_start":
            let method = event["method"] as? String ?? "POST"
            let url = event["url"] as? String ?? ""
            let bytes = event["bytes"] as? Int ?? 0
            appendLog(kind: "http", text: "\(method) \(url) (\(bytes) B)")
        case "http_head":
            let status = event["status"] as? Int ?? 0
            let ttfb = event["ttfbMs"] as? Int ?? 0
            appendLog(kind: status >= 400 ? "error" : "http", text: "HTTP \(status) (TTFB \(ttfb) ms)")
        case "http_end":
            let bytes = event["bytes"] as? Int ?? 0
            let totalMs = event["totalMs"] as? Int ?? 0
            appendLog(kind: "http", text: "Stream done (\(bytes) B in \(totalMs) ms)")
        case "http_error":
            let msg = event["message"] as? String ?? "HTTP error"
            appendLog(kind: "error", text: "HTTP error: \(msg)")
        case "js_log":
            let level = event["level"] as? String ?? "info"
            let text = event["text"] as? String ?? ""
            if !text.isEmpty {
                appendLog(kind: level == "error" ? "error" : "js", text: text)
            }
        case "retry":
            let attempt = event["attempt"] as? Int ?? 1
            let msg = event["message"] as? String ?? ""
            appendLog(kind: "retry", text: "Retry #\(attempt): \(msg)")
        case "failed":
            let msg = event["message"] as? String ?? "Generation failed"
            lastError = msg
            appendLog(kind: "error", text: msg)
        default:
            break
        }
    }

    func clearDebugLogs() {
        logs.removeAll()
        streamedText = ""
        streamedThinking = ""
    }

    func copyDebugLogs() {
        let df = ISO8601DateFormatter()
        let lines = logs.reversed().map { item in
            let header = "[\(df.string(from: item.timestamp))] [\(item.kind.uppercased())] \(item.text)"
            if let d = item.detail, !d.isEmpty { return "\(header)\n\(d)" }
            return header
        }
        UIPasteboard.general.string = lines.joined(separator: "\n\n")
    }

    private func appendLog(kind: String, text: String, detail: String? = nil) {
        logs.insert(AgentLogItem(timestamp: Date(), kind: kind, text: text, detail: detail), at: 0)
        if logs.count > 200 { logs.removeLast() }
    }

    private func prettyJSON(_ data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else {
            return nil
        }
        return String(data: pretty, encoding: .utf8)
    }
}

struct StarterTemplate: Identifiable {
    let id: String
    let title: String
    let filename: String
    let json: String

    static let all: [StarterTemplate] = [
        StarterTemplate(
            id: "video_demo",
            title: "Onboarding Card",
            filename: "Screen1.match",
            json: """
            {
              "v": 1,
              "peek": [],
              "body": [
                { "t": "spacer" },
                {
                  "t": "box",
                  "bg": "#E7E4DD",
                  "al": "center",
                  "r": 24,
                  "h": 220,
                  "pad": 24,
                  "c": [
                    { "t": "icon", "i": "image", "tone": "dim" }
                  ]
                },
                { "t": "spacer" }
              ],
              "foot": [
                {
                  "t": "button",
                  "a": "continue",
                  "label": { "v": "Continue", "s": "button" },
                  "s": "primary",
                  "tone": "orange",
                  "fill": true
                }
              ]
            }
            """
        ),
        StarterTemplate(
            id: "focus_player",
            title: "Audio Player",
            filename: "Player.match",
            json: """
            {
              "v": 1,
              "peek": [],
              "body": [
                {
                  "t": "box",
                  "bg": "#1F2430",
                  "al": "center",
                  "r": 28,
                  "h": 240,
                  "pad": 24,
                  "c": [
                    { "t": "icon", "i": "headphones", "tone": "amber" }
                  ]
                },
                {
                  "t": "col",
                  "gap": 4,
                  "c": [
                    { "t": "text", "v": "Ambient Study", "s": "title" },
                    { "t": "text", "v": "Late Night Synth • 42 min", "s": "sub" }
                  ]
                },
                { "t": "bar", "v": 0.38, "h": 6, "tone": "orange" },
                {
                  "t": "row",
                  "gap": 12,
                  "va": "center",
                  "c": [
                    { "t": "num", "n": [1, 38, 0, 9], "s": "caption", "tone": "dim" },
                    { "t": "spacer" },
                    { "t": "chip", "label": { "v": "Spatial", "s": "label" }, "i": "sparkles", "on": true }
                  ]
                }
              ],
              "foot": [
                {
                  "t": "row",
                  "gap": 12,
                  "va": "center",
                  "c": [
                    { "t": "button", "a": "prev", "i": "rotate-ccw", "s": "outline" },
                    { "t": "button", "a": "play", "label": { "v": "Play", "s": "button" }, "i": "play", "s": "primary", "tone": "orange", "fill": true, "w": 1 },
                    { "t": "button", "a": "next", "i": "rotate-cw", "s": "outline" }
                  ]
                }
              ]
            }
            """
        )
    ]
}

extension Color {
    init(rgbHex: UInt32) {
        let r = Double((rgbHex >> 16) & 0xFF) / 255.0
        let g = Double((rgbHex >> 8) & 0xFF) / 255.0
        let b = Double(rgbHex & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}

extension UIColor {
    convenience init(rgbHex: UInt32) {
        let r = CGFloat((rgbHex >> 16) & 0xFF) / 255.0
        let g = CGFloat((rgbHex >> 8) & 0xFF) / 255.0
        let b = CGFloat(rgbHex & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b, alpha: 1.0)
    }
}
