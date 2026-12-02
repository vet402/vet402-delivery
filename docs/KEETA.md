# Keeta remeasure lane

Keeta sellers are listed in `src/keeta/constants.ts` (`KEETA_SELLERS`). The daily runner invokes `npm run keeta -- --dry-run` when `~/.config/vet402-daily/keeta-enabled` exists.

## Sellers (2026-11-16)

| Host | payTo (pinned) | Per run |
|------|----------------|---------|
| `keespecs.xyz` | catalog payTo | up to 12 payable routes |
| `kta-oracle.top` | `keeta_aab4y4nd5ug4nnzjtp5fslfsrdv7pnxfbeexafwolqs4mgxrb2ppontfqb64tzi` | up to 3 payable routes (`freeTrial: true`) |

Run-wide caps are unchanged: 15 purchases, 0.25 USDC per run, 6 USDC / month, 20_000 atomic per purchase.

### kta-oracle.top (`freeTrial`)

The oracle catalog lists both Keeta USDC and KTA accepts; vet402 pays only the USDC accept (`pickKeetaAccept`). Unpaid GETs often return 200 during the advertised sandbox trial, so the lane builds `PaymentRequired` from the catalog accept and sends a paid GET first. If the unpaid GET returns 402, the usual 402 path is used. After a signature is sent and the block is not on the ledger, the budget commit stays (same as the 402 path). If the seller answered 2xx with a body, named no transaction and the payer balance did not move, the row keeps `settled: null`, that seller is left out for the rest of the run and the daily runner writes one notice line (`served without settlement`). Anything else, or a second seller in the same run, stops with `keeta_tx_not_found` and halts the lane. vet402 does not publish the block itself: whether the seller settles is what the lane measures. On 2026-12-02 kta-oracle.top served `/whale/alerts` this way after 21 settled purchases. `free_response` is only for an unpaid GET 200 with an empty body (no signature). Paid GET 402 is `refused` / `paid_get_402` with commit kept.