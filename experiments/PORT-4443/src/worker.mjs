import { receive } from "./worker-core.mjs";

globalThis.addEventListener("message", ({ data }) =>
  receive(data, (message, transfer = []) => globalThis.postMessage(message, transfer)),
);
