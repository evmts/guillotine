using Workerd = import "/workerd/workerd.capnp";

const config :Workerd.Config = (
  services = [(name = "main", worker = .edge)],
  sockets = [(name = "http", address = "127.0.0.1:44430", http = (), service = "main")],
);

const edge :Workerd.Worker = (
  modules = [
    (name = "worker.mjs", esModule = embed "worker.mjs"),
    (name = "engine.mjs", esModule = embed "../../src/engine.mjs"),
    (name = "constants.mjs", esModule = embed "../../src/constants.mjs"),
    (name = "ckzg.wasm", wasm = embed "../../dist/ckzg.wasm"),
    (name = "setup.img.gz", data = embed "../../dist/setup.p0.img.gz"),
  ],
  compatibilityDate = "2026-01-01",
);
