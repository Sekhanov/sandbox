# COR-11327: trades processed without a restriction on a merged CID

**Terms.**
- **CID**: FactSet entity ID of a company (e.g. `0HTL3M-E`). A restriction stores it in its `CID` field.
- **Security ID**: FactSet security ID (`fsym_id`, e.g. `JL6P5B-L`). Trades and restrictions store it in their `SECURITY_ID` field.
- **CID change**: FactSet merges an old CID into a new CID (SMA `sym_merged_entity_id`). The company's securities then have the new CID.

**Problem.** A client restricts ACME under CID `A1`. FactSet then merges `A1` into CID `B2`, so ACME's securities now have CID `B2`. Before the fix (COR-11307, Prod 2610, 2026-10-14) the engine searched restrictions only by the security's current CID `B2` and its security ID, missed the restriction on `A1` and gave the trade a wrong status. These scripts find such trades and correct their status.

Status: draft, not run on production yet.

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

## Run

```zsh
cd app && npm ci && cp .env.example .env   # fill in RDS_* (SMA), DB_* (central), CLIENT_DB_* (client)
umask 077                                   # output holds employee trade data

npm run 00
npm run 01
npm run 02
npm run 03 -- --client ACME                 # client id (clients_v2.id), not the DB name
npm run 04 -- --fix-date 2026-10-14         # fix deploy date in the region
npm run 05 -- --commit                      # without --commit: dry run; commit under the CNG, then ask for the PERSONAL_TRADE cache refresh
npm run 06 -- --commit                      # only to undo 05
```

Output: JSON in `out/missed_restriction/`, CSV of every step in `out/steps/` (`--dir` changes `out`).

## How `04` decides

### How the engine applies restriction rules

- A rule has a condition and a status:
  - `IN` rule: the security **is** on the list → status (e.g. on Allow List → Preclear Not Needed);
  - `NOT_IN` rule: the security is **not** on the list → status (e.g. not on Restriction List → Preclear Not Needed).
