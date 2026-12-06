// The web APIs a bare JavaScript engine doesn't have and the harness
// expects: the ones that need nothing from the host but a clock, random
// bytes and timers. Loaded first; streams and fetch build on these.

import { on, send } from "../host.ts";

declare const __chime_random: (length: number) => ArrayBuffer;

const g = globalThis as Record<string, any>;

// ---- console ----

function show(value: unknown): string {
	if (typeof value === "string") return value;
	if (value instanceof Error) return value.stack ? `${value.message}\n${value.stack}` : value.message;
	try {
		return JSON.stringify(value) ?? String(value);
	} catch {
		return String(value);
	}
}
const log =
	(level: string) =>
	(...args: unknown[]) =>
		send({ t: "log", level, text: args.map(show).join(" ") });
g.console = { log: log("info"), info: log("info"), debug: log("debug"), warn: log("warn"), error: log("error"), trace: log("debug") };

// ---- timers ----

let nextTimer = 1;
const timers = new Map<number, { run: () => void; every?: number }>();

g.setTimeout = (run: (...args: unknown[]) => void, ms = 0, ...args: unknown[]) => {
	const id = nextTimer++;
	timers.set(id, { run: () => run(...args) });
	send({ t: "timer", id, ms: Math.max(0, Number(ms) || 0) });
	return id;
};
g.setInterval = (run: (...args: unknown[]) => void, ms = 0, ...args: unknown[]) => {
	const id = nextTimer++;
	const every = Math.max(1, Number(ms) || 0);
	timers.set(id, { run: () => run(...args), every });
	send({ t: "timer", id, ms: every });
	return id;
};
g.clearTimeout = g.clearInterval = (id: number) => {
	if (timers.delete(id)) send({ t: "timer.clear", id });
};
on("timer", (message) => {
	const id = message.id as number;
	const timer = timers.get(id);
	if (!timer) return;
	if (timer.every === undefined) timers.delete(id);
	else send({ t: "timer", id, ms: timer.every });
	timer.run();
});

g.queueMicrotask ??= (run: () => void) => {
	Promise.resolve().then(run);
};

if (g.performance === undefined) {
	const start = Date.now();
	g.performance = { now: () => Date.now() - start, timeOrigin: start };
}

// ---- events and abort ----

class Event {
	type: string;
	target: unknown = null;
	defaultPrevented = false;
	constructor(type: string) {
		this.type = type;
	}
	preventDefault(): void {
		this.defaultPrevented = true;
	}
}

type Listener = ((event: Event) => void) | { handleEvent(event: Event): void };

class EventTarget {
	#listeners = new Map<string, { listener: Listener; once: boolean }[]>();

	addEventListener(type: string, listener: Listener | null, options?: boolean | { once?: boolean }): void {
		if (!listener) return;
		const list = this.#listeners.get(type) ?? [];
		if (list.some((entry) => entry.listener === listener)) return;
		list.push({ listener, once: typeof options === "object" && !!options.once });
		this.#listeners.set(type, list);
	}

