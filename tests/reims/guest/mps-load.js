/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
// GPU load through Metal Performance Shaders from JXA: C = A x B on N x N float matrices, A and B all ones, so every
// element of C must be exactly N. Three buffers of N*N*4 bytes (N=6144: 151 MB each, 453 MB in all).
// usage: osascript -l JavaScript mps-load.js [seconds] [N]
ObjC.import('Metal'); ObjC.import('MetalPerformanceShaders'); ObjC.import('Foundation');
const B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
function atobBytes(s) { const o = []; for (let i = 0; i < s.length; i += 4) { const c = [0,1,2,3].map(k => s[i+k] == '=' ? 0 : B64.indexOf(s[i+k])); const x = (c[0] << 18) | (c[1] << 12) | (c[2] << 6) | c[3]; o.push((x >> 16) & 255, (x >> 8) & 255, x & 255); } return o; }
function run(argv) {
  const secs = parseInt(argv[0] || '60'), N = parseInt(argv[1] || '6144'), bytes = N * N * 4;
  const dev = $.MTLCreateSystemDefaultDevice();
  console.log('device: ' + ObjC.unwrap(dev.name));
  // ones: 1 MB of 1.0f (00 00 80 3f), appended up to the size
  const one = $.NSData.alloc.initWithBase64EncodedStringOptions($('AACAPw==' .repeat(1)), 0);
  const chunk = $.NSMutableData.data; for (let i = 0; i < 262144; i++) { if (i == 0) chunk.appendData(one); else break; }
  const mb = $.NSMutableData.data; const row = $.NSMutableData.data;
  const rowPattern = $.NSData.alloc.initWithBase64EncodedStringOptions($('AACAP'.length ? 'AACAPwAAgD8AAIA/AACAPw==' : ''), 0); // 4 floats
  let blk = $.NSMutableData.dataWithData(rowPattern);
  while (blk.length < 1048576) blk.appendData($.NSData.dataWithData(blk));
  const all = $.NSMutableData.dataWithCapacity(bytes);
  while (all.length < bytes) all.appendData(blk);
  const mk = () => dev.newBufferWithBytesLengthOptions(all.bytes, bytes, $.MTLResourceStorageModeShared);
  const bA = mk(), bB = mk(), bC = dev.newBufferWithLengthOptions(bytes, $.MTLResourceStorageModeShared);
  console.log('buffers: 3 x ' + (bytes / 1048576).toFixed(0) + ' MB');
  const desc = $.MPSMatrixDescriptor.matrixDescriptorWithRowsColumnsRowBytesDataType(N, N, N * 4, 0x10000020 /* MPSDataTypeFloat32; the constant is not bridged */);
  const mA = $.MPSMatrix.alloc.initWithBufferDescriptor(bA, desc), mB = $.MPSMatrix.alloc.initWithBufferDescriptor(bB, desc), mC = $.MPSMatrix.alloc.initWithBufferDescriptor(bC, desc);
  const mm = $.MPSMatrixMultiplication.alloc.initWithDeviceTransposeLeftTransposeRightResultRowsResultColumnsInteriorColumnsAlphaBeta(dev, false, false, N, N, N, 1.0, 0.0);
  const q = dev.newCommandQueue;
  const t0 = Date.now(); let passes = 0;
  while ((Date.now() - t0) / 1000 < secs) {
    const cb = q.commandBuffer; mm.encodeToCommandBufferLeftMatrixRightMatrixResultMatrix(cb, mA, mB, mC);
    cb.commit; cb.waitUntilCompleted; passes++;
    if (cb.status != $.MTLCommandBufferStatusCompleted) throw new Error('command buffer status ' + cb.status);
  }
  const dt = (Date.now() - t0) / 1000, d = $.NSData.dataWithBytesNoCopyLengthFreeWhenDone(bC.contents, bytes, false);
  let bad = 0, checked = 0;
  for (const idx of [0, 1, N - 1, N, N * N / 2, N * N - 1, 777777 % (N * N), 12345678 % (N * N)]) {
    const b = atobBytes(ObjC.unwrap(d.subdataWithRange({location: idx * 4, length: 4}).base64EncodedStringWithOptions(0)));
    const v = new DataView(new Uint8Array(b).buffer).getFloat32(0, true); checked++;
    if (v != N) { bad++; console.log('mismatch at ' + idx + ': ' + v + ' want ' + N); }
  }
  return JSON.stringify({passes: passes, seconds: +dt.toFixed(1), GFLOPS: Math.round(passes * 2 * N * N * N / dt / 1e9), checked: checked, mismatches: bad});
}
