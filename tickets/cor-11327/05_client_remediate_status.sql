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

WITH remediable_trades AS (
    SELECT *
    FROM jsonb_to_recordset(current_setting('missed_restriction.candidates')::jsonb)
             AS candidate(transaction_id text, current_status text, proposed_status text, remediable boolean)
    WHERE candidate.remediable),
support AS (SELECT user_key FROM userdb.users WHERE email_address = 'support@paragondatalabs.com'),
old_rows AS ( -- active STATUS and COMMENT rows of the trades to fix, locked until the end
    SELECT old_row.transaction_id, old_row.extra_id, old_row_type.attribute_type, old_row.attribute_value
    FROM remediable_trades
    JOIN bk_txn_extra old_row ON old_row.transaction_id = remediable_trades.transaction_id AND old_row.is_active IS NOT FALSE
    JOIN bk_txn_extra_types old_row_type ON old_row_type.extra_type_id = old_row.extra_type_id
        AND old_row_type.attribute_type IN ('STATUS', 'COMMENT')
    FOR UPDATE OF old_row),
trades_to_change AS ( -- remediable trades whose active status is still the one 04 found (any change since, including this fix, adds a new status row)
    SELECT remediable_trades.transaction_id, remediable_trades.proposed_status AS new_status, support.user_key,
           old_status.extra_id AS old_extra_id,
           ARRAY(SELECT old_comment.extra_id FROM old_rows old_comment
                 WHERE old_comment.transaction_id = remediable_trades.transaction_id AND old_comment.attribute_type = 'COMMENT') AS old_comment_extra_ids
    FROM remediable_trades
    JOIN old_rows old_status ON old_status.transaction_id = remediable_trades.transaction_id
        AND old_status.attribute_type = 'STATUS' AND old_status.attribute_value = remediable_trades.current_status
    CROSS JOIN support), -- no support user: nothing is changed
deactivated AS (
    UPDATE bk_txn_extra old_row SET is_active = false
    FROM trades_to_change
    WHERE old_row.extra_id = trades_to_change.old_extra_id OR old_row.extra_id = ANY (trades_to_change.old_comment_extra_ids)),
new_status AS (
    INSERT INTO bk_txn_extra (transaction_id, extra_type_id, attribute_value, created_by, modified_by, is_active)
    SELECT trades_to_change.transaction_id, (SELECT extra_type_id FROM bk_txn_extra_types WHERE attribute_type = 'STATUS'), trades_to_change.new_status,
           trades_to_change.user_key, trades_to_change.user_key, true
    FROM trades_to_change
    RETURNING extra_id, transaction_id),
new_comment AS (
    INSERT INTO bk_txn_extra (transaction_id, extra_type_id, attribute_value, created_by, modified_by, is_active)
    SELECT trades_to_change.transaction_id, (SELECT extra_type_id FROM bk_txn_extra_types WHERE attribute_type = 'COMMENT'),
           'Status re-evaluated: restriction on a merged FactSet entity ID was not applied at processing time',
           trades_to_change.user_key, trades_to_change.user_key, true
    FROM trades_to_change
    RETURNING extra_id, transaction_id)
-- Result: every remediable trade, whether it changed now, its status now, and the ids 06 needs to undo the change.
SELECT remediable_trades.transaction_id, remediable_trades.current_status, remediable_trades.proposed_status,
       new_status.extra_id IS NOT NULL AS applied,
       CASE WHEN new_status.extra_id IS NOT NULL THEN remediable_trades.proposed_status
            ELSE (SELECT string_agg(status.attribute_value, ';') -- unchanged trade: this statement still sees its rows as they were
                  FROM bk_txn_extra status JOIN bk_txn_extra_types status_type USING (extra_type_id)
                  WHERE status.transaction_id = remediable_trades.transaction_id AND status.is_active IS NOT FALSE
                    AND status_type.attribute_type = 'STATUS') END AS status_now,
       trades_to_change.old_extra_id, trades_to_change.old_comment_extra_ids,
       new_status.extra_id AS new_status_extra_id, new_comment.extra_id AS new_comment_extra_id
FROM remediable_trades
LEFT JOIN trades_to_change ON trades_to_change.transaction_id = remediable_trades.transaction_id
LEFT JOIN new_status ON new_status.transaction_id = remediable_trades.transaction_id
LEFT JOIN new_comment ON new_comment.transaction_id = remediable_trades.transaction_id;

-- Dry run. Under the CNG use COMMIT (app: --commit), then ask for the PERSONAL_TRADE cache refresh.
ROLLBACK;
