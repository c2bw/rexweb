import { test, expect } from "../assets/node_modules/@playwright/test/index.mjs";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { performance } from "node:perf_hooks";
import { connected, host, login } from "./browser.mjs";

const samples = join(process.env.REXWEB_E2E_HOME, "samples.json");
const resources = async () => JSON.parse(await readFile(samples, "utf8"));
const select = (page, size) => page.getByRole("button", { name: `Benchmark ${size}`, exact: true }).click();

function percentiles(values) {
  const sorted = values.slice().sort((a, b) => a - b);
  const at = (p) => Math.round(sorted[Math.ceil(sorted.length * p) - 1] * 10) / 10;
  return { p50: at(0.5), p95: at(0.95), peak: at(1) };
}

async function settle() {
  await expect.poll(async () => (await resources()).sockets).toBe(0);
  await expect.poll(async () => (await resources()).bridges).toBe(0);
  return resources();
}

test("measures terminal startup, rendering and owned resource cleanup", async ({ browser }) => {
  test.setTimeout(240_000);
  const results = [];
  for (const panes of [1, 10, 25, 50]) {
    const baseline = await settle();
    const context = await browser.newContext();
    const page = await context.newPage();
    await page.setViewportSize({ width: 1920, height: 1080 });
    await page.addInitScript(() => {
      const NativeWebSocket = window.WebSocket;
      const frameToAck = [];
      window.rexwebBenchFrameToAck = frameToAck;
      window.WebSocket = class extends NativeWebSocket {
        constructor(...args) {
          super(...args);
          if (new URL(this.url).pathname !== "/ws/terminal") return;
          const received = new Map();
          this.addEventListener("message", ({ data }) => {
            if (!(data instanceof ArrayBuffer) || new Uint8Array(data)[0] !== 2) return;
            received.set(new DataView(data).getBigUint64(1).toString(), performance.now());
          });
          const send = this.send.bind(this);
          this.send = (data) => {
            if (typeof data === "string") {
              const { type, seq } = JSON.parse(data);
              if (type === "ack" && received.has(seq)) {
                if (frameToAck.length < 2048) frameToAck.push(performance.now() - received.get(seq));
                received.delete(seq);
              }
            }
            return send(data);
          };
        }
      };
    });
    const outputAck = [];
    let snapshotAcks = [];
    let start;
    page.on("websocket", (socket) => {
      if (new URL(socket.url()).pathname !== "/ws/terminal") return;
      const sent = new Map();
      const snapshotEnds = new Set();
      socket.on("framereceived", ({ payload }) => {
        if (Buffer.isBuffer(payload) && payload[0] === 2) {
          sent.set(payload.readBigUInt64BE(1).toString(), performance.now());
        }
        if (typeof payload === "string") {
          const message = JSON.parse(payload);
          if (message.type === "snapshot_end") snapshotEnds.add(message.seq);
        }
      });
      socket.on("framesent", ({ payload }) => {
        if (typeof payload !== "string") return;
        const message = JSON.parse(payload);
        if (message.type !== "ack") return;
        if (snapshotEnds.delete(message.seq) && start !== undefined) snapshotAcks.push(performance.now() - start);
        if (sent.has(message.seq)) {
          outputAck.push(performance.now() - sent.get(message.seq));
          sent.delete(message.seq);
        }
      });
    });

    await login(page);
    await connected(page);
    let peaks = { bridges: 0, sockets: 0, processes: 0, memory: 0, mailbox: 0 };
    const sampler = setInterval(() => {
      resources()
        .then((reading) => {
          for (const key of Object.keys(peaks)) peaks[key] = Math.max(peaks[key], reading[key]);
        })
        .catch(() => {});
    }, 100);
    try {
      start = performance.now();
      await select(page, panes);
      const workspace = page.locator("#rexweb-workspace");
      await expect(workspace).toHaveAttribute("data-session-id", `session:z-benchmark-${panes}`);
      await expect(host(page)).toHaveCount(panes);
      const connectedPanes = page.getByText("Connected", { exact: true });
      const expected = Math.min(32, panes);
      await expect(connectedPanes).toHaveCount(expected, { timeout: 30_000 });
      const startup = snapshotAcks.splice(-expected);
      start = undefined;

      const terminal = page.locator('[id^="pane-frame-"]').filter({ has: connectedPanes }).first();
      const terminalHost = terminal.locator('[phx-hook="TerminalHook"]');
      const block = await terminalHost.getAttribute("data-block-id");
      await terminalHost.focus();

      const echo = [];
      for (const char of "ABCDEFGHIJKLMNOPQRSTUVWXYZ") {
        const started = performance.now();
        await page.keyboard.press(char);
        await page.waitForFunction(([block, char]) => {
          return window.__rexwebTerminals[block]?.getViewportText().trimEnd().endsWith(char);
        }, [block, char]);
        echo.push(performance.now() - started);
      }

      const bursts = [];
      for (let index = 1; index <= 5; index++) {
        const started = performance.now();
        await page.keyboard.press("#");
        await expect.poll(() => outputAck.length).toBeGreaterThanOrEqual(26 + index);
        bursts.push(performance.now() - started);
      }
      const historyRows = await page.evaluate((block) =>
        window.__rexwebTerminals[block].getBufferText().split("\n").length, block);

      const rendererAck = await page.evaluate(() => window.rexwebBenchFrameToAck);
      expect(rendererAck.length).toBeGreaterThanOrEqual(31);
      await page.close();
      const settled = await settle();
      results.push({ panes, attached: expected, startupMs: percentiles(startup),
        echoMs: percentiles(echo), outputAckMs: percentiles(rendererAck), burstObservedMs: percentiles(bursts),
        historyRows, baseline, peaks, settled });
    } finally {
      clearInterval(sampler);
      await context.close();
    }
  }

  const context = await browser.newContext();
  const page = await context.newPage();
  let authFrames = 0;
  page.on("websocket", (socket) => {
    if (new URL(socket.url()).pathname !== "/ws/terminal") return;
    socket.on("framesent", ({ payload }) => {
      if (typeof payload === "string" && JSON.parse(payload).type === "auth") authFrames++;
    });
  });
  const before = await settle();
  await login(page);
  await connected(page);
  for (let index = 0; index < 100; index++) {
    const next = authFrames + 1;
    await page.getByTitle("Resnapshot terminal").click();
    await expect.poll(() => authFrames).toBe(next);
    await connected(page);
  }
  await page.close();
  const after = await settle();
  await context.close();
  console.log(JSON.stringify({ cases: results, cycles: { count: 100, before, after } }));
});