	removeEventListener(type: string, listener: Listener | null): void {
		const list = this.#listeners.get(type);
		if (!list) return;
		this.#listeners.set(
			type,
			list.filter((entry) => entry.listener !== listener),
		);
	}

	dispatchEvent(event: Event): boolean {
		event.target = this;
		for (const entry of [...(this.#listeners.get(event.type) ?? [])]) {
			if (entry.once) this.removeEventListener(event.type, entry.listener);
			if (typeof entry.listener === "function") entry.listener.call(this, event);
			else entry.listener.handleEvent(event);
		}
		const handler = (this as Record<string, any>)[`on${event.type}`];
		if (typeof handler === "function") handler.call(this, event);
		return !event.defaultPrevented;
	}
}

class DOMException extends Error {
	constructor(message = "", name = "Error") {
		super(message);
		this.name = name;
	}
}

class AbortSignal extends EventTarget {
	aborted = false;
	reason: unknown = undefined;
	onabort: ((event: Event) => void) | null = null;

	throwIfAborted(): void {
		if (this.aborted) throw this.reason;
	}

	static abort(reason?: unknown): AbortSignal {
		const signal = new AbortSignal();
		abort(signal, reason);
		return signal;
	}

	static timeout(ms: number): AbortSignal {
		const signal = new AbortSignal();
		g.setTimeout(() => abort(signal, new DOMException("The operation timed out.", "TimeoutError")), ms);
		return signal;
	}

	static any(signals: Iterable<AbortSignal>): AbortSignal {
		const combined = new AbortSignal();
		for (const signal of signals) {
			if (signal.aborted) {
				abort(combined, signal.reason);
				break;
			}
			signal.addEventListener("abort", () => abort(combined, signal.reason), { once: true });
		}
		return combined;
	}
}

function abort(signal: AbortSignal, reason?: unknown): void {
	if (signal.aborted) return;
	signal.aborted = true;
	signal.reason = reason ?? new DOMException("This operation was aborted", "AbortError");
	signal.dispatchEvent(new Event("abort"));
}

class AbortController {
	signal = new AbortSignal();
	abort(reason?: unknown): void {
		abort(this.signal, reason);
	}
}

Object.assign(g, { Event, EventTarget, DOMException, AbortSignal, AbortController });

// ---- text ----

class TextEncoder {
	readonly encoding = "utf-8";

	encode(text = ""): Uint8Array {
		// Three bytes cover any UTF-16 unit; a surrogate pair's four are
		// within the six its two units reserve.
		const bytes = new Uint8Array(text.length * 3);
		return bytes.slice(0, this.encodeInto(text, bytes).written);
	}

	encodeInto(text: string, bytes: Uint8Array): { read: number; written: number } {
		let at = 0;
		let read = 0;
		for (; read < text.length; read++) {
			let code = text.charCodeAt(read);
			if (code >= 0xd800 && code <= 0xdbff && read + 1 < text.length) {
				const low = text.charCodeAt(read + 1);
				if (low >= 0xdc00 && low <= 0xdfff) {
					code = 0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00);
					read++;
				}
			} else if (code >= 0xd800 && code <= 0xdfff) {
				code = 0xfffd;
			}
			const size = code < 0x80 ? 1 : code < 0x800 ? 2 : code < 0x10000 ? 3 : 4;
			if (at + size > bytes.length) {
				if (size === 4) read--;
				break;
			}
			if (size === 1) {
				bytes[at++] = code;
			} else if (size === 2) {
				bytes[at++] = 0xc0 | (code >> 6);
				bytes[at++] = 0x80 | (code & 0x3f);
			} else if (size === 3) {
				bytes[at++] = 0xe0 | (code >> 12);
				bytes[at++] = 0x80 | ((code >> 6) & 0x3f);
				bytes[at++] = 0x80 | (code & 0x3f);
			} else {
				bytes[at++] = 0xf0 | (code >> 18);
				bytes[at++] = 0x80 | ((code >> 12) & 0x3f);
				bytes[at++] = 0x80 | ((code >> 6) & 0x3f);
				bytes[at++] = 0x80 | (code & 0x3f);
			}
		}
		return { read, written: at };
	}
}

function asBytes(input: unknown): Uint8Array {
	if (input === undefined || input === null) return new Uint8Array(0);
	if (input instanceof Uint8Array) return input;
	if (input instanceof ArrayBuffer) return new Uint8Array(input);
	if (ArrayBuffer.isView(input)) return new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
	throw new TypeError("Expected bytes");
}

class TextDecoder {
	readonly encoding = "utf-8";
	readonly fatal: boolean;
	readonly ignoreBOM: boolean;
	// The start of a character whose rest hasn't arrived yet.
	#held = new Uint8Array(0);
	#started = false;

