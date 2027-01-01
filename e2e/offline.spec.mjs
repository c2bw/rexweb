import { test, expect, chromium } from "../assets/node_modules/@playwright/test/index.mjs";
import { createServer } from "node:http";
import { connected, host, login, observeWire, pane, paste, screen, tabs, upgradeStatus } from "./browser.mjs";

test("reorders sessions by dragging up and down and keeps the order after reload", async ({ page }) => {
  await login(page);
  await connected(page);
  const rows = page.locator("[data-session-row]");
  const first = "session:fake-1";
  const second = "session:fake-2";
  const order = () => rows.evaluateAll((items) => items.map((item) => item.dataset.sessionRow));

  async function drag(from, to, position) {
    const source = await page.locator(`[data-session-row="${from}"] [data-session-drag-handle]`).boundingBox();
    const target = await page.locator(`[data-session-row="${to}"]`).boundingBox();
    await page.mouse.move(source.x + source.width / 2, source.y + source.height / 2);
    await page.mouse.down();
    await page.mouse.move(target.x + target.width / 2, target.y + target.height * position, { steps: 8 });
    await expect(page.locator(`[data-session-row="${to}"]`)).toHaveAttribute(
      "data-session-drop", position < 0.5 ? "before" : "after",
    );
    await page.mouse.up();
  }

  await expect.poll(order).toEqual([first, second]);
  await drag(second, first, 0.25);
  await expect.poll(order).toEqual([second, first]);
  await expect(page.getByTestId(`session-item-${first}`)).toHaveAttribute("aria-current", "true");

  await page.reload();
  await connected(page);
  await expect.poll(order).toEqual([second, first]);
  await drag(second, first, 0.75);
  await expect.poll(order).toEqual([first, second]);

  const handle = page.locator(`[data-session-row="${second}"] [data-session-drag-handle]`);
  await handle.press("ArrowUp");
  await expect.poll(order).toEqual([second, first]);
  await expect(handle).toBeFocused();
  await page.keyboard.press("ArrowDown");
  await expect.poll(order).toEqual([first, second]);
});

test("manages reusable harnesses and launches a custom script", async ({ page }) => {
  const prompt = "Review the failing tests.\nExplain each fix in plain language.";
  const flags = '--dangerously-skip-permissions --add-dir "/tmp/review files" --prompt-interactive={prompt}';
  await login(page);
  await connected(page);
  const openScripts = page.getByRole("button", { name: "Custom scripts" });
  const dialog = page.getByRole("dialog", { name: "Custom scripts" });
  const harnessPicker = dialog.getByRole("combobox", { name: "Coding harness", exact: true });
  await openScripts.click();
  await expect(dialog.getByText("Add a coding harness to run your scripts.")).toBeVisible();
  async function addHarness(name, command, options) {
    await dialog.getByRole("button", { name: "Add harness", exact: true }).click();
    await dialog.getByLabel("Name", { exact: true }).fill(name);
    await dialog.getByLabel("Command", { exact: true }).fill(command);
    await dialog.getByLabel("CLI flags").fill(options);
    await dialog.getByRole("button", { name: "Save harness" }).click();
    await expect(dialog.getByRole("button", { name: `Edit harness ${name}` })).toBeVisible();
  }
  await addHarness("AGY Review", "agy", flags);
  await addHarness("Codex Review", "codex", "");

  await dialog.getByRole("button", { name: "New script" }).click();
  await dialog.getByLabel("Name", { exact: true }).fill("Review tests");
  await dialog.getByLabel("Prompt", { exact: true }).fill(prompt);
  const agy = (await dialog.getByLabel("Default coding harness").selectOption({ label: "AGY Review" }))[0];
  await dialog.getByRole("button", { name: "Save script" }).click();
  await expect(dialog.getByRole("button", { name: "Run Review tests" })).toBeVisible();

  await page.reload();
  await connected(page);
  const initialTabs = await tabs(page).count();
  await openScripts.click();
  await dialog.getByRole("button", { name: "Edit harness Codex Review" }).click();
  await expect(dialog.getByLabel("Command", { exact: true })).toHaveValue("codex");
  await dialog.getByLabel("CLI flags").fill("--no-alt-screen");
  await dialog.getByRole("button", { name: "Save harness" }).click();
  await dialog.getByRole("button", { name: "Edit Review tests" }).click();
  await expect(dialog.getByLabel("Prompt", { exact: true })).toHaveValue(prompt);
  await expect(dialog.getByLabel("Default coding harness")).toHaveValue(agy);
  await dialog.getByLabel("Name", { exact: true }).fill("Review test failures");
  await dialog.getByRole("button", { name: "Save script" }).click();
  await dialog.getByRole("button", { name: "Run Review test failures" }).click();
  await expect(harnessPicker).toHaveValue(agy);
  await expect(dialog.getByText(`agy ${flags}`, { exact: true })).toBeVisible();
  await expect(dialog.getByLabel("Rex session")).not.toHaveValue("");
  await dialog.getByLabel("Additional message", { exact: true }).fill("Focus on the integration tests.");
  const codex = (await harnessPicker.selectOption({ label: "Codex Review" }))[0];
  await expect(dialog.getByText("codex --no-alt-screen", { exact: true })).toBeVisible();
  await dialog.getByLabel("Rex session").selectOption({ label: "Create new session" });
  await dialog.getByRole("button", { name: "Add message" }).click();
  await dialog.getByLabel("Additional message 2").fill("Include the failing assertions.");
  await expect(harnessPicker).toHaveValue(codex);
  await expect(dialog.getByLabel("Rex session")).toHaveValue("");
  await expect(dialog.getByLabel("Additional message", { exact: true })).toHaveValue("Focus on the integration tests.");

  await dialog.getByRole("button", { name: "Run script" }).click();
  await expect(dialog.getByRole("alert")).toContainText("Rex could not launch");
  await expect(harnessPicker).toHaveValue(codex);
  await expect(dialog.getByLabel("Rex session")).toHaveValue("");
  await expect(dialog.getByLabel("Additional message 2")).toHaveValue("Include the failing assertions.");

  await harnessPicker.selectOption(agy);
  await expect(dialog.getByText(`agy ${flags}`, { exact: true })).toBeVisible();
  await dialog.getByLabel("Rex session").selectOption({ label: "Fixture 1" });
  await dialog.getByRole("button", { name: "Run script" }).click();
  await expect(dialog).toBeHidden();
  await expect(tabs(page)).toHaveCount(initialTabs + 1);
  await page.getByTitle("Close tab").last().click();
  await page.getByTestId("confirm-accept-btn").click();
  await expect(tabs(page)).toHaveCount(initialTabs);

  await openScripts.click();
  await dialog.getByRole("button", { name: "Run Review test failures" }).click();
  await expect(dialog.getByLabel("Additional message", { exact: true })).toHaveValue("");
  await expect(dialog.getByLabel("Additional message 2")).toHaveCount(0);
  await dialog.getByRole("button", { name: "Cancel", exact: true }).click();

  await dialog.getByRole("button", { name: "Edit harness AGY Review" }).click();
  page.once("dialog", (confirmation) => confirmation.accept());
  await dialog.getByRole("button", { name: "Delete harness" }).click();
  await dialog.getByRole("button", { name: "Run Review test failures" }).click();
  await expect(harnessPicker).toHaveValue("");
  await expect(dialog.getByRole("button", { name: "Run script" })).toBeDisabled();
  await dialog.getByRole("button", { name: "Cancel", exact: true }).click();

  await dialog.getByRole("button", { name: "Edit Review test failures" }).click();
  page.once("dialog", (confirmation) => confirmation.accept());
  await dialog.getByRole("button", { name: "Delete script" }).click();
  await expect(dialog.getByText("Review test failures", { exact: true })).toHaveCount(0);
  await dialog.getByRole("button", { name: "Edit harness Codex Review" }).click();
  page.once("dialog", (confirmation) => confirmation.accept());
  await dialog.getByRole("button", { name: "Delete harness" }).click();
  await expect(dialog.getByText("Add a coding harness to run your scripts.")).toBeVisible();
});

test("hydrates alternate screen, focuses xterm, sends key and paste, searches and reloads", async ({ page }) => {
  const marker = "M6_PASTE_Ω";
  const wire = observeWire(page, marker);
  await login(page);
  await connected(page);
  await expect.poll(() => screen(page)).toMatchObject({
    text: expect.stringContaining("    M6_SNAPSHOT 日本語"),
    alternate: true, cursor: { x: 7, y: 5 },
  });
  await expect(host(page)).toBeFocused();
  await page.keyboard.press("Q");
  await paste(page, marker);
  await expect.poll(() => screen(page)).toMatchObject({
    text: expect.stringContaining("QM6_PASTE_Ω"),
  });
  expect(wire.terminalBinary).toBeGreaterThanOrEqual(3);
  expect(wire.liveFrames).toBeGreaterThan(0);
  expect(wire.leaked).toBe(false);

  await page.getByTitle("Search scrollback").click();
  const search = page.getByPlaceholder("Find in terminal…");
  await search.fill("M6_SNAPSHOT");
  await search.press("Enter");
  await expect.poll(() => page.evaluate(() => window.__rexwebTerminal.getSelection())).toBe("M6_SNAPSHOT");

  await page.reload();
  await connected(page);
  await expect.poll(() => screen(page)).toMatchObject({
    text: expect.stringContaining("M6_SNAPSHOT 日本語"), alternate: true,
  });
});

