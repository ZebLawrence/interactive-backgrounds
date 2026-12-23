// Makes the macOS app's copy of Hangar's assets: everything hangar/html/assets/manifest.json lists, in a form
// Metal reads directly. Nothing here runs in the app; build.sh runs it (through prepare-assets.sh) and bundles
// the result.
//
//   node hangar/swift/tools/prepare-assets.mjs <basis_transcoder dir> <meshopt_decoder.mjs> <out dir> [--jobs N] [--force]
//
// Textures. The web page's KTX2 files are Basis Universal UASTC (Zstandard, full mip chains), which no GPU
// samples as it is: the page transcodes them in a worker as they arrive. Here that is done once, at build time,
// with the same transcoder (three.js's copy, the one assets/sky/tools/prepare-macos.sh already fetches):
//   colour, normal, ORM, images   -> ASTC 4x4 (8 bits a pixel; UASTC is built to transcode to it with next to no loss)
//   height                        -> EAC R11  (4 bits a pixel: a height map is one channel)
// Every mip level of the KTX2 is kept as it is (none are regenerated), and rows stay in the KTX2's order.
// sRGB or linear follows the web loader (assets.js): a material's colour map and an image are sRGB unless the
// manifest marks the image `linear`; normal, ORM and height maps are linear. The KTX2's own transfer function
// is checked against that and a mismatch stops the build.
//
// The Milky Way is not made here: assets/sky/tools/prepare-macos.sh makes the copy every app shares.
//
// The texture container (.tex), little-endian:
//   0   "HGRTEX01"
//   8   uint32 width, height, levels
//   20  uint32 format: 1 = ASTC 4x4 (16-byte blocks), 2 = EAC R11 (8-byte blocks)
//   24  uint32 flags: bit 0 = sRGB
//   28  uint32 0
//   32  per level: uint32 offset from the start of the file, uint32 byte count
//   ..  the levels' blocks, largest first, each starting on a 16-byte boundary
// Row 0 of the data is the KTX2's row 0, so a texture coordinate samples the same texel in Metal as in three.js
// (which uploads compressed textures without flipping). The material maps, Mars and the ground maps were encoded
// bottom row first (basisu -y_flip), so with the level's WebGL-style UVs (v up) they need no flip in the
// shaders; the models' textures were encoded top row first, as glTF's UVs (v down) expect, and need none either.
//
// Models. The three GLBs are meshopt-compressed (EXT_meshopt_compression), quantised (KHR_mesh_quantization)
// and carry KTX2 textures (KHR_texture_basisu). Each is re-packed as a plain GLB the app's small loader reads:
// float32 positions, normals and texture coordinates, uint32 indices, no extensions, and its images turned
// into external .tex files beside it (`"uri": "<model>.<n>.tex"`), sRGB for base colour and emissive.
//
// Outputs are skipped when newer than both their source and this script, and written through a temporary
// file, so an interrupted run never leaves half a texture behind.
import { readFileSync, writeFileSync, mkdirSync, existsSync, statSync, renameSync } from 'node:fs';
import { createRequire } from 'node:module';
import { fork } from 'node:child_process';
import { availableParallelism } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const self = fileURLToPath(import.meta.url);
const here = dirname(self);
const htmlDir = resolve(here, '../../html');

const ASTC_4x4 = 10, EAC_R11 = 20; // the transcoder's cTFASTC_4x4_RGBA and cTFETC2_EAC_R11
const FORMAT = { [ASTC_4x4]: { id: 1, name: 'ASTC 4x4' }, [EAC_R11]: { id: 2, name: 'EAC R11' } };
const KHR_DF_TRANSFER_SRGB = 2;

// ---------------------------------------------------------------------------------------------------------
// Textures

let basisModule = null;
async function basis(dir) {
  if (!basisModule) {
    const require = createRequire(import.meta.url);
    const BASIS = require(resolve(dir, 'basis_transcoder.js'));
    basisModule = await BASIS({ wasmBinary: readFileSync(join(dir, 'basis_transcoder.wasm')) });
    basisModule.initializeBasis();
  }
  return basisModule;
}

/** The transfer function in a KTX2's data format descriptor (2 = sRGB, 1 = linear). */
function ktx2Transfer(bytes) {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const dfd = view.getUint32(48, true);
  return bytes[dfd + 14];
}

