import { test, expect } from "../assets/node_modules/@playwright/test/index.mjs";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createConnection, createServer } from "node:net";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import { connected, host, login, observeWire, pane, paste, screen, tabs } from "./browser.mjs";

function executable(names) {
  return names.find((name) => process.env.PATH.split(delimiter).some((dir) => existsSync(join(dir, name))));
}

function fixtureLabel(fixture) {
  return `${process.env.REXWEB_E2E_SESSION}-${test.info().project.name}-${fixture}`;
}

async function selectFixture(page, fixture) {
  const session = page.getByRole("button", { name: fixtureLabel(fixture), exact: true });
  await session.click();
  await expect(session).toHaveAttribute("aria-current", "true");
}

async function start(page, fixture) {
  await login(page);
  await selectFixture(page, fixture);
  await connected(page);
  await host(page).locator("canvas").click();
  await expect(host(page)).toBeFocused();
}

async function command(page, value) {
  await host(page).focus();
  await paste(page, value);
  await page.keyboard.press("Enter");
}

async function rendered(page, marker) {
  await expect.poll(() => screen(page)).toMatchObject({ text: expect.stringContaining(marker) });
}

test("updates agent badges when Rex reports Done, Working, and Idle in an open session", async ({ page }) => {
  await start(page, "agent-status");
  const tab = page.getByTestId(/^tab-agent-status-/);
  const paneStatus = page.getByTestId(/^program-status-/);
  for (const [state, label] of [["done", "Done"], ["working", "Working"], ["idle", "Idle"]]) {
    await command(page, `printf '\\033]7501;state=${state}:app=rexweb-test\\033\\\\'`);
    await expect(tab).toHaveText(label);
    await expect(paneStatus).toHaveText(label);
  }
  await command(page, "printf '\\033]7501;id=tool:state=working:app=rexweb-test\\033\\\\'");
  await expect(tab).toHaveText("Working");
  await expect(paneStatus).toHaveText("Working");
  await command(page, "printf '\\033]7501;state=done:app=rexweb-test\\033\\\\'");
  await expect(tab).toHaveText("Done");
  await expect(paneStatus).toHaveText("Done");
  await command(page, "printf '\\033]7501;state=clear\\033\\\\'");
  await expect(tab).toHaveCount(0);
  await expect(paneStatus).toHaveCount(0);
});

test("moves a floating pane and docks the same terminal back into tiles", async ({ page }) => {
  await start(page, "agent-status");
  const floatFocused = async () => {
    await page.getByTestId("open-palette-btn").click();
    await page.getByTestId("palette-item-pane.float").click();
    const layer = page.locator("[data-layer-id]");
    await expect(layer).toHaveCount(1);
    return layer;
  };

  // With no tiled anchor, docking opens a tab and keeps the original terminal.
  let layer = await floatFocused();
  const original = await layer.locator(".rex-terminal-host").getAttribute("id");
  await layer.getByRole("button", { name: "Dock in new tab", exact: true }).click();
  await expect(layer).toHaveCount(0);
  await expect(page.locator(".rex-terminal-host")).toHaveCount(2);
  await expect(page.locator(`[id="${original}"]`)).toBeVisible();

  layer = await floatFocused();
  const moved = await layer.locator(".rex-terminal-host").getAttribute("id");
  const handle = layer.locator("[data-layer-drag-handle]");
  const previous = await layer.getAttribute("data-bounds");
  const box = await handle.boundingBox();
  await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
  await page.mouse.down();
  await page.mouse.move(box.x + box.width / 2 + 60, box.y + box.height / 2 + 35, { steps: 6 });
  await page.mouse.up();
  await expect(layer).not.toHaveAttribute("data-bounds", previous);

  const dragged = await layer.getAttribute("data-bounds");
  await handle.press("ArrowRight");
  await expect(layer).not.toHaveAttribute("data-bounds", dragged);

  await layer.getByRole("button", { name: "Dock", exact: true }).click();
  await expect(layer).toHaveCount(0);
  await expect(page.locator(".rex-terminal-host")).toHaveCount(2);
  await expect(page.locator(`[id="${moved}"]`)).toBeVisible();
});

