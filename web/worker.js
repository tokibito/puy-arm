// Runs the emulator (built with `puy build --target web`) once for app.js.

import { start } from "./emulator/puy.js";

const at = (path) => new URL(path, import.meta.url).href;

self.onmessage = async ({ data }) => {
  try {
    const { exitCode } = await start({
      wasm: at("emulator/puy-arm.wasm"),
      payload: at("emulator/puy-arm.puyc"),
      args: [at("puy.zst"), data.source],
      onStdout: (output) => postMessage({ output }),
      onStderr: (error) => postMessage({ error }),
    });
    postMessage({ exitCode });
  } catch (e) {
    postMessage({ failure: e.message });
  }
};
