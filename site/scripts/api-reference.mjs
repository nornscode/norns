// Writes the API reference (one page per tag) from ../openapi.yaml and
// src/data/sdk-methods.json, and public/operations.json for checkers.
import { mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import GithubSlugger from "github-slugger";
import { deref, operations } from "./openapi.mjs";

const OUT = new URL("../src/content/docs/api/", import.meta.url);
const sdks = JSON.parse(readFileSync(new URL("../src/data/sdk-methods.json", import.meta.url), "utf8"));
const LANGUAGES = { python: "Python", typescript: "TypeScript", elixir: "Elixir" };
const CALL = {
  // The worker registers its subagents: `norns.run(agent)`
  python: (m) => (m === "run" ? "norns.run()" : `client.${m}()`),
  typescript: (m) => `client.${m}()`,
  elixir: (m) => `NornsSdk.Client.${m}`,
};

// The pages, in sidebar order. A tag in the spec that isn't here fails the build.
const PAGES = {
  Agents: "Agents, their definitions, grants, pause and spend.",
  Subagents: "Create and change subagents, and send them messages.",
  Runs: "Read, answer, retry, fork and cancel runs.",
  "Run groups": "List, cap and cancel a set of runs together.",
  Conversations: "Conversations and sessions.",
  Goals: "Goals, their milestones and their log.",
  Triggers: "Schedules, one-time triggers and event triggers.",
  Events: "Publish and list events.",
  Webhooks: "Inbound webhooks that start runs.",
  Tools: "The tool catalog and tool health.",
  Connections: "Messaging connections and their routes.",
  Credentials: "Secrets, OAuth apps and personal sign-ins.",
  Workers: "Connected workers, serverless workers and API keys.",
  Gards: "Worker contexts that runs can be bound to.",
};

const slug = (s) => s.toLowerCase().replace(/[^a-z0-9]+/g, "-");
// Heading ids come from this library, which numbers repeats on a page.
const sluggers = Object.fromEntries(Object.keys(PAGES).map((tag) => [tag, new GithubSlugger()]));
const oneLine = (s) => (s ?? "").trim().replace(/\s+/g, " ");
const cell = (s) => oneLine(s).replace(/\|/g, "\\|").replace(/</g, "&lt;");

function typeName(schema) {
  if (!schema) return "any";
  if (schema.$ref) return schema.$ref.split("/").at(-1);
  if (schema.enum) return schema.enum.filter((v) => v !== null).map((v) => `\`${v}\``).join(", ");
  if (schema.oneOf) return schema.oneOf.map(typeName).join(" or ");
  const types = [schema.type ?? "any"].flat();
  const shown = types.filter((t) => t !== "null").map((t) => (t === "array" ? `array of ${typeName(schema.items)}` : t));
  return shown.join(" or ") + (types.includes("null") ? " or null" : "");
}

function description(schema, extra = "") {
  const parts = [oneLine(schema.description ?? (schema.$ref ? deref(schema).description : ""))];
  if (schema.default !== undefined) parts.push(`Default \`${schema.default}\`.`);
  if (schema.maximum !== undefined) parts.push(`At most ${schema.maximum}.`);
  return [extra, ...parts].filter(Boolean).join(" ");
}

function table(title, rows) {
  if (!rows.length) return "";
  return [`**${title}**`, "", "| Name | Type | |", "| --- | --- | --- |", ...rows, "", ""].join("\n");
}

const row = (name, schema, required, text) =>
  `| \`${name}\` | ${cell(typeName(schema))} | ${cell([required ? "Required." : "", text ?? description(schema)].filter(Boolean).join(" "))} |`;

function fields(schema) {
  const s = deref(schema);
  return Object.entries(s?.properties ?? {}).map(([name, prop]) => row(name, prop, s.required?.includes(name)));
}

function responses(op) {
  return Object.entries(op.responses).map(([code, r]) => {
    const res = deref(r);
    const data = res.content?.["application/json"]?.schema?.properties?.data;
    const name = data?.$ref ? typeName(data) : data?.items?.$ref ? `list of ${typeName(data.items)}` : "";
    return `| \`${code}\` | ${cell(res.description)}${name ? ` (${name})` : ""} |`;
  });
}

/** The schemas a page's responses return, by name. */
function returned(ops) {
  const names = new Map();
  for (const op of ops) {
    for (const r of Object.values(op.responses)) {
      const data = deref(r).content?.["application/json"]?.schema?.properties?.data;
      const ref = data?.$ref ?? data?.items?.$ref;
      if (ref) names.set(ref.split("/").at(-1), { $ref: ref });
    }
  }
  return names;
}

function render(op) {
  const covered = sdks.operations[op.key] ?? {};
  const body = op.requestBody?.content?.["application/json"]?.schema;
  // An ID in the path speaks for itself.
  const inPath = op.parameters.filter((p) => p.in === "path" && p.description);
  const inQuery = op.parameters.filter((p) => p.in === "query");
  const text = op.summary === op.description ? "" : (op.description ?? "").trim();
  return [
    `## ${op.summary}`,
    "",
    "```http",
    `${op.method} /api/v2${op.path}`,
    "```",
    "",
    text ? `${text}\n` : "",
    ["**SDKs**", "",
      ...Object.keys(LANGUAGES).map((k) => `- ${LANGUAGES[k]}: ${covered[k] ? `\`${CALL[k](covered[k])}\`` : `not in ${sdks.versions[k]}`}`),
      ""].join("\n"),
    table("Path", inPath.map((p) => row(p.name, p.schema, false, oneLine(p.description)))),
    table("Query", inQuery.map((p) => row(p.name, p.schema, p.required, description({ ...p.schema, description: p.description })))),
    body ? table("Body", fields(body)) : "",
    ["**Responses**", "", "| Status | |", "| --- | --- |", ...responses(op), "", ""].join("\n"),
  ].filter((part) => part !== "").join("\n");
}

const all = operations();
const byTag = Map.groupBy(all, (op) => op.tags[0]);
const unknown = [...byTag.keys()].filter((tag) => !PAGES[tag]);
if (unknown.length) throw new Error(`openapi.yaml has tags with no page: ${unknown.join(", ")}. Add them to PAGES.`);

mkdirSync(OUT, { recursive: true });
for (const file of readdirSync(OUT)) if (file !== "index.md") rmSync(new URL(file, OUT));

Object.entries(PAGES).forEach(([tag, about], order) => {
  const ops = byTag.get(tag) ?? [];
  const objects = [...returned(ops)].map(([name, ref]) =>
    [`## The ${name} object`, "", table("Fields", fields(ref))].join("\n"));
  writeFileSync(new URL(`${slug(tag)}.md`, OUT), [
    "---",
    `title: ${tag}`,
    `description: ${JSON.stringify(about)}`,
    "editUrl: https://github.com/nornscode/norns/edit/main/openapi.yaml",
    `sidebar: { order: ${order + 1} }`,
    "tableOfContents: { maxHeadingLevel: 2 }",
    "---",
    "",
    about,
    "",
    ops.map(render).join("\n"),
    objects.join("\n"),
  ].join("\n"));
});

writeFileSync(new URL("../public/operations.json", import.meta.url), `${JSON.stringify({
  sdks: sdks.versions,
  operations: all.map((op) => ({
    operation: op.key,
    page: `/api/${slug(op.tags[0])}/#${sluggers[op.tags[0]].slug(op.summary)}`,
    sdks: sdks.operations[op.key] ?? {},
  })),
}, null, 1)}\n`);
console.log(`API reference: ${all.length} operations on ${byTag.size} pages.`);
