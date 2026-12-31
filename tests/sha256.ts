export async function sha256(data: Uint8Array<ArrayBuffer> | Uint8Array<ArrayBuffer>[]) {
  const bytes = Array.isArray(data) ? await new Blob(data).arrayBuffer() : data;
  return new Uint8Array(await crypto.subtle.digest("SHA-256", bytes)).toHex();
}
