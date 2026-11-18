-- Client DB. Input: candidates.json (04). Output: remediation.json (for 06; dry run: remediation.dry-run.json). Fixes the rows with remediable = true.
-- Changes the status the same way the app does (ExceptionsRepository.bulkUpdateExceptionStatus):
-- the old STATUS and COMMENT rows become inactive (kept as history), a new STATUS row and a new COMMENT row are added.
-- Skips a trade whose status is no longer current_status from 04. Dry run unless --commit.
-- Result columns:
--   transaction_id  - the trade
--   current_status  - status found by 04
--   proposed_status - status to set
--   applied         - true: changed now; false: skipped (status is no longer the one 04 found, e.g. already fixed)
--   status_now      - status after this run
--   old_extra_id, old_comment_extra_ids            - rows set inactive (06 makes them active again)
--   new_status_extra_id, new_comment_extra_id      - rows added (06 deletes them)
BEGIN;

WITH fixes AS (
    SELECT *
    FROM jsonb_to_recordset(current_setting('missed_restriction.candidates')::jsonb)
             AS candidate(transaction_id text, current_status text, proposed_status text, remediable boolean)
    WHERE candidate.remediable),
support AS (SELECT user_key FROM userdb.users WHERE email_address = 'support@paragondatalabs.com'),
target AS ( -- active status still the one 04 found (any change since, incl. this fix, adds a new status row)
    SELECT fixes.transaction_id, fixes.proposed_status AS new_status, support.user_key,
           old_status.extra_id AS old_extra_id,
           ARRAY(SELECT old_comment.extra_id FROM bk_txn_extra old_comment
                 WHERE old_comment.transaction_id = fixes.transaction_id AND old_comment.is_active IS NOT FALSE
                   AND old_comment.extra_type_id IN (SELECT extra_type_id FROM bk_txn_extra_types WHERE attribute_type = 'COMMENT')) AS old_comment_extra_ids
    FROM fixes
    JOIN bk_txn_extra old_status ON old_status.transaction_id = fixes.transaction_id AND old_status.is_active IS NOT FALSE
        AND old_status.extra_type_id IN (SELECT extra_type_id FROM bk_txn_extra_types WHERE attribute_type = 'STATUS')
        AND old_status.attribute_value = fixes.current_status
    CROSS JOIN support -- no support user: nothing is changed
    FOR UPDATE OF old_status),
deactivated AS (
    UPDATE bk_txn_extra old_row SET is_active = false
    FROM target
    WHERE old_row.extra_id = target.old_extra_id OR old_row.extra_id = ANY (target.old_comment_extra_ids)),
new_status AS (
    INSERT INTO bk_txn_extra (transaction_id, extra_type_id, attribute_value, created_by, modified_by, is_active)
    SELECT target.transaction_id, (SELECT extra_type_id FROM bk_txn_extra_types WHERE attribute_type = 'STATUS'), target.new_status,
           target.user_key, target.user_key, true
    FROM target
    RETURNING extra_id, transaction_id),
new_comment AS (
    INSERT INTO bk_txn_extra (transaction_id, extra_type_id, attribute_value, created_by, modified_by, is_active)
    SELECT target.transaction_id, (SELECT extra_type_id FROM bk_txn_extra_types WHERE attribute_type = 'COMMENT'),
           'Status re-evaluated: restriction on a merged FactSet entity ID was not applied at processing time',
           target.user_key, target.user_key, true
    FROM target
    RETURNING extra_id, transaction_id)
-- Result: every remediable trade, whether it changed now, its status now, and the ids 06 needs to undo the change.
SELECT fixes.transaction_id, fixes.current_status, fixes.proposed_status,
       new_status.extra_id IS NOT NULL AS applied,
       CASE WHEN new_status.extra_id IS NOT NULL THEN fixes.proposed_status
            ELSE (SELECT string_agg(status.attribute_value, ';') -- unchanged trade: this statement still sees its rows as they were
                  FROM bk_txn_extra status JOIN bk_txn_extra_types status_type USING (extra_type_id)
                  WHERE status.transaction_id = fixes.transaction_id AND status.is_active IS NOT FALSE
                    AND status_type.attribute_type = 'STATUS') END AS status_now,
       target.old_extra_id, target.old_comment_extra_ids,
       new_status.extra_id AS new_status_extra_id, new_comment.extra_id AS new_comment_extra_id
FROM fixes
LEFT JOIN target ON target.transaction_id = fixes.transaction_id
LEFT JOIN new_status ON new_status.transaction_id = fixes.transaction_id
LEFT JOIN new_comment ON new_comment.transaction_id = fixes.transaction_id;

-- Dry run. Under the CNG use COMMIT (app: --commit), then ask for the PERSONAL_TRADE cache refresh.
ROLLBACK;
