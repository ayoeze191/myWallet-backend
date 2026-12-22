const express = require("express");
const cors = require("cors");
const { pool } = require("./db/pool");
const { register, metricsMiddleware } = require("./metrics");
const authRoutes = require("./routes/auth");
const walletRoutes = require("./routes/wallets");
const transferRoutes = require("./routes/transfers");
const withdrawalRoutes = require("./routes/withdrawals");
const webhookRoutes = require("./routes/webhooks");
const fundCallbackRoutes = require("./routes/fundCallback");
const {
  publicContributionRoutes,
  contributionRoutes,
} = require("./routes/contributions");

// Builds the public API. Kept separate from server.js so tests can exercise
// it without running migrations, starting schedulers, or binding a port.
function createApp() {
  const app = express();

  const allowedOrigins = [
    "http://localhost:5173",
    "https://neon-salmiakki-04c60d.netlify.app",
    ...(process.env.CORS_ORIGINS || "")
      .split(",")
      .map((o) => o.trim())
      .filter(Boolean),
  ];
  app.use(cors({ origin: allowedOrigins }));
  app.use(metricsMiddleware);

  // Probes are mounted before every router: several routers apply
  // requireAuth to all requests that reach them, which would answer a probe
  // with 401.
  //
  // Liveness: is the process able to serve at all? Deliberately ignores the
  // database, so a Postgres outage doesn't make Kubernetes restart every pod
  // in a loop when restarting cannot help.
  app.get("/health", (req, res) => res.json({ status: "ok" }));

  // Readiness: can this pod do useful work right now? Failing it takes the
  // pod out of the Service's rotation without restarting it.
  app.get("/ready", async (req, res) => {
    try {
      await pool.query("SELECT 1");
      res.json({ status: "ready" });
    } catch {
      res.status(503).json({ status: "unavailable", reason: "database" });
    }
  });

  app.use("/webhooks/paystack", express.raw({ type: "application/json" }));
  app.use(webhookRoutes);

  app.use(express.json());
  app.use(fundCallbackRoutes);
  app.use(authRoutes);
  app.use(publicContributionRoutes);
  app.use(walletRoutes);
  app.use(transferRoutes);
  app.use(withdrawalRoutes);
  app.use(contributionRoutes);

  // eslint-disable-next-line no-unused-vars -- Express needs all 4 args
  app.use((err, req, res, next) => {
    console.error(err);
    res.status(500).json({ error: "Internal server error" });
  });

  return app;
}

// Served on its own port, which the public Service does not expose: only
// Prometheus inside the cluster can reach it.
function createMetricsApp() {
  const app = express();
  app.get("/metrics", async (req, res) => {
    res.set("Content-Type", register.contentType);
    res.send(await register.metrics());
  });
  return app;
}

module.exports = { createApp, createMetricsApp };
