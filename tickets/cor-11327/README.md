# COR-11327: trades approved despite a restriction on a merged FactSet ID

**Problem.** The client restricts company ACME, ID `A1`. FactSet later changes ACME's ID to `B2`. Before the fix (COR-11307, Prod 2610, 2026-10-14), the engine checked only `B2`, missed the restriction on `A1`, and approved ACME trades. These scripts find such trades and correct them.

Status: draft, not run on production yet.

## Scripts

Run them in this order, once per client. Each script uses the files made by the scripts before it.

| Step | Database | Question it answers | Uses | Makes |
|---|---|---|---|---|
| `00` | SMA | Did any company change its ID more than once (`A1` → `B2` → `C3`)? Must be 0: FactSet links every old ID to the latest one. Safety check. | — | count on screen |
| `01` | Client | Which restrictions did the client ever have, and with which company IDs (including edited and deleted ones)? | — | `restrictions.json` |
| `02` | SMA | Which of them changed their ID, and which shares carry the other ID? | `restrictions.json` | `security_cid_changes.json` |
| `03` | Central | Which rules does the client use (lists that block a trade, status they set)? | `--client` | `client_rules.json` |
| `04` | Client | Which trades in those shares were approved by mistake before the fix? Shows the correct status, and `remediable` (safe to fix) or `review_reason` (a person decides). Changes nothing. | files from `01`, `02`, `03`, `--fix-date` | `candidates.json` |
| `05` | Client | Fix: set the correct status and a comment on every `remediable` trade from `04`. Saves the old status and comments. | `candidates.json` | result on screen |
| `06` | Client | Undo `05`. | backup from `05` | result on screen |

`05` and `06` change nothing unless you add `--commit`.

## Run

```zsh
cd app && npm ci && cp .env.example .env   # fill in RDS_* (SMA), DB_* (central), CLIENT_DB_* (client)
umask 077                                   # output files hold employee trade data

npm run 00
npm run 01
npm run 02
npm run 03 -- --client ACME
npm run 04 -- --fix-date 2026-10-14         # date the fix was deployed in the region
```

JSON files go to `out/missed_restriction/` (`--dir <folder>` to change `out`). Each result is also saved as CSV in `out/steps/`.

**Fix (under a CNG):**

1. A DBA creates the backup table (below).
2. `npm run 05` (dry run, check `applied`), then `npm run 05 -- --commit`.
3. Ask operations for the `PERSONAL_TRADE` cache refresh.

Undo: `npm run 06`, then `npm run 06 -- --commit`, then the cache refresh.

```sql
CREATE TABLE public.missed_restriction_status_backup (
    transaction_id text NOT NULL, old_extra_id int NOT NULL, old_comment_extra_ids int[] NOT NULL, old_status text, new_status text NOT NULL,
    new_status_extra_id int NOT NULL, new_comment_extra_id int NOT NULL,
    applied_at timestamptz NOT NULL DEFAULT now(), rolled_back_at timestamptz
);
```

## How `04` decides

A trade is listed when all of these hold:
1. Its security is in `security_cid_changes.json` (from `02`).
2. The engine ran the restriction check (`RULE_STATUS` contains `RESTRICTION_CHECK_`) and processed the trade before `--fix-date` (`modified_date` of `RULE_STATUS`; its `created_date` is the trade date).
3. A restriction has the CID the engine missed (`restricted_cid`), live or deleted.
4. The engine could not find that restriction: when the trade was processed, the restriction had no CID row equal to `security_cid` and no `SECURITY_ID` row equal to the trade's security. (After a merge the app may add the new CID; then the engine found it.)
5. The restriction was active on the trade date: an `Active` status row by the end of that day, no `Cleared`/`Inactive` before it.
6. Its list matches a client rule (`LIST_NAME`, `LIKE`), and that rule would have changed the result:
   - an `IN` rule before the first rule that fired (or no rule fired), or
   - a `NOT_IN` rule (allow-list) that fired because the restriction was missed.
   - Rules skipped for the employee (`AUTH0_FALSE`) are ignored.
7. Per trade, only the first such rule counts (the engine stops at the first rule with an action). Its `IN` status is `proposed_status`.

Not listed, because the missed restriction could not change the result:
- The rule sets Pending Match, no rule fired and the trade was not exempted before (no `PRECLR_NOTNEEDED_…:true` in `RULE_STATUS`): its status was still the start status Pending Match, so it went through preclear matching anyway.
- A SIC rule set the status after the restriction check (`SIC_CHECK` in `RULE_STATUS`): its status replaces any restriction status.

`remediable = true`: no `review_reason` and `proposed_status` differs from `current_status`. `05` fixes it.
`remediable = false` with an empty `review_reason`: the status is already correct. Nothing to do.

## Review

For each trade with a `review_reason`, do the check of every reason in it (a trade can have several). Fix the trade only if every check says "fix".

| `review_reason` | What happened | Check | Fix when |
|---|---|---|---|
| `employee_filter` | The rule applies only to employees with an attribute (`employee_filter` column, e.g. a department). | Did the employee have that attribute value on `trade_date`? | Yes |
| `preclear_linked` | The trade is matched to an approved preclear (`preclear_id`) or has the Matched status. | Must the restriction apply despite the approved preclear? | Yes |
| `status_changed_by_user` | Someone changed the status after processing (`status_rows` > 1). | Was the change made without knowing about the restriction (trade history in the app)? | Yes |
| `pending_match_action` | The missed rule sets Pending Match, but a later rule fired or the trade was exempt (*Preclear Not Needed*). With the restriction, the trade would have become Pending Match and gone to preclear matching. | Does an approved preclear match this trade? | No (yes: match the preclear in the app instead) |
| `not_in_rule` | An allow-list rule (`NOT_IN`) fired because the restriction was missed. The correct status is the result of the next rules. | Which status would the next rules in `client_rules.json` give? | Always; set the status you found |
| `deleted_restriction` | The restriction was deleted; the database has no deletion date. | Was it deleted after `trade_date` (ask the client's compliance team)? | Yes |
| `processed_before_merge` | The engine processed the trade before the CID change, so it probably searched by the restricted CID and the bug did not apply. | Did the engine know the new CID already (SMA was updated before `merge_date`)? | Yes |

**To fix a reviewed trade:** in `out/missed_restriction/candidates.json` set `"remediable": true` (and `"proposed_status"` to the status you found, if it differs), then run `05` (dry run, then `--commit`). Do not rerun `04` after editing: it overwrites the file.

## Known limits

- `04` uses today's rules: there is no history of which rule version was active when.
- Deleted restrictions have no deletion date, so their trades always go to review.

## Why `migdb` is read

A restriction deleted in the app can still have been active on the trade date, so its trades are affected.
- Before release AWS2609, a delete removed the restriction from `disclosures` / `attribute_extra`. The only copy is in `migdb.deleted_disclosures` / `migdb.deleted_attribute_extra`.
- Since AWS2609 (COR-11301), a delete copies to `migdb` and sets `is_active = false`, so the restriction is in both places. `04` counts it once and marks it deleted.