test("renders shell ANSI/Unicode, resizes the PTY and retains its process across browser closure", async ({ page, context }) => {
  await start(page, "shell");
  const marker = `M6_SHELL_${test.info().project.name}:`;
  const outputLine = async () => (await screen(page)).text.split("\n").find((line) => line.startsWith(marker));
  await page.keyboard.type("export M6_PROCESS=$$");
  await page.keyboard.press("Enter");
  await command(page, `printf '\\033[32m${marker}%s 日本語\\033[0m\\n' "$M6_PROCESS"`);
  await expect.poll(outputLine).toMatch(/:\d+ 日本語/);
  const original = (await outputLine()).match(/:(\d+) 日本語/)[1];
  await expect.poll(() => page.evaluate((marker) => {
    const term = window.__rexwebTerminal;
    const row = term.getViewportText().split("\n").findIndex((line) => line.startsWith(marker));
    return row >= 0 ? term.getForeground(row, 0) : null;
  }, marker)).toBe(2); // ANSI green

  await page.getByTitle("Toggle terminal dark/light theme").click();
  await expect.poll(() => host(page).locator("canvas").evaluate((canvas) =>
    Array.from(canvas.getContext("2d").getImageData(0, 0, 1, 1).data)
  )).toEqual([255, 255, 255, 255]);
  await connected(page);
  await rendered(page, `${marker}${original} 日本語`);
  await command(page, "printf 'M6_THEME_PID:%s\\n' \"$$\"");
  await rendered(page, `M6_THEME_PID:${original}`);

  const initialSize = (await screen(page)).size;
  await page.setViewportSize({ width: 1030, height: 670 });
  await expect.poll(async () => (await screen(page)).size).not.toEqual(initialSize);
  const { rows, cols } = (await screen(page)).size;
  await command(page, "stty size");
  await expect.poll(async () => (await screen(page)).text.split("\n")).toContain(`${rows} ${cols}`);

  await page.close();
  const reopened = await context.newPage();
  await reopened.goto("/");
  await selectFixture(reopened, "shell");
  await connected(reopened);
  await command(reopened, "printf 'M6_PROCESS:%s:%s\\n' \"$M6_PROCESS\" \"$$\"");
  await rendered(reopened, `M6_PROCESS:${original}:${original}`);
});

test("reattaches to running Vim or Neovim with known cells and cursor", async ({ page }) => {
  const vim = executable(["nvim", "vim", "vim.tiny"]);
  test.skip(!vim, "Vim or Neovim binary unavailable");
  await start(page, "vim");
  await command(page, "echo M7_''PRE_VIM_PRIMARY");
  await rendered(page, "M7_PRE_VIM_PRIMARY");
  const openVim = `TERM=xterm-256color ${vim} -Nu NONE -i NONE -n -c 'normal! 0lll' vim-fixture.txt`;
  const expected = { text: expect.stringMatching(/^M6_VIM\n/), alternate: true, cursor: { x: 3, y: 0 } };
  await command(page, openVim);
  await expect.poll(() => screen(page)).toMatchObject(expected);
  await page.keyboard.type(":qa!");
  await page.keyboard.press("Enter");
  await expect.poll(() => screen(page)).toMatchObject({ alternate: false });
  await rendered(page, "M7_PRE_VIM_PRIMARY");

  await command(page, openVim);
  await expect.poll(() => screen(page)).toMatchObject(expected);
  const selected = await host(page).getAttribute("data-session-id");
  await page.reload();
  await connected(page);
  await expect(host(page)).toHaveAttribute("data-session-id", selected);
  await host(page).focus();
  await expect.poll(() => screen(page)).toMatchObject(expected);
  await page.keyboard.type(":qa!");
  await page.keyboard.press("Enter");
  await expect.poll(() => screen(page)).toMatchObject({ alternate: false });
  const primaryRestored = await page.evaluate(() =>
    window.__rexwebTerminal.getBufferText().includes("M7_PRE_VIM_PRIMARY"));
  console.log(`Vim reattachment kept the prior primary-screen marker: ${primaryRestored}`);
  await command(page, "echo M6_''AFTER_VIM");
  await rendered(page, "M6_AFTER_VIM");
});

