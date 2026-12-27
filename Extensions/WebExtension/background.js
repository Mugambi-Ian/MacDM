import { createBackground } from "./lib/background-core.js";
import { createPlatform } from "./platform.js";

createBackground({
  platform: createPlatform(),
  fetch: (...args) => globalThis.fetch(...args),
  now: () => Date.now(),
  setTimeout: (run, ms) => globalThis.setTimeout(run, ms),
  clearTimeout: (timer) => globalThis.clearTimeout(timer),
  randomUUID: () => globalThis.crypto.randomUUID(),
}).start();
