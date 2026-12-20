// Prepares a LOCAL development share server:
//  - creates .dev.vars with a random PLAYBACK_SECRET (only if missing)
//  - applies the D1 migrations to the local (on-disk) database
// Never prints secret values. Nothing here talks to Cloudflare.
import { execFileSync } from "node:child_process";
import { existsSync, writeFileSync } from "node:fs";
import { randomBytes } from "node:crypto";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { wranglerBin } from "../test/server.mjs";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const devVars = join(root, ".dev.vars");
if (!existsSync(devVars)) {
  writeFileSync(devVars, `PLAYBACK_SECRET=${randomBytes(32).toString("hex")}\nREGISTRATION_CODE=${randomBytes(9).toString("base64url")}\n`, { mode: 0o600 });
  console.log("Created share-server/.dev.vars (random local secrets; gitignored).");
}
execFileSync(wranglerBin(), ["d1", "migrations", "apply", "mango-loom-shares", "--local"], {
  cwd: root, stdio: "inherit", env: { ...process.env, CI: "1" },
});
console.log("Local database ready. `npm run dev` serves http://127.0.0.1:8787 (local only).");
