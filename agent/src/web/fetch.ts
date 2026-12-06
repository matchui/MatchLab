// fetch and the classes around it, over the host's HTTP client. A
// request is one message out; the response comes back as a head, then
// its body in chunks, so a model's reply streams as it is written.

import { ReadableStream, TransformStream, WritableStream } from "web-streams-polyfill";
import { on, send } from "../host.ts";
import { base64ToBytes, bytesToBase64 } from "./base.ts";

const g = globalThis as Record<string, any>;
Object.assign(g, { ReadableStream, WritableStream, TransformStream });

type HeadersInit = Headers | Record<string, string> | Iterable<[string, string]> | undefined | null;

class Headers {
	#map = new Map<string, { name: string; values: string[] }>();

	constructor(init?: HeadersInit) {
		if (!init) return;
		if (init instanceof Headers) {
			init.forEach((value, name) => this.append(name, value));
		} else if (typeof (init as any)[Symbol.iterator] === "function") {
			for (const [name, value] of init as Iterable<[string, string]>) this.append(name, value);
		} else {
			for (const name of Object.keys(init)) {
				const value = (init as Record<string, unknown>)[name];
				if (value !== undefined && value !== null) this.append(name, String(value));
			}
		}
	}

	append(name: string, value: string): void {
		const key = name.toLowerCase();
		const entry = this.#map.get(key);
		if (entry) entry.values.push(String(value));
		else this.#map.set(key, { name: key, values: [String(value)] });
	}
	set(name: string, value: string): void {
		this.#map.set(name.toLowerCase(), { name: name.toLowerCase(), values: [String(value)] });
	}
	get(name: string): string | null {
		const entry = this.#map.get(name.toLowerCase());
		return entry ? entry.values.join(", ") : null;
	}
	has(name: string): boolean {
		return this.#map.has(name.toLowerCase());
	}
	delete(name: string): void {
		this.#map.delete(name.toLowerCase());
	}
	getSetCookie(): string[] {
		return this.#map.get("set-cookie")?.values ?? [];
	}
	forEach(run: (value: string, name: string, parent: Headers) => void): void {
		for (const [name, value] of this.entries()) run(value, name, this);
	}
	entries(): IterableIterator<[string, string]> {
		return [...this.#map.values()]
			.sort((a, b) => (a.name < b.name ? -1 : 1))
			.map((entry) => [entry.name, entry.values.join(", ")] as [string, string])
			[Symbol.iterator]();
	}
	keys(): IterableIterator<string> {
		return [...this.entries()].map(([name]) => name)[Symbol.iterator]();
	}
	values(): IterableIterator<string> {
		return [...this.entries()].map(([, value]) => value)[Symbol.iterator]();
	}
	[Symbol.iterator](): IterableIterator<[string, string]> {
		return this.entries();
	}
}

function bodyBytes(body: unknown): Uint8Array | undefined {
	if (body === undefined || body === null) return undefined;
	if (typeof body === "string") return new TextEncoder().encode(body);
	if (body instanceof Uint8Array) return body;
	if (body instanceof ArrayBuffer) return new Uint8Array(body);
	if (ArrayBuffer.isView(body)) return new Uint8Array(body.buffer, body.byteOffset, body.byteLength);
	if (body instanceof Blob) return body.bytesNow();
	if (body instanceof URLSearchParams) return new TextEncoder().encode(body.toString());
	throw new TypeError("This kind of request body is not supported here");
}

class Blob {
	readonly type: string;
	#bytes: Uint8Array;

