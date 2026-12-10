/**
 * End-of-run ledger recheck for purchases marked unsettled during the run, and balance vs settled tally.
 */
import { toAtomic } from "../daily/steps.js";
import type { KeetaRemeasureRow } from "./buy.js";
import { KEETA_USDC } from "./constants.js";
import { KEETA_VERIFY_TRIES, KEETA_VERIFY_WAIT_MS, verifyKeetaPayment, type KeetaLedgerReader } from "./ledger.js";

export const LATE_SETTLEMENT_PREFIX = "late settlement after unsettled";

export function isKeetaRunHaltStop(stopped: string | null | undefined): boolean {
  if (!stopped) return false;
  return (
    stopped.startsWith("keeta_tx_not_found:") ||
    stopped.startsWith("keeta_tx_mismatch:") ||
    stopped.startsWith("keeta_ledger_unreadable:") ||
    stopped.startsWith("keeta_sign_timeout:") ||
    stopped.startsWith(LATE_SETTLEMENT_PREFIX) ||
    stopped.startsWith("keeta_balance_mismatch:")
  );
}

function deliveredAfterSettle(row: KeetaRemeasureRow): boolean {
  const st = row.httpStatus;
  return st !== null && st >= 200 && st < 300 && (row.bodyBytes ?? 0) > 0;
}

function servedUnsettledHosts(rows: KeetaRemeasureRow[], firstNewRowIndex: number): string[] {
  const hosts: string[] = [];
  const seen = new Set<string>();
  for (let i = firstNewRowIndex; i < rows.length; i++) {
    const row = rows[i]!;
    if (row.outcome !== "sent" || row.settled !== null) continue;
    if (seen.has(row.host)) continue;
    seen.add(row.host);
    hosts.push(row.host);
  }
  return hosts;
}

export async function closeKeetaRunAfterPurchases(opts: {
  rows: KeetaRemeasureRow[];
  firstNewRowIndex: number;
  payer: string;
  reader: KeetaLedgerReader;
  sleep: (ms: number) => Promise<void>;
  readBalance: () => Promise<bigint>;
  runStartBalance: bigint;
}): Promise<{ rows: KeetaRemeasureRow[]; stopped: string | null; servedUnsettled: string[] }> {
  const rows = opts.rows.map((r) => ({ ...r }));
  let stopped: string | null = null;

  for (let i = opts.firstNewRowIndex; i < rows.length; i++) {
    const row = rows[i]!;
    if (row.outcome !== "sent" || row.settled !== null) continue;
    if (!row.tx || !row.payTo || !row.priceUsdc) continue;

    let verified;
    try {
      verified = await verifyKeetaPayment(
        opts.reader,
        {
          blockHash: row.tx,
          payer: opts.payer,
          payTo: row.payTo,
          amount: toAtomic(row.priceUsdc).toString(),
          asset: KEETA_USDC,
        },
        { tries: KEETA_VERIFY_TRIES, waitMs: KEETA_VERIFY_WAIT_MS, sleep: opts.sleep },
      );
    } catch (e) {
      stopped = `keeta_ledger_unreadable: ${(e as Error).message}`;
      break;
    }
    if (verified.settled === true) {
      rows[i] = { ...row, settled: true, delivered: deliveredAfterSettle(row) };
      stopped = `${LATE_SETTLEMENT_PREFIX}: block ${row.tx}`;
    } else if (verified.settled === false) {
      stopped = `keeta_tx_mismatch: ${verified.detail}`;
      break;
    }
  }

  const servedUnsettled = servedUnsettledHosts(rows, opts.firstNewRowIndex);

  let endBalance: bigint;
  try {
    endBalance = await opts.readBalance();
  } catch (e) {
    return {
      rows,
      stopped: stopped ?? `keeta_ledger_unreadable: balance after run: ${(e as Error).message}`,
      servedUnsettled,
    };
  }

  let settledSum = 0n;
  for (let i = opts.firstNewRowIndex; i < rows.length; i++) {
    const row = rows[i]!;
    if (row.outcome === "sent" && row.settled === true && row.priceUsdc) settledSum += toAtomic(row.priceUsdc);
  }
  const spent = opts.runStartBalance - endBalance;
  if (spent !== settledSum) {
    stopped = `keeta_balance_mismatch: balance drop ${spent} != settled sum ${settledSum}`;
  }

  return { rows, stopped, servedUnsettled };
}