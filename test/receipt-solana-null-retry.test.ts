import { test } from "node:test";
import assert from "node:assert/strict";
import { checkSolanaPayment } from "../src/receipt/chain.js";
import type { Observation } from "../src/receipt/types.js";

// 2026-12-05: a finalized Solana payment came back null once from the public RPC, the records run read
// that as "transaction not found" and halted. A null answer is now asked again before it counts.
const PAYER = "9VaAPD1CPE4i8pquaRwE7LvZXMmvGdgffD4Q8xJgaQRu";
const PAYTO = "3tvSUk2R16rrL4eo2diYpMUsBH1wa3tafqJE44x3bVgs";
const MINT = "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v";
const o = { payment: { network: "solana:5eykt4UsFv8P8NJdTREpY1vzqKqZKvdp", transaction: "sig", payer: PAYER, payTo: PAYTO, amount: "20000" } } as unknown as Observation;
const bal = (owner: string, amount: string, accountIndex: number) => ({ accountIndex, mint: MINT, owner, uiTokenAmount: { amount } });
const tx = {
  transaction: { message: { accountKeys: [{ pubkey: PAYER }, { pubkey: PAYTO }], instructions: [] } },
  meta: { err: null, preBalances: [10, 0], postBalances: [10, 0], preTokenBalances: [bal(PAYER, "100000", 0), bal(PAYTO, "0", 1)], postTokenBalances: [bal(PAYER, "80000", 0), bal(PAYTO, "20000", 1)] },
};

test("a null getTransaction answer is asked again and the payment then checks", async () => {
  let calls = 0;
  const rpc = async () => (++calls < 3 ? null : tx);
  const r = await checkSolanaPayment(rpc, o, 0);
  assert.equal(r.ok, true, r.detail);
  assert.equal(calls, 3);
});

test("a transaction that stays missing is still reported as not found", async () => {
  let calls = 0;
  const rpc = async () => { calls++; return null; };
  const r = await checkSolanaPayment(rpc, o, 0);
  assert.deepEqual(r, { ok: false, detail: "transaction not found" });
  assert.equal(calls, 4);
});
