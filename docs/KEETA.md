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

- **Unsettled (run continues):** The seller answered **2xx or 5xx with a body**, named no transaction, and the payer USDC balance did **not** move. The row keeps `settled: null`, that seller is skipped for the rest of the run, and the daily runner writes one notice line (`served without settlement`). The budget commit **stays** for both 2xx and 5xx: a second buy of that URL the same UTC day is `already_bought`, and run/month caps still count the attempt (safe side if the block staples later).
- **End-of-run recheck:** Before results are written, every **unsettled** purchase from that run is polled on the ledger again (same tries and wait as during the buy). If a block then staples, the row is recorded **`settled: true`** (late confirmation) and the lane **halts** with `late settlement after unsettled` so a person can reconcile. If the block still never appears, the row stays unsettled and the run does not halt for that reason alone.
- **End-of-run balance:** The payer USDC balance is read again and compared to the sum of **`settled: true`** rows from that run (balance drop must equal that sum). A mismatch halts with `keeta_balance_mismatch`.
- **Halt:** The payer balance **moved** during the buy, balance could not be read before/after, the paid response had **no body**, the paid fetch threw, the seller **named a transaction**, a **second seller** in the same run is unsettled, **late settlement after unsettled**, or **balance vs settled mismatch** — `keeta_tx_not_found` (or related stop) and the lane halts.

vet402 does not publish the block itself: whether the seller settles is what the lane measures. On 2026-12-02 kta-oracle.top served `/whale/alerts` with 2xx this way after 21 settled purchases. `free_response` is only for an unpaid GET 200 with an empty body (no signature). Paid GET 402 is `refused` / `paid_get_402` with commit kept.