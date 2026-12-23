import { readFileSync } from "node:fs";
import { parse } from "yaml";

const METHODS = ["get", "post", "put", "patch", "delete"];

export const spec = parse(readFileSync(new URL("../../openapi.yaml", import.meta.url), "utf8"));

/** A path with every parameter as `{}`, without its query string. */
export const normalize = (path) =>
  path
    .split("?")[0]
    .replace(/#\{[^}]*\}|\$\{(?:[^{}]|\{[^}]*\})*\}|\{[^}]*\}/g, "{}")
    .replace(/\/$/, "");

/** Every operation in openapi.yaml, `key` being `METHOD /path/{}`. */
export function operations() {
  return Object.entries(spec.paths).flatMap(([path, item]) =>
    METHODS.filter((m) => item[m]).map((m) => ({
      ...item[m],
      method: m.toUpperCase(),
      path,
      key: `${m.toUpperCase()} ${normalize(path)}`,
      parameters: [...(item.parameters ?? []), ...(item[m].parameters ?? [])].map(deref),
    })),
  );
}

/** Follows a `$ref` within the spec. */
export function deref(node) {
  if (!node?.$ref) return node;
  return deref(node.$ref.slice(2).split("/").reduce((at, key) => at[key], spec));
}
