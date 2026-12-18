# Keeta remeasure lane

Keeta sellers are listed in `src/keeta/constants.ts` (`KEETA_SELLERS`). The daily runner invokes `npm run keeta -- --dry-run` when `~/.config/vet402-daily/keeta-enabled` exists.

## Sellers (2026-11-16)

| Host | payTo (pinned) | Per run |
|------|----------------|---------|
| `keespecs.xyz` | catalog payTo | up to 12 payable routes |
| `kta-oracle.top` | `keeta_aab4y4nd5ug4nnzjtp5fslfsrdv7pnxfbeexafwolqs4mgxrb2ppontfqb64tzi` | up to 3 payable routes (`freeTrial: true`) |

Run-wide caps are unchanged: 15 purchases, 0.25 USDC per run, 6 USDC / month, 20_000 atomic per purchase.

### kta-oracle.top (`freeTrial`)

The oracle catalog lists both Keeta USDC and KTA accepts; vet402 pays only the USDC accept (`pickKeetaAccept`). Unpaid GETs often return 200 during the advertised sandbox trial, so the lane builds `PaymentRequired` from the catalog accept and sends a paid GET first. If the unpaid GET returns 402, the usual 402 path is used.

### When vet402's block is not on the ledger

After a signature is sent, vet402 polls mainnet for the block. If it never appears:

- **Unsettled (run continues):** The seller answered **2xx or 5xx with a body**, named no transaction, vet402 read the payer USDC balance before and after the attempt, both reads succeeded, and the balance did **not** move. The row keeps `settled: false`, that seller and payTo are skipped for the rest of the run, and the daily runner writes one notice line (`served without settlement`). The budget commit **stays** for both 2xx and 5xx: a second buy of that URL the same UTC day is `already_bought`, and run/month caps still count the attempt (safe side if the block staples later).
- **End-of-run recheck:** Before results are written, every **unsettled** purchase from that run (`settled` not true) is polled on the ledger again (same tries and wait as during the buy). If a block then staples, the row is recorded **`settled: true`** (late confirmation) and the lane **halts** with `late settlement after unsettled` so a person can reconcile. If the block still never appears, the row stays unsettled and the run does not halt for that reason alone.
- **End-of-run balance:** The payer USDC balance is read again and compared to the sum of **`settled: true`** rows from that run (balance drop must equal that sum). A mismatch halts with `keeta_balance_mismatch`. If the balance cannot be read at end of run, the lane halts with `keeta_ledger_unreadable` (fail-closed), including after a zero-loss `keeta_tx_not_found` stop in the same run.
- **Daily HALT-keeta (`run.sh`):** Still halts for payer balance **moved** during the buy, `keeta_tx_mismatch`, `keeta_ledger_unreadable`, `keeta_sign_timeout`, **late settlement after unsettled**, **balance vs settled mismatch**, and any unknown stop. **`keeta_tx_not_found` alone** (zero-loss, balance verified) does **not** write HALT-keeta. The runner asks `keeta-lane.ts --lane-verdict`; if that subprocess fails or returns an unexpected result, the lane halts (fail-closed).
- **Seven-day hold:** After an unsettled `keeta_tx_not_found` stop, that payTo is left out of the plan for seven UTC days (`not_settled_hold`). Legacy result rows with `settled: null` but a sent unsettled attempt count the same way.

vet402 does not publish the block itself: whether the seller settles is what the lane measures. On 2026-12-02 kta-oracle.top served `/whale/alerts` with 2xx this way after 21 settled purchases. `free_response` is only for an unpaid GET 200 with an empty body (no signature). Paid GET 402 is `refused` / `paid_get_402` with commit kept.