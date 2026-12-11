/**
 * A paying run's chain-check exit looks only at rows that run sent.
 * Older pending, ambiguous, or unmatched rows stay with scripts/evm-chaincheck.ts (its own exit 3).
 * no_transfer is a decision, not an open check, and does not change the exit.
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { payChainExit, recordKey, unresolvedThisRun, type EvmCheckSummary } from "../src/evm/chaincheck.js";
import type { ChainBuyRecord } from "../src/evm/evm-buy.js";

type Sent = Pick<ChainBuyRecord, "agentId" | "at" | "resource" | "authorization"> & { lane?: string };

const summary = (over: Partial<Pick<EvmCheckSummary, "pending" | "ambiguous" | "unmatched">>): Pick<EvmCheckSummary, "pending" | "ambiguous" | "unmatched"> => ({
  pending: [],
  ambiguous: [],
  unmatched: [],
  ...over,
});

/** A sent row whose window is five minutes, the shape of a host purchase. */
function sent(at: string, resource: string): Sent {
  return {
    lane: "robinhood",
    agentId: "host:" + new URL(resource).host,
    at,
    resource,
    authorization: { nonce: "0x" + "ab".repeat(32), validAfter: "0", validBefore: String(Math.floor(Date.parse(at) / 1000) + 300) },
  };
}

const gateway = sent("2026-12-08T21:03:24.531Z", "https://gateway.spraay.app/api/v1/oracle/gas");
const oldPending = "robinhood|payto:0xold|2026-09-30T12:32:19.486Z|https://clawhunter.fun/api/v1/creators/x";

test("past pending and an old unmatched transfer do not fail a run whose own rows are decided", () => {
  const u = unresolvedThisRun(
    summary({
      pending: [oldPending],
      unmatched: [{ tx: "0x" + "11".repeat(32), time: "2026-09-30T12:32:20.000Z", transfers: [], candidates: [], reason: "old" }],
    }),
    [gateway],
  );
  assert.deepEqual(u, { pending: [], ambiguous: [], unmatched: [] });
  assert.equal(payChainExit(u), 0);
});

test("a row this run sent that is still pending exits 3; an ambiguous row this run sent does too", () => {
  const key = recordKey(gateway);
  const pending = unresolvedThisRun(summary({ pending: [key, oldPending] }), [gateway]);
  assert.deepEqual(pending.pending, [key]);
  assert.equal(payChainExit(pending), 3);
  const ambiguous = unresolvedThisRun(summary({ ambiguous: [key] }), [gateway]);
  assert.deepEqual(ambiguous.ambiguous, [key]);
  assert.equal(payChainExit(ambiguous), 3);
});

test("an unmatched transfer inside this run's window exits 3; one outside it does not", () => {
  const inside = unresolvedThisRun(
    summary({ unmatched: [{ tx: "0x" + "ab".repeat(32), time: "2026-12-08T21:04:00.000Z", transfers: [], candidates: [], reason: "this run" }] }),
    [gateway],
  );
  assert.deepEqual(inside.unmatched, ["0x" + "ab".repeat(32)]);
  assert.equal(payChainExit(inside), 3);
  const outside = unresolvedThisRun(
    summary({ unmatched: [{ tx: "0x" + "cd".repeat(32), time: "2026-11-08T00:00:00.000Z", transfers: [], candidates: [], reason: "older week" }] }),
    [gateway],
  );
  assert.deepEqual(outside.unmatched, []);
  assert.equal(payChainExit(outside), 0);
});

test("nothing sent this run: historical pending is not this run's exit", () => {
  const u = unresolvedThisRun(summary({ pending: [oldPending], ambiguous: [oldPending] }), []);
  assert.equal(payChainExit(u), 0);
});

test("a null summary (the lane file had no sent row) is exit 0", () => {
  assert.equal(payChainExit(unresolvedThisRun(null, [gateway])), 0);
});

test("evm-lane --pay: this run's open chain check exits 3; a thrown chain check exits 2; c.failed no longer exits 1", () => {
  const src = readFileSync(new URL("../scripts/evm-lane.ts", import.meta.url), "utf8");
  assert.match(src, /checkLaneFiles\(r\.lane, payer, resultsDir\)/);
  assert.match(src, /unresolvedThisRun\(c\.summary/);
  assert.match(src, /payChainExit\(/);
  assert.match(src, /process\.exitCode = 3/);
  assert.match(src, /process\.exitCode = 2/);
  assert.doesNotMatch(src, /if \(c\.failed\) process\.exitCode = 1/);
  // The pending exit (3) must not replace an exception exit (2) from an earlier lane in the same process.
  const guard = src.indexOf("process.exitCode !== 2");
  const setException = src.indexOf("process.exitCode = 2");
  assert.ok(guard !== -1 && setException > guard, "pending is skipped when the exit is already the chain-check exception");
});
