// Checks what the build can't: that the quickstart here is the one in the
// README, which .github/workflows/first-run.yml runs every day.
import { readFileSync } from "node:fs";

const read = (path) => readFileSync(new URL(path, import.meta.url), "utf8");
const commands = (text) => [...text.matchAll(/```bash\n([\s\S]*?)```/g)].map((m) => m[1]);

const readme = read("../../README.md").match(/<!-- quickstart:start -->([\s\S]*?)<!-- quickstart:end -->/);
if (!readme) {
  console.log("README.md has no quickstart markers yet: nothing to compare.");
} else if (commands(readme[1]).join() !== commands(read("../src/content/docs/quickstart.md")).join()) {
  console.error("The commands in site/src/content/docs/quickstart.md and README.md's quickstart differ. Make them the same.");
  process.exit(1);
} else {
  console.log("The quickstart matches README.md.");
}
