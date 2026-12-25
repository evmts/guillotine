// A static file server with a strict policy and no cross-origin isolation headers,
// which is what an ordinary dapp host looks like.
//
//   node demo/server.mjs [port]
import { createReadStream, existsSync, statSync } from "node:fs";
import { createServer } from "node:http";
import { extname, resolve, sep } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { makeBlob } from "../test/helpers.mjs";

const root = fileURLToPath(new URL("..", import.meta.url));
const TYPES = {
  ".html": "text/html; charset=utf-8",
  ".mjs": "text/javascript",
  ".js": "text/javascript",
  ".wasm": "application/wasm",
  ".bin": "application/octet-stream",
};
const POLICY = "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'";

export function serve(port = 0) {
  const requests = [];
  const server = createServer((request, response) => {
    const { pathname } = new URL(request.url, "http://localhost");
    requests.push(pathname);
    response.setHeader("content-security-policy", POLICY);
    const blob = /^\/blob\/(\d+)$/.exec(pathname);
    if (blob) return response.end(makeBlob(`bench-${blob[1]}`));
    const file = resolve(root, `.${decodeURIComponent(pathname)}`);
    if (!file.startsWith(root.endsWith(sep) ? root : root + sep) || !existsSync(file) || !statSync(file).isFile()) {
      response.statusCode = 404;
      return response.end("not found");
    }
    response.setHeader("content-type", TYPES[extname(file)] ?? "application/octet-stream");
    createReadStream(file).pipe(response);
  });
  return new Promise((ready) => {
    server.listen(port, "127.0.0.1", () => ready({ server, requests, origin: `http://127.0.0.1:${server.address().port}` }));
  });
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  const { origin } = await serve(Number(process.argv[2] ?? 4443));
  console.log(`${origin}/demo/index.html`);
}
