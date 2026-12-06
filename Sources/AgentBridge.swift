import Foundation
import JavaScriptCore
import Security

/// Native Swift <-> JavaScriptCore bridge for the Chime-borrowed Pi Durable agent harness.
/// Runs `agent.js` on a dedicated serial queue and bridges timers, streaming HTTP fetch,
/// sandboxed local storage, and Match Lab screen rendering tools.
final class AgentBridge: @unchecked Sendable {
    struct ToolCallbacks: Sendable {
        let renderScreen: @Sendable (_ json: String, _ name: String?, _ newName: String?, _ createNew: Bool, _ summary: String?) async -> (ok: Bool, error: String?, name: String, created: Bool)
        let getScreen: @Sendable (_ name: String?) async -> (name: String, json: String?)
        let createScreen: @Sendable (_ name: String?) async -> String
        let removeScreen: @Sendable (_ name: String) async -> (ok: Bool, message: String)
        let listScreens: @Sendable () async -> [[String: Any]]
    }

    private let queue = DispatchQueue(label: "com.onlytrails.matchlab.agent", qos: .userInitiated)
    private var context: JSContext?
    private let storeRoot: URL
    private let callbacks: ToolCallbacks
    private let onEvent: @Sendable ([String: Any]) -> Void

    private var nextCommandId = 1
    private var pendingCommands: [Int: CheckedContinuation<Any?, Error>] = [:]
    private var timers: [Int: DispatchSourceTimer] = [:]
    private var fetchTasks: [Int: Task<Void, Never>] = [:]
    private var isReady = false
    private var readyWaiters: [CheckedContinuation<Void, Error>] = []