test("reattaches to running htop", async ({ page }) => {
  test.skip(!executable(["htop"]), "htop binary unavailable");
  await start(page, "htop");
  await command(page, "TERM=xterm-256color htop -p $$");
  const expected = { text: expect.stringContaining("F10"), alternate: true };
  await expect.poll(() => screen(page)).toMatchObject(expected);
  const selected = await host(page).getAttribute("data-session-id");
  await page.reload();
  await connected(page);
  await expect(host(page)).toHaveAttribute("data-session-id", selected);
  await host(page).focus();
  await expect.poll(() => screen(page)).toMatchObject(expected);
  await page.keyboard.press("q");
  await expect.poll(() => screen(page)).toMatchObject({ alternate: false });
});

test("reattaches to nested tmux and returns to Rex shell", async ({ page }) => {
  test.skip(!executable(["tmux"]), "tmux binary unavailable");
  await start(page, "tmux");
  const socket = join(process.env.REXWEB_E2E_HOME, `tmux-${test.info().project.name}.sock`);
  await command(page, `TERM=xterm-256color tmux -S "${socket}" -f /dev/null new-session "/bin/bash --noprofile --norc"`);
  await expect.poll(() => screen(page)).toMatchObject({ alternate: true });
  await command(page, "echo M6_''NESTED_TMUX");
  await rendered(page, "M6_NESTED_TMUX");
  const selected = await host(page).getAttribute("data-session-id");
  await page.reload();
  await connected(page);
  await expect(host(page)).toHaveAttribute("data-session-id", selected);
  await host(page).focus();
  await expect.poll(() => screen(page)).toMatchObject({
    text: expect.stringContaining("M6_NESTED_TMUX"), alternate: true,
  });
  await page.keyboard.type("exit");
  await page.keyboard.press("Enter");
  await expect.poll(() => screen(page)).toMatchObject({ alternate: false });
});

test("renames a disposable Rex session and splits, resizes, zooms and closes its tab", async ({ page }) => {
  await start(page, "workspace");
  const sessionButton = page.getByRole("button", { name: fixtureLabel("workspace"), exact: true });
  const sessionId = await sessionButton.getAttribute("phx-value-session_id");
  await page.locator(`[phx-click="start_rename_session"][phx-value-session_id="${sessionId}"]`).click();
  const label = page.locator('[phx-submit="submit_rename_session"] input[name="label"]');
  const renamed = fixtureLabel("workspace") + "-renamed";
  await label.fill(renamed);
  await label.press("Enter");
  await expect(page.getByRole("button", { name: renamed, exact: true })).toBeVisible();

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
  await page.reload();
  // The selected session's button also names its tab count, so find it by its ID.
  await page.getByTestId(`session-item-${sessionId}`).click();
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
});

