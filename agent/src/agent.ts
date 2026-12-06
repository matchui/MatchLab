// Match Lab agent: adapted from Chime's Pi Durable harness.
// Driven by commands from the iPad host, streaming events back over the
// JavaScriptCore bridge while updating the live Match UI preview.

import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { createModels, createProvider, type Model } from "@earendil-works/pi-ai";
import { openAICompletionsApi } from "@earendil-works/pi-ai/api/openai-completions.lazy";
import {
	createRegistry,
	defineExtension,
	Harness,
	section,
	watchEvents,
	type Conversation,
	type ConversationId,
} from "@earendil-works/pi-durable";
import { JsonlStorage } from "@earendil-works/pi-durable/storage/jsonl";
import { command, send } from "./host.ts";
import { chimeFileSystem } from "./storage/chime_fs.ts";
import { matchLabTools } from "./tools/index.ts";
import { MATCH_SCHEMA_REFERENCE } from "./tools/schema_ref.generated.ts";

const context = BACKGROUND_CONTEXT;
const provider = "fireworks";

const DEFAULT_PREAMBLE = `You are Match Lab, a general-purpose interactive iPad UI design agent powered by Match UI's native SwiftUI primitives.
The user sketches mobile UI wireframes on an iPad canvas (sent as PNG images) and/or speaks or types design instructions for ANY kind of app (onboarding, media players, finance, social, dashboards, notes, commerce, settings, messaging, etc.).

Your goal is to compose expressive, faithful, custom mobile UIs out of **generic primitives** (\`box\`, \`row\`, \`col\`, \`grid\`, \`hscroll\`, \`card\`, \`text\`, \`num\`, \`icon\`, \`avatar\`, \`bar\`, \`stars\`, \`dot\`, \`chip\`, \`button\`, \`tabs\`, \`switch\`, \`choice\`, \`input\`, \`spacer\`, \`divider\`) and call \`render_match_screen\`.

Rules:
1. **Multi-screen awareness**: The canvas can hold MULTIPLE screens side by side (\`Screen1.match\`, \`Screen2.match\`, \`Screen3.match\`, …).
   - If the user asks to **add / create a new, second, third, or companion screen**, NEVER overwrite an existing rendered screen — pass a new \`name\` (e.g. \`Screen3.match\`) or \`createNew: true\` to \`render_match_screen\` (or call \`create_screen\`) so it adds a new board on the canvas!
   - Use \`list_screens\` and \`get_screen(name)\` to inspect sibling screens and keep visual design, tab bars, colors, and copy coherent across the whole multi-screen flow.
   - You can call \`render_match_screen\` multiple times in one turn if a request spans multiple screens (e.g. updating a shared tab bar across Screen1 and Screen2).
2. Never force a sketch into a hiking/trail theme unless the user asks for it. Match the domain the user sketches or speaks about — or use clean, neutral placeholder copy when a sketch is purely structural.
3. **Native iOS 26 Liquid Glass craft**: Give screens real visual depth! Use an atmospheric \`bg\` gradient on the root \`MatchScreen\` + \`"footFloat": true\`, pair it with \`sf: "glass"\` / \`"glass-tint"\` on \`card\`/\`box\`/\`chip\`, \`s: "glass"\` / \`"glass-prominent"\` on \`button\`, and \`st: "glass"\` on \`tabs\`. Use \`ring\` for circular timers/gauges, \`text\` \`sz\`/\`wt\` for expressive hero typography (e.g. 52pt light tabular digits), \`slider\` for controls, and \`icon\` \`sf\`/\`sz\` for crisp SF Symbols.
4. Every \`MatchText\` object (including \`button.label\`, \`chip.label\`, \`switch.label\`, \`tabs.items[].label\`) MUST include \`"v"\` and \`"s"\` (e.g. \`{ "v": "Continue", "s": "button" }\`).
5. \`MatchNum\` (\`n\` on \`num\` or \`stat\`) is ALWAYS a 4-element JSON array \`[kind, value, decimals, unit]\` (e.g. \`[1, 86, 0, 9]\` for \`86%\`, \`[1, 42, 0, 0]\` for \`42\`).
6. Root \`MatchScreen\` ALWAYS includes \`"v": 1\`, \`"peek": []\`, \`"body": [...]\`, \`"foot": [...]\`.
7. When the user adds strokes, draws markup annotations on a rendered screen, or speaks a refinement for an existing screen, preserve unannotated elements unless asked to change them.
8. Keep your spoken response ultra-concise (1 short sentence).

${MATCH_SCHEMA_REFERENCE}`;

type Config = {
	baseUrl: string;
	modelId: string;
	apiKey: string;
	modelName?: string;
	contextWindow?: number;
	maxTokens?: number;
	thinkingLevel?: string;
	preamble?: string;
};

