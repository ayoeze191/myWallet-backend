// Pure-function tests: no database or network needed.
const { test } = require("node:test");
const assert = require("node:assert/strict");
const { feeFor } = require("../src/services/fees");

test("transfer fee tiers include their upper bound", () => {
  assert.equal(feeFor("transfer", 1), 10);
  assert.equal(feeFor("transfer", 5000), 10);
  assert.equal(feeFor("transfer", 5000.01), 25);
  assert.equal(feeFor("transfer", 50000), 25);
  assert.equal(feeFor("transfer", 50001), 50);
});

test("withdrawal fee accepts amounts passed as strings", () => {
  // NUMERIC columns come back from pg as strings.
  assert.equal(feeFor("withdrawal", "4999.99"), 10);
  assert.equal(feeFor("withdrawal", "1000000"), 50);
});
