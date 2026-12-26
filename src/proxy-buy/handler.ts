/**
 * GET /v1/buy?url=<seller endpoint>: vet402 buys the seller's answer for the agent.
 * GET /v1/buy/records/<id> (or /v1/buy?record=<id>): the record of one purchase (public, no account).
 *
 * The unpaid request is free: vet402 reads the seller's 402, checks it, and answers 402 with the price (seller
 * price + fee) on every chain it can pay that seller on: an x402 PAYMENT-REQUIRED header for Solana, an MPP
 * WWW-Authenticate challenge for Tempo. The agent pays on one of them; vet402 pays the seller on the same chain.
 *
 * Before a paid request is taken: purchases that stopped half way (a function killed at its time limit, an
 * outcome not known) are reconciled first (reconcile.ts). While one of them still cannot be settled, new paid
 * requests from the same agent or to the same seller are refused (503, nothing charged).
 * With the flag off, nothing is quoted, verified, settled, written or paid (503). Tempo needs its own flag as well
 * (`tempoEnabled`): without it no Tempo price is offered and a Tempo payment is refused (503).
 * Requests per client are counted in the database, so the limit holds across serverless instances.
 */
import { createHash } from "node:crypto";
import { paymentOf } from "./payment-header.js";
import { decodePaymentSignatureHeader } from "@x402/core/http";
import { Credential } from "mppx";
import { BUY_PATH, OFFER_TTL_SECONDS, QUOTES_PER_MINUTE, RECORD_PATH_PREFIX, REFUND_POLICY, REFUND_POLICY_NOT_DELIVERED } from "./constants.js";
import type { Allowlist } from "./allowlist.js";
import type { DayCaps, Store } from "./store.js";
import { quote, type Quote, type QuoteDeps, type Refused } from "./quote.js";
import { paySolana, paymentRequiredHeader, sellerOnHoldDetail, solanaPriceInfo, solanaRequirements, type SolanaSide } from "./solana.js";
import { holdActive, ND_SELLER_HOLD_MS } from "./not-delivered.js";
import { databaseLikelyAwake } from "../usage/count.js";
import { payTempo, tempoPriceInfo, tempoRoute, type TempoSide } from "./tempo.js";
import type { PaidAnswer } from "./flow.js";
import { reconcile } from "./reconcile.js";
import { atomicToUsdc } from "../constants.js";

export interface ProxyBuyOptions {
  enabled: boolean;
  /**
   * 2026-12-26: new purchases are paused. /v1/buy takes the agent's USDC and pays the seller from vet402's wallet,
   * which is a payment on someone else's behalf, so it stays off until that shape is reviewed. Off (the default):
   * 410 buy_paused before anything is read, verified or settled. VET402_BUY_ENABLED=1 turns it back on. The records
   * and the reconciler (refunds) work either way.
   */
  buyEnabled?: boolean;
  /**
   * Tempo is taken only when this is true (VET402_PROXY_TEMPO_ENABLED=1): off, a Tempo payment is refused with 503
   * and no Tempo price is offered, even with Tempo configured.
   */
  tempoEnabled?: boolean;
  /** e.g. https://buy.example.com (used in record links and the x402 resource URL). */
  publicOrigin: string;
  feeAtomic: bigint;
  allowlist: Allowlist;
  store: Store;
  caps: { solana?: DayCaps; tempo?: DayCaps };
  maxRefund: bigint;
  quoteDeps: Omit<QuoteDeps, "allowlist">;
  solana?: SolanaSide;
  tempo?: TempoSide;
  now?: () => Date;
  quotesPerMinute?: number;
  /** How long one request may keep waiting on chains (below the platform's function limit). */
  requestBudgetMs?: number;
  /** A non-final purchase older than this is taken to be abandoned and goes to the reconciler. */
  staleMs?: number;
  sleep?: (ms: number) => Promise<void>;
  pollMs?: number;
  /** At most one reconcile turn per this many ms across instances before paid requests (0: every request). */
  reconcileGateMs?: number;
}

/** What a caller of the paused /v1/buy reads. */
export const BUY_PAUSED_DETAIL =
  "/v1/buy is paused since 2026-12-26 and this request took no payment. Records of earlier purchases stay at /v1/buy/records/<id>. /v1/check still checks a seller before you pay it yourself.";

/** Default spacing of the reconcile turns that paid requests trigger (the cron runs every 30 minutes anyway). */
export const RECONCILE_GATE_MS = 30_000;

