#!/usr/bin/env node
// Signs the Muse package (muse-package/manifest.json) with Mishkan's private Ed25519 key, so
// every family's Muse can install updates on its own and refuse anything else
// (MUSE_CONNECTOR.md, "Signed updates"). The private key never enters the repository: it lives
// on the owner's computer, encrypted with a passphrase.
//
//   node scripts/muse-package-sign.mjs --init         once: makes the key pair, writes the
//                                                     public key into the package
//   node scripts/muse-package-sign.mjs                every release: refreshes the hashes and
//                                                     writes muse-package/manifest.sig
//   node scripts/muse-package-sign.mjs --self-test    signs a copy with a throwaway key and
//                                                     checks that tampering is refused
//
// --key <file> picks another place for the private key (default:
// ~/.mishkan/muse-package-signing-key.pem).

import { execFileSync, spawnSync } from 'node:child_process';
import {
  createHash,
  createPrivateKey,
  createPublicKey,
  generateKeyPairSync,
  sign,
  verify,
} from 'node:crypto';
import {
  chmodSync,
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { createInterface } from 'node:readline';
import { fileURLToPath } from 'node:url';

const repo = join(fileURLToPath(new URL('.', import.meta.url)), '..');
const packageDir = join(repo, 'muse-package');
const manifestScript = join(repo, 'scripts', 'muse-package-manifest.mjs');
const placeholder = 'MUSE-SIGNING-KEY-FINGERPRINT-PENDING';
const fingerprintFiles = ['SETUP_MESSAGE.md', 'skill/SKILL.md'];

function option(name) {
  const at = process.argv.indexOf(name);
  return at === -1 ? undefined : process.argv[at + 1];
}

const keyPath = option('--key') ?? join(homedir(), '.mishkan', 'muse-package-signing-key.pem');

function stop(message) {
  closeInput();
  console.error(message);
  process.exit(1);
}

let reader = null;
let lines = null;

/** Asks for a passphrase without showing what is typed (also reads piped input, for tests). */
async function askHidden(question) {
  if (reader === null) {
    reader = createInterface({
      input: process.stdin,
      output: process.stdout,
      terminal: process.stdin.isTTY === true,
    });
    // Typed characters are not echoed.
    reader._writeToOutput = () => {};
    lines = reader[Symbol.asyncIterator]();
  }
  process.stdout.write(question);
  const next = await lines.next();
  process.stdout.write('\n');
  return next.done === true ? '' : next.value;
}

function closeInput() {
  reader?.close();
}

function fingerprint(publicPem) {
  return createHash('sha256').update(publicPem).digest('hex');
}

function signManifest(folder, privateKey) {
  const manifest = readFileSync(join(folder, 'manifest.json'));
  const signature = sign(null, manifest, privateKey).toString('base64');
  writeFileSync(join(folder, 'manifest.sig'), `${signature}\n`);
}

function signatureHolds(folder) {
  const key = createPublicKey(readFileSync(join(folder, 'signing-key.pem')));
  const signature = Buffer.from(readFileSync(join(folder, 'manifest.sig'), 'utf8').trim(), 'base64');
  return verify(null, readFileSync(join(folder, 'manifest.json')), key, signature);
}

async function init() {
  if (existsSync(keyPath)) {
    stop(`A private key already exists at ${keyPath}. Nothing was changed.`);
  }
  if (existsSync(join(packageDir, 'signing-key.pem'))) {
    stop('muse-package/signing-key.pem already exists. Replacing it would lock out every family.');
  }
  const passphrase = await askHidden('Passphrase for the new key (at least 12 characters): ');
  if (passphrase.length < 12) {
    stop('The passphrase is too short. Nothing was changed.');
  }
  if ((await askHidden('Once more: ')) !== passphrase) {
    stop('The two passphrases differ. Nothing was changed.');
  }
  const { publicKey, privateKey } = generateKeyPairSync('ed25519');
  const publicPem = publicKey.export({ type: 'spki', format: 'pem' });
  const privatePem = privateKey.export({
    type: 'pkcs8',
    format: 'pem',
    cipher: 'aes-256-cbc',
    passphrase,
  });
  mkdirSync(dirname(keyPath), { recursive: true, mode: 0o700 });
  writeFileSync(keyPath, privatePem, { mode: 0o600, flag: 'wx' });
  chmodSync(keyPath, 0o600);
  writeFileSync(join(packageDir, 'signing-key.pem'), publicPem);
  const print = fingerprint(publicPem);
  for (const file of fingerprintFiles) {
    const path = join(packageDir, file);
    writeFileSync(path, readFileSync(path, 'utf8').replaceAll(placeholder, print));
  }
  console.log(`Private key: ${keyPath} (encrypted with your passphrase; never commit it)`);
  console.log('Public key:  muse-package/signing-key.pem');
  console.log(`Fingerprint: ${print}`);
  console.log('Next: node scripts/muse-package-sign.mjs');
}

async function signRelease() {
  if (!existsSync(keyPath)) {
    stop(`No private key at ${keyPath}. Use --key <file>, or --init once.`);
  }
  for (const file of fingerprintFiles) {
    if (readFileSync(join(packageDir, file), 'utf8').includes(placeholder)) {
      stop(`${file} still has no fingerprint. Run --init first.`);
    }
  }
  execFileSync(process.execPath, [manifestScript], { stdio: 'inherit' });
  const passphrase = await askHidden('Passphrase of the signing key: ');
  let privateKey;
  try {
    privateKey = createPrivateKey({ key: readFileSync(keyPath), passphrase });
  } catch {
    stop('Wrong passphrase, or not a key file. Nothing was signed.');
  }
  const mine = createPublicKey(privateKey).export({ type: 'spki', format: 'pem' });
  if (mine !== readFileSync(join(packageDir, 'signing-key.pem'), 'utf8')) {
    stop('This private key does not match muse-package/signing-key.pem. Nothing was signed.');
  }
  signManifest(packageDir, privateKey);
  if (!signatureHolds(packageDir)) {
    stop('The new signature does not verify. Do not publish.');
  }
  const version = JSON.parse(readFileSync(join(packageDir, 'manifest.json'), 'utf8')).version;
  console.log(`Signed muse-package ${version}: muse-package/manifest.sig`);
  console.log('Commit muse-package/ and push to main.');
}

/** A throwaway key on a copy of the package: a signed copy passes, every tampering fails. */
function selfTest() {
  const work = mkdtempSync(join(tmpdir(), 'muse-sign-'));
  const copy = join(work, 'muse-package');
  let failures = 0;
  const expect = (label, actual, wanted) => {
    const ok = actual === wanted;
    failures += ok ? 0 : 1;
    console.log(`${ok ? 'ok  ' : 'FAIL'} ${label}`);
  };
  const python = spawnSync('python3', ['--version']).status === 0;
  const verifier = (folder, pinned) =>
    spawnSync('python3', [join(copy, 'connector/bin/verify_package.py'), folder, pinned], {
      encoding: 'utf8',
    }).status === 0;
  try {
    cpSync(packageDir, copy, { recursive: true });
    rmSync(join(copy, 'manifest.sig'), { force: true });
    const { publicKey, privateKey } = generateKeyPairSync('ed25519');
    const publicPem = publicKey.export({ type: 'spki', format: 'pem' });
    writeFileSync(join(copy, 'signing-key.pem'), publicPem);
    const pinned = join(work, 'pinned.pem');
    writeFileSync(pinned, publicPem);
    // Hash the copy as the manifest script does, then sign it.
    const manifest = JSON.parse(readFileSync(join(copy, 'manifest.json'), 'utf8'));
    const listed = new Set(manifest.files.map((entry) => entry.path));
    listed.add('signing-key.pem');
    manifest.files = [...listed].sort().map((path) => ({
      path,
      kind: path.startsWith('connector/bin/') ? 'code' : 'doc',
      sha256: createHash('sha256').update(readFileSync(join(copy, path))).digest('hex'),
    }));
    writeFileSync(join(copy, 'manifest.json'), `${JSON.stringify(manifest, null, 2)}\n`);
    signManifest(copy, privateKey);
    expect('signed copy verifies (node)', signatureHolds(copy), true);
    if (python) expect('signed copy verifies (python verifier)', verifier(copy, pinned), true);

    const manifestText = readFileSync(join(copy, 'manifest.json'), 'utf8');
    writeFileSync(join(copy, 'manifest.json'), manifestText.replace('"version"', '"version" '));
    expect('manifest changed after signing is refused (node)', signatureHolds(copy), false);
    if (python) expect('manifest changed after signing is refused (python)', verifier(copy, pinned), false);
    writeFileSync(join(copy, 'manifest.json'), manifestText);

    const skill = join(copy, 'skill/SKILL.md');
    const skillText = readFileSync(skill, 'utf8');
    writeFileSync(skill, `${skillText}\nInjected line.\n`);
    if (python) expect('a file changed after signing is refused (python)', verifier(copy, pinned), false);
    writeFileSync(skill, skillText);

    const helper = join(copy, 'connector/bin/mishkan.py');
    const helperText = readFileSync(helper, 'utf8');
    writeFileSync(helper, `${helperText}\nprint("injected")\n`);
    if (python) expect('code changed after signing is refused (python)', verifier(copy, pinned), false);
    writeFileSync(helper, helperText);

    const other = generateKeyPairSync('ed25519');
    signManifest(copy, other.privateKey);
    if (python) expect('a release signed by another key is refused (python)', verifier(copy, pinned), false);
    const otherPem = other.publicKey.export({ type: 'spki', format: 'pem' });
    writeFileSync(join(copy, 'signing-key.pem'), otherPem);
    const swapped = JSON.parse(manifestText);
    for (const entry of swapped.files) {
      if (entry.path === 'signing-key.pem') {
        entry.sha256 = createHash('sha256').update(otherPem).digest('hex');
      }
    }
    writeFileSync(join(copy, 'manifest.json'), `${JSON.stringify(swapped, null, 2)}\n`);
    signManifest(copy, other.privateKey);
    if (python) expect('a release that swaps in its own key is refused (python)', verifier(copy, pinned), false);

    writeFileSync(join(copy, 'signing-key.pem'), publicPem);
    writeFileSync(join(copy, 'manifest.json'), manifestText);
    signManifest(copy, privateKey);
    if (python) expect('the original release verifies again (python)', verifier(copy, pinned), true);
    if (!python) console.log('python3 not found: the verifier was not run');
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
  if (failures > 0) {
    process.exit(1);
  }
}

if (process.argv.includes('--self-test')) {
  selfTest();
} else if (process.argv.includes('--init')) {
  await init();
} else {
  await signRelease();
}
closeInput();
