# COR-11327: trades processed without a restriction on a merged CID

**Terms.**
- **CID**: FactSet entity ID of a company (e.g. `0HTL3M-E`). A restriction stores it in its `CID` field.
- **Security ID**: FactSet security ID (`fsym_id`, e.g. `JL6P5B-L`). Trades and restrictions store it in their `SECURITY_ID` field.
- **CID change**: FactSet merges an old CID into a new CID (SMA `sym_merged_entity_id`). The company's securities then have the new CID.

**Problem.** A client restricts ACME under CID `A1`. FactSet then merges `A1` into CID `B2`, so ACME's securities now have CID `B2`. Before the fix (COR-11307, Prod 2610, 2026-10-14) the engine searched restrictions only by the security's current CID `B2` and its security ID, missed the restriction on `A1` and gave the trade a wrong status. These scripts find such trades and correct their status.

**What this ticket changes.** Only the status of affected trades, in the client DB. `05` changes it the same way a user does in the app, so the old status stays as history. `06` undoes `05`. `00`–`04` only read data.

## Scripts

Run once per client, in order. Each script uses the files of the previous ones.

| Step | DB | Does | Makes |
|---|---|---|---|
| `00` | SMA | Safety check: companies whose CID changed more than once. Must be 0. | count on screen |
| `01` | Client | All restrictions with their CIDs, including edited and deleted ones. | `restrictions.json` |
| `02` | SMA | Which of the CIDs from 01 changed, and which securities now have a different CID (`restricted_cid`: CID on the restriction; `security_cid`: the security's current CID). | `security_cid_changes.json` |
| `03` | Central | The client's rules and status names. | `client_rules.json` |
| `04` | Client | Affected trades with the correct status.| `candidates.json` |
| `05` | Client | Sets the correct status on every `remediable` trade. | `remediation.json` (dry run: `remediation.dry-run.json`) |
| `06` | Client | Undoes `05` from `remediation.json`. | `rollback.json` (dry run: `rollback.dry-run.json`) |

`05` and `06` roll back unless you add `--commit`. `05 --commit` stops if `remediation.json` exists, because `06` needs that file to undo an earlier commit.

## Clients

| Region | Client id (`clients_v2.id`) | `--fix-date` (COR-11307 deploy date in the region) |
|---|---|---|
| TBD | TBD | TBD |

## Before you start

1. Install Node.js 20.12 or later. Make sure you can connect to the region's databases.
2. Unzip the archive, then:
   ```zsh
   cd remediation/app && npm ci && cp .env.example .env
   ```
3. Fill in `.env`. The names are the same as in the services' settings:
   - `RDS_*`: SMA DB of the region (`compliance-security-master` settings).
   - `DB_*`: central DB `rulesenginedb` (`compliance-rules-engine` settings).
   - `CLIENT_DB_*`: the client's DB (`compliance-rules-engine` settings). Change it for each client.
4. The output files hold employee trade data. Run `umask 077` in the shell first. Do not attach the output files to this ticket.

## Run

Run in `remediation/app`. Use a separate output folder for each client (`--dir`). Otherwise the next client's files replace this client's files.

```zsh
umask 077
npm run 00                                                # once per region
npm run 01 -- --dir ../out/ACME
npm run 02 -- --dir ../out/ACME
npm run 03 -- --dir ../out/ACME --client ACME             # client id (clients_v2.id), not the DB name
npm run 04 -- --dir ../out/ACME --fix-date 2026-10-14     # see Clients
npm run 05 -- --dir ../out/ACME                           # dry run: changes nothing
npm run 05 -- --dir ../out/ACME --commit                  # under the CNG
```

Output: JSON in `<dir>/missed_restriction/`, CSV of every step in `<dir>/steps/`. The screen shows the first 20 rows.

After each step, check the result:

| Step | Continue if | Otherwise |
|---|---|---|
| `00` | `chained_changes` = 0 | Stop. Tell the ticket reporter. |
| `01` | at least 1 row | 0 rows: the client has no restrictions. Nothing to do for this client. |
| `02` | at least 1 row | 0 rows: no restriction is on a changed CID. Nothing to do for this client. |
| `03` | `Saved … client_rules.json` | `returned no row`: wrong `--client`. Use `clients_v2.id`. |
| `04` | at least 1 row | 0 rows: nothing to fix for this client. |
| `05` dry run | `applied` = true on each row of `remediation.dry-run.json` | Tell the ticket reporter. |
| `05 --commit` | the same rows as the dry run | Undo with `06` (below). Tell the ticket reporter. |

After `04`: if some rows have `remediable` = false, give `candidates.json` to the ticket reporter for review (see Review) over a secure channel. Run `05` after the review. `05` changes only rows with `remediable` = true.

After `05 --commit`:
1. Keep `<dir>/missed_restriction/remediation.json` until the client confirms the result. `06` needs it to undo `05`.
2. Ask for the PERSONAL_TRADE cache refresh for the client.

**Undo** (only if needed):

```zsh
npm run 06 -- --dir ../out/ACME            # dry run: rolled_back = true on each row
npm run 06 -- --dir ../out/ACME --commit   # under the CNG, then ask for the PERSONAL_TRADE cache refresh
```

## How `04` decides

**Engine rules.** The engine checks the client's restriction rules in order. A rule **fires** when its condition is true; the engine then sets the rule's status and stops.
- `IN` rule fires when the security **is** on its list; `NOT_IN` rule when it is **not**.
- Each check is written in `RULE_STATUS`: `RESTRICTION_CHECK_1: true (On Allow List)` fired, `false (Not on Allow List)` did not fire, `false (AUTH0_FALSE)` skipped (the rule is not for this employee).

**CTEs in script order.** `status_name`, `cid_changes`, `client_rules` only read the input files.

1. `trades`: trades of the securities from `02`, processed before `--fix-date`, with a restriction check in `RULE_STATUS`. Without trades whose status a SIC rule set (it replaces the restriction status).
2. `restriction_field`: the fields (STATUS, CID, SECURITY_ID, list) of the restrictions from `01`, live and deleted.
3. `trade_missed_restriction`: trade + restriction on `restricted_cid` that
   - was active on the trade date, and
   - the engine could not find: at processing time it had no `CID` = `security_cid` and no `SECURITY_ID` = the trade's security ID.
4. `would_fire_rules`: rules for the restriction's list that would have changed the result:
   - an `IN` rule before the rule that fired, or any `IN` rule if none fired;
   - a `NOT_IN` rule that fired (`true (Not on …)`), because the security was in fact on the list.

   Not a rule skipped for the employee (`AUTH0_FALSE`).
5. `first_would_fire_rule`: per trade, the rule with the lowest number, as the engine stops at the first. Its status is `proposed_status` (empty for a `NOT_IN` rule).
6. `affected`: without trades where `proposed_status` is the status the trade already got.
7. `state`: the trade now: `current_status`, number of status rows, linked preclear.
8. `reviewed`: `review_reason` (see Review); `remediable = true` when it is empty.

Examples (seed trades):
- Stopped at rule 5, missed restriction for rule 4: rule 4 comes first → counts (trade 17).
- Stopped at rule 1, missed restriction for rule 4: the engine stops at rule 1 anyway → doesn't count (trade 20).
- No rule fired, missed restriction for rule 1 → counts (trade 01).
- Missed restriction for rule 2, `RESTRICTION_CHECK_2: false (AUTH0_FALSE)` → doesn't count (trade 15).
- `NOT_IN` rule 5 fired, missed restriction on its list → counts, `not_in_rule` (trade 21).
- Rule 5 gave Preclear Not Needed, missed rule 1 gives the same → dropped in `affected` (trade 07).

## How `05` and `06` change data

A trade's status and its comment (the note the user sees next to the status in the app) are rows in `bk_txn_extra`: `attribute_type` STATUS or COMMENT.

`05` changes the status the same way the app does when a user changes it (`ExceptionsRepository.bulkUpdateExceptionStatus`):
1. The active STATUS row and the active COMMENT rows become inactive (kept as history).
2. A new STATUS row with `proposed_status` and a new COMMENT row with "Status re-evaluated: …" are added.

Example: a trade with `current_status` Pending Match, `proposed_status` Preclear Not Needed and one earlier comment ("Checked by compliance", any text).

Before `05`:

| `attribute_type` | `attribute_value` | `is_active` |
|---|---|---|
| STATUS | Pending Match | true |
| COMMENT | Checked by compliance | true |

After `05`:

| `attribute_type` | `attribute_value` | `is_active` | Changed by |
|---|---|---|---|
| STATUS | Pending Match | false | step 1 |
| COMMENT | Checked by compliance | false | step 1 |
| STATUS | Preclear Not Needed | true | step 2 |
| COMMENT | Status re-evaluated: restriction on a merged FactSet entity ID was not applied at processing time | true | step 2 |

- `05` skips a trade whose active status is no longer `current_status` from `04` (someone changed it since): `applied = false`.
- `remediation.json` keeps the IDs of the rows made inactive and added.
- `06` uses them: the old rows become active again, the added rows are deleted. It skips a trade whose status or comment changed after `05`.

## Review

Every trade with `remediable = false` has a `review_reason`. A person checks each reason of the trade and fixes the trade only if every reason says **Fix**.

**To fix:** in `<dir>/missed_restriction/candidates.json` set `"remediable": true` (and `"proposed_status"` if it changed), then run `05`. Don't rerun `04`: it overwrites the file.

**`attribute_filter`**: the rule uses the restriction only if a restriction field matches a value (`ATTRIBUTE_TYPE` in `client_rules.json`, e.g. the employee's department). `04` does not check this.
- Why not `remediable`: the value can come from the employee's data at processing time (e.g. department), which the DB does not keep.
- Fix: the field matched for this trade.
- Leave: it did not match, so the rule would not fire.

**`preclear_linked`**: the trade has a linked preclear (`MATCHING_PRE_CLEAR_ID`). The engine links one whenever it sets Matched.
- Why not `remediable`: overriding an approved preclear is a compliance decision, not data.
- Fix: compliance says the restriction overrides the preclear.
- Leave: the preclear stands.

**`status_changed_by_user`**: someone changed the status by hand after processing.
- Why not `remediable`: the reason for the change is known only to the person (maybe in the comment).
- Fix: the change had another reason; the person did not know about the restriction.
- Leave: it was a compliance decision.

**`pending_match_action`**: the rule sets Pending Match. The engine would then try to match a preclear; `04` does not.
- Why not `remediable`: matching depends on the preclears, their approval window and owner; `04` does not repeat this engine step.
- Fix (Pending Match): the employee has no approved preclear for this security on `trade_date`.
- Leave: a preclear exists. Link it in the app instead (the trade becomes Matched).

**`not_in_rule`**: an allow-list rule fired only because the restriction was missed. The status comes from the next rules, so `proposed_status` is empty.
- Why not `remediable`: the status depends on every later rule and on preclear matching; `04` checks only the rules with the missed restriction.
- Fix: go through the next rules in `client_rules.json` and set `proposed_status` to their result.
- Leave: that result is the current status.

**`deleted_restriction`**: the restriction was deleted, and the deletion date is not stored.
- Why not `remediable`: the DB does not store when it was deleted.
- Fix: the client's compliance says it was deleted after `trade_date`.
- Leave: it was deleted before.

**`processed_before_merge`**: the trade was processed before the CID change (`merge_date`), so the security probably still had `restricted_cid` and the engine found the restriction.
- Why not `remediable`: SMA keeps only the security's current CID, not the date it got that CID, so `04` cannot tell which CID the engine searched by.
- Fix: the restriction rule did not fire (see `rule_status`).
- Leave: it fired; the status is correct.

## Notes:

- `04` uses today's rules; there is no history of rule versions.
- Deleted restrictions always go to review (no deletion date).
- Why `migdb` is read. A deleted restriction may still have been active on the trade date.
  - Before AWS2609, a delete removed it from `disclosures` / `attribute_extra`; the only copy is in `migdb.deleted_*`.
  - Since AWS2609, a delete copies it to `migdb` and sets `is_active = false`, so it is in both places; `01` marks it deleted once.
