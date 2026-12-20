// A tiny reverse proxy that simulates a connection dropping mid-upload:
// the FIRST PUT of part N is cut off halfway (socket destroyed, nothing
// forwarded). Everything else is streamed through unchanged.
import { createServer, request } from "node:http";

export function startFlakyProxy(target, { dropPart = 2 } = {}) {
  const t = new URL(target);
  let dropped = 0;
  const server = createServer((req, res) => {
    if (req.method === "PUT" && new RegExp(`/parts/${dropPart}$`).test(req.url) && dropped === 0) {
      dropped++;
      const half = Number(req.headers["content-length"] || 0) / 2;
      let seen = 0;
      req.on("data", (c) => { seen += c.length; if (seen >= half) req.socket.destroy(); });
      return;
    }
    const up = request({ host: t.hostname, port: t.port, path: req.url, method: req.method, headers: { ...req.headers, host: t.host } }, (r) => {
      res.writeHead(r.statusCode, r.headers);
      r.pipe(res);
    });
    up.on("error", () => { res.destroy(); });
    req.pipe(up);
  });
  return new Promise((resolve) => server.listen(0, "127.0.0.1", () => {
    resolve({ origin: `http://127.0.0.1:${server.address().port}`, dropped: () => dropped, close: () => new Promise((r) => server.close(r)) });
  }));
}