test("copies selected terminal text and leaves the clipboard intact on focus clicks", async ({ page }) => {
  await page.addInitScript(() => {
    window.fixtureClipboard = { text: "existing clipboard", writes: 0 };
    Object.defineProperty(navigator, "clipboard", {
      value: {
        writeText: async (text) => {
          window.fixtureClipboard.text = text;
          window.fixtureClipboard.writes++;
        },
      },
    });
  });
  const inputs = [];
  await page.routeWebSocket("**/ws/terminal", (socket) => {
    const server = socket.connectToServer();
    socket.onMessage((data) => {
      if (typeof data === "string") {
        const message = JSON.parse(data);
        if (message.type === "input" || message.type === "paste") inputs.push(message);
      }
      server.send(data);
    });
  });
  await login(page);
  await connected(page);
  await expect.poll(() => screen(page)).toMatchObject({
    alternate: true, text: expect.stringContaining("M6_SNAPSHOT 日本語"),
  });

  const { size } = await screen(page);
  const canvas = await host(page).locator("canvas").boundingBox();
  const x = (column) => canvas.x + (column + 0.5) * canvas.width / size.cols;
  const y = canvas.y + 2.5 * canvas.height / size.rows;
  const clipboard = () => page.evaluate(() => window.fixtureClipboard);
  const clipboardStatus = pane(page).locator("[data-pane-clipboard-status]");
  await page.mouse.click(x(4), y);
  expect(await clipboard()).toEqual({ text: "existing clipboard", writes: 0 });
  await expect(clipboardStatus).toBeEmpty();
  await page.keyboard.press("Control+c");
  await expect.poll(() => inputs).toEqual([{ type: "input", data: "\x03" }]);

  await page.mouse.move(x(4), y);
  await page.mouse.down();
  await page.mouse.move(x(21), y, { steps: 5 });
  await page.mouse.up();
  await expect.poll(clipboard).toEqual({ text: "M6_SNAPSHOT 日本語", writes: 1 });
  await expect(clipboardStatus).toHaveText("Text copied");
  await expect(clipboardStatus).toHaveCSS("opacity", "1");
  await page.keyboard.press("Control+c");
  await expect.poll(clipboard).toEqual({ text: "M6_SNAPSHOT 日本語", writes: 2 });
  await page.mouse.click(x(4), y, { button: "right" });
  await expect.poll(clipboard).toEqual({ text: "M6_SNAPSHOT 日本語", writes: 3 });
  expect(inputs).toHaveLength(1);

  const copied = (await clipboard()).text;
  await paste(page, copied);
  await expect.poll(() => inputs).toEqual([
    { type: "input", data: "\x03" },
    { type: "paste", text: copied },
  ]);
  await expect.poll(async () => (await screen(page)).text.split("\n")[5]).toContain(copied);

  await page.mouse.click(x(4), y);
  expect(await clipboard()).toEqual({ text: copied, writes: 3 });
  await expect(clipboardStatus).toBeEmpty();
});

test("switches and renames a session, creates a tab and mutates a nested layout", async ({ page }) => {
  await login(page);
  await page.getByRole("button", { name: "Fixture 2", exact: true }).click();
  await expect(host(page)).toHaveAttribute("data-session-id", "session:fake-2");

  const rename = page.locator('[phx-value-session_id="session:fake-2"][phx-click="start_rename_session"]');
  const label = page.locator('[phx-submit="submit_rename_session"] input[name="label"]');
  await rename.click();
  await label.fill("");
  await label.press("Enter");
  await expect(page.getByText(/Rename session failed/)).toBeVisible();
  await label.fill("Renamed fixture");
  await label.press("Enter");
  await expect(page.getByRole("button", { name: "Renamed fixture", exact: true })).toBeVisible();

  await page.getByTestId("new-window-btn").click();
  await expect(tabs(page)).toHaveCount(2);
  await connected(page);
  await page.getByTitle("Split Right").click();
  await expect(pane(page)).toHaveCount(2);
  await pane(page).last().getByTitle("Split Down").click();
  await expect(pane(page)).toHaveCount(3);

  const divider = page.locator('[phx-hook="SplitPaneHook"][data-direction="horizontal"]');
  const box = await divider.boundingBox();
  const x = box.x + box.width / 2;
  const y = box.y + box.height / 2;
  await page.mouse.move(x, y);
  await page.mouse.down();
  await page.mouse.move(x + 115, y, { steps: 4 });
  await page.mouse.up();
  await expect(divider.locator("xpath=preceding-sibling::*[1]")).toHaveCSS("flex-grow", /^0\.[6-9]/);

  await pane(page).first().getByTitle("Toggle zoom").click();
  await expect(pane(page)).toHaveCount(1);
  await pane(page).first().getByTitle("Toggle zoom").click();
  await expect(pane(page)).toHaveCount(3);

  await pane(page).last().getByTitle("Close pane").click();
  await expect(page.getByTestId("action-confirm-dialog")).toBeVisible();
  await page.getByTestId("confirm-accept-btn").click();
  await expect(pane(page)).toHaveCount(2);
  await page.getByTitle("Close tab").last().click();
  await expect(page.getByTestId("action-confirm-dialog")).toBeVisible();
  await page.getByTestId("confirm-accept-btn").click();
  await expect(tabs(page)).toHaveCount(1);

  await rename.click();
  await label.fill("Fixture 2");
  await label.press("Enter");
  await expect(page.getByRole("button", { name: "Fixture 2", exact: true })).toBeVisible();
});

test("keeps the keyboard in the focused pane after a page load", async ({ page }) => {
  await login(page);
  await connected(page);
  await page.getByTitle("Split Right").click();
  await expect(pane(page)).toHaveCount(2);
  const [first, second] = [host(page).first(), host(page).last()];
  const ready = () => expect(page.locator('[data-pane-dot][data-pane-state="connected"]')).toHaveCount(2);
  await expect(second).toBeFocused();
  await ready();

  await first.click();
  await expect(first).toHaveAttribute("data-focused", "true");
  await page.reload();
  await ready();
  await expect(first).toHaveAttribute("data-focused", "true");
  await expect(first).toBeFocused();
  await page.keyboard.type("FOCUS_INPUT");
  const text = (terminal) => terminal.evaluate((el) =>
    window.__rexwebTerminals[el.dataset.blockId].getViewportText());
  await expect.poll(() => text(first)).toContain("FOCUS_INPUT");
  expect(await text(second)).not.toContain("FOCUS_INPUT");

  await pane(page).last().getByTitle("Close pane").click();
  await page.getByTestId("confirm-accept-btn").click();
  await expect(pane(page)).toHaveCount(1);
});

test("enforces socket upgrade and grants, writer takeover and immediate logout revocation", async ({ page, context }) => {
  const origin = process.env.REXWEB_E2E_URL;
  expect(await upgradeStatus({ origin })).toBe(401);
  const writer = observeWire(page, "M6_TAKEOVER");
  await page.goto("/login");
  await page.locator("#username").fill("operator");
  await page.locator("#password").fill("wrong-fixture-password");
  await page.locator('button[type="submit"]').click();
  await expect(page.getByText("Invalid credentials.", { exact: true })).toBeVisible();
  await expect(page.getByLabel("Username")).toHaveValue("operator");
  await expect(page.getByLabel("Password")).toBeEmpty();
  await login(page);
  await connected(page);
  const cookie = (await context.cookies()).map(({ name, value }) => `${name}=${value}`).join("; ");
  expect(await upgradeStatus({ origin: "http://127.0.0.1:1", cookie })).toBe(403);
  expect(await upgradeStatus({ cookie })).toBe(403);

  expect(Boolean(writer.grant)).toBe(true);
  for (const grant of [writer.grant, "fixture-absent-grant"]) {
    const result = await page.evaluate((grant) => new Promise((resolve, reject) => {
      const ws = new WebSocket(`ws://${location.host}/ws/terminal`, "rexweb.terminal.v1");
      let received = false;
      ws.onopen = () => ws.send(JSON.stringify({ type: "auth", grant }));
      ws.onmessage = () => { received = true; };
      ws.onclose = ({ code }) => resolve({ code, received });
      ws.onerror = () => reject(new Error("Grant probe transport failed"));
    }), grant);
    expect(result).toEqual({ code: 4001, received: false });
  }

  const viewer = await context.newPage();
  const viewerWire = observeWire(viewer, "M6_TAKEOVER");
  await viewer.goto("/");
  await connected(viewer);
  await expect.poll(() => viewerWire.writable).toBe(false);
  await expect(viewer.locator("[data-pane-ro]")).toHaveJSProperty("hidden", false);
  await expect(viewer.getByRole("button", { name: "Take over" })).toBeVisible();
  await expect(host(viewer)).toBeFocused();
  await viewer.keyboard.type("M6_TAKEOVER");
  await expect(viewer.locator("[data-pane-notice]")).toHaveText("Read-only. Use Take over to type here.");
  await expect.poll(() => screen(viewer)).not.toMatchObject({ text: expect.stringContaining("M6_TAKEOVER") });

  await viewer.getByRole("button", { name: "Take over" }).click();
  await expect.poll(() => viewerWire.writable).toBe(true);
  await expect(viewer.getByRole("button", { name: "Take over" })).toBeHidden();
  await connected(viewer);
  await expect(viewer.locator("[data-pane-notice]")).toBeEmpty();
  await expect(page.getByRole("button", { name: "Take over" })).toBeVisible();
  await viewer.keyboard.type("M6_TAKEOVER");
  await expect.poll(() => screen(viewer)).toMatchObject({ text: expect.stringContaining("M6_TAKEOVER") });

  await viewer.getByTestId("logout-btn").click();
  await expect(viewer).toHaveURL(/\/login$/);
  await expect(page).toHaveURL(/\/login$/);
  expect(await upgradeStatus({ origin, cookie })).toBe(401);
});

