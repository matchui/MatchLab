# Match Lab

iPad visual studio & AI design agent for authoring, previewing, and inspecting [Match](https://github.com/matchui/Match) screens on device.

## Structure

- `Sources/` — SwiftUI iPad app (canvas, phone preview, sketch canvas, inspector, agent bridge)
- `agent/` — TypeScript agent runtime bundled into `Resources/agent.js`
- `build-ipad.sh` — Bazel build & install helper for iPad simulator / connected device
