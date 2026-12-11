import { test, expect } from "../assets/node_modules/@playwright/test/index.mjs";
import { checkWasm } from "../scripts/ghostty-wasm.mjs";
import { login, upgradeStatus } from "./browser.mjs";

test("boots the release, serves local assets and authenticates a real LiveView connection", async ({ page, context, request }) => {
  const origin = process.env.REXWEB_E2E_URL;
  const response = await request.get("/login");
  expect(response.status()).toBe(200);
  expect(response.headers()["content-security-policy"]).toMatch(/script-src 'self' 'wasm-unsafe-eval'/);
  const wasm = await request.get("/wasm/ghostty-vt-small.wasm");
  expect(wasm.status()).toBe(200);
  expect(wasm.headers()["content-type"]).toMatch(/^application\/wasm/);
  checkWasm(await wasm.body());

  const externalRequests = [];
  const pageErrors = [];
  page.on("request", (req) => {
    if (new URL(req.url()).origin !== origin) externalRequests.push(true);
  });
  page.on("pageerror", () => pageErrors.push(true));
  let joined = false;
  page.on("websocket", (socket) => {
    if (new URL(socket.url()).pathname !== "/live/websocket") return;
    socket.on("framereceived", ({ payload }) => {
      if (typeof payload !== "string") return;
      const [, , , event, message] = JSON.parse(payload);
      if (event === "phx_reply" && message.status === "ok" && message.response.rendered) joined = true;
    });
  });
  await login(page);
  await expect.poll(() => joined).toBe(true);
  expect(await upgradeStatus({ origin })).toBe(401);
  const cookie = (await context.cookies()).map(({ name, value }) => `${name}=${value}`).join("; ");
  expect(await upgradeStatus({ origin, cookie })).toBe(101);
  expect(externalRequests).toHaveLength(0);
  expect(pageErrors).toHaveLength(0);
  await page.getByTestId("logout-btn").click();
  await expect(page).toHaveURL(/\/login$/);
});