export interface ProxyBuy {
  handle(req: Request): Promise<Response>;
}

/** vercel.json gives api/buy.ts a maxDuration of 300 s; a request stops waiting on chains well before it. */
export const DEFAULT_REQUEST_BUDGET_MS = 240_000;
export const DEFAULT_STALE_MS = 330_000;

const json = (status: number, body: unknown, headers: Record<string, string> = {}) =>
  new Response(JSON.stringify(body, null, 2), { status, headers: { "content-type": "application/json", "cache-control": "no-store", ...headers } });

/** The client address as the platform reports it (Vercel sets x-real-ip; the node adapter overwrites it with the socket address). */
function clientIp(req: Request): string {
  return rateKeyOfIp(req.headers.get("x-real-ip")?.trim() || req.headers.get("x-forwarded-for")?.split(",")[0]?.trim() || "unknown");
}

/**
 * The rate limits count one IPv6 client per /64: a single host usually holds a whole /64, so counting each address
 * would let one client multiply its limit (2026-10-02, handoff item 1). IPv4 and IPv4-mapped IPv6 stay per address.
 */
export function rateKeyOfIp(ip: string): string {
  const v = ip.replace(/^\[|\]$/g, "").split("%")[0]!.toLowerCase();
  if (!v.includes(":")) return v;
  const mapped = /^(?:0{0,4}:){0,5}(?:0{0,4}:)?ffff:(\d{1,3}(?:\.\d{1,3}){3})$/.exec(v) ?? /^::ffff:(\d{1,3}(?:\.\d{1,3}){3})$/.exec(v);
  if (mapped) return mapped[1]!;
  // IPv4-mapped in hex (::ffff:0102:0304) is one IPv4 client, not the shared ::ffff /64.
  const hexMapped = /^(?:0{0,4}:){0,5}(?:0{0,4}:)?ffff:([0-9a-f]{1,4}):([0-9a-f]{1,4})$/.exec(v) ?? /^::ffff:([0-9a-f]{1,4}):([0-9a-f]{1,4})$/.exec(v);
  if (hexMapped) {
    const hi = parseInt(hexMapped[1]!, 16);
    const lo = parseInt(hexMapped[2]!, 16);
    return `${hi >> 8}.${hi & 255}.${lo >> 8}.${lo & 255}`;
  }
  // More than one "::" is not an address: keep the string as it came (no merging with a real /64).
  if (v.split("::").length > 2) return v;
  const [head, tail] = v.includes("::") ? v.split("::", 2) as [string, string] : [v, null];
  const left = head ? head.split(":") : [];
  const right = tail === null ? [] : tail ? tail.split(":") : [];
  if (tail === null && left.length !== 8) return v;
  const groups = tail === null ? left : [...left, ...Array(Math.max(0, 8 - left.length - right.length)).fill("0"), ...right];
  if (groups.length !== 8 || groups.some((g) => !/^[0-9a-f]{1,4}$/.test(g))) return v;
  return `${groups.slice(0, 4).map((g) => g.replace(/^0+(?=.)/, "")).join(":")}::/64`;
}

function toResponse(a: PaidAnswer): Response {
  if (a.kind === "answer") return new Response(a.body as BodyInit, { status: a.status, headers: { "cache-control": "no-store", ...a.headers } });
  return json(a.status, a.body, a.headers ?? {});
}

function refusedResponse(r: Refused): Response {
  return json(r.status, { verdict: "REFUSE", reason: r.reason, detail: r.detail, charged: false });
}

/** A free quote re-reads the held sellers at most this often (and only while the database is awake anyway). */
export const HOLD_VIEW_REFRESH_MS = 60_000;

/**
 * The sellers held after a refund for an undelivered answer, as this instance last read them, for the free 402. Read
 * after each paid Solana request (the database is awake then) and, for a quote, only while the database is awake
 * anyway after a cron run (usage/count.ts databaseLikelyAwake): a quote never wakes the database. So a quote may not
 * show a hold that the paid request then refuses before any charge (Store.ndHoldSince decides there).
 */
