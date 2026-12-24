// Draw every Mermaid block of the guide as an SVG, for hook.py to put into the
// pages. `make diagrams` runs this.
//
//     node tools/diagrams/draw.mjs [folder with Markdown] [output folder]
//
// Each drawing is named by the SHA-256 of its source, so only new and changed
// ones are drawn. A change of the tool itself draws all of them again. A block
// that does not parse, or that this tool cannot draw, fails the run with its
// file and line.

import { createHash } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { allFences } from "./lib/fences.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const DRAWING = /^([0-9a-f]{64})\.(?:svg|json)$/;

/** A hash of everything that decides how a drawing looks. */
function toolVersion() {
  const hash = createHash("sha256");
  const inside = (folder) => fs.readdirSync(path.join(HERE, folder)).map((f) => `${folder}/${f}`);
  const files = ["draw.mjs", "package-lock.json", ...inside("lib"), ...inside("icons/kubernetes")].sort();
  for (const file of files) hash.update(file).update(fs.readFileSync(path.join(HERE, file)));
  return hash.digest("hex");
}

export async function run(root, out, log = console) {
  const fences = allFences(root);
  const version = toolVersion();
  const stamp = path.join(out, "version");
  fs.mkdirSync(path.join(out, "icons"), { recursive: true });
  const drawings = () => fs.readdirSync(out).filter((file) => DRAWING.test(file));
  const iconFiles = () => fs.readdirSync(path.join(out, "icons")).filter((file) => file.endsWith(".svg"));
  if (!fs.existsSync(stamp) || fs.readFileSync(stamp, "utf8") !== version) {
    for (const file of drawings()) fs.rmSync(path.join(out, file));
    for (const file of iconFiles()) fs.rmSync(path.join(out, "icons", file));
    fs.writeFileSync(stamp, version);
  }

  const failures = [];
  const icons = new Set();
  const wanted = new Map(fences.map((f) => [f.id, f]));
  let drawn = 0;
  for (const [id, fence] of wanted) {
    const facts = path.join(out, `${id}.json`);
    const picture = path.join(out, `${id}.svg`);
    if (!fs.existsSync(picture)) {
      const { draw } = await import("./lib/draw.mjs"); // slow to load, and often not needed
      try {
        const { svg, ...rest } = await draw(fence.text);
        fs.writeFileSync(facts, JSON.stringify(rest));
        fs.writeFileSync(picture, svg); // last: a picture means that both are there
        drawn++;
      } catch (error) {
        failures.push(`${path.relative("", fence.file)}:${fence.line}: ${error.message}`);
        continue;
      }
    }
    for (const name of JSON.parse(fs.readFileSync(facts, "utf8")).icons) icons.add(name);
  }

  // Leave only what the pages use now.
  const { iconFile } = await import("./lib/icons.mjs");
  for (const name of icons) {
    const file = path.join(out, "icons", `${name}.svg`);
    if (!fs.existsSync(file)) fs.writeFileSync(file, iconFile(name));
  }
  for (const file of iconFiles()) if (!icons.has(path.basename(file, ".svg"))) fs.rmSync(path.join(out, "icons", file));
  for (const file of drawings()) if (!wanted.has(file.match(DRAWING)[1])) fs.rmSync(path.join(out, file));
  fs.writeFileSync(path.join(out, "index.json"),
    `${JSON.stringify(fences.map(({ file, line, id }) => ({ page: path.relative(root, file), line, id })), null, 1)}\n`);

  for (const failure of failures) log.error(failure);
  log.log(`diagrams: ${fences.length} in the pages, ${drawn} drawn now, ${failures.length} failed, ${icons.size} icons`);
  return failures.length === 0;
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const [root = path.join(HERE, "../../full-guide"), out = path.join(HERE, ".cache")] = process.argv.slice(2);
  if (!(await run(root, out))) process.exit(1);
}
