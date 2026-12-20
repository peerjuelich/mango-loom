// Runs the app's real Swift sharing client (ShareIntegrationTests) against a
// real local share server, through a proxy that drops part 2 mid-upload.
//   node test/swift-integration.mjs        (from share-server/)
import { spawn } from "node:child_process";
import { join } from "node:path";
import { ROOT, startServer } from "./server.mjs";
import { startFlakyProxy } from "./flaky-proxy.mjs";

const srv = await startServer({ registrationCode: null, vars: { REGISTRATION_MODE: "open", PART_SIZE_MB: String(5 * 1024 * 1024 / 1e6) } });
const proxy = await startFlakyProxy(srv.origin, { dropPart: 2 });
let code = 1;
try {
  // Async spawn: the proxy lives in this process and must keep serving.
  const child = spawn("swift", ["test", "--filter", "ShareIntegrationTests"], {
    cwd: join(ROOT, ".."), stdio: "inherit",
    env: { ...process.env, MANGO_SHARE_TEST_SERVER: proxy.origin, MANGO_SHARE_TEST_DIRECT: srv.origin },
  });
  code = await new Promise((resolve) => child.on("exit", (c) => resolve(c ?? 1)));
  console.log(`proxy dropped ${proxy.dropped()} upload(s) mid-stream`);
  if (proxy.dropped() !== 1) { console.error("expected exactly one dropped upload"); code = code || 1; }
} finally {
  await proxy.close();
  await srv.stop();
}
process.exit(code);