export class HoldView {
  private holds: { host: string; payTo: string; at: string }[] = [];
  private readAt = -Infinity;
  constructor(private readonly store: Store) {}
  async refresh(now: Date): Promise<void> {
    this.holds = await this.store.ndHolds("solana", new Date(now.getTime() - ND_SELLER_HOLD_MS));
    this.readAt = now.getTime();
  }
  async refreshForQuote(now: Date): Promise<void> {
    if (now.getTime() - this.readAt < HOLD_VIEW_REFRESH_MS || !databaseLikelyAwake(now)) return;
    await this.refresh(now).catch(() => undefined);
  }
  /** The latest hold time for this seller (same host or same payTo), or null. */
  latest(host: string, payTo: string): string | null {
    let at: string | null = null;
    for (const h of this.holds) if ((h.host === host.toLowerCase() || h.payTo === payTo) && (!at || h.at > at)) at = h.at;
    return at;
  }
}

/** Most distinct clients a quote limit holds in one window; past it, a new client's quote is refused (quotes are free). */
export const MEMORY_RATE_MAX_KEYS = 50_000;

/**
 * A per-key limit of `max` in each `windowMs`, in memory (a fixed window per key, like the database's per-minute
 * counter). A new window starts from an empty map; within one, at most MEMORY_RATE_MAX_KEYS keys, so each call
 * is O(1) and memory stays bounded.
 */
export function memoryRateLimit(max: number, windowMs: number, maxKeys = MEMORY_RATE_MAX_KEYS): (key: string, nowMs: number) => boolean {
  const seen = new Map<string, number>();
  let current = -1;
  return (key, nowMs) => {
    const window = Math.floor(nowMs / windowMs);
    if (window !== current) {
      seen.clear();
      current = window;
    }
    const n = seen.get(key);
    if (n === undefined) {
      if (seen.size >= maxKeys || max < 1) return false;
      seen.set(key, 1);
      return true;
    }
    if (n >= max) return false;
    seen.set(key, n + 1);
    return true;
  };
}

