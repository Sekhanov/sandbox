# Local test with seed data

Tests scripts `00`–`06` on a local client DB with known cases. SMA is DEV (`02` reads real CID changes there). Terms (CID, security ID, CID change): see `README.md`.

## Seed data

In `compliance-rules-engine/lambdas/rules-engine-3.0/src/seed`, client `pdl4`:

| File | What |
|---|---|
| `central/configs/clients.ts`, `central/configs/tradeConfigs.ts` (`missedRestriction`) | client `pdl4` and its rules |
| `client/data/missedRestriction.ts` | restrictions on old CIDs and 23 trades; the comment on each trade says what `04` must return |
| `client/data-seeders/seedMissedRestriction.ts` | inserts them (deleted restrictions also into `migdb`) |
| `sql/migdb.sql` | `migdb.deleted_disclosures`, `migdb.deleted_attribute_extra` |

Securities, their security IDs and CIDs are real SMA DEV data, picked with `seed_sma_dev_securities.sql`.

## 1. Seed

```zsh
cd ~/Projects/BA/compliance-rules-engine/lambdas/rules-engine-3.0
# .env: DB_LOCAL=true, CLIENT_DB_LOCAL=true, CLIENT_DB_NAME empty (else every client goes into one DB)
npm run db:seed
```

## 2. Configure `app/.env`

```
DB_HOST=localhost          # central
DB_PORT=5432
DB_NAME=rules-engine
DB_USERNAME=postgres
DB_PASSWORD=postgres

CLIENT_DB_HOST=localhost   # client
CLIENT_DB_PORT=5432
CLIENT_DB_NAME=compliance-pdl4
CLIENT_DB_USERNAME=postgres
CLIENT_DB_PASSWORD=postgres
```

Keep `RDS_*` on SMA DEV and `PGSSLMODE=no-verify` in `.env`: `00` and `02` need SSL. Local Postgres has no SSL, so the commands for the local DBs set `PGSSLMODE=disable` (a variable set in the shell wins over `.env`).

## 3. Run

```zsh
cd <path>/cor-11327/app
npm run 00                                          # SMA DEV
PGSSLMODE=disable npm run 01
npm run 02                                          # SMA DEV
PGSSLMODE=disable npm run 03 -- --client pdl4       # client id, not the DB name
PGSSLMODE=disable npm run 04 -- --fix-date 2026-10-14
PGSSLMODE=disable npm run 05                        # dry run
PGSSLMODE=disable npm run 05 -- --commit
PGSSLMODE=disable npm run 06 -- --commit            # undo 05
```

`05 --commit` stops if `remediation.json` exists: move it away before a new run. To start over, run `npm run db:seed` again.

## 4. Expected results

`00`: `chained_changes` = 0.

`04`: 12 rows. Trade `nn` = `transaction_id` `TXN-MISSED-nn` (the number in `trade(n, …)` in `missedRestriction.ts`).

| Trade | `review_reason` | `remediable` |
|---|---|---|
| 01, 09, 13 | | true |
| 05 | `status_changed_by_user` | false |
| 06 | `preclear_linked` | false |
| 08 | `processed_before_merge` | false |
| 16 | `attribute_filter` | false |
| 17, 19 | `pending_match_action` | false |
| 21 | `not_in_rule` | false |
| 22, 23 | `deleted_restriction` | false |

Not in the result: 02, 03, 04, 07, 10, 11, 12, 14, 15, 18, 20 (see the comments in `missedRestriction.ts`).

`05`: trades 01, 09, 13 with `applied = true`, `status_now` = Preclear Not Needed.

`06 --commit`: the same trades with `rolled_back = true`, `status_now` = Pending Match. `04` then gives the 12 rows again.

To test the `05` skip: after `04`, change the status of trade 01 by hand; `05` then shows it with `applied = false`.