test("closes on an incompatible snapshot and can explicitly reattach", async ({ page }) => {
  let first = true;
  let closed = false;
  await page.routeWebSocket("**/ws/terminal", (socket) => {
    const server = socket.connectToServer();
    if (!first) return;
    first = false;
    socket.onClose(() => { closed = true; server.close(); });
    server.onMessage((data) => {
      if (Buffer.isBuffer(data) && data[0] === 1 && data.readBigUInt64BE(1) === 1n) {
        const altered = Buffer.from(data);
        altered.writeUInt16LE(2, 17);
        socket.send(altered);
      } else {
        socket.send(data);
      }
    });
  });
  await login(page);
  await expect.poll(() => closed).toBe(true);
  await expect(page.getByTestId(/^pane-status-/)).toHaveText(/Snapshot decode failed/);
  await expect.poll(async () => (await screen(page)).text.trim()).toBe("");
  await paste(page, "DO_NOT_REPLAY");
  await expect(page.locator("[data-pane-notice]")).toHaveText("Input skipped because the terminal is disconnected.");
  await page.getByTitle("Resnapshot terminal").click();
  await connected(page);
  await expect(page.locator("[data-pane-notice]")).toBeEmpty();
  await expect.poll(() => screen(page)).toMatchObject({ alternate: true });
});

test("refuses modified WASM before instantiating the decoder", async ({ page }) => {
  await page.route("**/wasm/ghostty-vt-small.wasm", async (route) => {
    const response = await route.fetch();
    const body = Buffer.concat([await response.body(), Buffer.from([0])]);
    await route.fulfill({ contentType: "application/wasm", body });
  });
  await login(page);
  await expect(page.getByTestId(/^pane-status-/)).toHaveText(/Ghostty WASM fetch or integrity check failed/);
  await expect.poll(async () => (await screen(page)).text.trim()).toBe("");
});

test("refuses modified ghostty-web renderer WASM before instantiating the terminal", async ({ page }) => {
  await page.route("**/wasm/ghostty-web-vt.wasm", async (route) => {
    const response = await route.fetch();
    const body = Buffer.concat([await response.body(), Buffer.from([0])]);
    await route.fulfill({ contentType: "application/wasm", body });
  });
  await login(page);
  await expect(page.getByTestId(/^pane-status-/)).toHaveText(
    /Renderer failed: ghostty-web WASM (fetch or integrity check failed|SHA-256 mismatch)/
  );
});

test("uses a fresh grant after socket loss and never replays input with an unknown outcome", async ({ page }) => {
  let attachments = 0;
  let inputMessages = 0;
  await page.routeWebSocket("**/ws/terminal", (socket) => {
    const server = socket.connectToServer();
    const first = ++attachments === 1;
    socket.onMessage((data) => {
      if (typeof data === "string" && JSON.parse(data).type === "input") inputMessages++;
      server.send(data);
    });
    if (first) {
      server.onMessage((data) => {
        if (typeof data === "string" && JSON.parse(data).type === "input_result") {
          socket.close({ code: 1012, reason: "fixture_restart" });
        } else {
          socket.send(data);
        }
      });
    }
  });

  await login(page);
  await connected(page);
  await expect(host(page)).toBeFocused();
  await page.keyboard.press("Q");
  await expect.poll(() => attachments).toBe(2);
  await connected(page);
  await expect(page.locator("[data-pane-notice]")).toHaveText("Input outcome unknown after disconnect");
  expect(inputMessages).toBe(1);

  await page.keyboard.press("Z");
  await expect.poll(async () => (await screen(page)).text.split("\n")[5]).toMatch(/Z$/);
  await expect(page.locator("[data-pane-notice]")).toBeEmpty();
  expect(inputMessages).toBe(2);
});

test("supports a new writer after logout releases the old session lease", async ({ page }) => {
  await login(page);
  await connected(page);
  await page.getByTestId("logout-btn").click();
  await expect(page).toHaveURL(/\/login$/);
  const wire = observeWire(page, "writer");
  await login(page);
  await connected(page);
  expect(wire.writable).toBe(true);
});

test("rejects a snapshot boundary with a mismatched byte total", async ({ page }) => {
  await page.routeWebSocket("**/ws/terminal", (socket) => {
    const server = socket.connectToServer();
    server.onMessage((data) => {
      const msg = typeof data === "string" && JSON.parse(data);
      socket.send(msg?.type === "snapshot_end"
        ? JSON.stringify({ ...msg, total_bytes: msg.total_bytes + 1 })
        : data);
    });
  });
  await login(page);
  await expect(page.getByTestId(/^pane-status-/)).toHaveText("Protocol error: invalid snapshot boundary");
  await expect.poll(async () => (await screen(page)).text.trim()).toBe("");
});

test("recovers a silent proxy connection after the heartbeat deadline", async ({ page }) => {
  await page.clock.install();
  let attachments = 0;
  let pings = 0;
  await page.routeWebSocket("**/ws/terminal", (socket) => {
    const server = socket.connectToServer();
    if (++attachments > 1) return;
    socket.onMessage((data) => {
      if (typeof data === "string" && JSON.parse(data).type === "ping") {
        pings++;
      } else {
        server.send(data);
      }
    });
  });
  await login(page);
  await connected(page);
  await page.clock.fastForward(20_001);
  await expect.poll(() => pings).toBe(1);
  await page.clock.fastForward(10_001);
  await expect(page.getByTestId(/^pane-status-/)).toHaveText(/heartbeat timed out.*Reconnecting/);
  await page.clock.fastForward(500);
  await connected(page);
  expect(attachments).toBe(2);
});

test("releases the old terminal when switching workspace tabs", async ({ page }) => {
  const sockets = [];
  page.on("websocket", (socket) => {
    if (new URL(socket.url()).pathname === "/ws/terminal") sockets.push(socket);
  });
  await login(page);
  await connected(page);
  const original = sockets[0];
  const originalTabCount = await tabs(page).count();
  const originalBlock = await host(page).getAttribute("data-block-id");
  await page.getByTestId("new-window-btn").click();
  await expect(tabs(page)).toHaveCount(originalTabCount + 1);
  await expect(host(page)).not.toHaveAttribute("data-block-id", originalBlock);
  await connected(page);
  await expect.poll(() => original.isClosed()).toBe(true);
  await expect.poll(() => sockets.filter((socket) => !socket.isClosed()).length).toBe(1);

  await tabs(page).first().click();
  await expect(host(page)).toHaveAttribute("data-block-id", originalBlock);
  await connected(page);
  await expect.poll(() => sockets.filter((socket) => !socket.isClosed()).length).toBe(1);

  await page.getByTitle("Close tab").last().click();
  await expect(page.getByTestId("action-confirm-dialog")).toBeVisible();
  await page.getByTestId("confirm-accept-btn").click();
  await expect(tabs(page)).toHaveCount(originalTabCount);
});

test("resnapshots after the browser is suspended during a terminal disconnect", async ({ page, context, browserName }) => {
  test.skip(browserName !== "chromium", "CDP lifecycle freeze is Chromium-specific");
  let currentSocket;
  let attachments = 0;
  await page.routeWebSocket("**/ws/terminal", (socket) => {
    attachments++;
    currentSocket = socket;
    socket.connectToServer();
  });
  await login(page);
  await connected(page);
  const debuggerSession = await context.newCDPSession(page);
  try {
    for (let cycle = 1; cycle <= 5; cycle++) {
      await debuggerSession.send("Page.setWebLifecycleState", { state: "frozen" });
      try {
        currentSocket.close({ code: 1012, reason: "fixture_sleep" });
      } finally {
        await debuggerSession.send("Page.setWebLifecycleState", { state: "active" });
      }
      await expect.poll(() => attachments).toBe(cycle + 1);
      await connected(page);
    }
  } finally {
    await debuggerSession.detach();
  }
  await expect.poll(() => screen(page)).toMatchObject({
    text: expect.stringContaining("M6_SNAPSHOT 日本語"),
    alternate: true,
  });
});