export function createProxyBuy(o: ProxyBuyOptions): ProxyBuy {
  const now = o.now ?? (() => new Date());
  const perMinute = o.quotesPerMinute ?? QUOTES_PER_MINUTE;
  const tempo = o.tempoEnabled === true ? o.tempo : undefined;
  const clientKey = (req: Request) => createHash("sha256").update(`vet402-buy-rate:${clientIp(req)}`).digest("hex").slice(0, 32);
  /** Paid requests: per client per minute, counted in the database (every serverless instance sees one count). */
  const allowed = async (req: Request): Promise<boolean> => {
    const t = now();
    return o.store.bump(`rate:${clientKey(req)}:${Math.floor(t.getTime() / 60_000)}`, perMinute, t);
  };
  /**
   * Free quotes: the same limit per client per minute, counted in this instance's memory, so a quote never
   * writes to the database (and never wakes a database that has stopped; see README, Neon's free plan). A
   * quote charges nothing and changes nothing; the limit only keeps one client from making vet402 read
   * sellers' 402s too often. Each instance counts on its own.
   */
  const quoteBucket = memoryRateLimit(perMinute, 60_000);
  const allowedQuote = (req: Request): boolean => quoteBucket(clientKey(req), now().getTime());
  const recordUrl = (id: string) => `${o.publicOrigin}${RECORD_PATH_PREFIX}${id}`;
  const quoteDeps: QuoteDeps = {
    ...o.quoteDeps,
    allowlist: o.allowlist,
    solanaPayer: o.solana ? o.quoteDeps.solanaPayer : null,
    tempoPayer: tempo ? o.quoteDeps.tempoPayer : null,
    now,
  };
  const staleMs = o.staleMs ?? DEFAULT_STALE_MS;
  const common = (caps: DayCaps) => ({
    store: o.store,
    feeAtomic: o.feeAtomic,
    now,
    recordUrl,
    caps,
    maxRefund: o.maxRefund,
    deadline: Date.now() + (o.requestBudgetMs ?? DEFAULT_REQUEST_BUDGET_MS),
    staleMs,
    ...(o.sleep ? { sleep: o.sleep } : {}),
    ...(o.pollMs !== undefined ? { pollMs: o.pollMs } : {}),
  });
  const solCtx = () => ({ ...common(o.caps.solana!), side: o.solana!, resourceUrl: `${o.publicOrigin}${BUY_PATH}` });
  const tempoCtx = () => ({ ...common(o.caps.tempo!), side: tempo! });
  const holdView = new HoldView(o.store);

  async function unpaid(req: Request, target: string | null): Promise<Response> {
    const q = await quote(target, quoteDeps);
    if ("ok" in q && q.ok === false) return refusedResponse(q);
    const qq = q as Quote;
    const headers: Record<string, string> = { "cache-control": "no-store" };
    const offers: Record<string, unknown> = {};
    // A seller held after a refund for an undelivered answer: said here, before the agent signs (as this instance knows it).
    let held: string | null = null;
    if (qq.solana.ok && o.solana?.notDeliveredRefund) {
      await holdView.refreshForQuote(now());
      const at = holdView.latest(qq.solana.known.host, qq.solana.accept.payTo);
      if (holdActive(at, qq.solana.known.lastDeliveredAt, now())) held = at;
    }
    if (held) {
      offers.solana = { refused: "seller_on_hold", detail: sellerOnHoldDetail(held) };
    } else if (qq.solana.ok && o.solana) {
      try {
        const c = { side: o.solana, feeAtomic: o.feeAtomic, resourceUrl: `${o.publicOrigin}${BUY_PATH}` };
        const reqs = await solanaRequirements(c, qq.solana, qq.target);
        headers["PAYMENT-REQUIRED"] = await paymentRequiredHeader(c, reqs, `vet402 buys ${new URL(qq.target).origin} for you: seller price + fee, answer returned as-is`);
        offers.solana = solanaPriceInfo(qq.solana, o.feeAtomic, !!o.solana.notDeliveredRefund);
      } catch {
        offers.solana = { refused: "facilitator_unavailable", detail: "the facilitator could not be read" };
      }
    } else {
      offers.solana = qq.solana.ok ? { refused: "chain_not_offered" } : { refused: qq.solana.reason, detail: qq.solana.detail };
    }
    if (qq.tempo.ok && tempo) {
      // A failure here takes only the Tempo offer away: the Solana offer above is still answered.
      try {
        const route = tempoRoute(qq.tempo, o.feeAtomic, qq.target);
        const expires = new Date(now().getTime() + OFFER_TTL_SECONDS * 1000).toISOString();
        const ch = await tempo.mpp.challenge(req, { ...route, expires });
        const www = ch.headers.get("www-authenticate");
        if (ch.status === 402 && www) {
          headers["www-authenticate"] = www;
          offers.tempo = tempoPriceInfo(qq.tempo, o.feeAtomic);
        } else {
          offers.tempo = { refused: "challenge_unavailable", detail: `mppx answered ${ch.status}` };
        }
      } catch {
        offers.tempo = { refused: "challenge_unavailable", detail: "the Tempo challenge could not be made" };
      }
    } else {
      offers.tempo = qq.tempo.ok || (o.tempo && !tempo) ? { refused: "chain_not_offered" } : { refused: qq.tempo.reason, detail: qq.tempo.detail };
    }
    if (!headers["PAYMENT-REQUIRED"] && !headers["www-authenticate"]) {
      return json(422, { verdict: "REFUSE", reason: "no_payable_offer", target: qq.target, offers, charged: false });
    }
    return json(
      402,
      {
        buy: {
          target: qq.target,
          what: "vet402 pays this seller from its own wallet after your payment settles, and returns the seller's answer with both transactions and a public record",
          fee: atomicToUsdc(o.feeAtomic),
          offers,
          refund: o.solana?.notDeliveredRefund && offers.solana && !("refused" in (offers.solana as object)) ? REFUND_POLICY_NOT_DELIVERED : REFUND_POLICY,
          stops: "you are not charged when the seller's price or payTo changes before your payment settles, or when vet402's daily cap or balance would be passed",
        },
      },
      headers,
    );
  }

  /**
   * Purchases that stopped half way: give the reconciler a short, bounded turn before a paid request. This never
   * refuses the request by itself: a purchase that cannot be settled yet holds up only new requests from the same
   * agent or to the same seller (solana.ts / tempo.ts), so one stuck purchase cannot stop the service.
   */
  async function reconcileSome(chain: "solana" | "tempo"): Promise<void> {
    // Only the paying chain's purchases: a Solana request never waits on Tempo's chain reads, nor the other way.
    // The other chain's rows are the cron's (and that chain's own requests').
    if ((await o.store.stale(now(), staleMs, 1, chain)).length === 0) return;
    // At most one such turn per window and chain across all instances: paid requests cannot multiply the chain reads.
    const gate = o.reconcileGateMs ?? RECONCILE_GATE_MS;
    if (gate > 0 && !(await o.store.bump(`reconcile-gate:${chain}:${Math.floor(now().getTime() / gate)}`, 1, now()).catch(() => false))) return;
    // With Tempo off, nothing Tempo is read, even for rows written while it was on. The wallet check is the cron's.
    const ctx = {
      ...common(o.caps.solana ?? o.caps.tempo!),
      ...(o.solana ? { solana: o.solana } : {}),
      ...(tempo ? { tempo } : {}),
      deadline: Date.now() + 20_000,
      limit: 5,
      maxTxReads: 200,
      walletCheck: false,
      onlyChain: chain,
    };
    await reconcile(ctx).catch(() => []);
  }

  /** Whether the payment header can be read at all (a cheap decode, before anything reads a chain). */
  function readable(pay: { chain: "solana" | "tempo"; header: string }): boolean {
    try {
      if (pay.chain === "solana") decodePaymentSignatureHeader(pay.header);
      else Credential.deserialize(pay.header);
      return true;
    } catch {
      return false;
    }
  }

  async function paid(target: string | null, pay: { chain: "solana" | "tempo"; header: string }): Promise<Response> {
    if (pay.chain === "tempo" && !tempo) {
      return json(503, { verdict: "REFUSE", reason: "tempo_disabled", detail: "proxy buy on Tempo is switched off; nothing was charged", charged: false });
    }
    const q = await quote(target, quoteDeps);
    if ("ok" in q && q.ok === false) return refusedResponse(q);
    const qq = q as Quote;
    // The reconciler's turn comes only after the payment header is readable and the seller was priced.
    if (readable(pay)) await reconcileSome(pay.chain);
    if (pay.chain === "solana") {
      if (!o.solana || !o.caps.solana) return json(400, { verdict: "REFUSE", reason: "chain_not_offered", detail: "Solana is not configured", charged: false });
      if (!qq.solana.ok) return refusedResponse(qq.solana);
      const answer = await paySolana(solCtx(), qq.target, qq.solana, pay.header);
      // The database is awake now: this instance's view of held sellers is brought up to date for its free quotes.
      if (o.solana.notDeliveredRefund) await holdView.refresh(now()).catch(() => undefined);
      return toResponse(answer);
    }
    if (!tempo || !o.caps.tempo) return json(400, { verdict: "REFUSE", reason: "chain_not_offered", detail: "Tempo is not configured", charged: false });
    if (!qq.tempo.ok) return refusedResponse(qq.tempo);
    return toResponse(await payTempo(tempoCtx(), qq.target, qq.tempo, pay.header));
  }

  async function record(id: string): Promise<Response> {
    if (!/^[0-9a-f]{32}$/.test(id)) return json(404, { error: "not_found" });
    const r = await o.store.getRecord(id);
    return r ? json(200, r, { "access-control-allow-origin": "*" }) : json(404, { error: "not_found" });
  }

  return {
    async handle(req) {
      const u = new URL(req.url);
      const path = u.pathname === "/api/buy" ? BUY_PATH : u.pathname;
      if (req.method === "GET" && path.startsWith(RECORD_PATH_PREFIX)) return record(path.slice(RECORD_PATH_PREFIX.length));
      if (req.method === "GET" && path === BUY_PATH && u.searchParams.has("record")) return record(u.searchParams.get("record") ?? "");
      if (path !== BUY_PATH) return json(404, { error: "not_found" });
      if (req.method !== "GET") return json(405, { verdict: "REFUSE", reason: "method_not_allowed", detail: "use GET", charged: false });
      if (o.buyEnabled !== true) return json(410, { verdict: "REFUSE", reason: "buy_paused", detail: BUY_PAUSED_DETAIL, charged: false });
      if (!o.enabled) return json(503, { verdict: "REFUSE", reason: "proxy_buy_disabled", detail: "proxy buy is switched off; nothing was charged", charged: false });
      // Every request below reads the seller's 402 at least once: limit them per client. A request that carries
      // a payment is limited in the database, as before; a free quote in this instance's memory.
      const target = u.searchParams.get("url");
      const pay = paymentOf(req.headers);
      let ok: boolean;
      if (pay) {
        try {
          ok = await allowed(req);
        } catch {
          return json(503, { verdict: "REFUSE", reason: "busy", detail: "try again shortly; nothing was charged", charged: false });
        }
      } else ok = allowedQuote(req);
      if (!ok) return json(429, { verdict: "REFUSE", reason: "rate_limited", detail: `at most ${o.quotesPerMinute ?? QUOTES_PER_MINUTE} requests per minute`, charged: false });
      if (pay) return paid(target, pay);
      return unpaid(req, target);
    },
  };
}