    init(
        callbacks: ToolCallbacks,
        onEvent: @escaping @Sendable ([String: Any]) -> Void
    ) {
        self.callbacks = callbacks
        self.onEvent = onEvent
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.storeRoot = appSupport.appendingPathComponent("MatchLab/agent-store", isDirectory: true)
        try? FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)
    }

    func boot() async throws {
        guard let url = Bundle.main.url(forResource: "agent", withExtension: "js") else {
            throw NSError(domain: "MatchLab", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing agent.js in app bundle"])
        }
        let script = try String(contentsOf: url, encoding: .utf8)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async { [weak self] in
                guard let self else {
                    cont.resume(throwing: CancellationError())
                    return
                }
                if self.isReady {
                    cont.resume()
                    return
                }
                self.readyWaiters.append(cont)

                guard let ctx = JSContext() else {
                    self.failReady(NSError(domain: "MatchLab", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to create JSContext"]))
                    return
                }
                ctx.exceptionHandler = { _, exc in
                    let msg = exc?.toString() ?? "JS exception"
                    NSLog("[MatchLab Agent JS] %@", msg)
                }

                // __chime_send(text: string)
                let sendBlock: @convention(block) (String) -> Void = { [weak self] text in
                    self?.handleMessageFromJS(text)
                }
                ctx.setObject(sendBlock, forKeyedSubscript: "__chime_send" as NSString)

                // __chime_random(length: number) -> Uint8Array / ArrayBuffer
                // Return a byte array that base.ts's getRandomValues can read, or Uint8Array via JS helper.
                let randomBlock: @convention(block) (Int) -> [UInt8] = { count in
                    let n = max(0, min(count, 65536))
                    var bytes = [UInt8](repeating: 0, count: n)
                    if n > 0 {
                        _ = SecRandomCopyBytes(kSecRandomDefault, n, &bytes)
                    }
                    return bytes
                }
                ctx.setObject(randomBlock, forKeyedSubscript: "__chime_random_bytes" as NSString)
                ctx.evaluateScript("""
                globalThis.__chime_random = function(len) {
                    var arr = __chime_random_bytes(len);
                    var buf = new ArrayBuffer(arr.length);
                    var view = new Uint8Array(buf);
                    for (var i = 0; i < arr.length; i++) view[i] = arr[i];
                    return buf;
                };
                """)

                self.context = ctx
                ctx.evaluateScript(script)
            }
        }
    }

    func command(_ method: String, args: [String: Any] = [:]) async throws -> Any? {
        try await withCheckedThrowingContinuation { cont in
            queue.async { [weak self] in
                guard let self else {
                    cont.resume(throwing: CancellationError())
                    return
                }
                let id = self.nextCommandId
                self.nextCommandId += 1
                self.pendingCommands[id] = cont
                self.sendToJS(["t": "cmd", "id": id, "method": method, "args": args])
            }
        }
    }

    func start(config: LabConfig) async throws {
        _ = try await command("agent.start", args: [
            "baseUrl": config.baseUrl,
            "modelId": config.modelId,
            "apiKey": config.apiKey,
            "modelName": config.modelId,
            "thinkingLevel": "low"
        ])
    }

    func openConversation() async throws {
        _ = try await command("agent.open", args: [:])
    }

    func newConversation() async throws {
        _ = try await command("agent.new", args: [:])
    }

    func submit(prompt: String, sketchPNGData: Data?) async throws {
        var args: [String: Any] = ["content": prompt]
        if let sketchPNGData {
            args["imageBase64"] = sketchPNGData.base64EncodedString()
            args["imageMimeType"] = "image/png"
        }
        _ = try await command("agent.submit", args: args)
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            for (_, timer) in self.timers { timer.cancel() }
            self.timers.removeAll()
            for (_, task) in self.fetchTasks { task.cancel() }
            self.fetchTasks.removeAll()
        }
    }

    // MARK: - Private JS Message Pump

    private func failReady(_ error: Error) {
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for w in waiters { w.resume(throwing: error) }
    }

    private func sendToJS(_ payload: [String: Any]) {
        guard let ctx = context,
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8),
              let recv = ctx.objectForKeyedSubscript("__chime_recv"),
              !recv.isUndefined else {
            return
        }
        _ = recv.call(withArguments: [text])
    }

    private func handleMessageFromJS(_ text: String) {
        guard let data = text.data(using: .utf8),
              let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = msg["t"] as? String else {
            return
        }

        switch type {
        case "ready":
            isReady = true
            let waiters = readyWaiters
            readyWaiters.removeAll()
            for w in waiters { w.resume() }

        case "log":
            let level = msg["level"] as? String ?? "info"
            let logText = msg["text"] as? String ?? ""
            NSLog("[MatchLab Agent %@] %@", level, logText)
            onEvent(["kind": "js_log", "level": level, "text": logText])

        case "result":
            guard let id = msg["id"] as? Int,
                  let cont = pendingCommands.removeValue(forKey: id) else { return }
            let ok = msg["ok"] as? Bool ?? false
            if ok {
                cont.resume(returning: msg["value"])
            } else {
                let errText = msg["error"] as? String ?? "Agent command failed"
                cont.resume(throwing: NSError(domain: "MatchLab", code: 3, userInfo: [NSLocalizedDescriptionKey: errText]))
            }

        case "agent":
            onEvent(msg)

        case "timer":
            guard let id = msg["id"] as? Int else { return }
            let ms = msg["ms"] as? Double ?? 0
            timers[id]?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(Int(max(0, ms))))
            timer.setEventHandler { [weak self] in
                self?.timers.removeValue(forKey: id)
                self?.sendToJS(["t": "timer", "id": id])
            }
            timers[id] = timer
            timer.resume()

        case "timer.clear":
            if let id = msg["id"] as? Int {
                timers.removeValue(forKey: id)?.cancel()
            }

        case "fetch":
            handleFetch(msg)

        case "fetch.abort":
            if let id = msg["id"] as? Int {
                fetchTasks.removeValue(forKey: id)?.cancel()
            }

        case "call":
            handleHostCall(msg)

        default:
            break
        }
    }

    // MARK: - Streaming Fetch Bridge

    private func handleFetch(_ msg: [String: Any]) {
        guard let id = msg["id"] as? Int,
              let urlStr = msg["url"] as? String,
              let url = URL(string: urlStr) else {
            if let id = msg["id"] as? Int {
                sendToJS(["t": "fetch.error", "id": id, "message": "Invalid URL"])
            }
            return
        }

        var req = URLRequest(url: url)
        req.httpMethod = msg["method"] as? String ?? "GET"
        req.timeoutInterval = 120
        if let headers = msg["headers"] as? [[String]] {
            for pair in headers where pair.count == 2 {
                req.addValue(pair[1], forHTTPHeaderField: pair[0])
            }
        }
        if let bodyB64 = msg["body"] as? String, let bodyData = Data(base64Encoded: bodyB64) {
            req.httpBody = bodyData
        }

        let startTime = Date()
        let method = req.httpMethod ?? "GET"
        onEvent(["kind": "http_start", "id": id, "method": method, "url": urlStr, "bytes": req.httpBody?.count ?? 0])

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let (bytes, response) = try await URLSession.shared.bytes(for: req)
                guard let http = response as? HTTPURLResponse else {
                    self.queue.async {
                        self.fetchTasks.removeValue(forKey: id)
                        self.sendToJS(["t": "fetch.error", "id": id, "message": "Non-HTTP response"])
                    }
                    return
                }
                let headerPairs: [[String]] = http.allHeaderFields.compactMap { key, value in
                    guard let k = key as? String else { return nil }
                    return [k, String(describing: value)]
                }
                let ttfbMs = Int(Date().timeIntervalSince(startTime) * 1000)
                self.onEvent(["kind": "http_head", "id": id, "status": http.statusCode, "ttfbMs": ttfbMs])
                self.queue.async {
                    self.sendToJS([
                        "t": "fetch.head",
                        "id": id,
                        "status": http.statusCode,
                        "statusText": HTTPURLResponse.localizedString(forStatusCode: http.statusCode),
                        "headers": headerPairs
                    ])
                }

                var totalBytes = 0
                var buffer = Data()
                buffer.reserveCapacity(4096)
                for try await byte in bytes {
                    try Task.checkCancellation()
                    buffer.append(byte)
                    totalBytes += 1
                    if byte == 0x0A || buffer.count >= 2048 {
                        let chunk = buffer
                        buffer.removeAll(keepingCapacity: true)
                        let b64 = chunk.base64EncodedString()
                        self.queue.async {
                            self.sendToJS(["t": "fetch.chunk", "id": id, "b64": b64])
                        }
                    }
                }
                if !buffer.isEmpty {
                    let b64 = buffer.base64EncodedString()
                    self.queue.async {
                        self.sendToJS(["t": "fetch.chunk", "id": id, "b64": b64])
                    }
                }
                let totalMs = Int(Date().timeIntervalSince(startTime) * 1000)
                self.onEvent(["kind": "http_end", "id": id, "bytes": totalBytes, "totalMs": totalMs])
                self.queue.async {
                    self.fetchTasks.removeValue(forKey: id)
                    self.sendToJS(["t": "fetch.end", "id": id])
                }
            } catch is CancellationError {
                self.queue.async {
                    self.fetchTasks.removeValue(forKey: id)
                }
            } catch {
                self.onEvent(["kind": "http_error", "id": id, "message": error.localizedDescription])
                self.queue.async {
                    self.fetchTasks.removeValue(forKey: id)
                    self.sendToJS(["t": "fetch.error", "id": id, "message": error.localizedDescription])
                }
            }
        }
        fetchTasks[id] = task
    }

    // MARK: - Host Calls (store.* and lab.*)

    private func handleHostCall(_ msg: [String: Any]) {
        guard let id = msg["id"] as? Int,
              let method = msg["method"] as? String else { return }
        let args = msg["args"] as? [String: Any] ?? [:]

        if method.hasPrefix("store.") {
            do {
                let value = try handleStoreCall(method: method, args: args)
                sendToJS(["t": "reply", "id": id, "ok": true, "value": value])
            } catch {
                sendToJS(["t": "reply", "id": id, "ok": false, "error": error.localizedDescription])
            }
            return
        }

        Task { [weak self] in
            guard let self else { return }
            switch method {
            case "lab.render_screen":
                let json = args["json"] as? String ?? ""
                let name = args["name"] as? String
                let newName = args["newName"] as? String
                let createNew = args["createNew"] as? Bool ?? false
                let summary = args["summary"] as? String
                let res = await self.callbacks.renderScreen(json, name, newName, createNew, summary)
                var replyVal: [String: Any] = ["ok": res.ok, "name": res.name, "created": res.created]
                if let err = res.error { replyVal["error"] = err }
                self.queue.async {
                    self.sendToJS(["t": "reply", "id": id, "ok": true, "value": replyVal])
                }

            case "lab.get_screen", "lab.get_current_screen":
                let name = args["name"] as? String
                let res = await self.callbacks.getScreen(name)
                var replyVal: [String: Any] = ["name": res.name]
                if let json = res.json { replyVal["json"] = json }
                self.queue.async {
                    self.sendToJS(["t": "reply", "id": id, "ok": true, "value": replyVal])
                }

            case "lab.create_screen":
                let name = args["name"] as? String
                let createdName = await self.callbacks.createScreen(name)
                self.queue.async {
                    self.sendToJS(["t": "reply", "id": id, "ok": true, "value": ["name": createdName]])
                }

            case "lab.remove_screen":
                let name = args["name"] as? String ?? ""
                let res = await self.callbacks.removeScreen(name)
                self.queue.async {
                    self.sendToJS(["t": "reply", "id": id, "ok": true, "value": ["ok": res.ok, "message": res.message]])
                }

            case "lab.list_screens":
                let list = await self.callbacks.listScreens()
                self.queue.async {
                    self.sendToJS(["t": "reply", "id": id, "ok": true, "value": ["screens": list]])
                }

            default:
                self.queue.async {
                    self.sendToJS(["t": "reply", "id": id, "ok": false, "error": "Unknown host call: \(method)"])
                }
            }
        }
    }

    private func resolveStoreURL(_ rel: String) throws -> URL {
        let cleaned = rel == "." ? "" : rel.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let url = cleaned.isEmpty ? storeRoot : storeRoot.appendingPathComponent(cleaned)
        let stdRoot = storeRoot.standardizedFileURL.path
        let stdTarget = url.standardizedFileURL.path
        guard stdTarget == stdRoot || stdTarget.hasPrefix(stdRoot + "/") else {
            throw NSError(domain: "MatchLab", code: 4, userInfo: [NSLocalizedDescriptionKey: "Path outside workspace"])
        }
        return url
    }

    private func fileStat(_ url: URL) throws -> [String: Any] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            throw NSError(domain: "MatchLab", code: 404, userInfo: [NSLocalizedDescriptionKey: "No such file or directory: \(url.lastPathComponent)"])
        }
        let attrs = try fm.attributesOfItem(atPath: url.path)
        let fileType = attrs[.type] as? FileAttributeType
        let typeStr = (fileType == .typeDirectory) ? "dir" : "file"
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        let mtime = ((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000.0
        return ["type": typeStr, "size": size, "mtimeMs": mtime]
    }

    private func handleStoreCall(method: String, args: [String: Any]) throws -> Any {
        let fm = FileManager.default
        let path = args["path"] as? String ?? "."

        switch method {
        case "store.exists":
            let url = try resolveStoreURL(path)
            return ["exists": fm.fileExists(atPath: url.path)]

        case "store.info":
            let url = try resolveStoreURL(path)
            return try fileStat(url)

        case "store.list":
            let url = try resolveStoreURL(path)
            guard fm.fileExists(atPath: url.path) else {
                return ["entries": []]
            }
            let names = try fm.contentsOfDirectory(atPath: url.path)
            let entries: [[String: Any]] = names.compactMap { name in
                let child = url.appendingPathComponent(name)
                guard var stat = try? fileStat(child) else { return nil }
                stat["name"] = name
                return stat
            }
            return ["entries": entries]

        case "store.read":
            let url = try resolveStoreURL(path)
            guard fm.fileExists(atPath: url.path) else {
                throw NSError(domain: "MatchLab", code: 404, userInfo: [NSLocalizedDescriptionKey: "No such file: \(path)"])
            }
            let data = try Data(contentsOf: url)
            if (args["encoding"] as? String) == "base64" {
                return ["bytes": data.base64EncodedString()]
            }
            return ["text": String(data: data, encoding: .utf8) ?? ""]

        case "store.write":
            let url = try resolveStoreURL(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let content = args["content"] as? String ?? ""
            let isBase64 = args["base64"] as? Bool ?? false
            let data = isBase64 ? (Data(base64Encoded: content) ?? Data()) : Data(content.utf8)
            try data.write(to: url, options: .atomic)
            return [:]

        case "store.append":
            let url = try resolveStoreURL(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let content = args["content"] as? String ?? ""
            let isBase64 = args["base64"] as? Bool ?? false
            let data = isBase64 ? (Data(base64Encoded: content) ?? Data()) : Data(content.utf8)
            if fm.fileExists(atPath: url.path) {
                let fh = try FileHandle(forWritingTo: url)
                defer { try? fh.close() }
                try fh.seekToEnd()
                try fh.write(contentsOf: data)
            } else {
                try data.write(to: url, options: .atomic)
            }
            return [:]

        case "store.truncate":
            let url = try resolveStoreURL(path)
            let size = UInt64(max(0, args["size"] as? Int ?? 0))
            if fm.fileExists(atPath: url.path) {
                let fh = try FileHandle(forWritingTo: url)
                defer { try? fh.close() }
                try fh.truncate(atOffset: size)
            }
            return [:]

        case "store.rename":
            let from = try resolveStoreURL(args["from"] as? String ?? "")
            let to = try resolveStoreURL(args["to"] as? String ?? "")
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: to.path) {
                try fm.removeItem(at: to)
            }
            try fm.moveItem(at: from, to: to)
            return [:]

        case "store.mkdir":
            let url = try resolveStoreURL(path)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            return [:]

        case "store.remove":
            let url = try resolveStoreURL(path)
            if fm.fileExists(atPath: url.path) {
                try fm.removeItem(at: url)
            }
            return [:]

        default:
            throw NSError(domain: "MatchLab", code: 5, userInfo: [NSLocalizedDescriptionKey: "Unsupported store method: \(method)"])
        }
    }
}
