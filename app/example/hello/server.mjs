// The example service: the smallest app that exercises everything the platform expects from a
// workload — a port, liveness and readiness probes, JSON logs on stdout, and a clean shutdown.
// Replace it with your own app; keep the three endpoints.
import http from "node:http";

const port = Number(process.env.PORT ?? 8080);
const version = process.env.APP_VERSION ?? "dev";
const greeting = process.env.GREETING ?? "Hello from the homelab platform";
let shuttingDown = false;

const log = (msg, extra = {}) =>
  console.log(JSON.stringify({ time: new Date().toISOString(), level: "info", msg, ...extra }));

export function handler(req, res) {
  const send = (status, body) => {
    res.writeHead(status, { "content-type": "application/json" });
    res.end(JSON.stringify(body));
  };
  switch (req.url) {
    // Liveness: "is the process alive". Never checks dependencies (a DB outage must not restart pods).
    case "/healthz":
      return send(200, { status: "ok" });
    // Readiness: "send me traffic". Goes 503 during shutdown so the endpoint is removed first.
    case "/readyz":
      return shuttingDown ? send(503, { status: "shutting down" }) : send(200, { status: "ready" });
    case "/":
      return send(200, { message: greeting, version });
    default:
      return send(404, { error: "not found" });
  }
}

export const server = http.createServer(handler);

if (process.argv[1] === new URL(import.meta.url).pathname) {
  server.listen(port, () => log("listening", { port, version }));
  // Kubernetes sends SIGTERM; finish in-flight requests, then exit.
  process.on("SIGTERM", () => {
    shuttingDown = true;
    log("SIGTERM received, draining");
    server.close(() => process.exit(0));
  });
}
