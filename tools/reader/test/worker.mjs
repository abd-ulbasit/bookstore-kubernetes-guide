// The site's own search worker and its built index, run in Node: what a reader's
// browser runs, without the browser. SITE names the built site (default: site/).
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import { fileURLToPath, pathToFileURL } from 'node:url';

export const ROOT = fileURLToPath(new URL('../../../', import.meta.url));
export const SITE = path.resolve(ROOT, process.env.SITE ?? 'site');

const [READY, QUERY, RESULT] = [1, 2, 3];

export async function start({ site = SITE, log = () => {} } = {}) {
  const file = path.join(site, 'javascripts/search-worker.js');
  if (!fs.existsSync(path.join(site, 'pagefind/pagefind.js'))) {
    throw new Error(`${site} has no search index. Run \`make build\` first (it needs Node).`);
  }
  const fetchFile = async (address) => {
    const target = fileURLToPath(new URL(String(address).replace(/\?.*/, '')));
    log(path.relative(site, target));
    if (!fs.existsSync(target)) return new Response(null, { status: 404 });
    return new Response(fs.readFileSync(target));
  };
  let take;
  const worker = {
    location: new URL(`${pathToFileURL(file)}?test`),
    postMessage: (message) => take?.(message),
  };
  Object.assign(globalThis, { self: worker, fetch: fetchFile });
  // In a block, so that a second start does not declare its names twice.
  vm.runInThisContext(`{${fs.readFileSync(file, 'utf8')}\n}`, {
    filename: file,
    importModuleDynamically: vm.constants.USE_MAIN_CONTEXT_DEFAULT_LOADER,
  });
  const send = (message, type) => new Promise((resolve) => {
    Object.assign(globalThis, { self: worker, fetch: fetchFile });   // a later start took them
    take = (answer) => answer.type === type && resolve(answer.data);
    worker.onmessage({ data: message });
  });
  await send({ type: 0, data: { config: {}, docs: [], options: { suggest: true } } }, READY);
  return (question) => send({ type: QUERY, data: question }, RESULT);
}

/** "07.05" for a chapter's address, the address itself for any other page. */
export function code(address) {
  const chapter = /^(\d\d)-[^/]+\/(\d\d)-/.exec(address);
  return chapter ? `${chapter[1]}.${chapter[2]}` : address.replace(/#.*/, '');
}

/** The pages of an answer, best first, each once. */
export const pages = ({ items }) => items.map((entries) => code(entries[0].location));