/** KTX2 bytes -> the .tex container. */
function transcode(b, bytes, { srgb, target, label }) {
  const file = new b.KTX2File(bytes);
  try {
    if (!file.isValid() || !file.startTranscoding()) throw new Error(`${label}: not a transcodable KTX2`);
    const isSrgb = ktx2Transfer(bytes) === KHR_DF_TRANSFER_SRGB;
    if (isSrgb !== srgb) throw new Error(`${label}: the file is ${isSrgb ? 'sRGB' : 'linear'} but it is used as ${srgb ? 'sRGB' : 'linear'}`);
    const w = file.getWidth(), h = file.getHeight(), levels = file.getLevels();
    const blocks = [];
    for (let level = 0; level < levels; level++) {
      const size = file.getImageTranscodedSizeInBytes(level, 0, 0, target);
      const dst = new Uint8Array(size);
      if (!file.transcodeImage(dst, level, 0, 0, target, 0, -1, -1)) throw new Error(`${label}: level ${level} failed to transcode`);
      blocks.push(dst);
    }
    const head = Buffer.alloc(32 + levels * 8);
    head.write('HGRTEX01', 0, 'ascii');
    head.writeUInt32LE(w, 8); head.writeUInt32LE(h, 12); head.writeUInt32LE(levels, 16);
    head.writeUInt32LE(FORMAT[target].id, 20); head.writeUInt32LE(srgb ? 1 : 0, 24);
    const parts = [head];
    let offset = head.length;
    blocks.forEach((blk, i) => {
      const pad = (16 - (offset % 16)) % 16;
      if (pad) { parts.push(Buffer.alloc(pad)); offset += pad; }
      head.writeUInt32LE(offset, 32 + i * 8); head.writeUInt32LE(blk.length, 36 + i * 8);
      parts.push(Buffer.from(blk.buffer, blk.byteOffset, blk.byteLength));
      offset += blk.length;
    });
    return { data: Buffer.concat(parts), w, h, levels };
  } finally { file.close(); file.delete(); }
}

function writeAtomic(path, data) {
  mkdirSync(dirname(path), { recursive: true });
  const tmp = `${path}.tmp-${process.pid}`;
  writeFileSync(tmp, data);
  renameSync(tmp, path);
}

// ---------------------------------------------------------------------------------------------------------
// Models

const COMPONENTS = { 5120: Int8Array, 5121: Uint8Array, 5122: Int16Array, 5123: Uint16Array, 5125: Uint32Array, 5126: Float32Array };
const TYPE_SIZE = { SCALAR: 1, VEC2: 2, VEC3: 3, VEC4: 4, MAT4: 16 };
const KNOWN_EXTENSIONS = new Set(['EXT_meshopt_compression', 'KHR_mesh_quantization', 'KHR_texture_basisu']);

function parseGlb(bytes, label) {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  if (view.getUint32(0, true) !== 0x46546c67 || view.getUint32(4, true) !== 2) throw new Error(`${label}: not a binary glTF 2 file`);
  let json = null, bin = null;
  for (let o = 12; o < bytes.length;) {
    const len = view.getUint32(o, true), type = view.getUint32(o + 4, true);
    const chunk = bytes.subarray(o + 8, o + 8 + len);
    if (type === 0x4e4f534a) json = JSON.parse(Buffer.from(chunk).toString('utf8'));
    else if (type === 0x004e4942 && !bin) bin = chunk;
    o += 8 + len + ((4 - (len % 4)) % 4);
  }
  if (!json) throw new Error(`${label}: no JSON chunk`);
  return { json, bin };
}

