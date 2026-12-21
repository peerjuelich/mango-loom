// Starts an isolated local share server (wrangler dev + miniflare R2/D1 in a
// temp dir) for tests. Secrets are random per run and never printed.
import { spawn, execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { randomBytes } from "node:crypto";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

export const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");

export function wranglerBin() {
  const local = join(ROOT, "node_modules", ".bin", "wrangler");
  return existsSync(local) ? local : "wrangler";
}

export async function freePort() {
  return new Promise((resolve, reject) => {
    const s = createServer();
    s.listen(0, "127.0.0.1", () => { const { port } = /** @type {any} */ (s.address()); s.close(() => resolve(port)); });
    s.on("error", reject);
  });
}

/**
 * @param {{ vars?: Record<string,string>, registrationCode?: string|null, quiet?: boolean }} opts
 */
export async function startServer(opts = {}) {
  const dir = mkdtempSync(join(tmpdir(), "mango-share-test-"));
  const persist = join(dir, "state");
  const envFile = join(dir, "secrets.env");
  const code = opts.registrationCode === undefined ? randomBytes(9).toString("base64url") : opts.registrationCode;
  writeFileSync(envFile, `PLAYBACK_SECRET=${randomBytes(32).toString("hex")}\n${code ? `REGISTRATION_CODE=${code}\n` : ""}`, { mode: 0o600 });
  const env = { ...process.env, CI: "1", WRANGLER_SEND_METRICS: "false", NO_COLOR: "1" };
  if (!process.env.MANGO_PRIVATE) execFileSync(wranglerBin(), ["d1", "migrations", "apply", "mango-loom-shares", "--local", "--persist-to", persist],
    { cwd: ROOT, env, stdio: "pipe" });
  const port = await freePort();
  const args = ["dev", "--local", "--ip", "127.0.0.1", "--port", String(port), "--persist-to", persist,
    "--env-file", envFile, "--test-scheduled", "--show-interactive-dev-session=false", "--inspector-port", String(await freePort())];
  if (process.env.MANGO_PRIVATE) args.push("--config", "wrangler.private.jsonc");
  for (const [k, v] of Object.entries(opts.vars || {})) args.push("--var", `${k}:${v}`);
  const proc = spawn(wranglerBin(), args, { cwd: ROOT, env, stdio: ["ignore", "pipe", "pipe"] });
  let log = "";
  proc.stdout.on("data", (d) => { log += d; if (!opts.quiet && process.env.SHARE_TEST_VERBOSE) process.stdout.write(d); });
  proc.stderr.on("data", (d) => { log += d; if (process.env.SHARE_TEST_VERBOSE) process.stderr.write(d); });
  const origin = `http://127.0.0.1:${port}`;
  const deadline = Date.now() + 90_000;
  for (;;) {
    if (proc.exitCode !== null) throw new Error(`wrangler dev exited early:\n${log.slice(-4000)}`);
    try {
      const r = await fetch(`${origin}/api/config`);
      if (r.ok) break;
    } catch { /* not up yet */ }
    if (Date.now() > deadline) { proc.kill(); throw new Error(`wrangler dev didn't start:\n${log.slice(-4000)}`); }
    await new Promise((r) => setTimeout(r, 300));
  }
  return {
    origin, persist, registrationCode: code, log: () => log,
    async stop() {
      proc.kill("SIGINT");
      await new Promise((r) => { const t = setTimeout(() => { proc.kill("SIGKILL"); r(null); }, 5000); proc.on("exit", () => { clearTimeout(t); r(null); }); });
      rmSync(dir, { recursive: true, force: true });
    },
  };
}

/** Check local Miniflare storage for the uploaded bytes. */
export function storageObjectExists(persist, key) {
  if (process.env.MANGO_PRIVATE) {
    const result = execFileSync(wranglerBin(), ["kv", "key", "list", "--binding", "CHUNKS", "--prefix", key,
      "--config", "wrangler.private.jsonc", "--local", "--persist-to", persist], {
      cwd: ROOT, env: {...process.env, CI: "1", WRANGLER_SEND_METRICS: "false"}});
    return JSON.parse(result.toString()).length > 0;
  }
  try {
    execFileSync(wranglerBin(), ["r2", "object", "get", `mango-loom-shares/${key}`, "--local", "--persist-to", persist, "--pipe"],
      { cwd: ROOT, env: { ...process.env, CI: "1", WRANGLER_SEND_METRICS: "false" }, stdio: ["ignore", "pipe", "pipe"], maxBuffer: 256 * 1024 * 1024 });
    return true;
  } catch {
    return false;
  }
}