test("keeps the palette choice, focus, and manual scroll through a LiveView patch", async ({ page }) => {
  await login(page);
  await connected(page);
  await page.getByTestId("open-palette-btn").click();
  const input = page.getByTestId("command-palette-input");
  const list = page.getByRole("listbox", { name: "Available commands" });
  await expect(input).toBeFocused();
  const first = await input.getAttribute("aria-activedescendant");
  await input.press("ArrowDown");
  await expect(input).not.toHaveAttribute("aria-activedescendant", first);
  const choice = await input.getAttribute("aria-activedescendant");
  const top = await list.evaluate((element) => {
    element.scrollTop = element.scrollHeight;
    return element.scrollTop;
  });
  expect(top).toBeGreaterThan(0);

  // Trigger a workspace patch while the palette has keyboard focus.
  await page.getByTestId("toggle-zen-btn").evaluate((button) => button.click());
  await expect(page.locator("#rexweb-workspace")).toHaveAttribute("data-zen", "true");
  await expect(input).toBeFocused();
  await expect(input).toHaveAttribute("aria-activedescendant", choice);
  await expect.poll(() => list.evaluate((element) => element.scrollTop)).toBe(top);
});

test("command palette drives workspace, splits, tabs, search, zoom, and destructive confirm via keyboard only", async ({ page }) => {
  await login(page);
  await connected(page);

  const runPalette = async (query) => {
    await page.keyboard.press("Control+Shift+P");
    const input = page.getByTestId("command-palette-input");
    await expect(input).toBeVisible();
    await input.fill(query);
    await page.keyboard.press("Enter");
    await expect(page.getByTestId("command-palette")).toHaveCount(0);
  };

  // Create a new tab via palette
  const initialTabs = await tabs(page).count();
  await runPalette("New Tab");
  await expect(tabs(page)).toHaveCount(initialTabs + 1);
  await connected(page);

  // Split right via palette
  await runPalette("Split Pane Right");
  await expect(page.getByTestId(/^terminal-host-/)).toHaveCount(2);

  // Focus next pane via palette
  await runPalette("Focus Next Pane");

  // Zoom focused pane via palette
  await runPalette("Toggle Pane Zoom");
  await expect(page.getByTestId(/^terminal-host-/)).toHaveCount(1);

  // Unzoom back to 2 panes
  await runPalette("Toggle Pane Zoom");
  await expect(page.getByTestId(/^terminal-host-/)).toHaveCount(2);

  // Open search via palette
  await runPalette("Find in Terminal");
  await expect(page.getByPlaceholder("Find in terminal…")).toBeVisible();
  await page.getByPlaceholder("Find in terminal…").press("Escape");
  await expect(page.getByPlaceholder("Find in terminal…")).toHaveCount(0);

  // Destructive action requires confirmation dialog even from palette
  await runPalette("Close Current Pane");
  await expect(page.getByTestId("action-confirm-dialog")).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(page.getByTestId("action-confirm-dialog")).toHaveCount(0);
  await expect(page.getByTestId(/^terminal-host-/)).toHaveCount(2);

  // Open palette and Escape restores focus to terminal
  await page.keyboard.press("Control+Shift+P");
  await expect(page.getByTestId("command-palette")).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(page.getByTestId("command-palette")).toHaveCount(0);
  await expect.poll(() =>
    page.evaluate(() => Boolean(document.activeElement?.closest(".rex-terminal-host")))
  ).toBe(true);

  await page.keyboard.press("Control+Shift+P");
  const search = page.getByTestId("command-palette-input");
  await expect(search).toBeFocused();
  await search.fill("Rename Current Tab");
  await page.keyboard.press("Enter");
  await expect(page.getByTestId("palette-param-input")).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(search).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(page.getByTestId("command-palette")).toHaveCount(0);

  // Clean up created tab via palette confirm flow
  await runPalette("Close Current Tab");
  await expect(page.getByTestId("action-confirm-dialog")).toBeVisible();
  await page.getByTestId("confirm-accept-btn").click();
  await expect(tabs(page)).toHaveCount(initialTabs);
});

test("Escape dismisses workspace UI while terminal keys still reach Rex", async ({ page }) => {
  const inputFrames = [];
  await page.routeWebSocket("**/ws/terminal", (socket) => {
    const server = socket.connectToServer();
    socket.onMessage((data) => {
      if (typeof data === "string") {
        const message = JSON.parse(data);
        if (message.type === "input") inputFrames.push(message.data);
      }
      server.send(data);
    });
  });

  await login(page);
  await connected(page);
  await expect(host(page)).toBeFocused();
  await page.keyboard.press("Escape");
  await page.keyboard.press("Tab");
  await expect.poll(() => inputFrames.join("")).toContain("\x1b\t");

  await page.keyboard.press("Alt+Shift+M");
  await expect(page.getByTestId("open-palette-btn")).toBeFocused();
  await page.keyboard.press("Shift+Tab");
  await page.keyboard.press("Shift+Tab");
  const activity = page.getByTestId("open-activity-btn");
  await expect(activity).toBeFocused();
  const terminalInput = inputFrames.join("");

  await page.keyboard.press("Enter");
  const drawer = page.getByTestId("activity-drawer");
  const close = page.getByTestId("close-activity-btn");
  await expect(close).toBeFocused();
  await page.keyboard.press("Shift+Tab");
  await expect(drawer.getByRole("button", { name: "Done" })).toBeFocused();
  await page.keyboard.press("Tab");
  await expect(close).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(drawer).toHaveCount(0);
  await expect(activity).toBeFocused();
  expect(inputFrames.join("")).toBe(terminalInput);

  for (const [launcherId, dialogId, closeId] of [
    ["open-appearance-btn", "appearance-modal", "close-appearance-btn"],
    ["open-forwards-btn", "forwards-modal", "close-forwards-btn"],
  ]) {
    const launcher = page.getByTestId(launcherId);
    await launcher.focus();
    await page.keyboard.press("Enter");
    await expect(page.getByTestId(closeId)).toBeFocused();
    await page.keyboard.press("Escape");
    await expect(page.getByTestId(dialogId)).toHaveCount(0);
    await expect(launcher).toBeFocused();
  }

  await page.keyboard.press("Control+Shift+P");
  const palette = page.getByTestId("command-palette-input");
  await expect(palette).toBeFocused();
  await palette.fill("Keyboard Shortcuts");
  await page.keyboard.press("Enter");
  const shortcuts = page.getByTestId("keymap-dialog");
  await expect(shortcuts.getByRole("button", { name: "Close", exact: true })).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(shortcuts).toHaveCount(0);
  await expect(page.getByTestId("open-forwards-btn")).toBeFocused();
});

test("repaints the attached terminal for the toolbar toggle, curated themes and Ghostty import", async ({ page }) => {
  const wire = observeWire(page, "THEME_INPUT");
  await login(page);
  await connected(page);
  const background = () => host(page).locator("canvas").evaluate((canvas) =>
    Array.from(canvas.getContext("2d").getImageData(0, 0, 1, 1).data)
  );
  const toggle = page.getByTitle("Toggle terminal dark/light theme");

  await expect.poll(background).toEqual([21, 25, 31, 255]);
  await toggle.click();
  await expect(toggle).toHaveText("Light");
  await expect.poll(background).toEqual([255, 255, 255, 255]);

  await page.getByTestId("open-appearance-btn").click();
  const select = page.getByTestId("pref-theme-select");
  await expect(select).toHaveValue("light");
  await select.focus();
  await select.selectOption("nordic");
  await expect.poll(background).toEqual([25, 30, 41, 255]);
  await expect(toggle).toHaveText("Nordic Slate");
  await expect(select).toBeFocused();
  await page.getByTestId("ghostty-theme-textarea").fill("background = #1e1e2e\nforeground = #000000\ncursor-color = #f5e0dc");
  await page.getByTestId("ghostty-theme-submit").click();
  await expect(page.getByTestId("ghostty-import-notice")).toBeVisible();
  await expect.poll(background).toEqual([30, 30, 46, 255]);
  await expect(toggle).toHaveText("Custom");
  await page.getByTestId("close-appearance-btn").click();
  await expect(page.getByTestId("open-appearance-btn")).toBeFocused();
  await connected(page);
  await expect.poll(() => wire.writable).toBe(true);

  await host(page).focus();
  await expect(host(page)).toBeFocused();
  await page.keyboard.type("THEME_INPUT");
  await expect.poll(() => screen(page)).toMatchObject({
    alternate: true, text: expect.stringContaining("THEME_INPUT"),
  });
  await expect.poll(() => page.evaluate(() => window.__rexwebTerminal.getForeground(2, 4))).toBe(2);
  await expect.poll(() => page.evaluate(() => window.__rexwebTerminal.getForeground(5, 7))).toBe(0);

  await page.reload();
  await connected(page);
  await expect.poll(background).toEqual([30, 30, 46, 255]);
  await page.getByTestId("open-appearance-btn").click();
  await page.getByTestId("pref-reset-btn").click();
  await expect.poll(background).toEqual([21, 25, 31, 255]);
  await expect(toggle).toHaveText("Dark");
});

