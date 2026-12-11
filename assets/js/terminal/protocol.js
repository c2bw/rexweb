/**
 * `rexweb.terminal.v1` binary envelope decoder and control message validator.
 *
 * Binary frame layout (Server -> Browser):
 *   byte 0     : frame type (0x01 = snapshot chunk, 0x02 = live VT output)
 *   bytes 1..8 : unsigned 64-bit big-endian sequence number (decoded as BigInt)
 *   bytes 9..N : payload bytes
 */

export const FRAME_SNAPSHOT = 0x01;
export const FRAME_OUTPUT = 0x02;
export const HEADER_BYTES = 9;
export const MAX_SNAPSHOT_BYTES = 8 * 1024 * 1024;
export const MAX_OUTPUT_BYTES = 256 * 1024;
const MAX_SEQUENCE = (1n << 64n) - 1n;

export function parseSequence(value) {
  if (typeof value !== "string" || !/^[1-9][0-9]{0,19}$/.test(value)) return null;
  const sequence = BigInt(value);
  return sequence <= MAX_SEQUENCE ? sequence : null;
}

export function decodeBinaryFrame(arrayBuffer) {
  if (!(arrayBuffer instanceof ArrayBuffer) || arrayBuffer.byteLength <= HEADER_BYTES) {
    throw new Error("Truncated binary terminal frame");
  }

  const view = new DataView(arrayBuffer);
  const frameType = view.getUint8(0);
  if (frameType !== FRAME_SNAPSHOT && frameType !== FRAME_OUTPUT) {
    throw new Error(`Unknown binary frame type: 0x${frameType.toString(16)}`);
  }

  const seq = view.getBigUint64(1, false);
  const payload = new Uint8Array(arrayBuffer, HEADER_BYTES);
  return { frameType, seq, payload };
}

export function concatUint8Arrays(chunks, totalBytes) {
  const merged = new Uint8Array(totalBytes);
  let offset = 0;
  for (const chunk of chunks) {
    merged.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return merged;
}

export function parseControlMessage(rawText) {
  let msg;
  try {
    msg = JSON.parse(rawText);
  } catch {
    return null;
  }
  if (!msg || typeof msg !== "object" || typeof msg.type !== "string") {
    return null;
  }
  return msg;
}