test("fits split, new tab and reopened terminals to their panes without a page refresh", async ({ page }) => {
  await start(page, "pane-fit");
  // The host clips an oversized canvas and leaves a gap around an undersized one.
  // Less than two cells of slack on each axis means the PTY size matches its pane.
  const slack = (terminal) => terminal.evaluate((el) => {
    const term = window.__rexwebTerminals?.[el.dataset.blockId];
    const canvas = el.querySelector("canvas");
    if (!term || !canvas) return null;
    const { cols, rows } = term.getDimensions();
    const box = canvas.getBoundingClientRect();
    const style = getComputedStyle(el);
    const width = el.clientWidth - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight);
    const height = el.clientHeight - parseFloat(style.paddingTop) - parseFloat(style.paddingBottom);
    return Math.max(
      Math.abs(width - 15 - box.width) / (box.width / cols),
      Math.abs(height - box.height) / (box.height / rows)
    );
  });
  const fits = async (count) => {
    await expect(host(page)).toHaveCount(count);
    for (let index = 0; index < count; index++) {
      await expect(pane(page).nth(index).getByTestId(/^pane-status-/)).toHaveText("Connected");
      await expect.poll(() => slack(host(page).nth(index)), { timeout: 8000 }).toBeLessThan(2);
    }
  };

  await fits(1);
  await pane(page).first().getByTitle("Split Right").click();
  await fits(2);
  await pane(page).last().getByTitle("Split Down").click();
  await fits(3);

  await pane(page).last().getByTitle("Close pane").click();
  await page.getByTestId("confirm-accept-btn").click();
  await fits(2);
  await page.setViewportSize({ width: 1130, height: 760 });
  await fits(2);
  await page.keyboard.press("Control+Shift+U");
  await fits(3);

  await page.getByTestId("new-window-btn").click();
  await expect(tabs(page)).toHaveCount(2);
  await fits(1);
});

test("checks one PTY query response, arrow and control keys, bracketed paste and SGR mouse", async ({ page }) => {
  test.skip(!executable(["python3"]), "Python 3 PTY fixture unavailable");
  await start(page, "input");
  await command(page, "python3 pty_probe.py");
  await rendered(page, "M7_QUERY_OK");
  await rendered(page, "WAIT_KEY");
  await page.keyboard.press("ArrowUp");
  await rendered(page, "M7_ARROW_OK");
  await rendered(page, "WAIT_CTRL");
  await page.keyboard.press("Control+c");
  await rendered(page, "M7_CTRL_OK");
  await rendered(page, "WAIT_PASTE");
  await paste(page, "貼り付け");
  await rendered(page, "M7_PASTE_OK");
  await rendered(page, "WAIT_MOUSE");
  await host(page).locator("canvas").click();
  await rendered(page, "M7_MOUSE_OK");
});

test("renders a bounded Unicode burst and keeps the recent screen on fresh attachment", async ({ page }) => {
  await start(page, "history");
  await command(page,
    "for n in {1..600}; do printf 'M7_LINE_%04d café 界 e\\314\\201 🔹\\n' \"$n\"; done");
  await rendered(page, "M7_LINE_0600 café 界 é 🔹");
  const history = () => page.evaluate(() => window.__rexwebTerminal.getBufferText());
  expect(await history()).toContain("M7_LINE_0001 café 界");
  await page.reload();
  await connected(page);
  await rendered(page, "M7_LINE_0600 café 界 é 🔹");
  console.log(`Ghostty hydration kept oldest measured line: ${(await history()).includes("M7_LINE_0001 café 界")}`);
});

test("keeps live Rex size ownership with the writer until the viewer takes over", async ({ page, context }) => {
  await start(page, "lease");
  await expect.poll(async () => (await screen(page)).size.cols).toBeGreaterThan(100);
  const writerSize = (await screen(page)).size;

  const viewer = await context.newPage();
  const wire = observeWire(viewer, "M7_TAKEOVER");
  const sessionId = await host(page).getAttribute("data-session-id");
  await viewer.setViewportSize({ width: 900, height: 630 });
  // Start directly in the writer's session so the wire counts describe this lease.
  await viewer.addInitScript((id) => sessionStorage.setItem("rexweb:workspace_session", id), sessionId);
  await viewer.goto("/");
  await expect(host(viewer)).toHaveAttribute("data-session-id", sessionId);
  await connected(viewer);
  await expect(viewer.getByRole("button", { name: "Take over" })).toBeVisible();
  expect(wire.writable).toBe(false);
  await expect.poll(async () => (await screen(viewer)).size).toEqual(writerSize);
  await viewer.keyboard.type("M7_TAKEOVER");
  expect(wire.inputFrames).toBe(0);
  expect(wire.resizeFrames).toBe(0);

  await viewer.getByRole("button", { name: "Take over" }).click();
  await expect.poll(() => wire.writable).toBe(true);
  await expect(page.getByRole("button", { name: "Take over" })).toBeVisible();
  await expect.poll(async () => (await screen(viewer)).size).not.toEqual(writerSize);
  const { rows, cols } = (await screen(viewer)).size;
  await command(viewer, "stty size");
  await expect.poll(async () => (await screen(viewer)).text.split("\n")).toContain(`${rows} ${cols}`);
});

