#!/usr/bin/env node
// Writes muse-package/manifest.json: every package file with its SHA-256, so each Muse can
// check what it downloads (MUSE_CONNECTOR.md, "Muse package").
//
//   node scripts/muse-package-manifest.mjs                         hashes only, same version
//   node scripts/muse-package-manifest.mjs --version 1.0.1 --note "מה השתפר"   a new release
//   node scripts/muse-package-manifest.mjs --check                 CI: fail if a hash is stale
//
// Files that run on the user's side are marked "kind": "code"; the skill installs them only
// after the user approves. Everything else is "doc" and updates on its own.

import { createHash } from 'node:crypto';
import { readdirSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import { join, relative, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = join(fileURLToPath(new URL('.', import.meta.url)), '..', 'muse-package');
const manifestPath = join(root, 'manifest.json');
const codeFiles = new Set(['connector/bin/mishkan.py']);

function walk(dir) {
  return readdirSync(dir).flatMap((name) => {
    const path = join(dir, name);
    return statSync(path).isDirectory() ? walk(path) : [path];
  });
}

function listFiles() {
  return walk(root)
    .map((path) => relative(root, path).split(sep).join('/'))
    .filter(
      (path) => path !== 'manifest.json' && !path.split('/').some((part) => part.startsWith('.')),
    )
    .sort();
}

function sha256(path) {
  return createHash('sha256')
    .update(readFileSync(join(root, path)))
    .digest('hex');
}

function option(name) {
  const at = process.argv.indexOf(name);
  return at === -1 ? undefined : process.argv[at + 1];
}

const current = JSON.parse(readFileSync(manifestPath, 'utf8'));
const files = listFiles().map((path) => ({
  path,
  kind: codeFiles.has(path) ? 'code' : 'doc',
  sha256: sha256(path),
}));

if (process.argv.includes('--check')) {
  const stale = files.filter((file) => {
    const listed = current.files.find((entry) => entry.path === file.path);
    return listed === undefined || listed.sha256 !== file.sha256 || listed.kind !== file.kind;
  });
  const gone = current.files.filter((entry) => !files.some((file) => file.path === entry.path));
  if (stale.length > 0 || gone.length > 0) {
    console.error('muse-package/manifest.json is out of date:');
    for (const file of [...stale, ...gone]) console.error(`  ${file.path}`);
    console.error('Run: node scripts/muse-package-manifest.mjs --version <next> --note "..."');
    process.exit(1);
  }
  console.log(`muse-package ${current.version}: ${files.length} files match the manifest`);
  process.exit(0);
}

const version = option('--version') ?? current.version;
if (!/^\d+\.\d+\.\d+$/.test(version)) {
  console.error('--version must look like 1.2.3');
  process.exit(1);
}
const note = option('--note');
if (version !== current.version && note === undefined) {
  console.error('A new version needs --note "what improved, in plain Hebrew"');
  process.exit(1);
}

const manifest = {
  name: current.name,
  version,
  released_at:
    version === current.version ? current.released_at : new Date().toISOString().slice(0, 10),
  min_api_version: current.min_api_version,
  source: current.source,
  manifest_url:
    'https://raw.githubusercontent.com/ElimelechEhrlich/mishkan/main/muse-package/manifest.json',
  files,
  changelog: note === undefined ? current.changelog : [`${version}: ${note}`, ...current.changelog],
};
writeFileSync(manifestPath, `${JSON.stringify(manifest, null, 2)}\n`);
console.log(`muse-package ${version}: ${files.length} files hashed`);
