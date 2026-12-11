import { test, expect } from "../assets/node_modules/@playwright/test/index.mjs";
import { readFile, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { connected, host, login, screen } from "./browser.mjs";

async function restart(service) {
  const directory = process.env.REXWEB_E2E_HOME;
  await writeFile(join(directory, "restart.request"), service, { flag: "wx" });
  await expect.poll(() => readFile(join(directory, `restart.${service}.done`), "utf8")
    .catch(() => ""), { timeout: 20_000 }).toBe(service);
}

test("reattaches after Phoenix restart and falls back when Rex no longer has the selected session", async ({ page }) => {
  test.setTimeout(60_000);
  const label = `${process.env.REXWEB_E2E_SESSION}-chromium-shell`;
  await login(page);
  await page.getByRole("button", { name: label, exact: true }).click();
  await connected(page);
  const originalSession = await host(page).getAttribute("data-session-id");
  await host(page).focus();
  await page.keyboard.type("export M7_ORIGINAL=$$");
  await page.keyboard.press("Enter");
  await page.keyboard.type("printf 'M7_BEFORE:%s\\n' \"$M7_ORIGINAL\"");
  await page.keyboard.press("Enter");
  await expect.poll(async () => (await screen(page)).text).toMatch(/M7_BEFORE:\d+/);
  const pid = (await screen(page)).text.match(/M7_BEFORE:(\d+)/)[1];

  await restart("phoenix");
  await login(page);
  await connected(page);
  await expect(host(page)).toHaveAttribute("data-session-id", originalSession);
  await host(page).focus();
  await page.keyboard.type("printf 'M7_AFTER:%s:%s\\n' \"$M7_ORIGINAL\" \"$$\"");
  await page.keyboard.press("Enter");
  await expect.poll(async () => (await screen(page)).text).toContain(`M7_AFTER:${pid}:${pid}`);

  await restart("rex");
  await expect(page.getByRole("button", { name: `${process.env.REXWEB_E2E_SESSION}-replacement`, exact: true })).toBeVisible({ timeout: 15_000 });
  await connected(page);
  await expect(host(page)).not.toHaveAttribute("data-session-id", originalSession);
  await expect(page.getByTestId("selection-notice")).toHaveText("Previously selected Rex session is unavailable");
});
