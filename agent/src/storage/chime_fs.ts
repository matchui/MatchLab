// The filesystem the agent's storage sees: every op becomes a host
// call, confined to the store. Paths the storage uses are absolute;
// the host only ever sees them relative to the store's root.
import type { Context } from "@earendil-works/chord";
import {
	err,
	FileError,
	type BinaryReader,
	type DirReader,
	type FileInfo,
	type FileSystem,
	type LineScan,
	type Result,
	type TextLine,
	type TextLineReader,
} from "@earendil-works/pi-durable/env";
import { call } from "../host.ts";
import { base64ToBytes, bytesToBase64 } from "../web/base.ts";

const decoder = new TextDecoder();
const encoder = new TextEncoder();

function fail<T>(error: unknown, path?: string): Result<T, FileError> {
	const message = error instanceof Error ? error.message : String(error);
	const code = message.includes("No such")
		? "not_found"
		: message.includes("workspace") || message.includes("Links are not")
			? "invalid"
			: "unknown";
	return err(new FileError(code, message, path));
}

function normalize(path: string): string {
	const parts: string[] = [];
	for (const segment of path.split("/")) {
		if (segment === "" || segment === ".") continue;
		if (segment === "..") parts.pop();
		else parts.push(segment);
	}
	return `/${parts.join("/")}`;
}

function absolute(path: string): string {
	return normalize(path.startsWith("/") ? path : `/${path}`);
}