test("keeps a typed token_flow token only in its field", async ({ page }) => {
  const token = "e2e-token-0123456789-0123456789-0123456789";
  const authorizations = [];
  const readers = { claude: { state: "ok" }, agy: { state: "not_found" } };
  const tokenFlow = createServer((request, response) => {
    authorizations.push(request.headers.authorization);
    response.setHeader("content-type", "application/json");
    response.end(JSON.stringify({ at: 1, rates: {}, readers, store: { state: "ok" }, importing: false }));
  });
  await new Promise((done) => tokenFlow.listen(0, "127.0.0.1", done));

  try {
    await login(page);
    await connected(page);
    await page.getByTestId("open-activity-btn").click();
    await page.getByTestId("toggle-add-host-btn").click();
    const form = page.getByTestId("host-profile-form");
    const field = form.getByLabel("Access token");
    const url = form.getByLabel("token_flow URL");
    const result = form.getByRole("status");

    // Updates of the form while another field has the focus don't empty the token.
    await field.fill(token);
    await url.fill("http://build.lan:4100");
    await expect(form.getByText("Without HTTPS the token crosses the network unencrypted.")).toBeVisible();
    await expect(field).toHaveValue(token);
    await url.fill(`http://127.0.0.1:${tokenFlow.address().port}`);
    await expect(form.getByText("Without HTTPS")).toHaveCount(0);

    // Required fields of the host needn't be filled in for a test.
    await form.getByRole("button", { name: "Test token_flow" }).click();
    await expect(result).toHaveText("✓ Claude · AGY not found");
    await expect(field).toHaveValue(token);
    expect(authorizations).toEqual([`Bearer ${token}`]);

    await form.getByLabel("Connection Kind").selectOption("local_unix");
    await expect(form.getByText("Enter the token again.")).toBeVisible();
    await expect(field).toHaveValue("");
    await expect(result).toHaveText("");

    // Enter saves. After an error the empty field has the focus.
    await form.getByLabel("Host ID").fill("e2e-usage");
    await form.getByLabel("Display Name").fill("Usage");
    await field.fill("too-short");
    await field.press("Enter");
    await expect(page.getByRole("alert")).toContainText("Nothing was saved.");
    await expect(field).toHaveValue("");
    await expect(field).toBeFocused();
    await expect(field).toHaveAccessibleDescription(/32 to 512 characters/);
    await field.fill(token);
    await field.press("Enter");
    await expect(form).toHaveCount(0);

    // A form that replaces another one doesn't take over what was typed.
    await page.getByTestId("edit-host-e2e-usage").click();
    await expect(form).toContainText("saved — leave blank to keep");
    await field.fill(token);
    await page.getByTestId("edit-host-local").click();
    await expect(form).toContainText("Edit Host (local)");
    await expect(field).toHaveValue("");
    expect(await page.content()).not.toContain(token);
  } finally {
    page.once("dialog", (dialog) => dialog.accept());
    await page.getByTestId("remove-host-e2e-usage").click({ timeout: 2000 }).catch(() => {});
    tokenFlow.close();
  }
});

// The server and its settings are shared by all tests.
async function resetTokenUsage(page) {
  await page.setViewportSize({ width: 1280, height: 900 });
  await page.goto("/");
  if (new URL(page.url()).pathname === "/login") await login(page);
  await expect(page.locator("[data-phx-main].phx-connected")).toHaveCount(1);

  // The timeframe can only be changed while a host is set up.
  const button = page.locator("#open-token-usage");
  if (await button.count()) {
    await button.click();
    const drawer = page.getByRole("dialog", { name: "Token usage" });
    await drawer.getByText("1h", { exact: true }).click();
    await expect(drawer.locator("#token-usage-chart")).toHaveAttribute("data-range", "1h");
    await drawer.getByRole("button", { name: "Close", exact: true }).click();
    await expect(drawer).toHaveCount(0);
  }

  await page.getByTestId("open-activity-btn").click();
  await expect(page.getByTestId("host-item-local")).toBeVisible();
  page.on("dialog", (dialog) => dialog.accept());
  const added = page.getByTestId(/^remove-host-e2e-/);
  for (let left = await added.count(); left > 0; left--) {
    await added.first().click();
    await expect(added).toHaveCount(left - 1);
  }
  await page.getByTestId("edit-host-local").click();
  await expect(page.getByTestId("host-profile-form")).toContainText("Edit Host (local)");
  const remove = page.getByTestId("host-input-token-flow-remove");
  if (await remove.count()) await remove.check();
  await page.getByTestId("save-host-btn").click();
  await expect(page.getByTestId("host-profile-form")).toHaveCount(0);
  await expect(button).toHaveCount(0);
}

// Cleans up also after a failure or timeout. An error here is reported beside the test's own.
const usageTest = test.extend({
  tokenFlow: async ({ page }, use) => {
    const server = createServer();
    await new Promise((done) => server.listen(0, "127.0.0.1", done));
    await use(server);
    server.closeAllConnections();
    server.close();
    await resetTokenUsage(page);
  },
});

usageTest("shows a host's token usage from setup until its token_flow stops, beside a terminal that stays", async ({ page, tokenFlow }) => {
  // Rates stay for 30 seconds after a host stops answering.
  test.slow();
  const token = "e2e-token-0123456789-0123456789-0123456789";
  const authorizations = [];
  let claude = { input: 151.2, output: 28.5 };
  tokenFlow.on("request", (request, response) => {
    authorizations.push(request.headers.authorization);
    const { pathname, searchParams } = new URL(request.url, "http://localhost");
    const status = { readers: { claude: { state: "ok" } }, store: { state: "ok" }, importing: false };
    const range = searchParams.get("range");
    const [bar, count, input] = range === "24h" ? [3600, 24, 36_000] : [120, 30, 1000];
    const newest = Math.floor(Date.now() / 1000 / bar) * bar;
    const counts = { claude: { input, cache_write: 0, cache_read: 0, output: 500 } };
    response.setHeader("content-type", "application/json");
    response.end(JSON.stringify(pathname.endsWith("/now")
      ? { at: newest, rates: { claude, codex: { input: 19.75, output: 3.5 } }, ...status }
      : { range, from: newest - (count - 1) * bar, to: newest + bar, bar_seconds: bar,
          totals: counts, bars: [{ start: newest, harnesses: counts }], ...status }));
  });
  const terminals = [];
  page.on("websocket", (socket) => {
    if (new URL(socket.url()).pathname === "/ws/terminal") terminals.push(socket);
  });
  const button = page.getByRole("button", { name: "Token usage:" });
  const drawer = page.getByRole("dialog", { name: "Token usage" });
  const close = drawer.getByRole("button", { name: "Close", exact: true });

  // The terminal of this host keeps its socket and what it shows.
  const undisturbed = async () => {
    await connected(page);
    expect((await screen(page)).text).toContain("M6_SNAPSHOT");
    expect(terminals.map((socket) => socket.isClosed())).toEqual([false]);
  };

  await login(page);
  await connected(page);
  await expect.poll(async () => (await screen(page))?.text).toContain("M6_SNAPSHOT");
  await undisturbed();
  await expect(button).toHaveCount(0);

  // Without a host the palette opens it, and it leads to the hosts.
  await page.getByTestId("open-palette-btn").click();
  await page.locator("#command-palette-dialog input").first().fill("token usage");
  await page.getByText("Open Token Usage").click();
  await expect(close).toBeFocused();
  await drawer.getByRole("button", { name: "Open Hosts & Activity" }).click();
  await expect(drawer).toHaveCount(0);

  // Set up on the host whose terminal is open.
  await page.getByTestId("edit-host-local").click();
  const form = page.getByTestId("host-profile-form");
  await form.getByLabel("token_flow URL").fill(`http://127.0.0.1:${tokenFlow.address().port}`);
  await form.getByLabel("Access token").fill(token);
  await form.getByRole("button", { name: "Test token_flow" }).click();
  await expect(form.getByRole("status")).toHaveText("✓ Claude");
  expect(authorizations).toEqual([`Bearer ${token}`]);
  await form.getByRole("button", { name: "Save Host" }).click();
  await expect(form).toHaveCount(0);
  await page.keyboard.press("Escape");
  await undisturbed();

  await expect(button).toHaveAccessibleName("Token usage: 171 tokens per second in, 32 out. Open details.");
  await expect(button).toHaveText(/↑\s*171\s*↓\s*32\s*tok\/s/);
  await button.click();
  await expect(drawer).toContainText("Now (last 30 s)");
  await expect(close).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(drawer).toHaveCount(0);
  await expect(button).toBeFocused();

  claude = { input: 12_400, output: 12_400 };
  await expect(button).toHaveText(/↑\s*12\.4k\s*↓\s*12\.4k/, { timeout: 15_000 });
  // The backend of this test has no agents, so the pills are put in here, with the classes
  // that the button gets beside them. A component test checks those.
  const pillClasses = [
    null,
    ["hidden md:inline-flex", "hidden xl:inline"],
    ["hidden min-[850px]:max-lg:inline-flex xl:inline-flex", "hidden xl:inline"],
  ];
  for (const [count, classes] of pillClasses.entries()) {
    for (const width of [640, 768, 1024, 1280]) {
      await page.setViewportSize({ width, height: 800 });
      await page.evaluate(([count, classes]) => {
        document.querySelector("#test-pills")?.remove();
        if (!count) return;
        const button = document.querySelector("#open-token-usage");
        button.className = button.className.replace(/ hidden .*$/, " " + classes[0]);
        button.lastElementChild.className = classes[1];
        const pill = (text) => `<button class="inline-flex items-center gap-1.5 rounded-full border px-2.5 py-0.5 text-[11px] font-medium"><span class="size-1.5 rounded-full"></span>${text}</button>`;
        button.insertAdjacentHTML("beforebegin",
          `<div id="test-pills" class="hidden sm:flex items-center gap-1 mr-0.5">${["12 attention", "12 working"].slice(0, count).map(pill).join("")}</div>`);
      }, [count, classes]);
      const right = await page.getByTestId("logout-btn").evaluate((el) => el.getBoundingClientRect().right);
      expect(right, `${count} pills at ${width}`).toBeLessThanOrEqual(width);
      expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
      if (count === 0) {
        await expect(button).toBeVisible();
        const [logo, rate] = await Promise.all([page.locator("header img").boundingBox(), button.boundingBox()]);
        expect(logo.x + logo.width).toBeLessThanOrEqual(rate.x);
      }
    }
  }
  await page.evaluate(() => document.querySelector("#test-pills").remove());

  await page.setViewportSize({ width: 639, height: 800 });
  await expect(button).toBeHidden();
  await undisturbed();

  await page.setViewportSize({ width: 1280, height: 900 });
  await button.click();
  const total = page.locator("#token-usage-total");
  await expect(total).toContainText(/Last 1h\s*1\.5k\s*tokens/);
  await drawer.getByText("24h", { exact: true }).click();
  await expect(page.locator("#token-usage-chart")).toHaveAttribute("data-range", "24h");
  await expect(total).toContainText(/Last 24h\s*36\.5k\s*tokens/);

  tokenFlow.closeAllConnections();
  tokenFlow.close();
  await expect(drawer).toContainText("doesn't answer, so its usage is missing.", { timeout: 20_000 });
  await expect(total).toContainText(/Last 24h\s*–\s*tokens/);
  await expect(drawer).toContainText("No numbers right now. The notes below say why.");
  await expect(page.locator("#token-usage-now")).toContainText(/–.*–\s*tok\/s/s, { timeout: 45_000 });
  await close.click();
  await expect(drawer).toHaveCount(0);
  await expect(button).toHaveText(/↑\s*–\s*↓\s*–/);
  await undisturbed();
});

