// One text block, the shape most tool results take.
import { describe } from "../host.ts";

export type TextResult = {
	content: [{ type: "text"; text: string }];
	isError?: boolean;
};

export function ok(text: string): TextResult {
	return { content: [{ type: "text", text }] };
}

export function failed(error: unknown): TextResult {
	return { content: [{ type: "text", text: `Failed: ${describe(error)}` }], isError: true };
}
