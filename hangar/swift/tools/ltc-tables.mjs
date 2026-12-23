// Makes the macOS app's copy of the area lights' tables: three.js's LTC_MAT_1 and LTC_MAT_2 (the linearly
// transformed cosines fit of the GGX BRDF, Heitz et al. 2016; examples/jsm/lights/RectAreaLightTexturesLib.js,
// the version the web page loads) as raw little-endian float32: 64 x 64 x 4 values of table 1, then of table 2,
// rows in the order three.js uploads them (row 0 = v 0).
//
//   node hangar/swift/tools/ltc-tables.mjs <RectAreaLightTexturesLib.js> <out file>
import { readFileSync, writeFileSync } from 'node:fs';

const [src, out] = process.argv.slice(2);
if (!src || !out) { console.error('usage: ltc-tables.mjs <RectAreaLightTexturesLib.js> <out file>'); process.exit(2); }
const text = readFileSync(src, 'utf8');
const table = (name) => {
  const m = text.match(new RegExp(`const ${name} = \\[([^\\]]*)\\]`));
  if (!m) throw new Error(`${src}: ${name} not found`);
  const v = m[1].split(',').map((s) => Number(s.replace(/\s+/g, ''))); // "- 4.5e-07": the minus stands apart
  if (v.length !== 64 * 64 * 4 || v.some((x) => !Number.isFinite(x))) throw new Error(`${name}: expected ${64 * 64 * 4} numbers, got ${v.length}`);
  return v;
};
const all = new Float32Array([...table('LTC_MAT_1'), ...table('LTC_MAT_2')]);
writeFileSync(out, Buffer.from(all.buffer));
console.log(`${out}: 2 x 64 x 64 RGBA float32`);