usageTest("draws a second chart by model, with its own tooltip", async ({ page, tokenFlow }) => {
  const counts = (n) => ({ input: n, cache_write: 0, cache_read: 0, output: 0 });
  const names = ["claude-opus", "claude-haiku", "gpt-large", "gpt-small", "gemini", "old-one", "older-one"];
  const usage = names.map((_, i) => (names.length - i) * 1000);
  tokenFlow.on("request", (request, response) => {
    const now = Math.floor(Date.now() / 1000);
    const newest = now - now % 120;
    const all = { claude: counts(usage.reduce((a, b) => a + b)) };
    const models = { claude: names.map((model, i) => ({ model, ...counts(usage[i]) })) };
    const bars = Array.from({ length: 30 }, (_, i) => ({ start: newest - (29 - i) * 120, harnesses: all, models }));
    const status = { readers: { claude: { state: "ok" } }, store: { state: "ok" }, importing: false };
    response.setHeader("content-type", "application/json");
    response.end(JSON.stringify(request.url.startsWith("/v1/now")
      ? { at: now, rates: { claude: { input: 100, output: 10 } }, ...status }
      : { range: "1h", from: newest - 29 * 120, to: newest + 120, bar_seconds: 120, bars, totals: all, ...status }));
  });
  await login(page);
  await connected(page);
  await page.getByTestId("open-activity-btn").click();
  await page.getByTestId("edit-host-local").click();
  const form = page.getByTestId("host-profile-form");
  await form.getByLabel("token_flow URL").fill(`http://127.0.0.1:${tokenFlow.address().port}`);
  await form.getByLabel("Access token").fill("e2e-token-0123456789-0123456789-0123456789");
  await form.getByRole("button", { name: "Save Host" }).click();
  await expect(form).toHaveCount(0);
  await page.keyboard.press("Escape");
  await page.locator("#open-token-usage").click();

  const chart = page.locator("#token-usage-models");
  const legend = chart.locator("[data-usage-legend]");
  const modelTable = page.locator("#token-usage-models-table");
  await expect(legend).toContainText(/claude-opus\s*210k/);
  await expect(legend).toContainText(/old-one\s*60k/);
  await expect(legend).toContainText(/older-one\s*30k/);
  await expect(legend).not.toContainText("Other");
  await expect(modelTable.locator("tbody tr")).toHaveCount(7);
  await expect(modelTable).toContainText(/claude-opus\s*210k/);
  await expect(modelTable).toContainText(/older-one\s*30k/);
  // Each table sits below its bar graph: harness chart -> harness table -> model chart -> model table.
  const boxes = await Promise.all([
    page.locator("#token-usage-chart").boundingBox(),
    page.locator("#token-usage-table").boundingBox(),
    chart.boundingBox(),
    modelTable.boundingBox(),
  ]);
  expect(boxes[0].y + boxes[0].height).toBeLessThanOrEqual(boxes[1].y);
  expect(boxes[1].y + boxes[1].height).toBeLessThanOrEqual(boxes[2].y);
  expect(boxes[2].y + boxes[2].height).toBeLessThanOrEqual(boxes[3].y);
  // Every model gets its own distinct colour, none of them a colour of the first chart.
  const colours = (within) => within.locator("[data-usage-legend] .rex-usage-mark")
    .evaluateAll((marks) => marks.map((mark) => getComputedStyle(mark).backgroundColor));
  const [first, second] = await Promise.all([colours(page.locator("#token-usage-chart")), colours(chart)]);
  expect(second).toHaveLength(7);
  expect(new Set([...first, ...second]).size).toBe(first.length + 7);

  // Each chart has its own tooltip, inside the drawer, and Escape closes only that.
  const tooltip = chart.locator(".rex-usage-tooltip");
  const other = page.locator("#token-usage-chart .rex-usage-tooltip");
  for (const width of [1280, 390]) {
    await page.setViewportSize({ width, height: 800 });
    await chart.locator("[data-usage-bar]").last().focus();
    await expect(tooltip).toBeVisible();
    await expect(tooltip).toContainText(/so far\s*claude-opus\s*7k/);
    await expect(tooltip).toContainText(/old-one\s*2k\s*older-one\s*1k\s*Total\s*28k/);
    await expect(other).toBeHidden();
    const [tip, box] = await Promise.all([tooltip.boundingBox(), page.locator("#token-usage-scroll").boundingBox()]);
    expect(tip.x).toBeGreaterThanOrEqual(box.x);
    expect(tip.x + tip.width).toBeLessThanOrEqual(box.x + box.width);
    expect(tip.y + tip.height).toBeLessThanOrEqual(box.y + box.height + 1);
    await page.keyboard.press("Escape");
    await expect(tooltip).toBeHidden();
    await expect(chart).toBeVisible();
    expect(await page.locator("#token-usage-scroll").evaluate((el) => el.scrollWidth - el.clientWidth)).toBe(0);
    await page.locator("#token-usage-range-1h").focus();
  }
});

