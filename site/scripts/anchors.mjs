// After a build: every section public/operations.json links to is on its page.
import { readFileSync } from "node:fs";

const dist = new URL("../dist/", import.meta.url);
const { operations } = JSON.parse(readFileSync(new URL("operations.json", dist), "utf8"));
const broken = operations.filter(({ page }) => {
  const [path, id] = page.split("#");
  return !readFileSync(new URL(`.${path}index.html`, dist), "utf8").includes(`id="${id}"`);
});
if (broken.length) {
  console.error(`operations.json links to sections that aren't there:\n${broken.map((o) => `- ${o.operation}: ${o.page}`).join("\n")}`);
  process.exit(1);
}
console.log(`operations.json: all ${operations.length} links have their section.`);
