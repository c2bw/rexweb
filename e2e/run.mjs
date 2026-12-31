import { spawn } from "node:child_process";
import { pbkdf2Sync, randomBytes } from "node:crypto";
import { access, copyFile, mkdir, mkdtemp, readFile, rename, rm, stat, writeFile } from "node:fs/promises";
import { constants } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { delimiter, join, resolve } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { makeSnapshot } from "./fixture.mjs";
import { verifyWasm } from "../scripts/ghostty-wasm.mjs";

const mode = process.argv[2];
if (!["offline", "live", "release"].includes(mode)) throw new Error("Choose offline, live or release");
if (mode === "live" && (process.env.REXWEB_LIVE !== "1" || process.env.REXWEB_REX_SOCKET)) {
  throw new Error("Set REXWEB_LIVE=1 and unset REXWEB_REX_SOCKET. The harness creates its own Rex server.");
}

const root = mkdtemp(join(tmpdir(), "rexweb-m6-"));
const children = [];
const abort = new AbortController();
for (const signal of ["SIGINT", "SIGTERM"]) {
  process.once(signal, () => abort.abort(new Error(signal)));
}

function start(command, args, options = {}) {
  const child = spawn(command, args, { stdio: "ignore", ...options });
  const result = new Promise((done) => {
    child.once("error", () => done(127));
    child.once("close", (code) => done(code ?? 1));
  });
  const job = { child, result };
  children.push(job);
  return job;
}

async function run(command, args, options) {
  const job = start(command, args, options);
  const code = await Promise.race([
    job.result,
    delay(12 * 60_000, null, { signal: abort.signal, ref: false }).then(() => null),
  ]);
  if (code !== 0) throw new Error(`${command} exit status: ${code ?? "timeout"}`);
}

async function ready(job, check, label) {
  for (let attempt = 0; attempt < 300; attempt++) {
    if (!job.child.pid || job.child.exitCode !== null || job.child.signalCode !== null) break;
    if (await check().catch(() => false)) return;
    await delay(200, null, { signal: abort.signal });
  }
  throw new Error(`${label} failed to become ready`);
}

async function stop({ child, result }) {
  if (!child.pid || child.exitCode !== null || child.signalCode !== null) return;
  child.kill("SIGTERM");
  if (await Promise.race([result, delay(5000, "timeout", { ref: false })]) === "timeout") {
    child.kill("SIGKILL");
    await result;
  }
}

async function installed(command) {
  for (const dir of process.env.PATH.split(delimiter)) {
    if (await access(join(dir, command), constants.X_OK).then(() => true, () => false)) return true;
  }
  return false;
}

async function freePort() {
  const listener = createServer();
  await new Promise((done, reject) => {
    listener.once("error", reject);
    listener.listen(0, "127.0.0.1", done);
  });
  const { port } = listener.address();
  await new Promise((done, reject) => listener.close((error) => error ? reject(error) : done()));
  return port;
}

