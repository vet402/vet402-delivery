/**
 * not_settled_hold on Keeta dry-run rows (seven-day window from src/remeasure/not-settled-hold.ts).
 */
import type { NotSettledHold } from "../remeasure/not-settled-hold.js";
import { normKeetaPayTo } from "../remeasure/not-settled-hold.js";
import type { KeetaRemeasureRow } from "./buy.js";
import { KEETA_SELLERS } from "./constants.js";

export const KEETA_ALL_SELLERS_ON_HOLD_WARN = "Keeta: all sellers on not_settled_hold; nothing paid today";

export function applyKeetaNotSettledHolds(
  rows: KeetaRemeasureRow[],
  holds: ReadonlyMap<string, NotSettledHold>,
): void {
  for (const row of rows) {
    if (row.outcome !== "would_pay") continue;
    const payTo = row.payTo ?? row.expectedPayTo;
    const hold = holds.get(normKeetaPayTo(payTo));
    if (!hold) continue;
    row.outcome = "refused";
    row.reason = "not_settled_hold";
    row.detail = `holdDate=${hold.holdDate} holdKey=${hold.holdKey}`;
  }
}

export function keetaAllSellersOnHold(holds: ReadonlyMap<string, NotSettledHold>, rows: readonly KeetaRemeasureRow[]): boolean {
  if (holds.size < KEETA_SELLERS.length) return false;
  const sellerKeys = new Set(KEETA_SELLERS.map((s) => normKeetaPayTo(s.payTo)));
  for (const k of sellerKeys) {
    if (!holds.has(k)) return false;
  }
  return !rows.some((r) => r.outcome === "would_pay");
}