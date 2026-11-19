-- Client DB. Input: remediation.json (05 --commit). Output: rollback.json (dry run: rollback.dry-run.json). Undoes 05.
-- Reverses the two steps of 05: the STATUS and COMMENT rows it made inactive become active again,
-- the STATUS and COMMENT rows it added are deleted.
-- Skips a trade whose status or comment changed after 05. Dry run unless --commit.
-- Result columns:
--   transaction_id  - the trade
--   current_status  - status before 05
--   proposed_status - status set by 05
--   rolled_back     - true: undone now; false: skipped (status or comment changed after 05, or already undone)
--   status_now      - status after this run
BEGIN;

WITH changed_trades AS ( -- trades 05 changed
    SELECT *
    FROM jsonb_to_recordset(current_setting('missed_restriction.remediation')::jsonb)
             AS changed_trade(transaction_id text, current_status text, proposed_status text, old_extra_id int, old_comment_extra_ids int[],
                              new_status_extra_id int, new_comment_extra_id int)
    WHERE changed_trade.new_status_extra_id IS NOT NULL),
trades_to_roll_back AS ( -- changed trades whose rows added by 05 are still active (any change since makes them inactive), locked until the end
    SELECT changed_trades.*
    FROM changed_trades
    JOIN bk_txn_extra new_status ON new_status.extra_id = changed_trades.new_status_extra_id
        AND new_status.transaction_id = changed_trades.transaction_id AND new_status.is_active
    JOIN bk_txn_extra new_comment ON new_comment.extra_id = changed_trades.new_comment_extra_id
        AND new_comment.transaction_id = changed_trades.transaction_id AND new_comment.is_active
    FOR UPDATE OF new_status, new_comment),
reactivated AS ( -- undoes step 1 of 05
    UPDATE bk_txn_extra old_row SET is_active = true
    FROM trades_to_roll_back
    WHERE old_row.extra_id = trades_to_roll_back.old_extra_id OR old_row.extra_id = ANY (trades_to_roll_back.old_comment_extra_ids)),
deleted AS ( -- undoes step 2 of 05
    DELETE FROM bk_txn_extra added_row
    USING trades_to_roll_back
    WHERE added_row.extra_id IN (trades_to_roll_back.new_status_extra_id, trades_to_roll_back.new_comment_extra_id))
-- Result: every trade 05 changed, whether it was rolled back now, and its status now.
SELECT changed_trades.transaction_id, changed_trades.current_status, changed_trades.proposed_status,
       trades_to_roll_back.transaction_id IS NOT NULL AS rolled_back,
       CASE WHEN trades_to_roll_back.transaction_id IS NOT NULL THEN changed_trades.current_status
            ELSE (SELECT string_agg(status.attribute_value, ';') -- skipped trade: this statement still sees its rows as they were
                  FROM bk_txn_extra status JOIN bk_txn_extra_types status_type USING (extra_type_id)
                  WHERE status.transaction_id = changed_trades.transaction_id AND status.is_active IS NOT FALSE
                    AND status_type.attribute_type = 'STATUS') END AS status_now
FROM changed_trades
LEFT JOIN trades_to_roll_back ON trades_to_roll_back.transaction_id = changed_trades.transaction_id;

-- Dry run. Under the CNG use COMMIT (app: --commit), then ask for the PERSONAL_TRADE cache refresh.
ROLLBACK;
