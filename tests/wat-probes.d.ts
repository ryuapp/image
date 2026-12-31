declare module "*wat-loops.wasm" {
  const module: WebAssembly.Module;
  export default module;
}
declare module "*wat-loops.wasm.json" {
  const sites: { sites: string[]; production: number };
  export default sites;
}
declare module "*wat-probes.wasm" {
  const module: WebAssembly.Module;
  export default module;
}
declare module "*wat-unit.wasm" {
  const module: WebAssembly.Module;
  export default module;
}
declare module "*wat-asan.wasm" {
  const module: WebAssembly.Module;
  export default module;
}
declare module "*wat-asan.wasm.json" {
  const sites: string[];
  export default sites;
}