usageTest("draws the usage chart, with a tooltip for mouse, touch and keyboard", async ({ page, tokenFlow }) => {
  // New numbers and a new bar come all the time, as the bars of 5m have ten seconds.
  const counts = (n) => ({ input: n, cache_write: n, cache_read: 100 * n, output: n });
  let used = 1000;
  tokenFlow.on("request", (request, response) => {
    const now = Math.floor(Date.now() / 1000);
    const { pathname, searchParams } = new URL(request.url, "http://localhost");
    const range = searchParams.get("range");
    const [bar, count] = { "5m": [10, 30], "1h": [120, 30], "7d": [21_600, 28] }[range] || [60, 30];
    const newest = now - now % bar;
    const from = newest - (count - 1) * bar;
    const bars = Array.from({ length: count }, (_, i) => ({
      start: from + i * bar,
      harnesses: { claude: counts(used), codex: counts(i % 3 ? used / 2 : 0), newbie: counts(used ? i % 2 : 0) },
    }));
    const status = { readers: { claude: { state: "ok" } }, store: { state: "ok" }, importing: false };
    if (used) used += 10;
    response.setHeader("content-type", "application/json");
    response.end(JSON.stringify(pathname.endsWith("/now")
      ? { at: now, rates: { claude: { input: 100, output: 10 } }, ...status }
      : { range, from, to: newest + bar, bar_seconds: bar, bars, ...status,
          totals: { claude: counts(used * count), codex: counts(used * 10) } }));
  });
  const drawer = page.getByRole("dialog", { name: "Token usage" });
  const bars = page.locator("[data-usage-bar]");
  const tooltip = page.locator(".rex-usage-tooltip");
  const plot = page.locator("[data-usage-plot]");
  const inDrawer = async () => {
    const [tip, box] = await Promise.all([tooltip.boundingBox(), page.locator("#token-usage-scroll").boundingBox()]);
    expect(tip.x).toBeGreaterThanOrEqual(box.x);
    expect(tip.x + tip.width).toBeLessThanOrEqual(box.x + box.width);
    expect(tip.y).toBeGreaterThanOrEqual(box.y);
    expect(tip.y + tip.height).toBeLessThanOrEqual(box.y + box.height);
  };
  const localTimes = () => bars.first().evaluate((bar) => {
    const time = (iso) => new Intl.DateTimeFormat(undefined, { hour: "numeric", minute: "2-digit", second: "2-digit" }).format(new Date(iso));
    return `${time(bar.dataset.start)} – ${time(bar.dataset.stop)}`;
  });

  await login(page);
  await connected(page);
  await page.getByTestId("open-activity-btn").click();
  await page.getByTestId("toggle-add-host-btn").click();
  const form = page.getByTestId("host-profile-form");
  await form.getByLabel("Connection Kind").selectOption("local_unix");
  await expect(form.getByLabel("Host ID")).toHaveCount(1);
  await form.getByLabel("Host ID").fill("e2e-chart");
  await form.getByLabel("Display Name").fill("Chart");
  await form.getByLabel("token_flow URL").fill(`http://127.0.0.1:${tokenFlow.address().port}`);
  await form.getByLabel("Access token").fill("e2e-token-0123456789-0123456789-0123456789");
  await form.getByLabel("Access token").press("Enter");
  await expect(form).toHaveCount(0);
  await page.keyboard.press("Escape");

  await page.locator("#open-token-usage").click();
  await expect(bars).toHaveCount(30);
  await drawer.getByText("5m", { exact: true }).click();
  await expect(page.locator("#token-usage-chart")).toHaveAttribute("data-range", "5m");
  expect(await bars.first().getAttribute("aria-label")).toContain(`${await localTimes()}: `);
  await expect(drawer.locator("[data-usage-axis] time").first()).not.toContainText("UTC");

  // The mouse opens it over the whole column, and leaving closes it.
  const box = await plot.boundingBox();
  await page.mouse.move(box.x + box.width / 2, box.y + 12);
  await expect(tooltip).toBeVisible();
  await expect(tooltip).toContainText(/Claude.*Total.*New input.*Output.*Cache reads/);
  await inDrawer();
  await page.mouse.move(box.x + box.width / 2, box.y - 60);
  await expect(tooltip).toBeHidden();

  // With the keyboard there is one tab stop, which starts at the newest bar.
  await drawer.getByRole("radio", { name: "5m" }).focus();
  await page.keyboard.press("Tab");
  await expect(tooltip).toContainText("so far");
  await page.keyboard.press("Home");
  await expect(tooltip).toContainText(await localTimes());
  await inDrawer();
  await page.keyboard.press("End");
  for (let i = 0; i < 10; i++) await page.keyboard.press("ArrowLeft");
  await inDrawer();
  const focused = () => page.evaluate(() => document.activeElement.dataset.start);
  const start = await focused();
  const span = (await tooltip.locator("p").textContent());
  const usage = await tooltip.locator("dl").first().textContent();

  // Both stay with their bar while new numbers and bars arrive.
  const newest = await bars.last().getAttribute("data-start");
  await expect(bars.last()).not.toHaveAttribute("data-start", newest, { timeout: 25_000 });
  await expect(tooltip.locator("dl").first()).not.toHaveText(usage, { timeout: 15_000 });
  expect(await focused()).toBe(start);
  await expect(tooltip.locator("p")).toHaveText(span);
  await expect(bars.and(page.locator("[tabindex='0']"))).toHaveCount(1);

  // The first Escape closes the tooltip, and the second one the drawer.
  await page.keyboard.press("Escape");
  await expect(tooltip).toBeHidden();
  expect(await focused()).toBe(start);
  await page.keyboard.press("ArrowRight");
  await expect(tooltip).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(tooltip).toBeHidden();

  // It closes the tooltip of the mouse without going back to that of the focus.
  await page.keyboard.press("ArrowLeft");
  await expect(tooltip).toBeVisible();
  const plotBox = await plot.boundingBox();
  await page.mouse.move(plotBox.x + 5, plotBox.y + 12);
  await expect(tooltip.locator("p")).not.toHaveText(span);
  await page.keyboard.press("Escape");
  await expect(tooltip).toBeHidden();
  await page.mouse.move(plotBox.x + 5, plotBox.y - 60);
  await expect(tooltip).toBeHidden();
  expect(await focused()).toBe(start);

  await page.keyboard.press("Escape");
  await expect(drawer).toHaveCount(0);

  // The timeframe is remembered. A finger opens the tooltip, and elsewhere closes it.
  await page.setViewportSize({ width: 390, height: 844 });
  await page.keyboard.press("Control+Shift+P");
  await page.locator("#command-palette-dialog input").first().fill("token usage");
  await page.getByText("Open Token Usage").click();
  await expect(drawer.getByRole("radio", { name: "5m" })).toBeChecked();
  await expect(bars).toHaveCount(30);
  const touch = (locator, x) => locator.evaluate((element, x) => {
    const { left, top, width } = element.getBoundingClientRect();
    const at = { bubbles: true, pointerId: 7, pointerType: "touch", clientX: left + x * width, clientY: top + 20 };
    for (const type of ["pointerdown", "pointerup", "pointerleave"]) element.dispatchEvent(new PointerEvent(type, at));
  }, x);
  for (const x of [0.01, 0.25, 0.5, 0.75, 0.99]) {
    await touch(plot, x);
    await expect(tooltip).toBeVisible();
    await inDrawer();
  }
  await touch(drawer.locator("h2"), 0.5);
  await expect(tooltip).toBeHidden();
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(390);

  await drawer.getByText("7d", { exact: true }).click();
  await expect(bars).toHaveCount(28);
  await expect(drawer).toContainText("UTC days");
  expect(await bars.first().getAttribute("aria-label")).toMatch(/^\w{3} \d+, \d\d:00 – \d\d:00 UTC: /);

  // Without a chart the timeframes are the last tab stop.
  used = 0;
  await drawer.getByText("1h", { exact: true }).click();
  await expect(drawer).toContainText("No usage in this timeframe.");
  await drawer.getByRole("radio", { name: "1h" }).focus();
  await page.keyboard.press("Tab");
  await expect(drawer.getByRole("button", { name: "Close", exact: true })).toBeFocused();
  await expect(page.getByTestId(/^pane-status-/).first()).toHaveText("Connected");
});

test("interactive UI panels: hosts/activity drawer, forwards/downloads, and mobile toolbar", async ({ page }) => {
  await login(page);
  await connected(page);

  // Hosts & Activity drawer
  await page.getByTestId("open-activity-btn").click();
  await expect(page.getByTestId("activity-drawer")).toBeVisible();
  await expect(page.getByTestId("host-item-local")).toBeVisible();
  await page.getByTestId("close-activity-btn").click();
  await expect(page.getByTestId("activity-drawer")).toHaveCount(0);

  // Loopback Forwards & Download path validation modal
  await page.getByTestId("open-forwards-btn").click();
  await expect(page.getByTestId("forwards-modal")).toBeVisible();
  await page.getByTestId("forward-target-port").fill("3000");
  await page.getByTestId("forward-listen-port").fill("14000");
  await page.getByTestId("create-forward-btn").click();
  const fwdRow = page.getByTestId(/^forward-row-/).first();
  await expect(fwdRow).toBeVisible();
  await expect(fwdRow).toContainText("127.0.0.1:14000 → 127.0.0.1:3000");
  await page.getByTestId(/^close-forward-/).first().click();
  await expect(page.getByTestId(/^forward-row-/)).toHaveCount(0);

  await page.getByTestId("download-path-input").fill("/tmp/../etc/passwd");
  await page.getByTestId("start-download-btn").click();
  await expect(page.getByRole("alert")).toContainText("path_traversal_rejected");
  await page.getByTestId("download-path-input").fill("/var/log/app.log");
  await page.getByTestId("start-download-btn").click();
  await expect(page.getByTestId(/^download-link-/).first()).toBeVisible();
  await page.getByTestId("close-forwards-btn").click();
  await expect(page.getByTestId("forwards-modal")).toHaveCount(0);

  if (process.env.REXWEB_CAPTURE_SCREENSHOTS === "1") {
    await page.screenshot({ path: "docs/screenshots/desktop-workspace.png" });
  }

  // 4. Responsive mobile UX on narrow viewport (390x844)
  await page.setViewportSize({ width: 390, height: 844 });
  await expect(page.getByTestId("sessions-sidebar")).toBeHidden();
  await expect(page.getByTestId("mobile-nav-btn")).toBeVisible();

  // Zero horizontal overflow on mobile
  const overflow = await page.evaluate(
    () => document.documentElement.scrollWidth - window.innerWidth
  );
  expect(overflow).toBeLessThanOrEqual(1);

  // Open slide-over sessions drawer and select a session (closes drawer automatically)
  await page.getByTestId("mobile-nav-btn").click();
  await expect(page.getByTestId("sessions-sidebar")).toBeVisible();
  const filter = page.getByTestId("session-filter-input");
  await filter.fill("no-fixture-matches-this");
  await expect(page.getByText("No matching sessions.")).toBeVisible();
  await filter.fill("");
  await filter.press("Escape");
  await expect(page.getByTestId("sessions-sidebar")).toBeHidden();
  await page.getByTestId("mobile-nav-btn").click();
  await page.getByTestId("session-item-session:fake-1").click();
  await expect(page.getByTestId("sessions-sidebar")).toBeHidden();

  const renameTab = page.getByRole("button", { name: "Rename tab" }).first();
  await expect(renameTab).toHaveCSS("opacity", "1");
  await renameTab.click();
  const renameForm = page.locator('[phx-submit="submit_rename_window"]');
  await expect(renameForm).toBeVisible();
  await renameForm.getByRole("textbox").press("Escape");
  await expect(renameForm).toHaveCount(0);
  await expect(tabs(page).first()).toBeFocused();

  // Terminal occupies full width on mobile
  const termBox = await host(page).boundingBox();
  expect(termBox.width).toBeGreaterThanOrEqual(350);

  // Mobile modifier toolbar has >= 38px touch targets and working Ctrl latch
  const toolbar = page.getByTestId("mobile-toolbar");
  await expect(toolbar).toBeVisible();
  const ctrlBtn = toolbar.locator('[data-mobile-mod="Ctrl"]');
  const ctrlBox = await ctrlBtn.boundingBox();
  expect(ctrlBox.height).toBeGreaterThanOrEqual(38);
  await ctrlBtn.click();
  await expect(ctrlBtn).toHaveAttribute("aria-pressed", "true");
  await ctrlBtn.click();
  await expect(ctrlBtn).toHaveAttribute("aria-pressed", "false");

  if (process.env.REXWEB_CAPTURE_SCREENSHOTS === "1") {
    await page.screenshot({ path: "docs/screenshots/mobile-workspace.png" });
  }
});

