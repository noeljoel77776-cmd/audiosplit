// Bundles the extension into dist/ (load dist/ as an unpacked extension).
import { build } from 'esbuild';
import { cpSync, mkdirSync, readFileSync, rmSync, writeFileSync, existsSync } from 'node:fs';

const out = 'dist';
rmSync(out, { recursive: true, force: true });
mkdirSync(out, { recursive: true });

await build({
  entryPoints: {
    background: 'src/background/service-worker.ts',
    offscreen: 'src/capture/offscreen.ts',
    'pcm-worklet': 'src/audio/pcm-worklet.ts',
    popup: 'src/popup/popup.ts',
  },
  bundle: true,
  format: 'esm',
  target: 'chrome116',
  outdir: out,
  sourcemap: true,
  logLevel: 'info',
});

cpSync('static', out, { recursive: true });

// Pin the extension ID with the public key so the native-messaging allowlist stays valid.
const manifest = JSON.parse(readFileSync('manifest.json', 'utf8'));
if (existsSync('.keys/pubkey.b64')) manifest.key = readFileSync('.keys/pubkey.b64', 'utf8').trim();
writeFileSync(`${out}/manifest.json`, JSON.stringify(manifest, null, 2));
console.log(`built → ${out}/ (extension id: ${existsSync('.keys/extension-id.txt') ? readFileSync('.keys/extension-id.txt', 'utf8') : 'unpinned'})`);