	constructor(parts: unknown[] = [], options: { type?: string } = {}) {
		const chunks = parts.map((part) => bodyBytes(part) ?? new Uint8Array(0));
		const bytes = new Uint8Array(chunks.reduce((sum, chunk) => sum + chunk.length, 0));
		let at = 0;
		for (const chunk of chunks) {
			bytes.set(chunk, at);
			at += chunk.length;
		}
		this.#bytes = bytes;
		this.type = options.type ?? "";
	}
	get size(): number {
		return this.#bytes.length;
	}
	bytesNow(): Uint8Array {
		return this.#bytes;
	}
	async arrayBuffer(): Promise<ArrayBuffer> {
		return this.#bytes.slice().buffer;
	}
	async text(): Promise<string> {
		return new TextDecoder().decode(this.#bytes);
	}
	slice(start = 0, end = this.#bytes.length, type = ""): Blob {
		return new Blob([this.#bytes.slice(start, end)], { type });
	}
	stream(): ReadableStream<Uint8Array> {
		const bytes = this.#bytes;
		return new ReadableStream({
			start(controller) {
				controller.enqueue(bytes);
				controller.close();
			},
		});
	}
}

class File extends Blob {
	readonly name: string;
	readonly lastModified: number;
	constructor(parts: unknown[], name: string, options: { type?: string; lastModified?: number } = {}) {
		super(parts, options);
		this.name = name;
		this.lastModified = options.lastModified ?? Date.now();
	}
}

// Present so feature checks pass; nothing here sends a form.
class FormData {
	#entries: [string, unknown][] = [];
	append(name: string, value: unknown): void {
		this.#entries.push([name, value]);
	}
	entries(): IterableIterator<[string, unknown]> {
		return this.#entries[Symbol.iterator]();
	}
	[Symbol.iterator](): IterableIterator<[string, unknown]> {
		return this.entries();
	}
}

async function drain(stream: ReadableStream<Uint8Array> | null): Promise<Uint8Array> {
	if (!stream) return new Uint8Array(0);
	const reader = stream.getReader();
	const chunks: Uint8Array[] = [];
	let total = 0;
	for (;;) {
		const { done, value } = await reader.read();
		if (done) break;
		chunks.push(value);
		total += value.length;
	}
	const bytes = new Uint8Array(total);
	let at = 0;
	for (const chunk of chunks) {
		bytes.set(chunk, at);
		at += chunk.length;
	}
	return bytes;
}

class Response {
	readonly status: number;
	readonly statusText: string;
	readonly headers: Headers;
	readonly url: string;
	readonly redirected = false;
	readonly type = "basic";
	body: ReadableStream<Uint8Array> | null;
	bodyUsed = false;

	constructor(body?: unknown, init: { status?: number; statusText?: string; headers?: HeadersInit; url?: string } = {}) {
		this.status = init.status ?? 200;
		this.statusText = init.statusText ?? "";
		this.headers = new Headers(init.headers);
		this.url = init.url ?? "";
		if (body instanceof ReadableStream) {
			this.body = body as ReadableStream<Uint8Array>;
		} else {
			const bytes = bodyBytes(body);
			this.body =
				bytes === undefined
					? null
					: new ReadableStream({
							start(controller) {
								controller.enqueue(bytes);
								controller.close();
							},
						});
		}
	}

	get ok(): boolean {
		return this.status >= 200 && this.status < 300;
	}

	async #take(): Promise<Uint8Array> {
		if (this.bodyUsed) throw new TypeError("Body has already been read");
		this.bodyUsed = true;
		return drain(this.body);
	}
	async arrayBuffer(): Promise<ArrayBuffer> {
		return (await this.#take()).slice().buffer;
	}
	async bytes(): Promise<Uint8Array> {
		return this.#take();
	}
	async text(): Promise<string> {
		return new TextDecoder().decode(await this.#take());
	}
	async json(): Promise<unknown> {
		return JSON.parse(await this.text());
	}
	async blob(): Promise<Blob> {
		return new Blob([await this.#take()], { type: this.headers.get("content-type") ?? "" });
	}
	clone(): Response {
		if (this.bodyUsed) throw new TypeError("Body has already been read");
		let copy: ReadableStream<Uint8Array> | null = null;
		if (this.body) [this.body, copy] = this.body.tee();
		return new Response(copy, { status: this.status, statusText: this.statusText, headers: this.headers, url: this.url });
	}
}

class Request {
	readonly url: string;
	readonly method: string;
	readonly headers: Headers;
	readonly signal: AbortSignal | undefined;
	readonly body: unknown;
	constructor(input: string | URL | Request, init: Record<string, any> = {}) {
		const from = input instanceof Request ? input : undefined;
		this.url = from ? from.url : String(input);
		this.method = (init.method ?? from?.method ?? "GET").toUpperCase();
		this.headers = new Headers(init.headers ?? from?.headers);
		this.signal = init.signal ?? from?.signal;
		this.body = init.body ?? from?.body;
	}
}

type Pending = {
	head(message: Record<string, any>): void;
	chunk(bytes: Uint8Array): void;
	end(): void;
	fail(error: Error): void;
};

let nextRequest = 1;
const pending = new Map<number, Pending>();

function fetch(input: string | URL | Request, init: Record<string, any> = {}): Promise<Response> {
	return new Promise((resolve, reject) => {
		const request = new Request(input, init);
		const signal = request.signal;
		if (signal?.aborted) {
			reject(signal.reason);
			return;
		}
		const id = nextRequest++;
		let answered = false;
		let controller!: ReadableStreamDefaultController<Uint8Array>;
		const stop = () => {
			if (pending.delete(id)) send({ t: "fetch.abort", id });
		};
		const body = new ReadableStream<Uint8Array>({
			start(given) {
				controller = given;
			},
			cancel: stop,
		});
		const fail = (error: unknown) => {
			pending.delete(id);
			if (!answered) {
				answered = true;
				reject(error);
			} else {
				try {
					controller.error(error);
				} catch {
					// The body was already closed or cancelled.
				}
			}
		};
		pending.set(id, {
			head(message) {
				answered = true;
				resolve(
					new Response(body, {
						status: message.status,
						statusText: message.statusText,
						headers: message.headers,
						url: request.url,
					}),
				);
			},
			chunk: (bytes) => controller.enqueue(bytes),
			end() {
				pending.delete(id);
				controller.close();
			},
			fail,
		});
		signal?.addEventListener(
			"abort",
			() => {
				if (!pending.has(id)) return;
				send({ t: "fetch.abort", id });
				fail(signal.reason);
			},
			{ once: true },
		);
		const bytes = bodyBytes(request.body);
		send({
			t: "fetch",
			id,
			url: request.url,
			method: request.method,
			headers: [...request.headers.entries()],
			body: bytes === undefined ? null : bytesToBase64(bytes),
		});
	});
}

on("fetch.head", (message) => pending.get(message.id as number)?.head(message));
on("fetch.chunk", (message) => pending.get(message.id as number)?.chunk(base64ToBytes(message.b64 as string)));
on("fetch.end", (message) => pending.get(message.id as number)?.end());
on("fetch.error", (message) => pending.get(message.id as number)?.fail(new TypeError(String(message.message))));

Object.assign(g, { Headers, Blob, File, FormData, Request, Response, fetch });
