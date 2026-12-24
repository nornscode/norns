// Which method of each published SDK covers which API operation.
//
//   npm run sdks             the latest releases on PyPI, npm and Hex
//   npm run sdks -- --check  exit 1 if src/data/sdk-methods.json is out of date
//
// Read from the packages people install, not from the repositories: a method
// merged but not released is not one they can call. Calls are found in the
// source itself, the way norns-tools' github_sdk_parity finds them.
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, readdirSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { normalize, operations } from "./openapi.mjs";

const OUT = new URL("../src/data/sdk-methods.json", import.meta.url);
const API = "/api/v2";

async function get(url) {
  const res = await fetch(url, { headers: { "user-agent": "norns-docs" } });
  if (!res.ok) throw new Error(`${url}: ${res.status}`);
  return res;
}

async function download(url) {
  const dir = mkdtempSync(join(tmpdir(), "norns-sdk-"));
  writeFileSync(join(dir, "download.tar"), Buffer.from(await (await get(url)).arrayBuffer()));
  return dir;
}

const untar = (dir, file) => execFileSync("tar", ["xf", file], { cwd: dir });

function* walk(dir) {
  for (const name of readdirSync(dir)) {
    const path = join(dir, name);
    if (statSync(path).isDirectory()) yield* walk(path);
    else yield path;
  }
}

