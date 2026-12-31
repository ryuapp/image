import { expect, test } from "vite-plus/test";

import imageModule from "../src/js/module.js";
import { checkedInstance, poison } from "./asan.ts";
import { createCodec } from "./codec.ts";

test("the codec factory gets a checked instance without changing the production module", () => {
  expect(WebAssembly.Module.exports(imageModule).some((e) => e.name === "__shadow")).toBe(false);
  expect(Reflect.get(createCodec(), "__shadow")).toBeInstanceOf(WebAssembly.Memory);
});

function fixture() {
  const faults: string[] = [];
  const instance = checkedInstance(WebAssembly.Instance, (m) => faults.push(m));
  const { memory } = instance.exports;
  if (!(memory instanceof WebAssembly.Memory)) throw new Error("No memory");
  function call(name: string, ...args: number[]) {
    const fn = instance.exports[name];
    if (typeof fn !== "function") throw new Error(name);
    return fn(...args);
  }
  return { instance, memory, call, faults };
}
test("ASan checks offsets without wrapping and reports the WAT location", () => {
  const { call, faults } = fixture();
  expect(() => call("probeRead", -2)).toThrow(/READ 4 bytes at 4294967297/);
  expect(faults[0]).toMatch(/asan-fixtures.wat:\d+ probeRead i32.load offset=3/);
});
test("ASan checks the reservation within the last physical page", () => {
  const { call, memory } = fixture();
  call("prepare", 40000);
  const limit = 32768 + 40000 + 64;
  expect(memory.buffer.byteLength).toBeGreaterThan(limit);
  call("probeStore", limit - 16);
  expect(() => call("probeStore", limit - 15)).toThrow(/WRITE 16.*reservation/);
});
test("ASan tracks individual bytes and detects reads after release", () => {
  const { call, instance, memory } = fixture();
  const p = 33001;
  const view = new Uint8Array(memory.buffer, p, 17);
  poison(instance, p + 15, 1);
  expect(() => call("probeStore", p)).toThrow(/WRITE 16.*poisoned/);
  expect([...view]).toEqual(Array(17).fill(0));
  poison(instance, p + 15, 1, false);
  call("probeStore", p);
  expect(call("probeRead", p - 3)).toBe(1);
  poison(instance, p, 16);
  expect(() => call("probeRead", p - 3)).toThrow(/READ 4.*poisoned/);
});
test("ASan inspects both sides of bulk copies, including interior redzones", () => {
  const { call, instance, memory } = fixture();
  poison(instance, 431, 1);
  call("probeFill", 431, 0);
  expect(() => call("probeCopy", 900, 400, 80)).toThrow(/READ 80.*poisoned/);
  expect(() => call("probeCopy", 400, 900, 80)).toThrow(/WRITE 80.*poisoned/);
  expect(() => call("probeFill", 400, 80)).toThrow(/WRITE 80.*poisoned/);
  expect(new Uint8Array(memory.buffer)[400]).toBe(0);
});
test("ASan catches a buffer overread inside an otherwise live allocation", () => {
  const { call } = fixture();
  expect(() => call("probeBuffer", 32768, 5)).toThrow(/READ 4.*buffer.*asan-fixtures.wat/);
  call("probeBuffer", 32768, 8);
});
test("PNG channel detection rejects a partial pixel before reading it", () => {
  const { call, faults } = fixture();
  expect(() => call("pngChannels", 32768, 5)).toThrow(WebAssembly.RuntimeError);
  expect(faults).toHaveLength(0);
  call("pngChannels", 32768, 8);
});
test("ASan detects poisoned bytes in real SIMD loads, isolated per instance", () => {
  const { call, instance } = fixture();
  poison(instance, 32783, 1);
  expect(() => call("pngChannels", 32768, 16)).toThrow(/READ 16.*png\/pack.wat/);
  fixture().call("pngChannels", 32768, 16);
});
test("VP8L arena rewind invalidates the unreclaimed tail", () => {
  const { call } = fixture();
  call("probeRelease", 32768);
  call("probeArena", 32772);
  expect(() => call("probeArena", 32773)).toThrow(/released arena/);
});