/// The store-relative form the host expects ("." is its root).
function storePath(path: string): string {
	return absolute(path).replace(/^\//, "") || ".";
}

type Stat = { type: string; size: number; mtimeMs: number };

async function readStat(path: string): Promise<Stat> {
	return call<Stat>("store.info", { path: storePath(path) });
}

function toInfo(path: string, stat: Stat): FileInfo {
	const full = absolute(path);
	return {
		name: full === "/" ? "" : (full.split("/").pop() ?? ""),
		path: full,
		kind: stat.type === "dir" ? "directory" : stat.type === "file" ? "file" : "symlink",
		size: stat.size,
		mtimeMs: stat.mtimeMs,
	};
}

async function listInfos(path: string): Promise<FileInfo[]> {
	const dir = await call<{ entries: ({ name: string } & Stat)[] }>("store.list", {
		path: storePath(path),
	});
	const base = absolute(path);
	return dir.entries.map((entry) => toInfo(`${base}/${entry.name}`, entry));
}

class SnapshotLines implements TextLineReader {
	private lines: string[];
	private index = 0;
	private terminated: boolean;

	constructor(text: string) {
		this.terminated = text.endsWith("\n");
		this.lines = text.split("\n");
		if (this.terminated) this.lines.pop();
	}

	async readLine(_context: Context): Promise<Result<TextLine | undefined, FileError>> {
		if (this.index >= this.lines.length) return { ok: true, value: undefined };
		const last = this.index === this.lines.length - 1;
		const line = { text: this.lines[this.index++], terminated: !last || this.terminated };
		return { ok: true, value: line };
	}

	async close(_context: Context): Promise<void> {}
}

class SnapshotBinary implements BinaryReader {
	constructor(
		private path: string,
		private bytes: Uint8Array,
	) {}

	async info(_context: Context): Promise<Result<FileInfo, FileError>> {
		try {
			return { ok: true, value: toInfo(this.path, await readStat(this.path)) };
		} catch (error) {
			return fail<FileInfo>(error, this.path);
		}
	}

	async read(
		offset: number,
		length: number,
		_context: Context,
	): Promise<Result<Uint8Array, FileError>> {
		return { ok: true, value: this.bytes.slice(offset, offset + length) };
	}

	async scanLines(
		options: { startLine: number; endLine?: number },
		_context: Context,
	): Promise<Result<LineScan, FileError>> {
		const starts: number[] = [0];
		for (let i = 0; i < this.bytes.length; i++) {
			if (this.bytes[i] === 10) starts.push(i + 1);
		}
		const count = starts.length;
		const length = this.bytes.length;
		const startLine = Math.max(0, Math.min(options.startLine, count));
		const endLine = Math.max(startLine, Math.min(options.endLine ?? count, count));
		if (endLine <= startLine) {
			return {
				ok: true,
				value: {
					newlines: count - 1,
					start: length,
					end: length,
					firstLineEnd: length,
					lastLineStart: length,
					selectedBytes: 0,
					firstLineBytes: 0,
				},
			};
		}
		const start = starts[startLine];
		const lastStart = starts[endLine - 1];
		let end = length;
		for (let i = lastStart; i < length; i++) {
			if (this.bytes[i] === 10) {
				end = i;
				break;
			}
		}
		const firstLineEnd = startLine + 1 < count ? starts[startLine + 1] - 1 : length;
		return {
			ok: true,
			value: {
				newlines: count - 1,
				start,
				end,
				firstLineEnd,
				lastLineStart: lastStart,
				selectedBytes: encoder.encode(decoder.decode(this.bytes.slice(start, end))).length,
				firstLineBytes: encoder.encode(decoder.decode(this.bytes.slice(start, firstLineEnd)))
					.length,
			},
		};
	}

	async close(_context: Context): Promise<void> {}
}

class SnapshotDir implements DirReader {
	private index = 0;

	constructor(private entries: FileInfo[]) {}

	async next(
		maxEntries: number,
		_context: Context,
	): Promise<Result<{ entries: FileInfo[]; done: boolean }, FileError>> {
		const entries = this.entries.slice(this.index, this.index + maxEntries);
		this.index += entries.length;
		return { ok: true, value: { entries, done: this.index >= this.entries.length } };
	}

	async close(_context: Context): Promise<void> {}
}

let tempCounter = 0;

export const chimeFileSystem: FileSystem = {
	id: "chime-store",
	cwd: "/",

	async joinPath(parts) {
		return { ok: true, value: normalize(parts.join("/")) };
	},

	async absolutePath(path) {
		return { ok: true, value: absolute(path) };
	},

	async canonicalPath(path) {
		// The store never contains links, so the lexical path is canonical.
		return { ok: true, value: absolute(path) };
	},

	async exists(path) {
		try {
			const found = await call<{ exists: boolean }>("store.exists", {
				path: storePath(path),
			});
			return { ok: true, value: found.exists };
		} catch (error) {
			return fail<boolean>(error, path);
		}
	},

	async readTextFile(path) {
		try {
			const file = await call<{ text: string }>("store.read", { path: storePath(path) });
			return { ok: true, value: file.text };
		} catch (error) {
			return fail<string>(error, path);
		}
	},

	async readTextLines(path, options) {
		try {
			const file = await call<{ text: string }>("store.read", { path: storePath(path) });
			const lines = file.text.split("\n");
			if (lines.length > 0 && lines[lines.length - 1] === "") lines.pop();
			const max = options?.maxLines;
			return { ok: true, value: max === undefined ? lines : lines.slice(0, max) };
		} catch (error) {
			return fail<string[]>(error, path);
		}
	},

	async readBinaryFile(path) {
		try {
			const file = await call<{ bytes: string }>("store.read", {
				path: storePath(path),
				encoding: "base64",
			});
			return { ok: true, value: base64ToBytes(file.bytes) };
		} catch (error) {
			return fail<Uint8Array>(error, path);
		}
	},

	async openTextLineReader(path) {
		try {
			const file = await call<{ text: string }>("store.read", { path: storePath(path) });
			return { ok: true, value: new SnapshotLines(file.text) };
		} catch (error) {
			return fail<TextLineReader>(error, path);
		}
	},

	async openBinaryReader(path) {
		try {
			const file = await call<{ bytes: string }>("store.read", {
				path: storePath(path),
				encoding: "base64",
			});
			return { ok: true, value: new SnapshotBinary(path, base64ToBytes(file.bytes)) };
		} catch (error) {
			return fail<BinaryReader>(error, path);
		}
	},

	async writeFile(path, content) {
		try {
			const rel = storePath(path);
			if (typeof content === "string") {
				await call("store.write", { path: rel, content });
			} else {
				await call("store.write", { path: rel, content: bytesToBase64(content), base64: true });
			}
			return { ok: true, value: undefined };
		} catch (error) {
			return fail<void>(error, path);
		}
	},

	async appendFile(path, content) {
		try {
			const rel = storePath(path);
			if (typeof content === "string") {
				await call("store.append", { path: rel, content });
			} else {
				await call("store.append", { path: rel, content: bytesToBase64(content), base64: true });
			}
			return { ok: true, value: undefined };
		} catch (error) {
			return fail<void>(error, path);
		}
	},

	async truncateFile(path, size) {
		try {
			await call("store.truncate", { path: storePath(path), size });
			return { ok: true, value: undefined };
		} catch (error) {
			return fail<void>(error, path);
		}
	},

	async flushFile(_path) {
		// The host closes its files after every call, so there is nothing to flush.
		return { ok: true, value: undefined };
	},

	async renameFile(sourcePath, destinationPath) {
		try {
			await call("store.rename", {
				from: storePath(sourcePath),
				to: storePath(destinationPath),
			});
			return { ok: true, value: undefined };
		} catch (error) {
			return fail<void>(error, sourcePath);
		}
	},

	async fileInfo(path) {
		try {
			return { ok: true, value: toInfo(path, await readStat(path)) };
		} catch (error) {
			return fail<FileInfo>(error, path);
		}
	},

	async listDir(path) {
		try {
			return { ok: true, value: await listInfos(path) };
		} catch (error) {
			return fail<FileInfo[]>(error, path);
		}
	},

	async openDirReader(path) {
		try {
			return { ok: true, value: new SnapshotDir(await listInfos(path)) };
		} catch (error) {
			return fail<DirReader>(error, path);
		}
	},

	async watch(_targets, _onChange) {
		return err(new FileError("not_supported", "The store does not watch files."));
	},

	async createDir(path, _options) {
		try {
			await call("store.mkdir", { path: storePath(path) });
			return { ok: true, value: undefined };
		} catch (error) {
			return fail<void>(error, path);
		}
	},

	async remove(path, options) {
		try {
			await call("store.remove", { path: storePath(path) });
			return { ok: true, value: undefined };
		} catch (error) {
			if (options?.force && error instanceof Error && error.message.includes("No such")) {
				return { ok: true, value: undefined };
			}
			return fail<void>(error, path);
		}
	},

	async createTempDir(prefix) {
		const name = `.tmp/${prefix ?? "tmp"}-${Date.now()}-${tempCounter++}`;
		try {
			await call("store.mkdir", { path: name });
			return { ok: true, value: `/${name}` };
		} catch (error) {
			return fail<string>(error, name);
		}
	},

	async createTempFile(options) {
		const name = `.tmp/${options?.prefix ?? "tmp"}-${Date.now()}-${tempCounter++}${options?.suffix ?? ""}`;
		try {
			await call("store.write", { path: name, content: "" });
			return { ok: true, value: `/${name}` };
		} catch (error) {
			return fail<string>(error, name);
		}
	},

	async cleanup() {
		try {
			await call("store.remove", { path: ".tmp" });
		} catch {
			// Best effort.
		}
	},
};
