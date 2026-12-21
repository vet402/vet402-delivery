/**
 * Celo leaf `asset` by week. The first seven recorded weeks (2026-11-01 through 2026-12-13) keep the
 * label they were recorded with, so their roots still match. Each later week in celo.json is the next
 * Sunday and its leaves are Celo USDC. Addresses are literals here on purpose, so this file also runs
 * against the code before the fix.
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { getAddress, type Hex } from "viem";
import { dayNumber, recordDigest } from "../src/evm/evm-anchor.js";
import { buildTree, verifyInclusion } from "../src/receipt/merkle.js";
import {
  buildCeloRootsFile,
  celoRootsFileProblems,
  CELO_REGISTRY,
  parseCeloExport,
  rowsForWeek,
  weekRootFromRows,
  type CeloPublicLeaf,
  type CeloRootsDay,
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
const PINNED_LATER_WEEK = "2026-12-20";
const PINNED_LATER_N = 39;
const NEXT_WEEK = "2026-12-27";
const DAY_MS = 86_400_000;

function loadCeloRoots(): CeloRootsFile {
  return JSON.parse(readFileSync(CELO_JSON, "utf8")) as CeloRootsFile;
}

function utcDayAfter(day: string, days: number): string {
  return new Date(Date.parse(`${day}T00:00:00Z`) + days * DAY_MS).toISOString().slice(0, 10);
}

function flipLastHex(hex: string): Hex {
  const last = hex.slice(-1);
  return `${hex.slice(0, -1)}${last === "a" ? "b" : "a"}` as Hex;
}

/**
 * One checker for the file on disk and for in-memory copies.
 * The first seven weeks stay exactly as recorded. Each later week is the Sunday seven days after
 * the previous one, with at least one USDC leaf, a root rebuilt from the leaf digests, and a proof.
 */
function assertCeloWeekFile(f: CeloRootsFile): void {
  const recorded = f.days.slice(0, RECORDED_WEEKS.length);
  assert.deepEqual(
    recorded.map((d) => d.day),
    RECORDED_WEEKS,
  );
  let leaves = 0;
  for (const d of recorded) {
    const digests = d.leaves.map((l) => recordDigest(l.record));
    assert.equal(buildTree(digests).root, d.root, `${d.day}: records rebuild the recorded root`);
    for (const l of d.leaves) {
      assert.equal(l.record.asset, MISLABEL, `${d.day} #${l.leafIndex}: asset as recorded`);
      assert.ok(verifyInclusion(l.digest, l.proof, d.root));
    }
    leaves += d.leaves.length;
  }
  assert.equal(leaves, 503);

  for (let i = RECORDED_WEEKS.length; i < f.days.length; i++) {
    const d = f.days[i];
    const prev = f.days[i - 1]?.day;
    assert.ok(d && prev);
    const expected = utcDayAfter(prev, 7);
    assert.equal(d.day, expected, `${d.day}: not 7 days after ${prev}`);
    assert.ok(d.leaves.length >= 1, `${d.day}: at least one leaf`);
    for (const l of d.leaves) {
      assert.equal(l.record.asset, USDC, `${d.day} #${l.leafIndex}: later week asset`);
    }
    const digests = d.leaves.map((l) => recordDigest(l.record));
    assert.equal(buildTree(digests).root, d.root, `${d.day}: records rebuild the recorded root`);
    for (const l of d.leaves) assert.ok(verifyInclusion(l.digest, l.proof, d.root), `${d.day} #${l.leafIndex}: proof`);
  }

  const pinned = f.days.find((d) => d.day === PINNED_LATER_WEEK);
  assert.ok(pinned, `${PINNED_LATER_WEEK} is missing`);
  assert.equal(pinned.n, PINNED_LATER_N);
  assert.deepEqual(celoRootsFileProblems(f), []);
}

/** Prefix through 2026-12-20, plus a week ending 2026-12-27 built from the export fixture. */
function withWeekEnding20261227(f: CeloRootsFile): CeloRootsFile {
  const copy = structuredClone(f);
  const pinAt = copy.days.findIndex((d) => d.day === PINNED_LATER_WEEK);
  assert.ok(pinAt >= 0, `${PINNED_LATER_WEEK} is missing`);
  const built = leavesOf(NEXT_WEEK, 7);
  const tx = copy.days[pinAt]!.tx;
  const records = built.leaves as CeloPublicLeaf[];
  const leaves = records.map((record, i) => ({
    leafIndex: i,
    digest: built.digests[i]!,
    proof: built.proofs[i]!,
    record,
  }));
  const added: CeloRootsDay = {
    day: NEXT_WEEK,
    dayNumber: dayNumber(NEXT_WEEK),
    root: built.root,
    n: built.n,
    published: built.n,
    tx,
    block: null,
    leaves,
  };
  copy.days = [...copy.days.slice(0, pinAt + 1), added];
  return copy;
}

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

test("recorded weeks in celo.json: the first seven stay pinned and each later week is the next Sunday with USDC leaves", () => {
  assertCeloWeekFile(loadCeloRoots());
});

test("a copy that changes the 8th week's asset to the recorded mislabel is refused", () => {
  const f = structuredClone(loadCeloRoots());
  const week = f.days[RECORDED_WEEKS.length];
  assert.ok(week);
  for (const l of week.leaves) l.record.asset = MISLABEL;
  assert.throws(() => assertCeloWeekFile(f), /later week asset/);
});

test("a copy that moves the 8th week 14 days later is refused", () => {
  const f = structuredClone(loadCeloRoots());
  const week = f.days[RECORDED_WEEKS.length];
  assert.ok(week);
  week.day = utcDayAfter(week.day, 14);
  assert.throws(() => assertCeloWeekFile(f), /not 7 days after/);
});

test("a copy that changes one character of the 8th week's root is refused", () => {
  const f = structuredClone(loadCeloRoots());
  const week = f.days[RECORDED_WEEKS.length];
  assert.ok(week);
  week.root = flipLastHex(week.root);
  assert.throws(() => assertCeloWeekFile(f), /records rebuild the recorded root/);
});

test("a copy that adds the week ending 2026-12-27 passes the same checks", () => {
  assertCeloWeekFile(withWeekEnding20261227(loadCeloRoots()));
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