test("downloads a real file through RexEx.Files via the browser modal and enforces single-use token", async ({ page }) => {
  await start(page, "download");
  const dir = mkdtempSync(join(tmpdir(), "rexweb-e2e-dl-"));
  const filePath = join(dir, "sample-live.txt");
  const expectedPayload = "RexWeb live download payload\nUTF-8: café 界 🔹\nline-3\n";
  writeFileSync(filePath, expectedPayload, "utf8");

  try {
    await page.getByTestId("open-forwards-btn").click();
    await expect(page.getByTestId("forwards-modal")).toBeVisible();
    await page.getByTestId("download-path-input").fill(filePath);
    await page.getByTestId("start-download-btn").click();

    const saveLink = page.locator('[data-testid^="download-link-"]').first();
    await expect(saveLink).toBeVisible({ timeout: 10000 });
    const href = await saveLink.getAttribute("href");
    expect(href).toMatch(/^\/downloads\/.+/);

    // Redeem with the authenticated browser context
    const resp = await page.request.get(href);
    expect(resp.status()).toBe(200);
    expect(await resp.text()).toBe(expectedPayload);

    // Second redemption of the same single-use token must fail with 404
    const replay = await page.request.get(href);
    expect(replay.status()).toBe(404);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("opens a real IPv4 loopback port forward via the browser modal, relays TCP traffic, and closes cleanly", async ({ page }) => {
  await start(page, "forward");

  // Start a disposable local TCP echo server on 127.0.0.1:0
  const echoServer = createServer((sock) => {
    sock.on("data", (chunk) => sock.write(chunk));
  });
  await new Promise((resolve) => echoServer.listen(0, "127.0.0.1", resolve));
  const targetPort = echoServer.address().port;

  try {
    await page.getByTestId("open-forwards-btn").click();
    await expect(page.getByTestId("forwards-modal")).toBeVisible();
    await page.getByTestId("forward-target-port").fill(String(targetPort));
    await page.getByTestId("forward-listen-port").fill("0");
    await page.getByTestId("create-forward-btn").click();

    const row = page.locator('[data-testid^="forward-row-"]').first();
    await expect(row).toBeVisible({ timeout: 10000 });
    const rowText = await row.innerText();
    const match = rowText.match(/127\.0\.0\.1:(\d+)\s*→/);
    expect(match).not.toBeNull();
    const listenPort = Number(match[1]);
    expect(listenPort).toBeGreaterThan(0);

    // Send real TCP payload through the Rex-owned loopback forward
    const echoed = await new Promise((resolve, reject) => {
      const client = createConnection({ host: "127.0.0.1", port: listenPort }, () => {
        client.write("REXWEB_LIVE_FORWARD_ECHO\n");
      });
      let buf = "";
      client.setTimeout(5000);
      client.on("data", (d) => {
        buf += d.toString("utf8");
        if (buf.includes("REXWEB_LIVE_FORWARD_ECHO\n")) {
          client.end();
          resolve(buf);
        }
      });
      client.on("error", reject);
      client.on("timeout", () => reject(new Error("TCP forward echo timeout")));
    });
    expect(echoed).toBe("REXWEB_LIVE_FORWARD_ECHO\n");

    // Close the forward from the UI and verify teardown
    await row.locator('[data-testid^="close-forward-"]').click();
    await expect(row).toHaveCount(0);
  } finally {
    await new Promise((resolve) => echoServer.close(resolve));
  }
});

test("reopens a closed pane with its original ID, live shell PID, and retained state via Undo Close (Ctrl+Shift+U)", async ({ page }) => {
  await start(page, "undo");
  await expect(pane(page)).toHaveCount(1);

  await pane(page).first().getByTitle("Split right").click();
  await expect(pane(page)).toHaveCount(2);

  const secondHost = host(page).last();
  await expect(secondHost).toHaveAttribute("data-block-id", /.+/);
  const originalBlockId = await secondHost.getAttribute("data-block-id");

  const paneScreen = async (blockId) =>
    page.evaluate(
      (id) => ({ text: (window.__rexwebTerminals?.[id] || window.__rexwebTerminal)?.getViewportText() || "" }),
      blockId
    );

  // Wait for the second pane terminal to connect, export a shell var, and capture its PID
  await expect(pane(page).last().getByTestId(/^pane-status-/)).toHaveText("Connected", { timeout: 10000 });
  await secondHost.click();
  await page.keyboard.type('export UNDO_E2E_STATE="preserved_ok"; echo "BEFORE_UNDO:$$:$UNDO_E2E_STATE"\n');
  await expect.poll(async () => (await paneScreen(originalBlockId)).text, { timeout: 10000 }).toMatch(/BEFORE_UNDO:\d+:preserved_ok/);
  const beforePid = (await paneScreen(originalBlockId)).text.match(/BEFORE_UNDO:(\d+):preserved_ok/)[1];

  // Close the newly created second pane via server-enforced confirmation dialog
  await pane(page).last().getByTitle("Close pane").click();
  await expect(page.getByTestId("action-confirm-dialog")).toBeVisible();
  await page.getByTestId("confirm-accept-btn").click();
  await expect(pane(page)).toHaveCount(1);

  // Press Ctrl+Shift+U to undo close and verify original block ID, live PID, and retained env var
  await page.keyboard.press("Control+Shift+U");
  await expect(pane(page)).toHaveCount(2, { timeout: 10000 });
  const reopenedHost = page.locator(`[data-block-id="${originalBlockId}"]`);
  await expect(reopenedHost).toBeVisible({ timeout: 10000 });
  await expect(pane(page).last().getByTestId(/^pane-status-/)).toHaveText("Connected", { timeout: 10000 });

  await reopenedHost.click();
  await page.keyboard.type('echo "AFTER_UNDO:$$:$UNDO_E2E_STATE"\n');
  await expect.poll(async () => (await paneScreen(originalBlockId)).text, { timeout: 10000 }).toContain(
    `AFTER_UNDO:${beforePid}:preserved_ok`
  );
});

test("detects a live listening TCP port in the pane and opens a one-click loopback forward", async ({ page }) => {
  test.skip(!executable(["python3"]), "Python 3 unavailable");
  await start(page, "ports");

  // Start a lightweight local TCP listener inside the Rex shell and print its allocated port
  await command(
    page,
    "python3 -c 'import socket,time; s=socket.socket(); s.bind((\"127.0.0.1\",0)); s.listen(1); print(\"LIVE_PORT:\" + str(s.getsockname()[1]), flush=True); time.sleep(30)' &"
  );
  await expect.poll(async () => (await screen(page)).text).toMatch(/LIVE_PORT:\d+/);
  const port = (await screen(page)).text.match(/LIVE_PORT:(\d+)/)[1];

  await page.getByTestId("open-forwards-btn").click();
  await expect(page.getByTestId("forwards-modal")).toBeVisible();

  const quickBtn = page.getByTestId(`quick-forward-${port}`);
  await expect.poll(async () => {
    if (await quickBtn.count()) return true;
    await page.getByTestId("refresh-ports-btn").click();
    return (await quickBtn.count()) > 0;
  }, { timeout: 10000, intervals: [400] }).toBe(true);

  await quickBtn.click();
  const row = page.locator('[data-testid^="forward-row-"]').first();
  await expect(row).toBeVisible({ timeout: 10000 });
  await expect(row).toContainText(`127.0.0.1:${port}`);

  await row.locator('[data-testid^="close-forward-"]').click();
  await expect(row).toHaveCount(0);
});