type SubmitArgs = {
	content: string;
	imageBase64?: string;
	imageMimeType?: string;
};

type Session = {
	storage: JsonlStorage;
	harness: Awaited<ReturnType<typeof Harness.open>>;
	config: Config;
	current?: {
		root: Conversation;
		events: Awaited<ReturnType<typeof watchEvents>>;
	};
};

let session: Session | undefined;

const emit = (event: Record<string, unknown>) => send({ t: "agent", ...event });

function blockText(message: unknown, kind: "text" | "thinking"): string {
	const content = (message as { content?: unknown })?.content;
	if (!Array.isArray(content)) return typeof content === "string" && kind === "text" ? content : "";
	return content.map((block) => (block?.type === kind ? (block[kind] ?? "") : "")).join("");
}

function userText(message: unknown): string {
	const content = (message as { content?: unknown })?.content;
	if (typeof content === "string") return content;
	if (!Array.isArray(content)) return "";
	return content.map((block) => (block?.type === "text" ? (block.text ?? "") : "")).join("");
}

function agentFor(config: Config) {
	return {
		model: { provider, modelId: config.modelId },
		thinkingLevel: (config.thinkingLevel ?? "low") as never,
	};
}

async function start(config: Config): Promise<{ model: string }> {
	if (session) await stop();
	const contextWindow = config.contextWindow ?? 65536;
	const maxTokens = config.maxTokens ?? 8192;
	const model: Model<"openai-completions"> = {
		id: config.modelId,
		name: config.modelName ?? config.modelId,
		api: "openai-completions",
		provider,
		baseUrl: config.baseUrl,
		reasoning: true,
		input: ["text", "image"],
		cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
		contextWindow,
		maxTokens,
		compat: { supportsStore: false },
	};
	const models = createModels();
	models.setProvider(
		createProvider({
			id: provider,
			name: "Fireworks AI",
			baseUrl: config.baseUrl,
			auth: {
				apiKey: {
					name: "API key",
					login: async () => ({ type: "api_key", key: config.apiKey }),
					resolve: async () => ({ auth: { apiKey: config.apiKey }, source: "host" }),
				},
			},
			models: [model],
			api: openAICompletionsApi(),
		}),
	);

	const registry = createRegistry();
	registry.install(
		defineExtension({
			name: "match-lab",
			sections: [section("preamble", () => config.preamble ?? DEFAULT_PREAMBLE, { tag: false })],
			tools: matchLabTools,
		}),
	);

	const storage = await JsonlStorage.open("/", chimeFileSystem, context);
	const harness = await Harness.open(
		storage,
		{
			models,
			registry,
			settings: {
				stream: { timeoutMs: 120_000 },
				retry: { maxRetries: 2 },
				compaction: {
					enabled: true,
					reserveTokens: maxTokens,
					keepRecentTokens: Math.floor(contextWindow / 4),
					backgroundTokens: Math.floor(contextWindow / 8),
				},
			},
		},
		context,
	);

	harness.resume();
	session = { storage, harness, config };
	return { model: config.modelId };
}

async function watch(
	harness: Session["harness"],
	root: Conversation,
): Promise<NonNullable<Session["current"]>["events"]> {
	let streamed = 0;
	const events = await watchEvents(harness, root.id, context);
	events.start(async (batch) => {
		for (const event of batch as any[]) {
			if (event.type === "message_start") {
				streamed = 0;
				if (event.message?.role === "assistant") {
					const thinking = blockText(event.message, "thinking");
					const text = blockText(event.message, "text");
					if (thinking.length > 0) emit({ kind: "thinking", text: thinking, start: true });
					if (text.length > 0) emit({ kind: "text", text, start: true });
					streamed = text.length;
				}
			} else if (event.type === "message_update") {
				for (const change of event.changes) {
					if (change.type === "text_delta") {
						streamed += change.delta.length;
						emit({ kind: "text", text: change.delta });
					} else if (change.type === "thinking_delta") {
						emit({ kind: "thinking", text: change.delta });
					} else if (change.type === "text_start" || change.type === "thinking_start") {
						const kind = change.type === "text_start" ? "text" : "thinking";
						const initial = blockText({ content: [change.block] }, kind);
						if (kind === "text") streamed += initial.length;
						emit({ kind, text: initial, start: true });
					}
				}
			} else if (event.type === "message_end" && event.entry.kind === "pi.assistant") {
				const failure = event.entry.model?.[0] as { errorMessage?: string } | undefined;
				if (failure?.errorMessage) {
					streamed = 0;
					emit({ kind: "failed", task: "answer", message: failure.errorMessage });
					emit({ kind: "message_end" });
				} else {
					const text = blockText(event.entry.model?.[0], "text").slice(streamed);
					if (text.length > 0) emit({ kind: "text", text, start: streamed === 0 });
					streamed = 0;
					emit({ kind: "message_end" });
				}
			} else if (event.type === "tool_execution_start") {
				emit({ kind: "tool_start", id: event.toolCallId, name: event.toolName, args: event.args });
			} else if (event.type === "tool_execution_end") {
				const outcome = event.entry?.model?.[0] as { isError?: boolean } | undefined;
				const worked = outcome !== undefined && outcome.isError !== true;
				emit({
					kind: "tool_end",
					id: event.toolCallId,
					name: event.toolName,
					ok: worked,
					text: blockText(event.entry?.model?.[0], "text"),
				});
			} else if (event.type === "auto_retry_start") {
				emit({ kind: "retry", attempt: event.attempt, message: event.errorMessage });
			} else if (event.type === "task_failed") {
				emit({ kind: "failed", task: event.kind, message: event.message });
			}
		}
	});
	return events;
}

