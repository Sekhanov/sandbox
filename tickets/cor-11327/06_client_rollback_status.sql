-- Client DB. Input: remediation.json (05 --commit). Undoes 05: old STATUS and COMMENT rows active again, rows added by 05 deleted.
-- Skips trades whose status or comment changed after 05. Dry run unless --commit.
-- Result columns:
--   transaction_id  - the trade
--   current_status  - status before 05
--   proposed_status - status set by 05
--   rolled_back     - true: undone now; false: skipped (status or comment changed after 05, or already undone)
--   status_now      - status after this run
BEGIN;

WITH changes AS ( -- trades 05 changed
    SELECT change.*
    FROM jsonb_to_recordset(current_setting('missed_restriction.remediation')::jsonb)
             AS change(transaction_id text, current_status text, proposed_status text, old_extra_id int, old_comment_extra_ids int[],
                       new_status_extra_id int, new_comment_extra_id int)
    WHERE change.new_status_extra_id IS NOT NULL),
target AS ( -- rows added by 05 still active (a later change makes them inactive)
    SELECT changes.*
    FROM changes
    JOIN bk_txn_extra new_status ON new_status.extra_id = changes.new_status_extra_id
        AND new_status.transaction_id = changes.transaction_id AND new_status.is_active
    JOIN bk_txn_extra new_comment ON new_comment.extra_id = changes.new_comment_extra_id
        AND new_comment.transaction_id = changes.transaction_id AND new_comment.is_active
    FOR UPDATE OF new_status),
reactivated AS ( -- old status and comments back
    UPDATE bk_txn_extra old_row SET is_active = true
    FROM target
    WHERE old_row.extra_id = target.old_extra_id OR old_row.extra_id = ANY (target.old_comment_extra_ids)),
removed AS ( -- rows added by 05
    DELETE FROM bk_txn_extra added_row USING target
    WHERE added_row.extra_id IN (target.new_status_extra_id, target.new_comment_extra_id))
-- Result: every trade 05 changed, whether it was rolled back now, and its status now.
SELECT changes.transaction_id, changes.current_status, changes.proposed_status,
       target.transaction_id IS NOT NULL AS rolled_back,
       CASE WHEN target.transaction_id IS NOT NULL THEN changes.current_status
            ELSE (SELECT string_agg(status.attribute_value, ';') -- skipped trade: this statement still sees its rows as they were
                  FROM bk_txn_extra status JOIN bk_txn_extra_types status_type USING (extra_type_id)
                  WHERE status.transaction_id = changes.transaction_id AND status.is_active IS NOT FALSE
                    AND status_type.attribute_type = 'STATUS') END AS status_now
FROM changes
LEFT JOIN target ON target.transaction_id = changes.transaction_id;

-- Dry run. Under the CNG use COMMIT (app: --commit), then ask for the PERSONAL_TRADE cache refresh.
ROLLBACK;