/** Re-pack one GLB: returns { glb, textures: [{ name, ktx2, srgb }] }. */
async function repackModel(bytes, name, meshoptPath) {
  const { json, bin } = parseGlb(bytes, name);
  for (const e of json.extensionsUsed ?? []) if (!KNOWN_EXTENSIONS.has(e)) throw new Error(`${name}: glTF extension ${e} is not handled by prepare-assets.mjs`);
  const { MeshoptDecoder } = await import(pathToFileURL(meshoptPath).href);
  await MeshoptDecoder.ready;

  // Every buffer view's bytes, decompressed.
  const viewBytes = (json.bufferViews ?? []).map((bv) => {
    const mo = bv.extensions?.EXT_meshopt_compression;
    if (mo) {
      const out = new Uint8Array(mo.count * mo.byteStride);
      MeshoptDecoder.decodeGltfBuffer(out, mo.count, mo.byteStride, bin.subarray(mo.byteOffset ?? 0, (mo.byteOffset ?? 0) + mo.byteLength), mo.mode, mo.filter ?? 'NONE');
      return { data: out, stride: mo.byteStride };
    }
    if ((bv.buffer ?? 0) !== 0) throw new Error(`${name}: an uncompressed view in a buffer other than the GLB's own`);
    return { data: bin.subarray(bv.byteOffset ?? 0, (bv.byteOffset ?? 0) + bv.byteLength), stride: bv.byteStride };
  });

  /** An accessor's values as plain numbers (normalised integers scaled to -1..1 or 0..1). */
  const readAccessor = (index) => {
    const a = json.accessors[index];
    if (a.sparse) throw new Error(`${name}: sparse accessors are not handled`);
    const C = COMPONENTS[a.componentType], n = TYPE_SIZE[a.type];
    const { data, stride: s } = viewBytes[a.bufferView];
    const stride = s || C.BYTES_PER_ELEMENT * n;
    const view = new DataView(data.buffer, data.byteOffset + (a.byteOffset ?? 0));
    const get = { 5120: 'getInt8', 5121: 'getUint8', 5122: 'getInt16', 5123: 'getUint16', 5125: 'getUint32', 5126: 'getFloat32' }[a.componentType];
    const norm = a.normalized ? { 5120: 127, 5121: 255, 5122: 32767, 5123: 65535 }[a.componentType] : 0;
    const out = new Float64Array(a.count * n);
    for (let i = 0; i < a.count; i++) {
      for (let k = 0; k < n; k++) {
        const v = view[get](i * stride + k * C.BYTES_PER_ELEMENT, true);
        out[i * n + k] = norm ? Math.max(v / norm, -1) : v;
      }
    }
    return { values: out, n, count: a.count, type: a.type };
  };

  // New accessors: floats for attributes, uint32 for indices, packed one after another.
  const chunks = [], accessors = [], bufferViews = [];
  let length = 0;
  const remap = new Map();
  const add = (index, asIndex) => {
    const k = `${index}|${asIndex}`;
    if (remap.has(k)) return remap.get(k);
    const { values, n, count, type } = readAccessor(index);
    const arr = asIndex ? Uint32Array.from(values) : Float32Array.from(values);
    const buf = Buffer.from(arr.buffer, arr.byteOffset, arr.byteLength);
    bufferViews.push({ buffer: 0, byteOffset: length, byteLength: buf.length, target: asIndex ? 34963 : 34962 });
    chunks.push(buf); length += buf.length;
    const acc = { bufferView: bufferViews.length - 1, componentType: asIndex ? 5125 : 5126, count, type };
    if (!asIndex && n === 3) {
      const min = [Infinity, Infinity, Infinity], max = [-Infinity, -Infinity, -Infinity];
      for (let i = 0; i < count; i++) for (let c = 0; c < 3; c++) { min[c] = Math.min(min[c], arr[i * 3 + c]); max[c] = Math.max(max[c], arr[i * 3 + c]); }
      acc.min = min; acc.max = max;
    }
    accessors.push(acc);
    remap.set(k, accessors.length - 1);
    return accessors.length - 1;
  };
  const KEEP = /^(POSITION|NORMAL|TANGENT|TEXCOORD_\d+|COLOR_\d+)$/;
  const meshes = (json.meshes ?? []).map((m) => ({
    ...m,
    primitives: m.primitives.map((p) => {
      if (p.extensions && Object.keys(p.extensions).length) throw new Error(`${name}: primitive extensions (${Object.keys(p.extensions)}) are not handled`);
      const attributes = {};
      for (const [sem, idx] of Object.entries(p.attributes)) if (KEEP.test(sem)) attributes[sem] = add(idx, false);
      const out = { attributes, mode: p.mode ?? 4 };
      if (p.indices !== undefined) out.indices = add(p.indices, true);
      if (p.material !== undefined) out.material = p.material;
      return out;
    }),
  }));

  // Which material slots use each texture decides its colour space (as hangar/tools/ktx2-textures.mjs did).
  const srgbTextures = new Set(), linearTextures = new Set();
  for (const mat of json.materials ?? []) {
    for (const ext of Object.keys(mat.extensions ?? {})) throw new Error(`${name}: material extension ${ext} is not handled`);
    const infos = [[mat.pbrMetallicRoughness?.baseColorTexture, srgbTextures], [mat.emissiveTexture, srgbTextures],
      [mat.normalTexture, linearTextures], [mat.occlusionTexture, linearTextures], [mat.pbrMetallicRoughness?.metallicRoughnessTexture, linearTextures]];
    for (const [info, set] of infos) {
      if (!info) continue;
      if (info.extensions && Object.keys(info.extensions).length) throw new Error(`${name}: texture-info extensions (${Object.keys(info.extensions)}) are not handled`);
      set.add(info.index);
    }
  }
  const imageSrgb = new Map();
  const textures = (json.textures ?? []).map((t, i) => {
    const source = t.extensions?.KHR_texture_basisu?.source ?? t.source;
    const srgb = srgbTextures.has(i);
    if (srgb && linearTextures.has(i)) throw new Error(`${name}: texture ${i} is used both as colour and as data`);
    if (imageSrgb.has(source) && imageSrgb.get(source) !== srgb) throw new Error(`${name}: image ${source} is used both as colour and as data`);
    imageSrgb.set(source, srgb);
    const out = { source };
    if (t.sampler !== undefined) out.sampler = t.sampler;
    return out;
  });
  const outTextures = [];
  const images = (json.images ?? []).map((im, i) => {
    if (im.mimeType !== 'image/ktx2' || im.bufferView === undefined) throw new Error(`${name}: image ${i} is not an embedded KTX2`);
    const file = `${name}.${i}.tex`;
    outTextures.push({ name: file, ktx2: viewBytes[im.bufferView].data, srgb: imageSrgb.get(i) ?? false });
    return { name: im.name, uri: file };
  });

  const out = { asset: { version: '2.0', generator: 'hangar/swift/tools/prepare-assets.mjs' } };
  for (const k of ['scene', 'scenes', 'nodes', 'materials', 'samplers']) if (json[k] !== undefined) out[k] = json[k];
  Object.assign(out, { meshes, textures, images, accessors, bufferViews, buffers: [{ byteLength: length }] });

  let jsonBuf = Buffer.from(JSON.stringify(out), 'utf8');
  if (jsonBuf.length % 4) jsonBuf = Buffer.concat([jsonBuf, Buffer.alloc(4 - (jsonBuf.length % 4), 0x20)]);
  let binBuf = Buffer.concat(chunks);
  if (binBuf.length % 4) binBuf = Buffer.concat([binBuf, Buffer.alloc(4 - (binBuf.length % 4))]);
  const header = Buffer.alloc(12), jh = Buffer.alloc(8), bh = Buffer.alloc(8);
  header.writeUInt32LE(0x46546c67, 0); header.writeUInt32LE(2, 4); header.writeUInt32LE(12 + 8 + jsonBuf.length + 8 + binBuf.length, 8);
  jh.writeUInt32LE(jsonBuf.length, 0); jh.writeUInt32LE(0x4e4f534a, 4);
  bh.writeUInt32LE(binBuf.length, 0); bh.writeUInt32LE(0x004e4942, 4);
  return { glb: Buffer.concat([header, jh, jsonBuf, bh, binBuf]), textures: outTextures };
}

