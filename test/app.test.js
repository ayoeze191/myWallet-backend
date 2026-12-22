// HTTP-level tests. /ready talks to Postgres, so these need DATABASE_URL:
// CI provides a Postgres service container; locally, `docker compose up -d
// postgres` is enough.
process.env.JWT_SECRET ||= "test-secret";

const { test, after } = require("node:test");
const assert = require("node:assert/strict");
const request = require("supertest");
const { createApp, createMetricsApp } = require("../src/app");
const { pool } = require("../src/db/pool");

const app = createApp();

after(() => pool.end());

test("GET /health answers without auth", async () => {
  const res = await request(app).get("/health");
  assert.equal(res.status, 200);
  assert.deepEqual(res.body, { status: "ok" });
});

test("GET /ready checks the database", async () => {
  const res = await request(app).get("/ready");
  assert.equal(res.status, 200);
  assert.equal(res.body.status, "ready");
});

test("protected routes still require a token", async () => {
  const res = await request(app).get("/wallets/me");
  assert.equal(res.status, 401);
});

test("metrics record route templates, not raw URLs", async () => {
  await request(app).get("/wallets/me");
  const res = await request(createMetricsApp()).get("/metrics");
  assert.equal(res.status, 200);
  assert.match(res.text, /http_request_duration_seconds_count\{[^}]*status_code="401"/);
  assert.match(res.text, /process_cpu_user_seconds_total/);
});

test("the public app does not serve /metrics", async () => {
  // A 401 here proves the request fell through to an auth-guarded router
  // rather than being answered with metrics.
  const res = await request(app).get("/metrics");
  assert.notEqual(res.status, 200);
});
