import { expect } from "../assets/node_modules/@playwright/test/index.mjs";
import { request } from "node:http";
import { randomBytes } from "node:crypto";

export const host = (page) => page.locator('[phx-hook="TerminalHook"]');
export const pane = (page) => page.locator('[id^="pane-frame-"]');
export const tabs = (page) => page.getByTestId(/^window-tab-/);
export const login = async (page) => {
  await page.goto("/");
  await expect(page).toHaveURL(/\/login$/);
  await page.locator("#username").fill("operator");
  await page.locator("#password").fill(process.env.REXWEB_E2E_PASSWORD);
  await page.locator('button[type="submit"]').click();
  await expect(page).toHaveURL(process.env.REXWEB_E2E_URL + "/");
};

export async function screen(page) {
  return page.evaluate(() => {
    const term = window.__rexwebTerminal;
    return term && {
      text: term.getViewportText(),
      cursor: term.getCursor(),
      size: term.getDimensions(),
      alternate: term.isAlternateBuffer(),
    };
  });
}

export async function connected(page) {
  await expect(page.getByTestId(/^pane-status-/).first()).toHaveText("Connected");
}

export async function paste(page, text) {
  await host(page).first().locator("textarea").evaluate((textarea, data) => {
    const event = new Event("paste", { bubbles: true, cancelable: true });
    Object.defineProperty(event, "clipboardData", {
      value: { getData: (type) => type === "text/plain" ? data : "" },
    });
    textarea.dispatchEvent(event);
  }, text);
}

export async function upgradeStatus({ origin, cookie } = {}) {
  const url = new URL("/ws/terminal", process.env.REXWEB_E2E_URL);
  return new Promise((resolve, reject) => {
    const req = request(url, { headers: {
      Connection: "Upgrade", Upgrade: "websocket",
      "Sec-WebSocket-Key": randomBytes(16).toString("base64"),
      "Sec-WebSocket-Version": "13", "Sec-WebSocket-Protocol": "rexweb.terminal.v1",
      ...(origin && { Origin: origin }), ...(cookie && { Cookie: cookie }),
    } });
    req.on("response", (response) => {
      response.resume();
      resolve(response.statusCode);
    });
    req.on("upgrade", (_response, socket) => {
      socket.destroy();
      resolve(101);
    });
    req.on("error", reject);
    req.setTimeout(3000, () => req.destroy(new Error("Upgrade probe timed out")));
    req.end();
  });
}

export function observeWire(page, marker) {
  const observation = { terminalBinary: 0, liveFrames: 0, leaked: false, grant: null, writable: null, inputFrames: 0, resizeFrames: 0 };
  page.on("websocket", (socket) => {
    const pathname = new URL(socket.url()).pathname;
    if (pathname === "/live/websocket") {
      const detect = ({ payload }) => {
        observation.liveFrames++;
        if (String(payload).includes(marker)) observation.leaked = true;
      };
      socket.on("framereceived", detect);
      socket.on("framesent", detect);
    }
    if (pathname === "/ws/terminal") {
      socket.on("framereceived", ({ payload }) => {
        if (Buffer.isBuffer(payload)) observation.terminalBinary++;
        if (typeof payload === "string") {
          const message = JSON.parse(payload);
          if (["ready", "permission"].includes(message.type)) observation.writable = message.writable;
        }
      });
      socket.on("framesent", ({ payload }) => {
        if (typeof payload !== "string") return;
        const message = JSON.parse(payload);
        if (message.type === "auth") observation.grant = message.grant;
        if (message.type === "input") observation.inputFrames++;
        if (message.type === "resize") observation.resizeFrames++;
      });
    }
  });
  return observation;
}
