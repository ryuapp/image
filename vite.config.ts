import { writeFile } from "node:fs/promises";
import { basename } from "node:path";

import { cloudflare } from "@cloudflare/vite-plugin";
import { cloudflareTest } from "@cloudflare/vitest-plugin";
import { $ } from "dax";
import { defineConfig, normalizePath } from "vite-plus";

import { compatibilityDate } from "./cloudflare.config.ts";
import pkg from "./package.json" with { type: "json" };

const compiler = "./src/waz/zig-out/bin/waz" + (process.platform === "win32" ? ".exe" : "");

async function runInstrumentation(mode: string, args: string[]) {
  if (mode !== "asan" && mode !== "loops" && mode !== "coverage")
    throw new Error("Unknown test mode");
  const name = mode === "coverage" ? "probes" : mode;
  const env = "WAT_" + mode.toUpperCase();
  const output = "dist/wat-" + name + ".wasm";
  const flag = "--" + mode;
  await $`${compiler} test src/wasm/image.waz --test-no-exec ${flag} -o ${output}`;
  const run = mode === "asan" ? "1" : crypto.randomUUID();
  const dir = $.path("dist/wat-hits").join(run);
  if (mode !== "asan") await dir.ensureDir();
  const strict = mode === "loops" ? "--loops-100" : "--branches-100";
  try {
    await $`vp test run ${args.filter((arg) => arg !== strict)}`.env(env, run);
    const report = mode === "asan" ? [] : ["--hits-dir", dir.toString(), "--report-dir", "dist"];
    if (mode !== "asan" && args.includes(strict)) report.push("--strict");
    await $`${compiler} test ${flag} ${report}`;
  } finally {
    if (mode !== "asan") await dir.remove({ recursive: true });
  }
}

if (import.meta.main) {
  const [mode, ...args] = process.argv.slice(2);
  await runInstrumentation(mode, args);
}

const wasmOutput = "waz-out/image.wasm";
const wasmImport = `../../${wasmOutput}`;
const packageDir = pkg.publishConfig.directory;

async function writePackageManifest() {
  const { name, version, description, license, type } = pkg;
  const manifest = {
    name,
    version,
    private: pkg.private,
    description,
    license,
    // Explicitly include image.wasm even though Git ignores generated Wasm.
    files: pkg.files.map((file) => basename(file)),
    type,
    types: "./index.d.ts",
    exports: { ".": { types: "./index.d.ts", import: "./index.js" } },
  };
  await writeFile(`${packageDir}/package.json`, JSON.stringify(manifest, null, 2) + "\n");
}

async function buildReleaseWasm() {
  await $`mise run build:release`;
}

async function buildDevWasm() {
  await $`mise build`;
  if (process.env.VITEST)
    await $`${compiler} test src/wasm/image.waz --test-no-exec -o dist/wat-unit.wasm`;
}

const coverageRun = process.env.WAT_COVERAGE;
const asan = process.env.WAT_ASAN === "1";
const loops = process.env.WAT_LOOPS;
const hitRun = coverageRun || loops;
if ([asan, coverageRun, loops].filter(Boolean).length > 1)
  throw new Error("Run WAT instrumentation modes separately");
