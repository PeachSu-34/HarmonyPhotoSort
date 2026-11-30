// Some media-provider copies clear EXIF InteroperabilityVersion. It describes the
// interoperability format, not image content. No other metadata or image bytes are normalized.
function ifdEntry(data: Uint8Array, base: number, end: number, relative: number,
  little: boolean, tag: number, type: number, count: number): number {
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const start = base + relative;
  if (!Number.isSafeInteger(start) || relative < 8 || start + 2 > end) {
    return -1;
  }
  const entries = view.getUint16(start, little);
  if (start + 2 + entries * 12 + 4 > end) {
    return -1;
  }
  let found = -1;
  for (let index = 0; index < entries; index++) {
    const entry = start + 2 + index * 12;
    if (view.getUint16(entry, little) === tag) {
      if (found >= 0 || view.getUint16(entry + 2, little) !== type ||
        view.getUint32(entry + 4, little) !== count) {
        return -1;
      }
      found = entry;
    }
  }
  return found;
}

export function cameraInteropVersionOffset(data: Uint8Array): number {
  if (data.length < 4 || data[0] !== 0xFF || data[1] !== 0xD8) {
    return -1;
  }
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  let position = 2;
  while (position + 4 <= data.length) {
    if (data[position] !== 0xFF || data[position + 1] === 0xDA || data[position + 1] === 0xD9) {
      return -1;
    }
    const length = view.getUint16(position + 2);
    const end = position + 2 + length;
    if (length < 2 || end > data.length) {
      return -1;
    }
    if (data[position + 1] === 0xE1 && length >= 16 &&
      data[position + 4] === 0x45 && data[position + 5] === 0x78 && data[position + 6] === 0x69 &&
      data[position + 7] === 0x66 && data[position + 8] === 0 && data[position + 9] === 0) {
      const base = position + 10;
      const little = data[base] === 0x49 && data[base + 1] === 0x49;
      if (!little && !(data[base] === 0x4D && data[base + 1] === 0x4D)) {
        return -1;
      }
      if (view.getUint16(base + 2, little) !== 42) {
        return -1;
      }
      const exif = ifdEntry(data, base, end, view.getUint32(base + 4, little), little, 0x8769, 4, 1);
      if (exif < 0) {
        return -1;
      }
      const interop = ifdEntry(data, base, end, view.getUint32(exif + 8, little), little, 0xA005, 4, 1);
      if (interop < 0) {
        return -1;
      }
      const version = ifdEntry(data, base, end, view.getUint32(interop + 8, little), little, 2, 7, 4);
      if (version < 0) {
        return -1;
      }
      const offset = version + 8;
      const zero = data[offset] === 0 && data[offset + 1] === 0 && data[offset + 2] === 0 && data[offset + 3] === 0;
      const standard = data[offset] === 0x30 && data[offset + 1] === 0x31 &&
        data[offset + 2] === 0x30 && data[offset + 3] === 0x30;
      return zero || standard ? offset : -1;
    }
    position = end;
  }
  return -1;
}
