// The page scripts have no DOM here; at least they must parse.
import { test } from "./harness.js";

test("every module parses", () => {
  for (const path of ["background.js", "popup.js", "options.js", "platform.js", "lib/recent.js"]) {
    checkModuleSyntax(readFile(`../${path}`));
  }
});