export default defineConfig({
  resolve: {
    // Route Vite's source imports to the runtime's CompiledWasm loader.
    alias: [{ find: /\.wasm\?source$/, replacement: ".wasm" }],
  },
  server: {
    watch: {
      ignored: ["**/src/waz/**/.zig-cache/**", "**/src/waz/zig-pkg/**", "**/src/waz/**/zig-out/**"],
    },
  },
  run: {
    cache: { tasks: false },
    tasks: {
      build: "mise build",
      fmt: "vp fmt --write",
      "fmt:check": "vp fmt --check",
      lint: "vp lint --deny-warnings",
      "lint:fix": "vp lint --fix --deny-warnings",
      typecheck: "vp check --no-fmt --no-lint",
      check: "vp check --deny-warnings",
      test: { command: "vp test run", dependsOn: ["test:wat", "typecheck"] },
      "test:wat": { command: compiler + " test", dependsOn: ["build"] },
      "test:asan": { command: "vp exec node vite.config.ts asan", dependsOn: ["build"] },
      "test:loops": { command: "vp exec node vite.config.ts loops", dependsOn: ["build"] },
      "coverage:wat": { command: "vp exec node vite.config.ts coverage", dependsOn: ["build"] },
      "test:fuzz": { command: "vp test run tests/fuzz.test.ts", dependsOn: ["build"] },
      "test:memory": { command: "vp exec node tests/memory.ts", dependsOn: ["build"] },
      "test:memory:limit": { command: "vp exec node tests/memory-limit.ts", dependsOn: ["build"] },
      dev: "vp exec cf dev",
      "build:worker": "vp exec cf build",
      deploy: "vp exec cf deploy",
    },
  },
  pack: {
    entry: ["src/js/index.js"],
    outDir: packageDir,
    platform: "neutral",
    target: "esnext",
    dts: false,
    // Keep the package's module labels stable across the bindings directory move.
    plugins: [
      {
        name: "image-package-wasm",
        resolveId(id) {
          if (id === wasmImport) return { id: "./image.wasm", external: true };
        },
      },
      {
        name: "image-package-labels",
        renderChunk(code) {
          return code.replace(/^\/\/ src\/js\/(?=[\w.-]+\.js$)/gm, "// src/");
        },
      },
    ],
    hooks: { "build:prepare": buildReleaseWasm, "build:done": writePackageManifest },
    copy: ["src/js/index.d.ts", wasmOutput, "LICENSE", "NOTICE.md", "README.md"],
  },
  fmt: {
    ignorePatterns: [
      "pnpm-lock.yaml",
      "NOTICE.md",
      "src/waz/**",
      "dist/**",
      ".cloudflare/**",
      "node_modules/**",
    ],
    printWidth: 100,
    tabWidth: 2,
    useTabs: false,
    semi: true,
    singleQuote: false,
    trailingComma: "all",
    endOfLine: "lf",
    sortImports: {},
    sortPackageJson: true,
  },
  lint: {
    ignorePatterns: ["dist/**", ".cloudflare/**", "node_modules/**"],
    plugins: ["typescript", "unicorn", "oxc", "import"],
    categories: { correctness: "error", suspicious: "error", perf: "error" },
    rules: {
      "no-await-in-loop": "off",
      "typescript/consistent-return": "off",
      "no-unused-vars": [
        "error",
        { args: "all", argsIgnorePattern: "^_", varsIgnorePattern: "^_", ignoreRestSiblings: true },
      ],
      eqeqeq: ["error", "always", { null: "ignore" }],
      "no-var": "error",
      "prefer-const": ["error", { destructuring: "all" }],
      "no-eval": "error",
      "no-implied-eval": "error",
      "no-throw-literal": "error",
      "no-debugger": "error",
      "no-duplicate-imports": "error",
      "typescript/no-explicit-any": "error",
      "typescript/no-floating-promises": "error",
      "typescript/no-misused-promises": "error",
      "typescript/consistent-type-imports": "error",
      "typescript/ban-ts-comment": "error",
      "typescript/no-non-null-assertion": "error",
      "import/no-self-import": "error",
      "import/no-duplicates": "error",
    },
    overrides: [
      {
        files: ["tests/**/*.ts"],
        rules: { "unicorn/no-useless-spread": "off", "unicorn/consistent-function-scoping": "off" },
      },
      {
        files: ["src/js/**/*.js"],
        rules: {
          "no-console": "error",
          "no-restricted-imports": ["error", { patterns: ["node:*"] }],
        },
      },
    ],
    options: { typeAware: true, typeCheck: true, reportUnusedDisableDirectives: "error" },
  },
  test: {
    include: [
      "tests/**/*.test.ts",
      ...(asan ? ["tests/asan.cases.ts"] : []),
      ...(loops ? ["tests/loops.cases.ts"] : []),
    ],
    testTimeout: 120000,
    setupFiles: loops
      ? ["tests/loops.setup.ts"]
      : asan
        ? ["tests/asan.setup.ts"]
        : coverageRun
          ? ["tests/wat-coverage.ts"]
          : [],
  },
  plugins: [
    {
      name: "image-wasm",
      enforce: "pre",
      async buildStart() {
        if (this.environment.mode === "build" && this.environment.name === "ssr")
          await buildReleaseWasm();
      },
      async configureServer(server) {
        await buildDevWasm();
        let pending = Promise.resolve();
        server.watcher.on("all", (event, path) => {
          if (!["add", "change", "unlink"].includes(event)) return;
          const file = normalizePath(path);
          const root = server.config.root;
          if (
            !file.startsWith(root + "/src/wasm/") &&
            !file.startsWith(root + "/src/waz/src/") &&
            !file.startsWith(root + "/src/waz/runtime/") &&
            !["build.waz", "mise.toml", "src/waz/build.zig", "src/waz/build.zig.zon"].some(
              (input) => file === root + "/" + input,
            )
          )
            return;
          pending = pending.then(buildDevWasm).catch((error: unknown) => {
            server.config.logger.error(
              error instanceof Error ? error.message : "Wasm build failed",
            );
          });
        });
      },
    },
    process.env.VITEST
      ? cloudflareTest({
          miniflare: {
            bindings: {
              ...Object.fromEntries(
                Object.entries(process.env).filter(([key]) =>
                  ["ORACLE_SEED", "ORACLE_PATH", "ORACLE_PROPERTY", "ORACLE_UNIT"].includes(key),
                ),
              ),
              DIFFERENTIAL: process.env.DIFFERENTIAL ?? "0",
              DIFFERENTIAL_SEED: process.env.DIFFERENTIAL_SEED ?? "491927",
              LARGE_VERIFY: process.env.LARGE_VERIFY ?? "0",
            },
            async outboundService(request) {
              const { Response } = await import("miniflare");
              const url = new URL(request.url);
              if (
                hitRun &&
                request.method === "POST" &&
                url.href === "https://coverage.test/hits"
              ) {
                const hits = new Uint8Array(await request.arrayBuffer());
                await $.path("dist/wat-hits").join(hitRun, crypto.randomUUID()).write(hits);
                return new Response(null, { status: 204 });
              }
              throw new Error("Unexpected test request: " + request.url);
            },
            modulesRules: [{ type: "CompiledWasm", include: ["**/*.wasm"] }],
            compatibilityDate,
            compatibilityFlags: ["nodejs_compat"],
          },
        })
      : cloudflare(),
  ],
});
