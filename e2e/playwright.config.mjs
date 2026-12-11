import { defineConfig } from "../assets/node_modules/@playwright/test/index.mjs";

const mode = process.env.REXWEB_E2E_MODE;
if (!process.env.REXWEB_E2E_URL) throw new Error("Use node e2e/run.mjs");

const benchmark = mode === "offline" && process.env.REXWEB_E2E_BENCHMARK === "1";
const restarts = mode === "live" && process.env.REXWEB_E2E_RESTARTS === "1";

export default defineConfig({
  testMatch: benchmark ? "**/benchmark.spec.mjs" : restarts ? "**/recovery.spec.mjs" : `**/${mode}.spec.mjs`,
  outputDir: `../tmp/playwright/${mode}-${new URL(process.env.REXWEB_E2E_URL).port}`,
  workers: 1,
  timeout: 45_000,
  reporter: "line",
  use: {
    baseURL: process.env.REXWEB_E2E_URL,
    trace: "off",
    screenshot: "off",
    video: "off",
    viewport: { width: 1280, height: 900 },
  },
  projects: (mode === "release" || benchmark || restarts ? ["chromium"] : ["chromium", "firefox", "webkit"])
    .map((browserName) => ({ name: browserName, use: { browserName } }))
    .concat(mode === "live" && process.env.REXWEB_TEST_CHROME === "1"
      ? [{ name: "chrome", use: { browserName: "chromium", channel: "chrome" } }]
      : []),
});
