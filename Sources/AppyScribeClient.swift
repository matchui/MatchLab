import AVFoundation
import Foundation

/// Streams 16 kHz, 16-bit signed little-endian mono PCM from the iPad microphone
/// to Appy's Scribe Live WebSocket API (`subprotocol: live-asr`) and delivers
/// live interim deltas + completed utterances.
final class AppyScribeClient: @unchecked Sendable {
    private let audioQueue = DispatchQueue(label: "com.onlytrails.matchlab.scribe.audio")
    private var engine: AVAudioEngine?
    private var wsTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pcmBuffer = Data()
    private let frameBytes = 3200 // 100 ms of 16 kHz mono int16 PCM

    private var completedUtterances: [String] = []
    private var interimText: String = ""
    private var isStopping = false
    private var closeContinuation: CheckedContinuation<String, Never>?

    var onTranscriptUpdate: (@Sendable (String) -> Void)?
    var onError: (@Sendable (String) -> Void)?

    func start(urlString: String, token: String) async throws {
        let granted = await requestMicPermission()
        guard granted else {
            throw NSError(domain: "AppyScribe", code: 1, userInfo: [NSLocalizedDescriptionKey: "Microphone permission denied"])
        }

        guard var comps = URLComponents(string: urlString) else {
            throw NSError(domain: "AppyScribe", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid Scribe URL"])
        }
        var items = comps.queryItems ?? []
        if !token.isEmpty {
            items.removeAll { $0.name == "access_token" }
            items.append(URLQueryItem(name: "access_token", value: token))
        }
        comps.queryItems = items
        guard let wsURL = comps.url else {
            throw NSError(domain: "AppyScribe", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid Scribe WebSocket URL"])
        }

        completedUtterances = []
        interimText = ""
        isStopping = false
        pcmBuffer.removeAll(keepingCapacity: true)

        let task = URLSession.shared.webSocketTask(with: wsURL, protocols: ["live-asr"])
        self.wsTask = task
        task.resume()

        // Send session.update requesting interim results + pcm16
        let updatePayload: [String: Any] = [
            "type": "session.update",
            "config": ["interim_results": true],
            "audio": ["format": "pcm16"]
        ]
        if let data = try? JSONSerialization.data(withJSONObject: updatePayload),
           let text = String(data: data, encoding: .utf8) {
            try await task.send(.string(text))
        }

        // Start receive loop
        receiveTask = Task { [weak self] in
            await self?.receiveLoop(task: task)
        }

        // Start microphone capture & resampling to 16 kHz mono int16 PCM
        try startAudioCapture()
    }

    func stop() async -> String {
        guard !isStopping else { return currentTranscript() }
        isStopping = true
        stopAudioCapture()

        guard let task = wsTask else {
            return currentTranscript()
        }

        // Flush any remaining audio bytes
        audioQueue.sync {
            if !self.pcmBuffer.isEmpty {
                let tail = self.pcmBuffer
                self.pcmBuffer.removeAll(keepingCapacity: true)
                task.send(.data(tail)) { _ in }
            }
        }

        // Ask Appy Scribe to finish the active utterance and close cleanly
        let closeMsg = "{\"type\":\"session.close\"}"
        try? await task.send(.string(closeMsg))

        let finalText = await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
            self.closeContinuation = cont
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                self?.finishSession()
            }
        }

        receiveTask?.cancel()
        receiveTask = nil
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        return finalText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Private Audio Capture

    private func requestMicPermission() async -> Bool {
        await withCheckedContinuation { cont in
            AVAudioApplication.requestRecordPermission { granted in
                cont.resume(returning: granted)
            }
        }
    }

    private func startAudioCapture() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true, options: .notifyOthersOnDeactivation)

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ),
        let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw NSError(domain: "AppyScribe", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to configure 16kHz PCM converter"])
        }

        input.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
            guard let self, !self.isStopping else { return }
            let ratio = targetFormat.sampleRate / inputFormat.sampleRate
            let outCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return }

            var error: NSError?
            var provided = false
            converter.convert(to: outBuffer, error: &error) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return buffer
            }

            guard error == nil, outBuffer.frameLength > 0, let ptr = outBuffer.int16ChannelData?[0] else { return }
            let byteCount = Int(outBuffer.frameLength) * MemoryLayout<Int16>.size
            let chunk = Data(bytes: ptr, count: byteCount)

            self.audioQueue.async {
                guard !self.isStopping else { return }
                self.pcmBuffer.append(chunk)
                while self.pcmBuffer.count >= self.frameBytes {
                    let frame = self.pcmBuffer.prefix(self.frameBytes)
                    self.pcmBuffer.removeFirst(self.frameBytes)
                    self.wsTask?.send(.data(Data(frame))) { _ in }
                }
            }
        }

        engine.prepare()
        try engine.start()
        self.engine = engine
    }

    private func stopAudioCapture() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - Private WebSocket Receive

    private func receiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                if case .string(let text) = message {
                    handleServerEvent(text)
                }
            } catch {
                if !isStopping {
                    onError?(error.localizedDescription)
                }
                finishSession()
                return
            }
        }
    }

    private func handleServerEvent(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return
        }

        switch type {
        case "transcription.delta":
            interimText = json["delta"] as? String ?? ""
            onTranscriptUpdate?(currentTranscript())

        case "transcription.completed":
            interimText = ""
            let outputs = json["outputs"] as? [String: Any]
            let polishing = outputs?["text_polishing"] as? [String: Any]
            let text = (polishing?["text"] as? String) ?? (json["transcript"] as? String) ?? ""
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                completedUtterances.append(trimmed)
                onTranscriptUpdate?(currentTranscript())
            }

        case "error":
            if let err = json["error"] as? [String: Any] {
                let fatal = err["fatal"] as? Bool ?? false
                let msg = (err["message"] as? String) ?? (err["code"] as? String) ?? "Scribe error"
                if fatal {
                    onError?(msg)
                    finishSession()
                }
            }

        case "session.closed":
            finishSession()

        default:
            break
        }
    }

    private func currentTranscript() -> String {
        var parts = completedUtterances
        let interim = interimText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !interim.isEmpty { parts.append(interim) }
        return parts.joined(separator: " ")
    }

    private func finishSession() {
        guard let cont = closeContinuation else { return }
        closeContinuation = nil
        cont.resume(returning: currentTranscript())
    }
}
