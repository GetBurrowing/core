// Write the third-party notices for one installed npm package tree
// (core task 01a2337d stage 3): every package under it, with its name,
// version, declared licence and the text of its licence and notice files.
// BSD-style licences require the notices to ship with the binaries; this is
// run by install-tools.sh after the engine is installed, in both profiles.
//
// Usage: node third-party-notices.mjs <package dir> <output file>
// Exits 1 when a package declares no licence, so a tree that changed under
// the pin is noticed at build time rather than shipped unaccounted for.
import { existsSync, readFileSync, readdirSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const [root, out] = process.argv.slice(2);
if (!root || !out) {
  console.error("usage: third-party-notices.mjs <package dir> <output file>");
  process.exit(2);
}

const seen = new Map();
function visit(dir) {
  const manifest = join(dir, "package.json");
  if (existsSync(manifest)) {
    const pkg = JSON.parse(readFileSync(manifest, "utf8"));
    if (typeof pkg.name === "string" && typeof pkg.version === "string") {
      const id = `${pkg.name}@${pkg.version}`;
      if (!seen.has(id)) {
        const license = typeof pkg.license === "string" ? pkg.license : typeof pkg.license?.type === "string" ? pkg.license.type : null;
        const texts = readdirSync(dir)
          .filter((f) => /^(licen[cs]e|copying|notice)/i.test(f) && statSync(join(dir, f)).isFile())
          .sort()
          .map((f) => readFileSync(join(dir, f), "utf8").trim());
        seen.set(id, { license, texts });
      }
    }
  }
  const nm = join(dir, "node_modules");
  if (!existsSync(nm)) return;
  for (const entry of readdirSync(nm).sort()) {
    if (entry.startsWith(".")) continue;
    const p = join(nm, entry);
    if (entry.startsWith("@")) {
      for (const sub of readdirSync(p).sort()) visit(join(p, sub));
    } else visit(p);
  }
}
visit(root);

const missing = [...seen].filter(([, v]) => v.license === null).map(([k]) => k);
const parts = [
  "THIRD-PARTY NOTICES",
  "",
  `The packages below are installed with ${[...seen.keys()][0] ?? root} in Burrow's agent host.`,
  `${seen.size} packages.`,
  "",
];
for (const [id, { license, texts }] of seen) {
  parts.push("=".repeat(78), `${id}`, `License: ${license ?? "(none declared)"}`, "");
  for (const t of texts) parts.push(t, "");
}
writeFileSync(out, `${parts.join("\n")}\n`, { mode: 0o644 });
console.log(`third-party-notices: ${seen.size} packages -> ${out}`);
if (missing.length > 0) {
  console.error(`third-party-notices: no licence declared by ${missing.join(", ")}`);
  process.exit(1);
}
