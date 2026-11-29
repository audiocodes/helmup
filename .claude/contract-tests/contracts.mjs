// Loads backend contracts; every failure throws, because a check against nothing passes silently.
import { readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
export const treeRoot = resolve(here, "..", "..");
const contractsDir = process.env.HELMSMAN_CONTRACTS_DIR || resolve(treeRoot, "contracts");

export function loadContract(name) {
  const path = join(contractsDir, name);
  let raw;
  try {
    raw = readFileSync(path, "utf8");
  } catch (err) {
    throw new Error(`contract ${path} is unreadable (${err.code}); set HELMSMAN_CONTRACTS_DIR to backend's contracts/`);
  }
  const doc = JSON.parse(raw);
  if (!doc || typeof doc !== "object" || !doc.generatedBy) {
    throw new Error(`contract ${path} is not a generated contract file`);
  }
  return doc;
}

export function loadSchema(file) {
  const path = join(contractsDir, "schemas", file);
  let doc;
  try {
    doc = JSON.parse(readFileSync(path, "utf8"));
  } catch (err) {
    throw new Error(`result schema ${path} is unreadable: ${err.message}`);
  }
  if (!doc?.properties) throw new Error(`result schema ${path} has no properties`);
  return doc;
}

export function vocab(contract, name, min = 1) {
  const v = contract.vocabularies?.[name];
  if (!v || !Array.isArray(v.values)) throw new Error(`contract has no vocabulary ${name}`);
  if (v.values.length < min) {
    throw new Error(`vocabulary ${name} has ${v.values.length} values, fewer than the floor of ${min}`);
  }
  if (v.values.includes("") && !["labelled", "unlabelled"].includes(v.emptyValue)) {
    throw new Error(`vocabulary ${name} has an empty member with no emptyValue policy`);
  }
  return v;
}

export function scalar(contract, name) {
  const s = contract.scalars?.[name];
  if (typeof s !== "string" || s === "") throw new Error(`contract has no scalar ${name}`);
  return s;
}

export function src(rel) {
  return readFileSync(join(treeRoot, rel), "utf8");
}

// block returns text from start up to (not including) end, so a label elsewhere cannot satisfy a check.
export function block(text, start, end, what) {
  const i = text.indexOf(start);
  if (i < 0) throw new Error(`${what}: no ${JSON.stringify(start)}`);
  const rest = text.slice(i);
  const j = rest.indexOf(end, start.length);
  if (j < 0) throw new Error(`${what}: ${JSON.stringify(start)} is not closed by ${JSON.stringify(end)}`);
  return rest.slice(0, j);
}

const escape = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

export function hasKey(text, key) {
  if (key === "") return /""\s*:/.test(text);
  return new RegExp(`(^|[\\s{,])["']?${escape(key)}["']?\\s*:`, "m").test(text);
}

export function guardSet(name) {
  const m = src(".claude/hooks/guard-read-only-agents.sh").match(new RegExp(`^${name}="([^"]*)"$`, "m"));
  if (!m) throw new Error(`guard-read-only-agents.sh no longer declares ${name}="..." on one line`);
  return m[1].split(/\s+/).filter(Boolean).sort();
}
