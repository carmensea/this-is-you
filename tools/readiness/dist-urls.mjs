// Searches the built app for web addresses. Anything not on the short list below would be a place the app could call out to.
//   npm run check:dist     (after npm run build)
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

// Each is an identifier or a sentence that nothing fetches. The browser tests in egress.mjs prove no request is made.
export const ALLOWED_HOSTS = {
  'www.w3.org': 'XML and SVG namespace names',
  'www.xfa.org': 'XFA namespace names, read by pdf.js as text',
  'ns.adobe.com': 'XMP and XFA namespace names',
  'www.apache.org': 'licence text in a comment',
  'apache.org': 'licence text in a comment',
  'react.dev': 'a link inside a React error message',
  'foo.bar': 'an example inside a pdf.js comment or message',
  'example.com': 'an example inside a pdf.js comment or message',
  localhost: 'this computer',
  '127.0.0.1': 'this computer',
};
const TEXT = /\.(js|mjs|css|html|svg|json|map|txt|xml|webmanifest)$/i;
const ADDRESS = /\b(?:https?|wss?|ftp):\/\/(\[[0-9a-f:]+\]|[A-Za-z0-9._-]+)/gi;

export function scanDist(dist) {
  const unexpected = [];
  let checked = 0;
  const walk = (dir) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) walk(full);
      else if (TEXT.test(entry.name) || !path.extname(entry.name)) {
        checked += 1;
        const text = fs.readFileSync(full, 'latin1');
        for (const [, host] of text.matchAll(ADDRESS)) {
          if (!(host.toLowerCase() in ALLOWED_HOSTS) && !unexpected.some((u) => u.host === host && u.file === path.relative(dist, full))) unexpected.push({ host, file: path.relative(dist, full) });
        }
      }
    }
  };
  walk(dist);
  return { checked, unexpected };
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const dist = path.resolve(process.argv[2] ?? 'dist');
  if (!fs.existsSync(dist)) throw new Error('Run npm run build first.');
  const { checked, unexpected } = scanDist(dist);
  for (const u of unexpected) console.log(`FAIL ${u.host} in ${u.file}`);
  console.log(unexpected.length ? `${unexpected.length} unexpected web addresses.` : `PASS ${checked} files in ${dist} name no web address outside the allowed list.`);
  process.exit(unexpected.length ? 1 : 0);
}
