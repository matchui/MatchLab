// Match Lab tools: full multi-screen CRUD (list, get, add, update, remove)
// plus Match UI v1 generic primitive schema reference.
import { Type } from "@earendil-works/pi-ai";
import { defineTool } from "@earendil-works/pi-durable";
import { call, send } from "../host.ts";
import { MATCH_SCHEMA_REFERENCE } from "./schema_ref.generated.ts";
import { failed, ok } from "./text.ts";

export const getMatchSchema = defineTool({
	name: "get_match_schema",
	description:
		"Return the exact Match UI v1 JSON wire schema: all generic primitive node types, field names, MatchNum array format, enums, and examples.",
	parameters: Type.Object({}),
	execute: async () => ok(MATCH_SCHEMA_REFERENCE),
});

export const listScreens = defineTool({
	name: "list_screens",
	description:
		"List all screen boards currently on the iPad canvas (names, whether each is active, whether it has rendered UI, and last summary).",
	parameters: Type.Object({}),
	execute: async () => {
		try {
			const res = await call<{
				screens: { name: string; active?: boolean; hasScreen?: boolean; summary?: string }[];
			}>("lab.list_screens", {});
			if (!res.screens.length) return ok("No screen boards on the canvas yet.");
			const lines = res.screens.map((s) => {
				const flags = [s.active ? "ACTIVE" : null, s.hasScreen ? "rendered" : "blank"].filter(Boolean).join(", ");
				return `- ${s.name} (${flags})${s.summary ? `: ${s.summary}` : ""}`;
			});
			return ok(lines.join("\n"));
		} catch (error) {
			return failed(error);
		}
	},
});

export const getScreen = defineTool({
	name: "get_screen",
	description:
		"Read the MatchScreen JSON of any screen board on the canvas by `name` (or omit `name` to read the currently active screen).",
	parameters: Type.Object({
		name: Type.Optional(
			Type.String({
				description: "Screen name to read, e.g. 'Screen1.match'. Omit for the currently active screen.",
			}),
		),
	}),
	execute: async (args) => {
		try {
			const res = await call<{ name: string; json: string | null }>("lab.get_screen", {
				name: args.name ?? null,
			});
			if (!res.json) return ok(`${res.name} is currently blank (no UI rendered yet).`);
			return ok(`${res.name}:\n${res.json}`);
		} catch (error) {
			return failed(error);
		}
	},
});

export const addScreen = defineTool({
	name: "add_screen",
	description:
		"Add a brand-new screen board onto the iPad canvas (with its own Sketch frame and live iPhone preview) without overwriting existing screens. " +
		"Optionally pass `screenJson` to render its initial Match UI v1 screen immediately in one step.",
	parameters: Type.Object({
		name: Type.Optional(
			Type.String({
				description: "Optional screen name, e.g. 'Screen3.match' or 'Files.match'. Defaults to the next ScreenN.match.",
			}),
		),
		screenJson: Type.Optional(
			Type.String({
				description: "Optional MatchScreen v1 JSON string to render immediately into the new screen.",
			}),
		),
		summary: Type.Optional(
			Type.String({
				description: "Short 1-line summary of this new screen.",
			}),
		),
	}),
	execute: async (args) => {
		try {
			if (args.screenJson) {
				const parsed = JSON.parse(args.screenJson);
				if (!parsed || typeof parsed !== "object" || !Array.isArray(parsed.body)) {
					return failed(new Error("screenJson must be a JSON object with a 'body' array of MatchNode."));
				}
				const result = await call<{ ok: boolean; error?: string; name: string }>("lab.render_screen", {
					json: JSON.stringify(parsed),
					name: args.name ?? null,
					createNew: true,
					summary: args.summary ?? null,
				});
				if (!result.ok) return failed(new Error(result.error ?? "Swift MatchScreen decoder rejected the JSON."));
				send({ t: "agent", kind: "screen_rendered", name: result.name, summary: args.summary ?? "" });
				return ok(`Added new screen board ${result.name} and rendered it live.`);
			}
			const res = await call<{ name: string }>("lab.create_screen", { name: args.name ?? null });
			return ok(`Added new blank screen board: ${res.name} (now active).`);
		} catch (error) {
			return failed(error);
		}
	},
});

