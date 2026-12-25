// Sends one request every 10 ms and reports how long each answer took.
import { get } from "node:http";

const port = Number(process.argv[2]);
let timer;
let samples = [];
let open = 0;

function sample() {
  const start = performance.now();
  const record = samples;
  open++;
  get({ port, host: "127.0.0.1", agent: false }, (response) => {
    response.resume();
    response.on("end", () => {
      record.push(performance.now() - start);
      open--;
    });
  }).on("error", () => open--);
}

process.on("message", async (message) => {
  if (message === "start") {
    samples = [];
    timer = setInterval(sample, 10);
    return;
  }
  clearInterval(timer);
  while (open > 0) await new Promise((resolve) => setTimeout(resolve, 5));
  process.send(samples);
});
process.send("ready");