const SDKS = {
  python: {
    async fetch() {
      const meta = await (await get("https://pypi.org/pypi/norns-sdk/json")).json();
      const dir = await download(meta.urls.find((u) => u.packagetype === "sdist").url);
      untar(dir, "download.tar");
      return { version: meta.info.version, dir };
    },
    file: /\/norns\/client\.py$/,
    // `    def name(` in a class
    owner: (lines, at) => find(lines, at, /^ {4}(?:async )?def (\w+)\(/),
  },
  typescript: {
    async fetch() {
      const meta = await (await get("https://registry.npmjs.org/norns-sdk/latest")).json();
      const dir = await download(meta.dist.tarball);
      untar(dir, "download.tar");
      return { version: meta.version, dir };
    },
    file: /\/dist\/index\.js$/,
    // `  async name(` in the class, or `    name: async (` in `  runs = {`
    owner(lines, at) {
      const nested = find(lines, at, /^ {4}(\w+): (?:async )?\(|^ {2}(?:async )?\*?(#?\w+)\([^)]*.*\{$|^ {2}(\w+) = \{/);
      if (!nested || !/^ {4}/.test(nested.line)) return nested;
      const group = find(lines, nested.at, /^ {2}(\w+) = \{/);
      return group && { ...nested, name: `${group.name}.${nested.name}` };
    },
  },
  elixir: {
    async fetch() {
      const meta = await (await get("https://hex.pm/api/packages/norns_sdk")).json();
      const version = meta.latest_stable_version ?? meta.releases[0].version;
      const dir = await download(`https://repo.hex.pm/tarballs/norns_sdk-${version}.tar`);
      untar(dir, "download.tar");
      untar(dir, "contents.tar.gz");
      return { version, dir };
    },
    file: /\/lib\/norns_sdk\/client\.ex$/,
    owner: (lines, at) => find(lines, at, /^ {2}(?:def|defp) (\w+)/),
    hidden: (o) => /^ {2}defp/.test(o.line),
  },
};

function find(lines, from, pattern) {
  for (let at = from; at >= 0; at--) {
    const m = lines[at].match(pattern);
    if (m) return { name: m.slice(1).find(Boolean), line: lines[at], at };
  }
  return null;
}

const LITERAL = String.raw`(?:f|r)?(?:"([^"\n]*)"|${"`"}([^${"`"}]*)${"`"}|'([^'\n]*)')`;
// A path is a literal, or a variable a literal was assigned to just before.
const PATH = String.raw`(?:${LITERAL}|(\w+)\s*[,)])`;
const ASSIGNED = new RegExp(String.raw`\b(\w+)\s*=\s*${LITERAL}`, "g");
const CALLS = [
  // request("GET", "/api/v2/runs")
  new RegExp(String.raw`request\w*\(\s*["'](GET|POST|PUT|PATCH|DELETE)["']\s*,\s*${PATH}`, "g"),
  // get(client, "/api/v2/runs"), client.get("/api/v2/runs")
  new RegExp(String.raw`\b(get|post|put|patch|delete)\(\s*(?:\w+\s*,\s*)?${PATH}`, "g"),
];

function methods(source, sdk) {
  const lines = source.split("\n");
  const starts = [0];
  for (const line of lines) starts.push(starts.at(-1) + line.length + 1);
  const lineOf = (index) => {
    let lo = 0;
    let hi = lines.length - 1;
    while (lo < hi) {
      const mid = (lo + hi + 1) >> 1;
      if (starts[mid] <= index) lo = mid;
      else hi = mid - 1;
    }
    return lo;
  };
  const assigned = [...source.matchAll(ASSIGNED)].map((m) => ({
    at: m.index,
    name: m[1],
    path: m.slice(2).find((g) => g !== undefined),
  }));
  const resolve = (name, at) => assigned.findLast((a) => a.name === name && a.at < at && a.at > at - 2000)?.path;
  const byMethod = new Map();
  const add = (method, call) => byMethod.set(method, (byMethod.get(method) ?? new Set()).add(call));
  const internal = [];
  for (const pattern of CALLS) {
    for (const m of source.matchAll(pattern)) {
      const path = m.slice(2, 5).find((g) => g !== undefined) ?? resolve(m[5], m.index);
      if (!path?.startsWith(API)) continue;
      const owner = sdk.owner(lines, lineOf(m.index));
      if (!owner) continue;
      const call = `${m[1].toUpperCase()} ${normalize(path.slice(API.length))}`;
      if (/^[_#]/.test(owner.name) || sdk.hidden?.(owner)) internal.push([owner.name, call]);
      else add(owner.name, call);
    }
  }
  // A private helper's calls belong to the public methods that use it.
  for (const [helper, call] of internal) {
    lines.forEach((line, at) => {
      if (!line.includes(`${helper}(`)) return;
      const owner = sdk.owner(lines, at);
      if (owner && owner.at !== at && !/^[_#]/.test(owner.name) && !sdk.hidden?.(owner)) add(owner.name, call);
    });
  }
  return byMethod;
}

const known = operations();
const versions = {};
const covered = Object.fromEntries(known.map((op) => [op.key, {}]));

await Promise.all(
  Object.entries(SDKS).map(async ([name, sdk]) => {
    const { version, dir } = await sdk.fetch();
    versions[name] = version;
    const file = [...walk(dir)].find((p) => sdk.file.test(p));
    const found = methods(readFileSync(file, "utf8"), sdk);
    // When two methods make a call, the one that makes the fewest is about it,
    // and streaming is never the plain way to make one.
    const rank = ([method, calls]) => calls.size + (/stream/.test(method) ? 100 : 0);
    for (const [method, calls] of [...found].sort((a, b) => rank(a) - rank(b))) {
      for (let call of calls) {
        if (!covered[call] && call.startsWith("PUT ")) call = call.replace("PUT", "PATCH");
        if (covered[call] && !covered[call][name]) covered[call][name] = method;
      }
    }
  }),
);

const sorted = (o) => Object.fromEntries(Object.keys(SDKS).filter((k) => o[k]).map((k) => [k, o[k]]));
const text = `${JSON.stringify(
  { versions: sorted(versions), operations: Object.fromEntries(Object.entries(covered).map(([k, v]) => [k, sorted(v)])) },
  null,
  2,
)}\n`;

const counts = Object.keys(SDKS).map((k) => `${k} ${versions[k]}: ${Object.values(covered).filter((v) => v[k]).length}`);
console.log(`${known.length} documented operations. Published SDKs cover ${counts.join(", ")}.`);

if (process.argv.includes("--check")) {
  if (readFileSync(OUT, "utf8") !== text) {
    console.error("src/data/sdk-methods.json is out of date: run `npm run sdks` and commit it.");
    process.exit(1);
  }
} else {
  writeFileSync(OUT, text);
}
