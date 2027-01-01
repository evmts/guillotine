import { parentPort } from "node:worker_threads";
import { receive } from "./worker-core.mjs";

parentPort.on("message", (data) => receive(data, (message, transfer = []) => parentPort.postMessage(message, transfer)));
