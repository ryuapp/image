import { inflate } from "./inflate.js";
import { orient } from "./transform.js";

async function readProfile(meta, codec) {
  const [request, n] = codec.profileRequest(
    meta.toneMapped,
    meta.parts?.length,
    meta.fields?.length,
    !!meta.icc,
  );
  if (!request) return;
  if (request === -2) return meta.icc;
  if (request === -1) {
    for (const [i, { tag, data }] of meta.parts.entries()) codec.profilePart(i, tag, data.length);
    const size = codec.iccOffsets(meta.parts.length);
    if (!size) return;
    const out = new Uint8Array(size);
    for (const { tag, data } of meta.parts) out.set(data, codec.profileOffset(tag));
    return out;
  }
  const field = meta.fields[request];
  const ptr = codec.input.value;
  new Uint8Array(codec.memory.buffer, ptr, n).set(field.subarray(0, n));
  const i = codec.profileStart(ptr, field.length);
  if (!i) return;
  for await (const bytes of inflate([field.subarray(i)], codec, true)) return bytes.slice();
}

export function hdrTables(meta, codec) {
  return profilePlan(codec, meta, 0, 0);
}
export async function colorProfile(meta, codec) {
  try {
    return await readProfile(meta, codec);
  } catch {
    // Ignore unreadable ancillary profiles.
  }
}

export async function applyMetadata(image, meta, codec) {
  const profile = await colorProfile(meta, codec);
  const span = codec.colorSpan(
    image.width,
    image.height,
    meta.toneMapped,
    meta.fields?.length,
    !!meta.cmyk,
    !!profile,
  );
  if (span) {
    const { data } = image;
    for (let i = 0; i < data.length; i += span)
      applyColors({ data: data.subarray(i, i + span) }, meta, codec, profile);
  }
  const n = meta.orientation;
  if (!codec.needsOrientation(n)) return image;
  return orient(codec, image, 0, undefined, n);
}

export function applyColors(image, meta, codec, bytes) {
  if (!codec.colorNeeded(meta.toneMapped, meta.fields?.length, !!meta.cmyk, !!bytes)) return;
  const { data } = image;
  for (;;) {
    const action = profilePlan(codec, meta, data.length, bytes?.length);
    if (!action) return;
    const pixels = new Uint8Array(codec.memory.buffer, codec.input.value, data.length);
    pixels.set(data);
    if (action === 2)
      new Uint8Array(codec.memory.buffer, codec.input.value + data.length, bytes.length).set(bytes);
    try {
      if (codec.colorRun(data.length, action === 2 ? bytes.length : 0)) {
        data.set(pixels);
        return;
      }
    } catch (error) {
      if (action !== 2) throw error;
    }
    bytes = undefined;
  }
}

function profilePlan(codec, { cmyk, fields }, size, icc) {
  const memory = new Uint8Array(codec.memory.buffer);
  function field(data, slot) {
    if (!data) return 0;
    const ptr = codec.colorSlot(slot, data.length);
    if (ptr > 0) memory.set(data, ptr);
    return ptr;
  }
  return codec.colorOpen(size, icc, !!cmyk, ...(fields?.map(field) ?? []));
}