test("initializes ghostty-web via SRI on a non-localhost HTTP origin (no crypto.subtle) and blocks tampered WASM", async ({ browserName }) => {
  test.skip(browserName !== "chromium", "Non-localhost host resolver rule is Chromium-specific");
  const lanUrl = process.env.REXWEB_E2E_LAN_URL;
  expect(lanUrl).toMatch(/^http:\/\/rexweb\.lan\.test:\d+$/);

  const lanBrowser = await chromium.launch({
    args: ["--host-resolver-rules=MAP rexweb.lan.test 127.0.0.1"],
  });

  try {
    const context = await lanBrowser.newContext({ baseURL: lanUrl });
    const page = await context.newPage();

    await page.goto(`${lanUrl}/login`);
    await page.locator("#username").fill("operator");
    await page.locator("#password").fill(process.env.REXWEB_E2E_PASSWORD);
    await page.locator('button[type="submit"]').click();
    await expect(page).toHaveURL(new RegExp(`^${lanUrl.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}/$`));

    // Confirm genuine non-secure HTTP context where crypto.subtle is unavailable
    const envCheck = await page.evaluate(() => ({
      origin: window.location.origin,
      isSecureContext: window.isSecureContext,
      hasSubtle: Boolean(window.crypto && window.crypto.subtle),
    }));
    expect(envCheck).toEqual({
      origin: lanUrl,
      isSecureContext: false,
      hasSubtle: false,
    });

    // ghostty-web must still initialize via native SRI and hydrate the snapshot
    await connected(page);
    await expect.poll(() => screen(page)).toMatchObject({
      text: expect.stringContaining("M6_SNAPSHOT 日本語"),
      alternate: true,
    });

    // Tampered ghostty-web-vt.wasm must STILL be refused by SRI on plain HTTP LAN
    const tamperPage = await context.newPage();
    await tamperPage.route("**/wasm/ghostty-web-vt.wasm", async (route) => {
      await route.fulfill({
        status: 200,
        contentType: "application/wasm",
        body: Buffer.from([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0xff]),
      });
    });
    await tamperPage.goto(`${lanUrl}/`);
    await expect(tamperPage.getByTestId(/^pane-status-/)).toContainText(/Renderer failed/i, {
      timeout: 10_000,
    });

    await context.close();
  } finally {
    await lanBrowser.close();
  }
});

test("forwards mouse wheel as SGR wheel events instead of arrow keys in alternate-screen TUIs", async ({ page }) => {
  const sentInputs = [];
  page.on("websocket", (ws) => {
    if (!ws.url().endsWith("/ws/terminal")) return;
    ws.on("framesent", ({ payload }) => {
      if (typeof payload !== "string") return;
      try {
        const msg = JSON.parse(payload);
        if (msg.type === "input") sentInputs.push(msg.data);
      } catch {
        // Ignore non-JSON frames
      }
    });
  });

  await login(page);
  await connected(page);

  // Enable alternate screen + SGR mouse tracking (?1049h ?1000h ?1006h), as chat harnesses do.
  await page.evaluate(() => window.__rexwebSendActiveInput("\x1b[?1049h\x1b[?1000h\x1b[?1006hMOUSE_WHEEL_READY"));
  await expect.poll(() => screen(page)).toMatchObject({
    text: expect.stringContaining("MOUSE_WHEEL_READY"),
    alternate: true,
  });

  sentInputs.length = 0;
  const box = await host(page).locator("canvas").boundingBox();
  expect(box).not.toBeNull();
  await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);

  await page.mouse.wheel(0, -100);
  await expect.poll(() => sentInputs.join("")).toMatch(/\x1b\[<64;\d+;\d+M/);
  expect(sentInputs.join("")).not.toContain("\x1b[A");

  sentInputs.length = 0;
  await page.mouse.wheel(0, 100);
  await expect.poll(() => sentInputs.join("")).toMatch(/\x1b\[<65;\d+;\d+M/);
  expect(sentInputs.join("")).not.toContain("\x1b[B");

  // Disable mouse tracking and DEC mode 1007 (alternate scroll): wheel must not emit arrow keys.
  await page.evaluate(() => window.__rexwebSendActiveInput("\x1b[?1000l\x1b[?1006l\x1b[?1007lALT_SCROLL_OFF"));
  await expect.poll(() => screen(page)).toMatchObject({
    text: expect.stringContaining("ALT_SCROLL_OFF"),
    alternate: true,
  });

  sentInputs.length = 0;
  await page.mouse.wheel(0, -100);
  await page.mouse.wheel(0, 100);
  await page.waitForTimeout(150);
  expect(sentInputs.join("")).toBe("");
});

test("drags panes to reorder them and drops a pane onto New Tab to move it to a new tab", async ({ page }) => {
  await login(page);
  await connected(page);

  const initialTabs = await tabs(page).count();
  await page.getByTestId("new-window-btn").click();
  await expect(tabs(page)).toHaveCount(initialTabs + 1, { timeout: 10_000 });
  await connected(page);

  // Split once so we have two side-by-side panes in the new tab
  await pane(page).first().getByTestId(/^split-right-/).click();
  await expect(pane(page)).toHaveCount(2, { timeout: 10_000 });

  const paneIds = async () =>
    page.locator("[data-pane-drop-target]").evaluateAll((els) => els.map((e) => e.dataset.paneDropTarget));

  const [firstId, secondId] = await paneIds();
  expect(firstId).toBeTruthy();
  expect(secondId).toBeTruthy();
  expect(firstId).not.toBe(secondId);

  // Drag the first pane's header onto the center of the second pane to swap their order
  await page
    .locator(`[data-pane-drag-handle="${firstId}"]`)
    .dragTo(page.locator(`[data-pane-drop-target="${secondId}"]`));

  await expect.poll(paneIds, { timeout: 10_000 }).toEqual([secondId, firstId]);

  // Drag the second pane's header onto the "+ Tab" button to move it into a new tab
  await page
    .locator(`[data-pane-drag-handle="${secondId}"]`)
    .dragTo(page.getByTestId("new-window-btn"));

  await expect(tabs(page)).toHaveCount(initialTabs + 2, { timeout: 10_000 });
  await expect.poll(paneIds, { timeout: 10_000 }).toEqual([secondId]);

  // Switch back to the source tab and verify only firstId remains there
  await tabs(page).nth(initialTabs).click();
  await expect.poll(paneIds, { timeout: 10_000 }).toEqual([firstId]);

  // Drag firstId onto the promoted tab in the tab bar to move it alongside secondId
  await page
    .locator(`[data-pane-drag-handle="${firstId}"]`)
    .dragTo(tabs(page).nth(initialTabs + 1));

  await expect(tabs(page)).toHaveCount(initialTabs + 1, { timeout: 10_000 });
  await expect.poll(paneIds, { timeout: 10_000 }).toEqual([secondId, firstId]);

  // Clean up the test tab so subsequent tests start with a clean state
  await page.getByTitle("Close tab").last().click();
  await expect(page.getByTestId("action-confirm-dialog")).toBeVisible();
  await page.getByTestId("confirm-accept-btn").click();
  await expect(tabs(page)).toHaveCount(initialTabs, { timeout: 10_000 });
});
