require("dotenv").config();
const { APP_BASE_URL, FRONTEND_BASE_URL } = require("./src/config");
const { migrate } = require("./src/db/migrate");
const { pool } = require("./src/db/pool");
const { createApp, createMetricsApp } = require("./src/app");
const { startSchedulers } = require("./src/services/scheduler");

if (!process.env.JWT_SECRET) {
  console.error("JWT_SECRET is not set in .env — refusing to start.");
  process.exit(1);
}

const PORT = process.env.PORT || 4000;
const METRICS_PORT = process.env.METRICS_PORT || 9464;

migrate()
  .then(() => {
    console.log("Database schema is up to date.");
    const server = createApp().listen(PORT, () => {
      console.log(`Ajo wallet system running on port ${PORT}`);
      console.log(`Invite links:     ${FRONTEND_BASE_URL}/join/<code>`);
      console.log(`Paystack returns: ${APP_BASE_URL}/wallets/fund/callback`);
      startSchedulers();
    });
    const metricsServer = createMetricsApp().listen(METRICS_PORT, () => {
      console.log(`Metrics on port ${METRICS_PORT} at /metrics`);
    });

    // Kubernetes sends SIGTERM before killing a pod during a rollout. Stop
    // taking new connections, let in-flight requests finish, then close the
    // pool, so a deploy doesn't cut off a transfer halfway through.
    let shuttingDown = false;
    function shutdown(signal) {
      if (shuttingDown) return;
      shuttingDown = true;
      console.log(`${signal} received — draining connections.`);
      metricsServer.close();
      server.close(() => {
        pool.end().finally(() => process.exit(0));
      });
      // Hard stop well inside Kubernetes' 30s grace period.
      setTimeout(() => process.exit(1), 20_000).unref();
    }
    process.on("SIGTERM", () => shutdown("SIGTERM"));
    process.on("SIGINT", () => shutdown("SIGINT"));
  })
  .catch((err) => {
    console.error("Database migration failed — refusing to start:", err);
    process.exit(1);
  });
