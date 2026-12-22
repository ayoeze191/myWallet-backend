const client = require("prom-client");

// One registry for the whole process. Default metrics cover the Node runtime:
// CPU, memory, event-loop lag, GC, open handles.
const register = new client.Registry();
client.collectDefaultMetrics({ register });

// The histogram behind every panel on the Grafana dashboard: its _count gives
// request rate, its status label gives error rate, its buckets give latency.
const httpRequestDuration = new client.Histogram({
  name: "http_request_duration_seconds",
  help: "HTTP request latency in seconds",
  labelNames: ["method", "route", "status_code"],
  buckets: [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5],
  registers: [register],
});

// Probes and scrapes would drown out real traffic on the dashboard.
const UNTRACKED = new Set(["/health", "/ready"]);

// Labels use the route *template* (/wallets/me/ledger, /contributions/:id),
// never the raw URL. Raw URLs contain IDs, and one label value per ID would
// create unbounded series and eventually exhaust Prometheus's memory.
function metricsMiddleware(req, res, next) {
  if (UNTRACKED.has(req.path)) return next();

  const end = httpRequestDuration.startTimer();
  res.on("finish", () => {
    const route = req.route ? `${req.baseUrl}${req.route.path}` : "unmatched";
    end({ method: req.method, route, status_code: res.statusCode });
  });
  next();
}

module.exports = { register, metricsMiddleware };
