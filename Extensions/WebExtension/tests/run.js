import "./url-shim.js";
import { results, runAll } from "./harness.js";
import "./pure.test.js";
import "./background.test.js";
import "./content.test.js";
import "./toast.test.js";
import "./package.test.js";
import "./syntax.test.js";

await runAll();
print(`${results.passed} passed, ${results.failed} failed`);
