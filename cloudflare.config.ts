import { defineConfig } from "cf/config";

export const compatibilityDate = "2026-12-01";

export default defineConfig({
  worker: {
    name: "ryuapp-image",
    entrypoint: "src/js/worker.js",
    compatibilityDate,
  },
});
