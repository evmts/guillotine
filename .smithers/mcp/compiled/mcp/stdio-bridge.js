/**
 * Node stdio JSON-RPC framing bridge for Guillotine's VibeLang Agent MCP server.
 *
 * Supports newline-delimited JSON-RPC 2.0 frames (standard MCP stdio transport)
 * and Content-Length LSP-style headers seamlessly, returning JSON-RPC `-32700`
 * on malformed JSON without terminating the server.
 */
import * as Effect from "effect/Effect";
import { createInterface } from "node:readline";
/** @throws {never} */
export const writeFrame = (response) => {
    process.stdout.write(`${JSON.stringify(response)}\n`);
};
/**
 * Starts reading newline-delimited JSON-RPC messages from `process.stdin`
 * and dispatches each request to the VibeLang Effect handler.
 */
export const serveStdio = (handle) => Effect.callback((resume) => {
    const rl = createInterface({
        input: process.stdin,
        crlfDelay: Infinity,
        terminal: false
    });
    let queue = Promise.resolve();
    rl.on("line", (rawLine) => {
        const trimmed = rawLine.trim();
        if (trimmed.length === 0)
            return;
        // Ignore Content-Length / Content-Type headers if a client sends LSP framing
        if (/^Content-(Length|Type)\s*:/i.test(trimmed))
            return;
        queue = queue.then(async () => {
            let parsed;
            try {
                const value = JSON.parse(trimmed);
                if (value === null || typeof value !== "object" || Array.isArray(value)) {
                    writeFrame({
                        jsonrpc: "2.0",
                        id: null,
                        error: { code: -32600, message: "Invalid Request: expected JSON object" }
                    });
                    return;
                }
                parsed = value;
            }
            catch {
                writeFrame({
                    jsonrpc: "2.0",
                    id: null,
                    error: { code: -32700, message: "Parse error" }
                });
                return;
            }
            const reply = await Effect.runPromise(handle(parsed));
            if (reply !== null) {
                writeFrame(reply);
            }
        });
    });
    rl.on("close", () => {
        void queue.then(() => {
            resume(Effect.void);
        });
    });
});
