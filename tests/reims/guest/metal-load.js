/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
// Metal compute load through the ObjC bridge, shader compiled from source at run time.
// usage: osascript -l JavaScript metal-load.js [seconds] [MB per buffer]
// JXA cannot pick setBuffer:offset:atIndex: (a shorter selector shares its name), and setBuffers:offsets:withRange:
// with JS arrays crashes osascript, so the buffers' GPU addresses go to the kernel as constant bytes and
// useResource marks them resident.
// Each pass writes o[i] = f(i % 1000) into two buffers (64 dependent FMAs per element); after the run, sampled
// elements of both buffers are compared with the same recurrence on the CPU. Prints passes, GB/s, mismatches.
ObjC.import('Metal'); ObjC.import('Foundation');
function f32(x) { return Math.fround(x); }
function ref(v) { let x = f32(v); for (let k = 0; k < 64; k++) x = f32(f32(x * f32(0.999)) + f32(0.5)); return x; }
function le64(addr) { let a = BigInt(addr), b = []; for (let i = 0; i < 8; i++) { b.push(Number(a & 0xffn)); a >>= 8n; } return b; }
function run(argv) {
  const secs = parseInt(argv[0] || '60'), mb = parseInt(argv[1] || '256');
  const n = (mb * 1024 * 1024) / 4, bytes = n * 4;
  const dev = $.MTLCreateSystemDefaultDevice();
  if (dev.isNil()) throw new Error('no Metal device');
  console.log('device: ' + ObjC.unwrap(dev.name));
  const src = `
#include <metal_stdlib>
using namespace metal;
kernel void work(constant ulong2& p [[buffer(0)]], uint i [[thread_position_in_grid]]) {
  device float* a = (device float*)p.x; device float* b = (device float*)p.y;
  float x = float(i % 1000);
  for (int k = 0; k < 64; k++) x = fma(x, 0.999f, 0.5f);
  a[i] = x; b[i] = x + 1.0f;
}`;
  const err = Ref();
  const lib = dev.newLibraryWithSourceOptionsError($(src), $.MTLCompileOptions.alloc.init, err);
  if (lib.isNil()) throw new Error('compile failed: ' + ObjC.unwrap(err[0].localizedDescription));
  const pso = dev.newComputePipelineStateWithFunctionError(lib.newFunctionWithName($('work')), err);
  if (pso.isNil()) throw new Error('pipeline failed');
  const A = dev.newBufferWithLengthOptions(bytes, $.MTLResourceStorageModeShared);
  const B = dev.newBufferWithLengthOptions(bytes, $.MTLResourceStorageModeShared);
  const raw = le64(A.gpuAddress).concat(le64(B.gpuAddress));
  const data = $.NSData.alloc.initWithBase64EncodedStringOptions($(btoaBytes(raw)), 0);
  const q = dev.newCommandQueue;
  console.log('buffers: 2 x ' + mb + ' MB, kernel compiled from source');
  const t0 = Date.now(); let passes = 0;
  while ((Date.now() - t0) / 1000 < secs) {
    const cb = q.commandBuffer; const enc = cb.computeCommandEncoder;
    enc.setComputePipelineState(pso);
    enc.setBytesLengthAtIndex(data.bytes, 16, 0);
    enc.useResourceUsage(A, $.MTLResourceUsageWrite); enc.useResourceUsage(B, $.MTLResourceUsageWrite);
    const tg = 256; // pso.maxTotalThreadsPerThreadgroup reads as 0 through the bridge here (see NOTES.md)
    enc.dispatchThreadsThreadsPerThreadgroup($.MTLSizeMake(n, 1, 1), $.MTLSizeMake(tg, 1, 1));
    enc.endEncoding; cb.commit; cb.waitUntilCompleted; passes++;
    if (cb.status != $.MTLCommandBufferStatusCompleted) throw new Error('command buffer status ' + cb.status);
  }
  const dt = (Date.now() - t0) / 1000;
  let bad = 0, checked = 0;
  for (const [buf, add] of [[A, 0], [B, 1]]) {
    for (const idx of [0, 1, 999, 1000, 12345, 7654321, n - 1, n >> 1]) {
      if (idx >= n) continue;
      const d = $.NSData.dataWithBytesNoCopyLengthFreeWhenDone(buf.contents, bytes, false);
      const b64 = ObjC.unwrap(d.subdataWithRange({location: idx * 4, length: 4}).base64EncodedStringWithOptions(0));
      const bs = atobBytes(b64); const dv = new DataView(new Uint8Array(bs).buffer);
      const got = dv.getFloat32(0, true), want = f32(ref(idx % 1000) + add);
      checked++; if (Math.abs(got - want) > 1e-3 * Math.abs(want)) { bad++; console.log('mismatch at ' + idx + ': ' + got + ' vs ' + want); }
    }
  }
  return JSON.stringify({passes: passes, seconds: +dt.toFixed(1), GBps: +(passes * bytes * 2 / dt / 1e9).toFixed(2), checked: checked, mismatches: bad});
}
const B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
function btoaBytes(a) { let o = ''; for (let i = 0; i < a.length; i += 3) { const x = (a[i] << 16) | ((a[i+1] || 0) << 8) | (a[i+2] || 0); o += B64[x >> 18] + B64[(x >> 12) & 63] + (i + 1 < a.length ? B64[(x >> 6) & 63] : '=') + (i + 2 < a.length ? B64[x & 63] : '='); } return o; }
function atobBytes(s) { const o = []; for (let i = 0; i < s.length; i += 4) { const c = [0,1,2,3].map(k => s[i+k] == '=' ? 0 : B64.indexOf(s[i+k])); const x = (c[0] << 18) | (c[1] << 12) | (c[2] << 6) | c[3]; o.push((x >> 16) & 255, (x >> 8) & 255, x & 255); } return o; }
