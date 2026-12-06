import SwiftUI

struct HistoryAndInspectorSheet: View {
    @Bindable var store: MatchLabStore
    @Environment(\.dismiss) private var dismiss

    @State private var selectedTab = 0
    @State private var jsonDraft = ""
    @State private var jsonError: String?

    @State private var apiKeyDraft = ""
    @State private var baseUrlDraft = ""
    @State private var modelIdDraft = ""
    @State private var scribeUrlDraft = ""
    @State private var scribeTokenDraft = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Section", selection: $selectedTab) {
                    Text("History").tag(0)
                    Text("Match JSON").tag(1)
                    Text("Agent & API").tag(2)
                }
                .pickerStyle(.segmented)
                .padding(16)

                Divider()

                switch selectedTab {
                case 0:
                    historyTab
                case 1:
                    jsonTab
                default:
                    agentTab
                }
            }
            .navigationTitle(store.currentScreenName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                jsonDraft = store.currentScreenJSON
                apiKeyDraft = store.config.apiKey
                baseUrlDraft = store.config.baseUrl
                modelIdDraft = store.config.modelId
                scribeUrlDraft = store.config.scribeUrl
                scribeTokenDraft = store.config.scribeToken
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var historyTab: some View {
        Group {
            if store.history.isEmpty {
                ContentUnavailableView(
                    "No Generated Screens Yet",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("Sketch on the canvas or load a template to start building Match UI screens.")
                )
            } else {
                List(store.history) { snap in
                    Button {
                        store.restoreSnapshot(snap)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(snap.name)
                                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                                Spacer()
                                Text(snap.timestamp, style: .time)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Text(snap.summary)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .padding(.vertical, 4)
                    }
                    .tint(.primary)
                }
            }
        }
    }

    private var jsonTab: some View {
        VStack(spacing: 12) {
            TextEditor(text: $jsonDraft)
                .font(.system(size: 12, design: .monospaced))
                .padding(8)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 16)
                .padding(.top, 12)

            if let jsonError {
                Text(jsonError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 16)
            }

            HStack {
                Button("Copy JSON") {
                    UIPasteboard.general.string = jsonDraft
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("Apply to Preview") {
                    let res = store.applyRenderedScreen(json: jsonDraft, name: store.currentScreenName, summary: "Manual JSON edit")
                    if res.ok {
                        jsonError = nil
                        dismiss()
                    } else {
                        jsonError = res.error
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(MatchLabStore.coral)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
    }

    private var agentTab: some View {
        Form {
            Section("Fireworks AI (OpenAI-Compatible)") {
                TextField("Base URL", text: $baseUrlDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Model ID", text: $modelIdDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("API Key", text: $apiKeyDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }

            Section("Appy Scribe Live (Speech-to-Text)") {
                TextField("WebSocket URL", text: $scribeUrlDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Access Token", text: $scribeTokenDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }

            Section {
                Button("Save & Reconnect Agent") {
                    let next = LabConfig(
                        apiKey: apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines),
                        baseUrl: baseUrlDraft.trimmingCharacters(in: .whitespacesAndNewlines),
                        modelId: modelIdDraft.trimmingCharacters(in: .whitespacesAndNewlines),
                        scribeUrl: scribeUrlDraft.trimmingCharacters(in: .whitespacesAndNewlines),
                        scribeToken: scribeTokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                    Task { await store.updateConfig(next) }
                }
                .tint(MatchLabStore.coral)
            }

            Section("Status: \(store.agentStatus)") {
                if !store.streamedText.isEmpty {
                    Text(store.streamedText)
                        .font(.footnote)
                }
                if store.logs.isEmpty {
                    Text("No agent activity yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.logs.prefix(25)) { item in
                        HStack(alignment: .top, spacing: 8) {
                            Text(item.kind.uppercased())
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(item.kind == "error" ? .red : .secondary)
                                .frame(width: 52, alignment: .leading)
                            Text(item.text)
                                .font(.system(size: 12, design: .monospaced))
                                .lineLimit(4)
                        }
                    }
                }
            }
        }
    }
}