// ---------------------------------------------------------------------------------------------------------
// The job list

/** Manifest path `assets/materials/steel/color.ktx2` -> cache path `materials/steel/color.tex`. */
const cachePath = (p, ext) => p.replace(/^assets\//, '').replace(/\.[^.]+$/, ext);

function jobList(manifest) {
  const jobs = [];
  for (const [tag, m] of Object.entries(manifest.materials ?? {})) {
    for (const [map, path] of Object.entries(m.maps ?? {})) {
      jobs.push({ kind: 'texture', label: `${tag}.${map}`, src: path, out: cachePath(path, '.tex'), srgb: map === 'color', target: map === 'height' ? EAC_R11 : ASTC_4x4 });
    }
  }
  for (const [name, m] of Object.entries(manifest.images ?? {})) {
    if (name === 'milkyway') continue; // assets/sky/tools/prepare-macos.sh makes the shared copy
    jobs.push({ kind: 'texture', label: `image.${name}`, src: m.file, out: cachePath(m.file, '.tex'), srgb: !m.linear, target: ASTC_4x4 });
  }
  for (const [name, m] of Object.entries(manifest.models ?? {})) {
    jobs.push({ kind: 'model', label: name, src: m.file, out: cachePath(m.file, '.glb') });
  }
  return jobs;
}

async function runJob(job, basisDir, meshoptPath, outDir) {
  const b = await basis(basisDir);
  const bytes = new Uint8Array(readFileSync(join(htmlDir, job.src)));
  const dst = join(outDir, job.out);
  if (job.kind === 'texture') {
    const t = transcode(b, bytes, job);
    writeAtomic(dst, t.data);
    return `${job.out}: ${t.w} x ${t.h}, ${t.levels} levels, ${FORMAT[job.target].name}${job.srgb ? ', sRGB' : ''}`;
  }
  const base = job.out.replace(/^.*\//, '').replace(/\.glb$/, '');
  const { glb, textures } = await repackModel(bytes, base, meshoptPath);
  const notes = [];
  for (const t of textures) {
    const r = transcode(b, t.ktx2, { srgb: t.srgb, target: ASTC_4x4, label: `${job.label}/${t.name}` });
    writeAtomic(join(dirname(dst), t.name), r.data);
    notes.push(`${t.name} ${r.w} x ${r.h}${t.srgb ? ' sRGB' : ''}`);
  }
  writeAtomic(dst, glb); // last: its presence says the model's textures are all there
  return `${job.out}: plain GLB, ${(glb.length / 1024).toFixed(0)} KB; ${notes.join(', ')}`;
}

// ---------------------------------------------------------------------------------------------------------

if (process.argv[2] === '--worker') {
  const [basisDir, meshoptPath, outDir] = process.argv.slice(3);
  process.on('message', async (job) => {
    try { process.send({ ok: true, note: await runJob(job, basisDir, meshoptPath, outDir) }); }
    catch (err) { process.send({ ok: false, note: String(err?.message ?? err) }); }
  });
  process.send({ ready: true });
} else {
  const args = process.argv.slice(2);
  const flag = (name) => { const i = args.indexOf(name); return i < 0 ? null : args.splice(i, 2)[1]; };
  const nJobs = Number(flag('--jobs')) || Math.min(6, availableParallelism());
  const force = args.includes('--force');
  const [basisDir, meshoptPath, outDir] = args.filter((a) => !a.startsWith('--')).map((a) => resolve(a));
  if (!basisDir || !meshoptPath || !outDir) { console.error('usage: prepare-assets.mjs <basis_transcoder dir> <meshopt_decoder.mjs> <out dir> [--jobs N] [--force]'); process.exit(2); }

  const manifest = JSON.parse(readFileSync(join(htmlDir, 'assets/manifest.json'), 'utf8'));
  const toolTime = statSync(self).mtimeMs;
  const stale = (job) => {
    const dst = join(outDir, job.out);
    if (force || !existsSync(dst)) return true;
    const t = statSync(dst).mtimeMs;
    return t < statSync(join(htmlDir, job.src)).mtimeMs || t < toolTime;
  };
  const all = jobList(manifest);
  // Biggest first, so the 8K maps don't end up alone at the tail.
  const todo = all.filter(stale).sort((a, b) => statSync(join(htmlDir, b.src)).size - statSync(join(htmlDir, a.src)).size);
  if (!todo.length) { console.log(`Hangar assets: ${all.length} files up to date in ${outDir}`); process.exit(0); }
  console.log(`Hangar assets: transcoding ${todo.length} of ${all.length} files into ${outDir} (${Math.min(nJobs, todo.length)} at a time)`);
  let failed = 0, next = 0, running = 0;
  await new Promise((done) => {
    const workers = Array.from({ length: Math.min(nJobs, todo.length) }, () => fork(self, ['--worker', basisDir, meshoptPath, outDir]));
    for (const w of workers) {
      w.on('message', (m) => {
        if (!m.ready) { running--; if (m.ok) console.log(`  ${m.note}`); else { failed++; console.error(`  FAILED ${m.note}`); } }
        if (next < todo.length) { running++; w.send(todo[next++]); }
        else { w.kill(); if (running === 0) done(); }
      });
      w.on('error', (err) => { console.error(err); failed++; done(); });
    }
  });
  if (failed) { console.error(`Hangar assets: ${failed} file(s) failed`); process.exit(1); }
  console.log('Hangar assets: done');
}