	constructor(label = "utf-8", options: { fatal?: boolean; ignoreBOM?: boolean } = {}) {
		const name = label.toLowerCase();
		if (name !== "utf-8" && name !== "utf8") throw new RangeError(`Unsupported encoding: ${label}`);
		this.fatal = !!options.fatal;
		this.ignoreBOM = !!options.ignoreBOM;
	}

	decode(input?: unknown, options: { stream?: boolean } = {}): string {
		let bytes = asBytes(input);
		if (this.#held.length > 0) {
			const joined = new Uint8Array(this.#held.length + bytes.length);
			joined.set(this.#held);
			joined.set(bytes, this.#held.length);
			bytes = joined;
			this.#held = new Uint8Array(0);
		}
		let end = bytes.length;
		if (options.stream) {
			// Hold back a trailing character that is still incomplete.
			let back = 1;
			while (back <= 3 && back <= end && (bytes[end - back] & 0xc0) === 0x80) back++;
			if (back <= end) {
				const lead = bytes[end - back];
				const need = lead >= 0xf0 ? 4 : lead >= 0xe0 ? 3 : lead >= 0xc0 ? 2 : 1;
				if (need > back) {
					this.#held = bytes.slice(end - back, end);
					end -= back;
				}
			}
		}
		let text = "";
		const units: number[] = [];
		const flush = () => {
			text += String.fromCharCode(...units);
			units.length = 0;
		};
		let at = 0;
		if (!this.#started && !this.ignoreBOM && end >= 3 && bytes[0] === 0xef && bytes[1] === 0xbb && bytes[2] === 0xbf) {
			at = 3;
		}
		if (end > 0) this.#started = true;
		while (at < end) {
			const lead = bytes[at++];
			let code: number;
			let more = 0;
			if (lead < 0x80) {
				code = lead;
			} else if (lead >= 0xc2 && lead < 0xe0) {
				code = lead & 0x1f;
				more = 1;
			} else if (lead >= 0xe0 && lead < 0xf0) {
				code = lead & 0x0f;
				more = 2;
			} else if (lead >= 0xf0 && lead < 0xf5) {
				code = lead & 0x07;
				more = 3;
			} else {
				code = -1;
			}
			for (; more > 0 && code >= 0; more--) {
				if (at >= end || (bytes[at] & 0xc0) !== 0x80) {
					code = -1;
					break;
				}
				code = (code << 6) | (bytes[at++] & 0x3f);
			}
			if (code < 0) {
				if (this.fatal) throw new TypeError("The encoded data was not valid UTF-8");
				code = 0xfffd;
			}
			if (code >= 0x10000) {
				code -= 0x10000;
				units.push(0xd800 + (code >> 10), 0xdc00 + (code & 0x3ff));
			} else {
				units.push(code);
			}
			if (units.length >= 4096) flush();
		}
		flush();
		if (!options.stream) this.#started = false;
		return text;
	}
}

Object.assign(g, { TextEncoder, TextDecoder });

// ---- base64 ----

const B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
const B64_VALUE = new Uint8Array(128);
for (let i = 0; i < B64.length; i++) B64_VALUE[B64.charCodeAt(i)] = i;

export function bytesToBase64(bytes: Uint8Array): string {
	let text = "";
	for (let i = 0; i < bytes.length; i += 3) {
		const a = bytes[i];
		const b = i + 1 < bytes.length ? bytes[i + 1] : 0;
		const c = i + 2 < bytes.length ? bytes[i + 2] : 0;
		text += B64[a >> 2] + B64[((a & 3) << 4) | (b >> 4)];
		text += i + 1 < bytes.length ? B64[((b & 15) << 2) | (c >> 6)] : "=";
		text += i + 2 < bytes.length ? B64[c & 63] : "=";
	}
	return text;
}

export function base64ToBytes(text: string): Uint8Array {
	let length = text.length;
	while (length > 0 && text[length - 1] === "=") length--;
	const bytes = new Uint8Array(Math.floor((length * 3) / 4));
	let at = 0;
	for (let i = 0; i < length; i += 4) {
		const a = B64_VALUE[text.charCodeAt(i)];
		const b = B64_VALUE[text.charCodeAt(i + 1)];
		const c = i + 2 < length ? B64_VALUE[text.charCodeAt(i + 2)] : 0;
		const d = i + 3 < length ? B64_VALUE[text.charCodeAt(i + 3)] : 0;
		bytes[at++] = (a << 2) | (b >> 4);
		if (i + 2 < length) bytes[at++] = ((b & 15) << 4) | (c >> 2);
		if (i + 3 < length) bytes[at++] = ((c & 3) << 6) | d;
	}
	return bytes;
}

g.btoa ??= (text: string) => bytesToBase64(Uint8Array.from(text, (char) => char.charCodeAt(0) & 0xff));
g.atob ??= (text: string) => String.fromCharCode(...base64ToBytes(text));

// ---- crypto ----

function getRandomValues<T extends ArrayBufferView>(view: T): T {
	const target = new Uint8Array(view.buffer, view.byteOffset, view.byteLength);
	for (let at = 0; at < target.length; at += 65536) {
		const size = Math.min(65536, target.length - at);
		target.set(new Uint8Array(__chime_random(size)), at);
	}
	return view;
}

g.crypto = {
	getRandomValues,
	randomUUID(): string {
		const bytes = getRandomValues(new Uint8Array(16));
		bytes[6] = (bytes[6] & 0x0f) | 0x40;
		bytes[8] = (bytes[8] & 0x3f) | 0x80;
		const hex = Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
		return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
	},
};

// ---- structuredClone ----

function clone(value: any, seen: Map<any, any>): any {
	if (typeof value !== "object" || value === null) {
		if (typeof value === "function" || typeof value === "symbol") {
			throw new DOMException("The value could not be cloned.", "DataCloneError");
		}
		return value;
	}
	const known = seen.get(value);
	if (known !== undefined) return known;
	if (value instanceof Date) return new Date(value.getTime());
	if (value instanceof RegExp) return new RegExp(value.source, value.flags);
	if (value instanceof ArrayBuffer) return value.slice(0);
	if (ArrayBuffer.isView(value)) {
		const Type = value.constructor as any;
		if (value instanceof DataView) return new DataView(value.buffer.slice(0), value.byteOffset, value.byteLength);
		return new Type(value);
	}
	if (value instanceof Map) {
		const copy = new Map();
		seen.set(value, copy);
		for (const [key, item] of value) copy.set(clone(key, seen), clone(item, seen));
		return copy;
	}
	if (value instanceof Set) {
		const copy = new Set();
		seen.set(value, copy);
		for (const item of value) copy.add(clone(item, seen));
		return copy;
	}
	if (value instanceof Error) {
		const copy = new (value.constructor as ErrorConstructor)(value.message);
		seen.set(value, copy);
		copy.name = value.name;
		if (value.stack !== undefined) copy.stack = value.stack;
		if ("cause" in value) (copy as any).cause = clone(value.cause, seen);
		return copy;
	}
	if (Array.isArray(value)) {
		const copy: any[] = new Array(value.length);
		seen.set(value, copy);
		for (let i = 0; i < value.length; i++) if (i in value) copy[i] = clone(value[i], seen);
		return copy;
	}
	const copy: Record<string, any> = {};
	seen.set(value, copy);
	for (const key of Object.keys(value)) copy[key] = clone(value[key], seen);
	return copy;
}

g.structuredClone ??= (value: unknown) => clone(value, new Map());

// ---- URL ----

const SPECIAL_PORTS: Record<string, string> = { "http:": "80", "https:": "443", "ws:": "80", "wss:": "443" };
const URL_PATTERN = /^([a-zA-Z][a-zA-Z0-9+.-]*:)(?:\/\/(?:([^@/?#]*)@)?(\[[^\]]*\]|[^:/?#]*)(?::(\d*))?)?([^?#]*)(\?[^#]*)?(#.*)?$/;

function encodeQuery(text: string): string {
	return encodeURIComponent(text).replace(/%20/g, "+").replace(/[!'()~]/g, (char) => `%${char.charCodeAt(0).toString(16).toUpperCase()}`);
}
function decodeQuery(text: string): string {
	try {
		return decodeURIComponent(text.replace(/\+/g, " "));
	} catch {
		return text;
	}
}

class URLSearchParams {
	#pairs: [string, string][] = [];
	#changed: (() => void) | undefined;

	constructor(init?: string | Record<string, string> | Iterable<[string, string]> | URLSearchParams, changed?: () => void) {
		this.#changed = changed;
		if (typeof init === "string") {
			const text = init.startsWith("?") ? init.slice(1) : init;
			for (const part of text.split("&")) {
				if (part.length === 0) continue;
				const split = part.indexOf("=");
				this.#pairs.push(split < 0 ? [decodeQuery(part), ""] : [decodeQuery(part.slice(0, split)), decodeQuery(part.slice(split + 1))]);
			}
		} else if (init && typeof (init as any)[Symbol.iterator] === "function") {
			for (const [key, value] of init as Iterable<[string, string]>) this.#pairs.push([String(key), String(value)]);
		} else if (init) {
			for (const key of Object.keys(init)) this.#pairs.push([key, String((init as Record<string, string>)[key])]);
		}
	}

	append(key: string, value: string): void {
		this.#pairs.push([String(key), String(value)]);
		this.#changed?.();
	}
	delete(key: string): void {
		this.#pairs = this.#pairs.filter(([name]) => name !== key);
		this.#changed?.();
	}
	get(key: string): string | null {
		return this.#pairs.find(([name]) => name === key)?.[1] ?? null;
	}
	getAll(key: string): string[] {
		return this.#pairs.filter(([name]) => name === key).map(([, value]) => value);
	}
	has(key: string): boolean {
		return this.#pairs.some(([name]) => name === key);
	}
	set(key: string, value: string): void {
		const at = this.#pairs.findIndex(([name]) => name === key);
		if (at < 0) {
			this.#pairs.push([String(key), String(value)]);
		} else {
			this.#pairs[at] = [String(key), String(value)];
			this.#pairs = this.#pairs.filter(([name], index) => name !== key || index === at);
		}
		this.#changed?.();
	}
	sort(): void {
		this.#pairs.sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
		this.#changed?.();
	}
	forEach(run: (value: string, key: string, parent: URLSearchParams) => void): void {
		for (const [key, value] of this.#pairs) run(value, key, this);
	}
	keys(): IterableIterator<string> {
		return this.#pairs.map(([key]) => key)[Symbol.iterator]();
	}
	values(): IterableIterator<string> {
		return this.#pairs.map(([, value]) => value)[Symbol.iterator]();
	}
	entries(): IterableIterator<[string, string]> {
		return this.#pairs.map(([key, value]) => [key, value] as [string, string])[Symbol.iterator]();
	}
	[Symbol.iterator](): IterableIterator<[string, string]> {
		return this.entries();
	}
	get size(): number {
		return this.#pairs.length;
	}
	toString(): string {
		return this.#pairs.map(([key, value]) => `${encodeQuery(key)}=${encodeQuery(value)}`).join("&");
	}
}

function normalizePath(path: string): string {
	const out: string[] = [];
	const parts = path.split("/");
	for (let i = 0; i < parts.length; i++) {
		const part = parts[i];
		if (part === "..") {
			if (out.length > 1) out.pop();
			if (i === parts.length - 1) out.push("");
		} else if (part === ".") {
			if (i === parts.length - 1) out.push("");
		} else {
			out.push(part);
		}
	}
	return out.join("/");
}

class URL {
	protocol = "";
	username = "";
	password = "";
	hostname = "";
	port = "";
	pathname = "";
	hash = "";
	#search = "";
	#params: URLSearchParams | undefined;

	constructor(input: string | URL, base?: string | URL) {
		const text = String(input).trim();
		let match = URL_PATTERN.exec(text);
		if (!match) {
			if (base === undefined) throw new TypeError(`Invalid URL: ${text}`);
			const from = new URL(base);
			let rest = text;
			let hash = "";
			let search: string | undefined;
			const hashAt = rest.indexOf("#");
			if (hashAt >= 0) {
				hash = rest.slice(hashAt);
				rest = rest.slice(0, hashAt);
			}
			const searchAt = rest.indexOf("?");
			if (searchAt >= 0) {
				search = rest.slice(searchAt);
				rest = rest.slice(0, searchAt);
			}
			if (rest.startsWith("//")) {
				match = URL_PATTERN.exec(`${from.protocol}${rest}${search ?? ""}${hash}`);
				if (!match) throw new TypeError(`Invalid URL: ${text}`);
			} else {
				let path: string;
				if (rest.startsWith("/")) path = rest;
				else if (rest.length === 0) path = from.pathname;
				else path = from.pathname.slice(0, from.pathname.lastIndexOf("/") + 1) + rest;
				this.protocol = from.protocol;
				this.username = from.username;
				this.password = from.password;
				this.hostname = from.hostname;
				this.port = from.port;
				this.pathname = normalizePath(path);
				this.#search = search ?? (rest.length === 0 ? from.search : "");
				this.hash = hash;
				return;
			}
		}
		const [, protocol, auth, host, port, path, search, hash] = match;
		this.protocol = protocol.toLowerCase();
		if (auth) {
			const split = auth.indexOf(":");
			this.username = split < 0 ? auth : auth.slice(0, split);
			this.password = split < 0 ? "" : auth.slice(split + 1);
		}
		this.hostname = (host ?? "").toLowerCase();
		this.port = port && port !== SPECIAL_PORTS[this.protocol] ? port : "";
		const special = this.protocol in SPECIAL_PORTS;
		this.pathname = special ? normalizePath(path || "/") : path;
		this.#search = search && search !== "?" ? search : "";
		this.hash = hash && hash !== "#" ? hash : "";
	}

	get search(): string {
		return this.#search;
	}
	set search(value: string) {
		this.#search = value.length === 0 || value === "?" ? "" : value.startsWith("?") ? value : `?${value}`;
		this.#params = undefined;
	}
	get searchParams(): URLSearchParams {
		this.#params ??= new URLSearchParams(this.#search, () => {
			const text = this.#params!.toString();
			this.#search = text.length > 0 ? `?${text}` : "";
		});
		return this.#params;
	}
	get host(): string {
		return this.port ? `${this.hostname}:${this.port}` : this.hostname;
	}
	get origin(): string {
		return this.protocol in SPECIAL_PORTS ? `${this.protocol}//${this.host}` : "null";
	}
	get href(): string {
		const auth = this.username ? `${this.username}${this.password ? `:${this.password}` : ""}@` : "";
		const authority = this.hostname || this.protocol in SPECIAL_PORTS || this.protocol === "file:" ? `//${auth}${this.host}` : "";
		return `${this.protocol}${authority}${this.pathname}${this.#search}${this.hash}`;
	}
	toString(): string {
		return this.href;
	}
	toJSON(): string {
		return this.href;
	}
	static canParse(input: string, base?: string): boolean {
		try {
			new URL(input, base);
			return true;
		} catch {
			return false;
		}
	}
}

Object.assign(g, { URL, URLSearchParams });

// ---- what scripts probe to learn where they are ----

g.navigator ??= { userAgent: "Chime" };
g.process ??= { env: {}, versions: {}, platform: "ios", arch: "arm64", argv: [], cwd: () => "/" };
