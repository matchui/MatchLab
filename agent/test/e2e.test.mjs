// End-to-end automated test for Match Lab's bundled agent.js harness:
// 1. Boots the exact match/lab/Resources/agent.js bundle inside a sandboxed VM
//    emulating the Swift JavaScriptCore host bridge (__chime_send / __chime_recv,
//    __chime_random, timers, streaming fetch, store.*, lab.*).
// 2. Sends a wireframe sketch PNG + prompt to Fireworks AI (model: "auto").
// 3. Verifies the agent calls `render_match_screen` with valid Match UI v1 JSON.
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import vm from "node:vm";

const here = path.dirname(fileURLToPath(import.meta.url));
const labDir = path.resolve(here, "../..");
const bundlePath = path.join(labDir, "Resources/agent.js");
const configPath = path.join(labDir, "Resources/local-config.json");

// Minimal 1x1 PNG (placeholder image to verify multimodal vision pipeline)
const TINY_PNG_B64 =
	"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";

test("Match Lab agent.js boots, talks to Fireworks model=auto, and renders valid MatchScreen JSON", async () => {
	assert.ok(fs.existsSync(bundlePath), "agent.js must be built first");
	assert.ok(fs.existsSync(configPath), "local-config.json must exist");
	const config = JSON.parse(fs.readFileSync(configPath, "utf8"));
	assert.ok(config.apiKey, "Fireworks API key required");

	const storeRoot = fs.mkdtempSync(path.join(os.tmpdir(), "matchlab-e2e-"));
	const renderedScreens = [];
	const agentEvents = [];
	const pendingCmds = new Map();
	const timers = new Map();
	let nextCmdId = 1;
	let resolveReady;
	const readyPromise = new Promise((r) => (resolveReady = r));

	const sandbox = {
		__chime_random: (len) => {
			const buf = crypto.randomBytes(len);
			return buf.buffer.slice(buf.byteOffset, buf.byteOffset + buf.byteLength);
		},
		__chime_send: (text) => {
			const msg = JSON.parse(text);
			handleFromJS(msg);
		},
	};
	const ctx = vm.createContext(sandbox);

	function sendToJS(payload) {
		ctx.__chime_recv(JSON.stringify(payload));
	}

	function resolveStore(rel) {
		const cleaned = rel === "." ? "" : String(rel).replace(/^\/+/, "");
		return cleaned ? path.join(storeRoot, cleaned) : storeRoot;
	}

	function handleStore(method, args) {
		const p = resolveStore(args.path ?? ".");
		switch (method) {
			case "store.exists":
				return { exists: fs.existsSync(p) };
			case "store.info": {
				if (!fs.existsSync(p)) throw new Error(`No such file: ${p}`);
				const st = fs.statSync(p);
				return { type: st.isDirectory() ? "dir" : "file", size: st.size, mtimeMs: st.mtimeMs };
			}
			case "store.list": {
				if (!fs.existsSync(p)) return { entries: [] };
				const entries = fs.readdirSync(p).map((name) => {
					const st = fs.statSync(path.join(p, name));
					return { name, type: st.isDirectory() ? "dir" : "file", size: st.size, mtimeMs: st.mtimeMs };
				});
				return { entries };
			}
			case "store.read": {
				if (!fs.existsSync(p)) throw new Error(`No such file: ${p}`);
				const buf = fs.readFileSync(p);
				if (args.encoding === "base64") return { bytes: buf.toString("base64") };
				return { text: buf.toString("utf8") };
			}
			case "store.write": {
				fs.mkdirSync(path.dirname(p), { recursive: true });
				const data = args.base64 ? Buffer.from(args.content, "base64") : Buffer.from(args.content, "utf8");
				fs.writeFileSync(p, data);
				return {};
			}
			case "store.append": {
				fs.mkdirSync(path.dirname(p), { recursive: true });
				const data = args.base64 ? Buffer.from(args.content, "base64") : Buffer.from(args.content, "utf8");
				fs.appendFileSync(p, data);
				return {};
			}
			case "store.truncate":
				if (fs.existsSync(p)) fs.truncateSync(p, args.size ?? 0);
				return {};
			case "store.rename":
				fs.renameSync(resolveStore(args.from), resolveStore(args.to));
				return {};
			case "store.mkdir":
				fs.mkdirSync(p, { recursive: true });
				return {};
			case "store.remove":
				fs.rmSync(p, { recursive: true, force: true });
				return {};
			default:
				throw new Error(`Unsupported store method: ${method}`);
		}
	}

	async function handleFetch(msg) {
		try {
			const headers = {};
			for (const [k, v] of msg.headers ?? []) headers[k] = v;
			const body = msg.body ? Buffer.from(msg.body, "base64") : undefined;
			const res = await fetch(msg.url, { method: msg.method, headers, body });
			sendToJS({
				t: "fetch.head",
				id: msg.id,
				status: res.status,
				statusText: res.statusText,
				headers: [...res.headers.entries()],
			});
			if (res.body) {
				for await (const chunk of res.body) {
					sendToJS({ t: "fetch.chunk", id: msg.id, b64: Buffer.from(chunk).toString("base64") });
				}
			}
			sendToJS({ t: "fetch.end", id: msg.id });
		} catch (err) {
			sendToJS({ t: "fetch.error", id: msg.id, message: String(err) });
		}
	}

	function handleFromJS(msg) {
		switch (msg.t) {
			case "ready":
				resolveReady();
				break;
			case "result": {
				const p = pendingCmds.get(msg.id);
				if (!p) break;
				pendingCmds.delete(msg.id);
				if (msg.ok) p.resolve(msg.value);
				else p.reject(new Error(msg.error));
				break;
			}
			case "agent":
				agentEvents.push(msg);
				break;
			case "timer": {
				const t = setTimeout(() => {
					timers.delete(msg.id);
					sendToJS({ t: "timer", id: msg.id });
				}, msg.ms ?? 0);
				timers.set(msg.id, t);
				break;
			}
			case "timer.clear": {
				const t = timers.get(msg.id);
				if (t) {
					clearTimeout(t);
					timers.delete(msg.id);
				}
				break;
			}
			case "fetch":
				handleFetch(msg);
				break;
			case "call": {
				try {
					if (msg.method.startsWith("store.")) {
						const value = handleStore(msg.method, msg.args ?? {});
						sendToJS({ t: "reply", id: msg.id, ok: true, value });
					} else if (msg.method === "lab.render_screen") {
						const parsed = JSON.parse(msg.args.json);
						assert.ok(Array.isArray(parsed.body), "MatchScreen must have body array");
						renderedScreens.push({
							name: msg.args.name || "Screen1.match",
							summary: msg.args.summary || "",
							screen: parsed,
						});
						sendToJS({
							t: "reply",
							id: msg.id,
							ok: true,
							value: { ok: true, name: msg.args.name || "Screen1.match" },
						});
					} else if (msg.method === "lab.get_current_screen") {
						const latest = renderedScreens.at(-1);
						sendToJS({
							t: "reply",
							id: msg.id,
							ok: true,
							value: { name: latest?.name ?? "Screen1.match", json: latest ? JSON.stringify(latest.screen) : null },
						});
					} else if (msg.method === "lab.list_screens") {
						sendToJS({ t: "reply", id: msg.id, ok: true, value: { screens: [] } });
					} else {
						sendToJS({ t: "reply", id: msg.id, ok: false, error: `Unknown call: ${msg.method}` });
					}
				} catch (err) {
					sendToJS({ t: "reply", id: msg.id, ok: false, error: err.message });
				}
				break;
			}
		}
	}

	function cmd(method, args = {}) {
		return new Promise((resolve, reject) => {
			const id = nextCmdId++;
			pendingCmds.set(id, { resolve, reject });
			sendToJS({ t: "cmd", id, method, args });
		});
	}

	const code = fs.readFileSync(bundlePath, "utf8");
	vm.runInContext(code, ctx, { filename: "agent.js" });
	await readyPromise;

	await cmd("agent.start", {
		baseUrl: config.baseUrl,
		modelId: config.modelId,
		apiKey: config.apiKey,
		thinkingLevel: "low",
	});
	await cmd("agent.open", {});

	const result = await cmd("agent.submit", {
		content:
			"Create a minimal onboarding screen with a centered image placeholder card and a terracotta orange Continue button at the bottom. Call render_match_screen.",
		imageBase64: TINY_PNG_B64,
		imageMimeType: "image/png",
	});

	for (const t of timers.values()) clearTimeout(t);
	await cmd("agent.stop", {});
	fs.rmSync(storeRoot, { recursive: true, force: true });

	assert.equal(result.status, "done", `Expected done status, got: ${JSON.stringify(result)}`);
	assert.ok(renderedScreens.length >= 1, "Agent should have called render_match_screen at least once");
	const first = renderedScreens[0];
	console.log("Rendered screen:", first.name, "-", first.summary);
	console.log(JSON.stringify(first.screen, null, 2));
});
