// 2026-12-04: the morning chain check of the base-compare lane stopped on mainnet.base.org's "request limit reached"
// (code -32011) since mid November, and the Arbitrum page was made from an older chain check. A rate limit answer is
// waited out and asked again; any other RPC error still stops the check.
import assert from "node:assert/strict";
import test from "node:test";
import { readEvmOutflows, withRateLimitRetry } from "../src/evm/chaincheck.js";

const limit = () => Object.assign(new Error("RPC Request failed."), { details: "request limit reached", code: -32011 });

test("withRateLimitRetry: a rate limit answer is waited out and asked again", async () => {
  const waits: number[] = [];
  let calls = 0;
  const v = await withRateLimitRetry(async () => {
    calls++;
    if (calls < 3) throw limit();
    return 7;
  }, { sleep: async (ms) => void waits.push(ms) });
  assert.equal(v, 7);
  assert.equal(calls, 3);
  assert.deepEqual(waits, [2000, 4000]);
});

test("withRateLimitRetry: another RPC error is not retried", async () => {
  let calls = 0;
  await assert.rejects(withRateLimitRetry(async () => { calls++; throw new Error("execution reverted"); }, { sleep: async () => {} }), /execution reverted/);
  assert.equal(calls, 1);
});

test("withRateLimitRetry: still limited after the last try, the error comes out", async () => {
  let calls = 0;
  await assert.rejects(withRateLimitRetry(async () => { calls++; throw limit(); }, { sleep: async () => {} }), /RPC Request failed/);
  assert.equal(calls, 5);
});

test("readEvmOutflows: one rate-limited getLogs does not stop the read", async () => {
  let limited = false;
  const client = {
    getBlockNumber: async () => 100n,
    getBlock: async ({ blockNumber }: { blockNumber: bigint }) => ({ timestamp: blockNumber * 2n }),
    getLogs: async () => {
      if (!limited) { limited = true; throw limit(); }
      return [];
    },
  };
  const out = await readEvmOutflows(client as never, { asset: "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913" }, "0x9b59abf3dc92e7f60a6eeb7c1dedc6deb0bb4e51", 20_000, 100_000, 10_000n, { sleep: async () => {} });
  assert.deepEqual(out, []);
  assert.ok(limited);
});

test("the Base chain check reads logs from base.drpc.org in 100-block ranges unless the env says otherwise", async () => {
  const { laneRpc, laneLogChunk } = await import("../src/evm/chaincheck-run.js");
  const saved = { a: process.env.BASE_RPC_URL, b: process.env.BASE_LOGS_RPC_URL, c: process.env.EVM_LOG_CHUNK };
  delete process.env.BASE_RPC_URL; delete process.env.BASE_LOGS_RPC_URL; delete process.env.EVM_LOG_CHUNK;
  try {
    assert.equal(laneRpc("base-compare"), "https://base.drpc.org");
    assert.equal(laneLogChunk("base-compare"), 100n);
    assert.equal(laneLogChunk("arbitrum"), 10000n);
    process.env.BASE_LOGS_RPC_URL = "https://example.invalid/base";
    assert.equal(laneRpc("base-compare"), "https://example.invalid/base");
  } finally {
    for (const [k, v] of [["BASE_RPC_URL", saved.a], ["BASE_LOGS_RPC_URL", saved.b], ["EVM_LOG_CHUNK", saved.c]] as const) {
      if (v === undefined) delete process.env[k]; else process.env[k] = v;
    }
  }
});