try {
  await verifyWasm();
  const directory = await root;
  const socket = join(directory, "rex.sock");
  const port = await freePort();
  const origin = `http://127.0.0.1:${port}`;
  const lanOrigin = `http://rexweb.lan.test:${port}`;
  const password = randomBytes(24).toString("hex");
  const salt = randomBytes(16);
  const hash = pbkdf2Sync(password, salt, 210000, 32, "sha256");
  const label = `rexweb-m6-${randomBytes(6).toString("hex")}`;
  const snapshot = join(directory, "snapshot.bin");
  const benchmark = mode === "offline" && process.env.REXWEB_E2E_BENCHMARK === "1";
  const restartTest = mode === "live" && process.env.REXWEB_E2E_RESTARTS === "1";
  const samples = join(directory, "samples.json");
  let restartRex;

  // Start Phoenix with a known endpoint even in release mode, where Rex is absent.
  const allowedOrigins = mode === "offline" ? `${origin},${lanOrigin}` : origin;
  const allowedHosts = mode === "offline" ? "127.0.0.1,rexweb.lan.test" : "127.0.0.1";
  const env = {
    ...process.env,
    MIX_ENV: "test", PORT: String(port), PHX_SERVER: "true", PHX_HOST: "127.0.0.1",
    SECRET_KEY_BASE: randomBytes(64).toString("hex"), RELEASE_DISTRIBUTION: "none",
    REXWEB_OPERATOR_USERNAME: "operator",
    REXWEB_OPERATOR_PASSWORD_HASH: `pbkdf2_sha256$210000$${salt.toString("base64")}$${hash.toString("base64")}`,
    REXWEB_ALLOWED_ORIGINS: allowedOrigins, REXWEB_ALLOWED_HOSTS: allowedHosts,
    REXWEB_E2E_LAN_URL: lanOrigin,
    REXWEB_REX_SOCKET: socket, REXWEB_E2E_MODE: mode, REXWEB_E2E_SNAPSHOT: snapshot,
    REXWEB_E2E_SAMPLES: benchmark ? samples : "",
  };

  if (mode === "offline") await makeSnapshot(snapshot, !benchmark);

  if (mode === "live") {
    const rex = process.env.REXWEB_REX_BIN || "rex";
    // Rex and its child shells inherit only this temporary home and a narrow environment.
    const rexEnv = {
      PATH: process.env.PATH, HOME: directory, XDG_CONFIG_HOME: join(directory, "config"),
      XDG_DATA_HOME: join(directory, "data"), XDG_STATE_HOME: join(directory, "state"),
      XDG_RUNTIME_DIR: directory, TERM: "xterm-256color", LANG: "C.UTF-8", SHELL: "/bin/bash",
    };
    await mkdir(rexEnv.XDG_CONFIG_HOME);
    const config = join(rexEnv.XDG_CONFIG_HOME, "init.lua");
    await writeFile(config, "-- Disposable RexWeb browser fixture\n", { mode: 0o600 });
    const args = ["server", "run", "--listen", `unix://${socket}`, "--config", config,
      "--state-dir", rexEnv.XDG_STATE_HOME, "--restore=false", "--no-fs"];
    await run(rex, ["version"], { env: rexEnv, stdio: "inherit" });
    const startRex = async () => {
      const job = start(rex, args, { cwd: directory, env: rexEnv });
      await ready(job, async () => (await stat(socket)).isSocket(), "isolated Rex socket");
      return job;
    };
    let server = await startRex();
    const client = ["--autostart=false", "--server", `unix://${socket}`];
    for (const method of ["session.view", "session.new_split", "session.resize_pane", "session.zoom_block"]) {
      await run(rex, [...client, "api", "describe", method], { env: rexEnv });
    }
    await writeFile(join(directory, "vim-fixture.txt"), "M6_VIM\n", { mode: 0o600 });
    await copyFile("e2e/pty_probe.py", join(directory, "pty_probe.py"));
    const projects = ["chromium", "firefox", "webkit"];
    if (process.env.REXWEB_TEST_CHROME === "1") projects.push("chrome");
    const tmux = await installed("tmux");
    for (const project of projects) {
      if (tmux) {
        const tmuxSocket = join(directory, `tmux-${project}.sock`);
        // In foreground mode the harness retains the exact tmux server PID even if its test fails.
        const tmuxServer = start("tmux", ["-D", "-S", tmuxSocket, "-f", "/dev/null"],
          { cwd: directory, env: rexEnv });
        await ready(tmuxServer, async () => (await stat(tmuxSocket)).isSocket(), "isolated tmux socket");
      }
      for (const fixture of ["shell", "vim", "htop", "tmux", "workspace", "input", "history", "lease", "download", "forward", "undo", "ports", "agent-status", "pane-fit"]) {
        await run(rex, [...client, "new", `${label}-${project}-${fixture}`, "--cwd", directory,
          "--shell=none", "--", "/bin/bash", "--noprofile", "--norc"], { env: rexEnv, stdio: ["ignore", "ignore", "inherit"] });
      }
    }
    restartRex = async () => {
      await stop(server);
      server = await startRex();
      await run(rex, [...client, "new", `${label}-replacement`, "--cwd", directory,
        "--shell=none", "--", "/bin/bash", "--noprofile", "--norc"], { env: rexEnv, stdio: ["ignore", "ignore", "inherit"] });
    };
    await writeFile(join(directory, "owned"), label, { mode: 0o600 });
    await run("mix", ["test", "--only", "live"], { env: { ...env, PHX_SERVER: undefined }, stdio: "inherit" });
  }

  const startApp = async () => {
    const job = mode === "release"
      ? start(resolve("_build/prod/rel/rex_web/bin/rex_web"), ["start"], { env })
      : start("mix", ["run", "--no-start", "--no-halt", "e2e/start.exs"], { env });
    await ready(job, async () => {
      const response = await fetch(`${origin}/login`, { signal: AbortSignal.timeout(1000) });
      return response.ok && (await response.text()).includes('id="password"');
    }, "RexWeb login/health probe");
    return job;
  };
  let app = await startApp();

  let testsFinished = false;
  const browserChecks = run("node", ["assets/node_modules/@playwright/test/cli.js", "test",
    "--config=e2e/playwright.config.mjs", ...process.argv.slice(3)], {
    env: { ...process.env, REXWEB_E2E_MODE: mode, REXWEB_E2E_URL: origin,
      REXWEB_E2E_LAN_URL: lanOrigin,
      REXWEB_E2E_PASSWORD: password, REXWEB_E2E_SESSION: label, REXWEB_E2E_HOME: directory,
      REXWEB_E2E_SNAPSHOT: snapshot },
    stdio: "inherit",
  }).finally(() => { testsFinished = true; });
  // The opt-in restart test requests fixed operations in this run's private directory.
  // Only the harness owns and signals the processes.
  if (restartTest) {
    const request = join(directory, "restart.request");
    const operations = [
      ["phoenix", async () => { await stop(app); app = await startApp(); }],
      ["rex", restartRex],
    ];
    await Promise.race([browserChecks, (async () => {
      for (const [service, restart] of operations) {
        while (await readFile(request, "utf8").catch(() => "") !== service) {
          if (testsFinished) return;
          await delay(100);
        }
        await restart();
        const completed = join(directory, `restart.${service}.done`);
        await rename(request, completed);
      }
    })()]);
  }
  await browserChecks;
} finally {
  for (const job of children.reverse()) await stop(job);
  await rm(await root, { recursive: true, force: true });
}