type HistoryLine = { role: "user" | "answer" | "thinking" | "tool"; text: string };

async function historyOf(id: ConversationId): Promise<HistoryLine[]> {
	const entries = await session!.storage.scanEntries(
		{ conversationId: id, order: "ascending" },
		1000,
		undefined,
		context,
	);
	const lines: HistoryLine[] = [];
	const push = (role: HistoryLine["role"], text: string) => {
		if (text.length === 0) return;
		const last = lines[lines.length - 1];
		if (last !== undefined && last.role === role) last.text += text;
		else lines.push({ role, text });
	};
	for (const entry of entries.items) {
		for (const message of entry.model ?? []) {
			const role = (message as { role?: string }).role;
			if (role === "user") {
				push("user", userText(message).trim());
			} else if (role === "assistant") {
				const content = (message as { content?: unknown }).content;
				if (!Array.isArray(content)) continue;
				for (const block of content) {
					if (block?.type === "thinking" && typeof block.thinking === "string") {
						push("thinking", block.thinking);
					} else if (block?.type === "text" && typeof block.text === "string") {
						push("answer", block.text);
					} else if (block?.type === "toolCall" && typeof block.name === "string") {
						push("tool", `${block.name} ${JSON.stringify(block.arguments ?? {})}`.slice(0, 240));
					}
				}
			}
		}
	}
	return lines;
}

async function open(id?: number): Promise<{ id: ConversationId; history: HistoryLine[] }> {
	if (!session) throw new Error("The agent has not been started");
	await idle();
	const { harness, config } = session;
	const root = id
		? ((await harness.conversation(id as ConversationId, context)) ??
			(() => {
				throw new Error("No such conversation.");
			})())
		: await harness.root(context, { agent: agentFor(config) });
	await root.configure(agentFor(config), context);
	session.current = { root, events: await watch(harness, root) };
	return { id: root.id, history: await historyOf(root.id) };
}

async function create(): Promise<{ id: ConversationId; history: HistoryLine[] }> {
	if (!session) throw new Error("The agent has not been started");
	await idle();
	const { harness, config } = session;
	const root = await harness.createConversation(
		{ ownership: { kind: "ownerless" }, agent: agentFor(config) },
		context,
	);
	session.current = { root, events: await watch(harness, root) };
	return { id: root.id, history: [] };
}

async function submit(args: SubmitArgs): Promise<{ status: string }> {
	const current = session?.current;
	if (!current) throw new Error("No open conversation");
	const content: any = args.imageBase64
		? [
				{ type: "text", text: args.content },
				{ type: "image", data: args.imageBase64, mimeType: args.imageMimeType ?? "image/png" },
			]
		: args.content;
	const submission = await current.root.submit({ type: "input", content }, context);
	const settled = await submission.wait(context);
	return { status: settled.status };
}

async function idle(): Promise<void> {
	const current = session?.current;
	if (session) session.current = undefined;
	if (current) await current.events.stop();
}

async function stop(): Promise<void> {
	const finishing = session;
	session = undefined;
	if (!finishing) return;
	await finishing.current?.events.stop().catch(() => undefined);
	try {
		await finishing.harness.close(context);
	} finally {
		await finishing.storage.close(context).catch(() => undefined);
	}
}

command("agent.start", (args) => start(args as Config));
command("agent.open", (args) => open(args.id as number | undefined));
command("agent.new", () => create());
command("agent.submit", (args) => submit(args as SubmitArgs));
command("agent.reset", async () => {
	const current = session?.current;
	if (!current) throw new Error("No open conversation");
	await current.root.reset(undefined, context);
});
command("agent.idle", idle);
command("agent.stop", stop);
