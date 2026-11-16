# COR-11327: trades processed without a restriction on a merged FactSet ID

**Problem.** A client restricts ACME under ID `A1`. FactSet then changes ACME's ID to `B2`. Before the fix (COR-11307, Prod 2610, 2026-10-14) the engine searched only by `B2`, missed the restriction and gave the trade a wrong status. These scripts find such trades and correct their status.

Status: draft, not run on production yet.

## Scripts

Run once per client, in order. Each script uses the files of the previous ones.

| Step | DB | Does | Makes |
|---|---|---|---|
| `00` | SMA | Safety check: companies whose ID changed more than once. Must be 0. | count on screen |
| `01` | Client | All restrictions with their company IDs, including edited and deleted ones. | `restrictions.json` |
| `02` | SMA | Which of those IDs changed, and which securities carry the other ID. | `security_cid_changes.json` |
| `03` | Central | The client's rules and status names. | `client_rules.json` |
| `04` | Client | Affected trades with the correct status. Read-only. | `candidates.json` |
| `05` | Client | Sets the correct status on every `remediable` trade. | `remediation.json` (only with `--commit`) |
| `06` | Client | Undoes `05` from `remediation.json`. | result on screen |

`05` and `06` roll back unless you add `--commit`.

## Run

```zsh
cd app && npm ci && cp .env.example .env   # fill in RDS_* (SMA), DB_* (central), CLIENT_DB_* (client)
umask 077                                   # output holds employee trade data

npm run 00
npm run 01
npm run 02
npm run 03 -- --client ACME
npm run 04 -- --fix-date 2026-10-14         # fix deploy date in the region
npm run 05 -- --commit                      # without --commit: dry run
npm run 06 -- --commit                      # only to undo 05
```

Output: JSON in `out/missed_restriction/`, CSV of every step in `out/steps/` (`--dir` changes `out`).

## How `04` decides

Steps in script order (CTE names in brackets):

1. **Trades** (`trades`): trades of the securities from `02` that the engine checked for restrictions (`RESTRICTION_CHECK_` in `RULE_STATUS`) before `--fix-date`. Skipped: trades whose final status a SIC rule set, because it replaces any restriction status.
2. **Missed restriction** (`missed`): a restriction on the other ID (live or deleted) that
   - was active on the trade date: an `Active` status by the end of that day, not `Cleared`/`Inactive` before it;
   - the engine could not find: at processing time it had no `CID` / `SECURITY_ID` row equal to the IDs the engine searched by.
3. **Rule that would fire** (`would_fire_rules`, `first_would_fire_rule`): a client rule whose `LIST_NAME` matches the restriction's list and that would have changed the result:
   - an `IN` rule before the rule that fired (or no rule fired), or
   - a `NOT_IN` rule that fired only because the restriction was missed.

   Rules the employee was skipped for (`AUTH0_FALSE` in `RULE_STATUS`) don't count. Only the first such rule counts, as in the engine; its status is `proposed_status`.
4. **Result changes** (`affected`): skipped when that rule sets Pending Match and the trade was still Pending Match (no rule fired and the security was not exempt), because the status would be the same.
5. **Decision** (`reviewed`): `review_reason` lists what a person must check (see Review).
   - `remediable = true`: no `review_reason` and the status differs from `proposed_status`; `05` fixes it.
   - `remediable = false`, empty `review_reason`: the status is already correct.
   - `review_reason` set: a person decides.

## Review

Check every reason of the trade. Fix it only if every check says "fix".

| `review_reason` | Why | Check | Fix when |
|---|---|---|---|
| `employee_filter` | The rule counts the restriction only if a restriction field matches a value (`ATTRIBUTE_TYPE`, e.g. the employee's department). | Did the restriction's field match for this trade on `trade_date`? | Yes |
| `preclear_linked` | The trade is matched to an approved preclear (`preclear_id`) or is Matched. | Must the restriction apply despite the preclear? | Yes |
| `status_changed_by_user` | Someone changed the status after processing (`status_rows` > 1). | Was it changed without knowing about the restriction? | Yes |
| `pending_match_action` | The rule sets Pending Match, so preclear matching would decide. | Does an approved preclear match the trade? | No (yes: link the preclear in the app) |
| `not_in_rule` | An allow-list rule fired wrongly; the correct status comes from the next rules. | Which status do the next rules in `client_rules.json` give? | Always, with that status |
| `deleted_restriction` | Deleted restriction; no deletion date is stored. | Was it deleted after `trade_date`? (ask the client's compliance) | Yes |
| `processed_before_merge` | Processed before the ID change, so the engine probably searched by the restricted ID. | Did SMA already have the new ID at processing time? | Yes |

**To fix a reviewed trade:** in `out/missed_restriction/candidates.json` set `"remediable": true` (and `"proposed_status"` if you found another status), then run `05`. Don't rerun `04`: it overwrites the file.

## Known limits

- `04` uses today's rules; there is no history of rule versions.
- Deleted restrictions always go to review (no deletion date).

## Why `migdb` is read

A deleted restriction may still have been active on the trade date.
- Before AWS2609, a delete removed it from `disclosures` / `attribute_extra`; the only copy is in `migdb.deleted_*`.
- Since AWS2609, a delete copies it to `migdb` and sets `is_active = false`, so it is in both places; `01` marks it deleted once.
