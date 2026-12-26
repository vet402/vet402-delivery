/** 2026-12-26: new purchases are paused. Fakes only: nothing is sent anywhere. */
import assert from "node:assert/strict";
import { test } from "node:test";
import { configFromEnv } from "../src/proxy-buy/config.js";
import { agentPaysSolana, paidReq, solRig } from "./proxy-buy-fakes.js";

const quoteUrl = `https://buy.test/v1/buy?url=${encodeURIComponent("https://seller.test/api/quote?sym=SOL")}`;

test("paused: a free quote and a paid request answer 410 buy_paused, and nothing is read or settled", async () => {
  const on = await solRig();
  const { header } = await agentPaysSolana(on.buy);
  const r = await solRig({ buyEnabled: false });
  for (const req of [new Request(quoteUrl), paidReq(header)]) {
    const res = await r.buy.handle(req);
    assert.equal(res.status, 410);
    const body = (await res.json()) as { reason: string; charged: boolean };
    assert.equal(body.reason, "buy_paused");
    assert.equal(body.charged, false);
    assert.equal(res.headers.get("payment-required"), null);
    assert.equal(res.headers.get("www-authenticate"), null);
  }
  assert.deepEqual(r.fetched, []);
  assert.equal(r.chain.landed.size, 0);
});

test("paused: records still answer", async () => {
  const r = await solRig({ buyEnabled: false });
  const id = "0".repeat(32);
  for (const path of [`/v1/buy/records/${id}`, `/api/buy?record=${id}`]) {
    const res = await r.buy.handle(new Request(`https://buy.test${path}`));
    assert.equal(res.status, 404);
    assert.deepEqual(await res.json(), { error: "not_found" });
  }
});

test("the switch is off unless VET402_BUY_ENABLED is exactly 1", () => {
  const on = (v?: string) => configFromEnv({ VET402_PROXY_PUBLIC_ORIGIN: "https://buy.test", ...(v === undefined ? {} : { VET402_BUY_ENABLED: v }) }).buyEnabled;
  assert.equal(on(), false);
  assert.equal(on("true"), false);
  assert.equal(on("1"), true);
});
