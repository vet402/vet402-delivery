/**
 * Celo leaf `asset` by week: recorded weeks (ending 2026-11-01 … 2026-12-13) keep the label they were
 * recorded with, so their roots still match; from the week ending 2026-12-20 the label is Celo USDC.
 * Addresses are literals here on purpose, so this file also runs against the code before the fix.
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { getAddress, type Hex } from "viem";
import { recordDigest } from "../src/evm/evm-anchor.js";
import { buildTree, verifyInclusion } from "../src/receipt/merkle.js";
import {
  buildCeloRootsFile,
  celoRootsFileProblems,
  CELO_REGISTRY,
  parseCeloExport,
  rowsForWeek,
  weekRootFromRows,
  type CeloPublicLeaf,
  type CeloRootsFile,
  type CeloSentWeek,
} from "../src/evm/celo-roots.js";

const ROOT = new URL("..", import.meta.url).pathname;
const FIXTURE = join(ROOT, "test/fixtures/celo-weekly-export.csv");
const CELO_JSON = join(ROOT, "data/evm/roots/celo.json");
/** Wrong label in the recorded weeks: no contract at this address on Celo. */
const MISLABEL = getAddress("0xcebA9300b2Ee9482aC3Ed268AEB685A8f46a2923");
/** Celo USDC (Circle), has code on Celo. */
const USDC = getAddress("0xcebA9300f2b948710d2653dD7B07f33A8B32118C");
const RECORDED_WEEKS = ["2026-11-01", "2026-11-08", "2026-11-15", "2026-11-22", "2026-11-29", "2026-12-06", "2026-12-13"];
const DAY_MS = 86_400_000;

/** Fixture rows moved forward by `weeks` whole weeks (same weekday and time). */
function shiftedRows(weeks: number) {
  return parseCeloExport(readFileSync(FIXTURE, "utf8")).map((r) => ({
    ...r,
    attempted_at: new Date(Date.parse(r.attempted_at) + weeks * 7 * DAY_MS).toISOString().replace(".000Z", "Z"),
  }));
}

function leavesOf(sunday: string, weeksFromFixture: number) {
  const rows = weeksFromFixture === 0 ? parseCeloExport(readFileSync(FIXTURE, "utf8")) : shiftedRows(weeksFromFixture);
  const close = new Date(Date.parse(`${sunday}T00:00:00Z`) + DAY_MS + 1000).toISOString();
  return weekRootFromRows(sunday, rowsForWeek(rows, sunday), close).root;
}

test("recorded weeks in celo.json: every leaf keeps the recorded asset label and proves into the recorded root", () => {
  const f = JSON.parse(readFileSync(CELO_JSON, "utf8")) as CeloRootsFile;
  assert.deepEqual(f.days.map((d) => d.day), RECORDED_WEEKS);
  let leaves = 0;
  for (const d of f.days) {
    const digests = d.leaves.map((l) => recordDigest(l.record));
    assert.equal(buildTree(digests).root, d.root, `${d.day}: records rebuild the recorded root`);
    for (const l of d.leaves) {
      assert.equal(l.record.asset, MISLABEL, `${d.day} #${l.leafIndex}: asset as recorded`);
      assert.ok(verifyInclusion(l.digest, l.proof, d.root));
    }
    leaves += d.leaves.length;
  }
  assert.equal(leaves, 503);
  assert.deepEqual(celoRootsFileProblems(f), []);
});

test("a recorded week rebuilt from export rows still gives the pinned root (asset = recorded label)", () => {
  const r = leavesOf("2026-11-08", 0);
  assert.equal(r.root, "0xbc4c6d156f8476aea9aae0300540fc62e2a85ac692234b417a7bd7fa252b0277");
  for (const l of r.leaves) assert.equal(l.asset, MISLABEL);
});

test("last recorded week (ending 2026-12-13) keeps the recorded label", () => {
  const r = leavesOf("2026-12-13", 5);
  assert.equal(r.n, 3);
  for (const l of r.leaves) assert.equal(l.asset, MISLABEL);
});

test("week ending 2026-12-20 and later: leaf asset is Celo USDC", () => {
  for (const [sunday, shift] of [["2026-12-20", 6], ["2027-01-03", 8]] as const) {
    const r = leavesOf(sunday, shift);
    assert.equal(r.n, 3);
    for (const l of r.leaves) assert.equal(l.asset, USDC, `${sunday}: asset`);
  }
});

test("celoRootsFileProblems refuses a leaf whose asset does not match its week", () => {
  const r = leavesOf("2026-12-20", 6);
  const wrong: CeloPublicLeaf[] = (r.leaves as CeloPublicLeaf[]).map((l) => ({ ...l, asset: MISLABEL }));
  const sent: CeloSentWeek = {
    lane: "celo",
    week: "2026-12-20",
    root: buildTree(wrong.map(recordDigest)).root,
    n: wrong.length,
    status: "sent",
    hash: `0x${"e".repeat(64)}` as Hex,
    block: "1",
    registry: CELO_REGISTRY,
    leaves: wrong,
  };
  const problems = celoRootsFileProblems(buildCeloRootsFile([sent], null));
  assert.ok(problems.some((p) => p.includes("2026-12-20") && p.includes("asset")), problems.join("; "));
});