- A rule **fires** when its condition is true: the engine sets its status and stops. Later rules are not checked.
- The engine checks the rules in order and writes each result in `RULE_STATUS`:
  - `RESTRICTION_CHECK_1: true (On Allow List)`: rule 1 fired;
  - `RESTRICTION_CHECK_1: false (Not on Allow List)`: did not fire, the engine went on to rule 2;
  - `RESTRICTION_CHECK_2: false (AUTH0_FALSE)`: skipped; the rule is not for this employee (e.g. needs a role they don't have), so the list was not checked.

Steps in script order (CTE names in brackets):

1. **Trades** (`trades`): trades of the securities from `02` that the engine checked for restrictions (`RESTRICTION_CHECK_` in `RULE_STATUS`) before `--fix-date`. Skipped: trades whose final status a SIC rule set, because it replaces any restriction status.
2. **Missed restriction** (`trade_missed_restriction`): a restriction (live or deleted) on `restricted_cid`, the CID from `02` that is not the security's current CID, that
   - was active on the trade date: an `Active` status by the end of that day, not `Cleared`/`Inactive` before it;
   - the engine could not find: at processing time it had no `CID` row equal to `security_cid` and no `SECURITY_ID` row equal to the trade's security ID.
3. **Rule that would fire** (`would_fire_rules`, `first_would_fire_rule`): a client rule whose `LIST_NAME` matches the restriction's list and that would have changed the result:
   - an `IN` rule before the rule that fired (or no rule fired), or
   - a `NOT_IN` rule that fired only because the restriction was missed.

   Rules the employee was skipped for (`AUTH0_FALSE` in `RULE_STATUS`) don't count. Only the first such rule counts, as in the engine; its status is `proposed_status`.

   Examples (seed trades, see `LOCAL_TEST.md`):
   - The engine stopped at rule 5; the missed restriction is for rule 4. Rule 4 comes first, so it would have fired: counts.
   - The engine stopped at rule 1; the missed restriction is for rule 4. The engine stops at rule 1 anyway: doesn't count.
   - No rule fired; the missed restriction is for rule 1. Rule 1 would have fired: counts.
   - The missed restriction is for rule 2, but `RULE_STATUS` has `RESTRICTION_CHECK_2: false (AUTH0_FALSE)`. Rule 2 is not for this employee, so it would not fire even with the restriction: doesn't count.
   - Rule 5 (`NOT_IN` Restriction List) fired: `RESTRICTION_CHECK_5: true (Not on Restriction List)`. The missed restriction is on the Restriction List, so rule 5 would not have fired: counts (`not_in_rule`).
4. **Result changes** (`affected`): skipped when that rule gives the status the restriction check already gave, because the result is the same. That status is the one of the rule that fired, Preclear Not Needed for an exempt security, or else Pending Match.
5. **Decision** (`reviewed`): `review_reason` lists why `05` must not fix the trade now (see Review).
   - `remediable = true`: no `review_reason`; `05` fixes it.
   - `remediable = false`: see `review_reason`.

## Review

Every trade with `remediable = false` has a `review_reason`. A person checks each reason of the trade and fixes the trade only if every reason says **Fix**.

**To fix:** in `out/missed_restriction/candidates.json` set `"remediable": true` (and `"proposed_status"` if it changed), then run `05`. Don't rerun `04`: it overwrites the file.

**`attribute_filter`**: the rule uses the restriction only if a restriction field matches a value (`ATTRIBUTE_TYPE` in `client_rules.json`, e.g. the employee's department). `04` does not check this.
- Why not `04`: the value can come from the employee's data at processing time (e.g. department), which the DB does not keep.
- Fix: the field matched for this trade.
- Leave: it did not match, so the rule would not fire.

**`preclear_linked`**: the trade has a linked preclear (`MATCHING_PRE_CLEAR_ID`), or its status is Matched.
- Why not `04`: overriding an approved preclear is a compliance decision, not data.
- Fix: compliance says the restriction overrides the preclear.
- Leave: the preclear stands.

**`status_changed_by_user`**: someone changed the status by hand after processing.
- Why not `04`: the reason for the change is known only to the person (maybe in the comment).
- Fix: the change had another reason; the person did not know about the restriction.
- Leave: it was a compliance decision.

**`pending_match_action`**: the rule sets Pending Match. The engine would then try to match a preclear; `04` does not.
- Why not `04`: matching depends on the preclears, their approval window and owner; `04` does not repeat this engine step.
- Fix (Pending Match): the employee has no approved preclear for this security on `trade_date`.
- Leave: a preclear exists. Link it in the app instead (the trade becomes Matched).

**`not_in_rule`**: an allow-list rule fired only because the restriction was missed. The status comes from the next rules, so `proposed_status` is empty.
- Why not `04`: the status depends on every later rule and on preclear matching; `04` checks only the rules with the missed restriction.
- Fix: go through the next rules in `client_rules.json` and set `proposed_status` to their result.
- Leave: that result is the current status.

**`deleted_restriction`**: the restriction was deleted, and the deletion date is not stored.
- Why not `04`: the DB does not store when it was deleted.
- Fix: the client's compliance says it was deleted after `trade_date`.
- Leave: it was deleted before.

**`processed_before_merge`**: the trade was processed before the CID change (`merge_date`), so the security probably still had `restricted_cid` and the engine found the restriction.
- Why not `04`: SMA keeps only the security's current CID, not the date it got that CID, so `04` cannot tell which CID the engine searched by.
- Fix: the restriction rule did not fire (see `rule_status`).
- Leave: it fired; the status is correct.

## Known limits

- `04` uses today's rules; there is no history of rule versions.
- Deleted restrictions always go to review (no deletion date).

## Why `migdb` is read

A deleted restriction may still have been active on the trade date.
- Before AWS2609, a delete removed it from `disclosures` / `attribute_extra`; the only copy is in `migdb.deleted_*`.
- Since AWS2609, a delete copies it to `migdb` and sets `is_active = false`, so it is in both places; `01` marks it deleted once.
