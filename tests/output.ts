import { type Image, type OutputOptions } from "../src/js/index.js";
import { type ByteStream } from "./bytes.ts";
// Consume the public pipeline completely, including errors on later pulls.
export async function outputBytes(
  image: Image,
  input: ByteStream,
  options: Partial<OutputOptions> = {},
) {
  const result = await image.input(input).output({ format: "webp", ...options });
  return new Response(result).bytes();
}