export const updateScreen = defineTool({
	name: "update_screen",
	description:
		"Update an existing screen board on the canvas with new Match UI v1 JSON (and optionally rename it via `newName`). " +
		"Omit `name` to update the currently active screen.",
	parameters: Type.Object({
		name: Type.Optional(
			Type.String({
				description: "Existing screen name to update, e.g. 'Screen1.match'. Omit for the active screen.",
			}),
		),
		newName: Type.Optional(
			Type.String({
				description: "Optional new filename for this screen board, e.g. 'Agents.match'.",
			}),
		),
		screenJson: Type.String({
			description: "Complete MatchScreen v1 JSON string ({ v: 1, peek: [], body: [...], foot: [...] }).",
		}),
		summary: Type.Optional(
			Type.String({
				description: "Short 1-line summary of what changed.",
			}),
		),
	}),
	execute: async (args) => {
		try {
			const parsed = JSON.parse(args.screenJson);
			if (!parsed || typeof parsed !== "object" || !Array.isArray(parsed.body)) {
				return failed(new Error("screenJson must be a JSON object with a 'body' array of MatchNode."));
			}
			const result = await call<{ ok: boolean; error?: string; name: string; created?: boolean }>(
				"lab.render_screen",
				{
					json: JSON.stringify(parsed),
					name: args.name ?? null,
					newName: args.newName ?? null,
					createNew: false,
					summary: args.summary ?? null,
				},
			);
			if (!result.ok) {
				return failed(new Error(result.error ?? "Swift MatchScreen decoder rejected the JSON."));
			}
			send({ t: "agent", kind: "screen_rendered", name: result.name, summary: args.summary ?? "" });
			return ok(`Updated ${result.name} live on the iPhone preview.`);
		} catch (error) {
			return failed(error);
		}
	},
});

export const removeScreen = defineTool({
	name: "remove_screen",
	description:
		"Remove a screen board from the iPad canvas by `name`. If it is the only remaining board, clears its sketch and rendered preview instead.",
	parameters: Type.Object({
		name: Type.String({
			description: "Screen name to remove, e.g. 'Screen2.match'.",
		}),
	}),
	execute: async (args) => {
		try {
			const res = await call<{ ok: boolean; message: string }>("lab.remove_screen", { name: args.name });
			if (!res.ok) return failed(new Error(res.message));
			return ok(res.message);
		} catch (error) {
			return failed(error);
		}
	},
});

// Alias kept for backwards compatibility with existing conversation history.
export const renderMatchScreen = defineTool({
	name: "render_match_screen",
	description:
		"Validate and render a Match UI v1 JSON screen live onto the iPad canvas. " +
		"Targets `name` if it exists, or creates a new board when `createNew: true` or `name` is new.",
	parameters: Type.Object({
		screenJson: Type.String({
			description: "Complete MatchScreen v1 JSON string ({ v: 1, peek: [], body: [...], foot: [...] }).",
		}),
		name: Type.Optional(Type.String({ description: "Target screen board name." })),
		createNew: Type.Optional(Type.Boolean({ description: "Set true to add a brand-new board." })),
		summary: Type.Optional(Type.String({ description: "Short 1-line summary of the render." })),
	}),
	execute: async (args) => {
		try {
			const parsed = JSON.parse(args.screenJson);
			if (!parsed || typeof parsed !== "object" || !Array.isArray(parsed.body)) {
				return failed(new Error("screenJson must be a JSON object with a 'body' array of MatchNode."));
			}
			const result = await call<{ ok: boolean; error?: string; name: string; created?: boolean }>(
				"lab.render_screen",
				{
					json: JSON.stringify(parsed),
					name: args.name ?? null,
					createNew: args.createNew ?? false,
					summary: args.summary ?? null,
				},
			);
			if (!result.ok) return failed(new Error(result.error ?? "Swift MatchScreen decoder rejected the JSON."));
			send({ t: "agent", kind: "screen_rendered", name: result.name, summary: args.summary ?? "" });
			return ok(
				result.created
					? `Created new board ${result.name} and rendered it live.`
					: `Rendered ${result.name} live on the iPhone preview.`,
			);
		} catch (error) {
			return failed(error);
		}
	},
});
