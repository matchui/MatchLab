// The door to the host. The native side gives a script two things:
// __chime_send(text) queues a message for the host, and the host calls
// __chime_recv(text) with its own. Everything else here is built on
// those: events one way, commands and replies the other.

declare const __chime_send: (text: string) => void;

type Json = Record<string, unknown>;
type Handler = (message: Json) => void;

const handlers = new Map<string, Handler>();

export function send(message: Json): void {
	__chime_send(JSON.stringify(message));
}

/** Handle every message of one type from the host. */
export function on(type: string, handler: Handler): void {
	handlers.set(type, handler);
}

(globalThis as Json).__chime_recv = (text: string) => {
	const message = JSON.parse(text) as Json;
	handlers.get(message.t as string)?.(message);
};

(globalThis as Json).__chime_unhandled = (message: string, stack: string) => {
	send({ t: "log", level: "error", text: `Unhandled rejection: ${message}\n${stack}` });
};

// Calls into the host that answer later (files, and whatever comes next).
let nextCall = 1;
const calls = new Map<number, { resolve: (value: unknown) => void; reject: (error: Error) => void }>();

export function call<T>(method: string, args: Json = {}): Promise<T> {
	return new Promise<T>((resolve, reject) => {
		const id = nextCall++;
		calls.set(id, { resolve: resolve as (value: unknown) => void, reject });
		send({ t: "call", id, method, args });
	});
}

on("reply", (message) => {
	const pending = calls.get(message.id as number);
	if (!pending) return;
	calls.delete(message.id as number);
	if (message.ok) pending.resolve(message.value);
	else pending.reject(new Error(String(message.error)));
});

// Commands from the host: it names a method and waits for the result.
type Command = (args: Json) => unknown;
const commands = new Map<string, Command>();

export function command(method: string, run: Command): void {
	commands.set(method, run);
}

on("cmd", (message) => {
	const id = message.id;
	const run = commands.get(message.method as string);
	if (!run) {
		send({ t: "result", id, ok: false, error: `No such command: ${message.method}` });
		return;
	}
	Promise.resolve()
		.then(() => run((message.args ?? {}) as Json))
		.then(
			(value) => send({ t: "result", id, ok: true, value: value ?? null }),
			(error) => send({ t: "result", id, ok: false, error: describe(error) }),
		);
});

export function describe(error: unknown): string {
	if (error instanceof Error) return error.stack ? `${error.message}\n${error.stack}` : error.message;
	return String(error);
}
