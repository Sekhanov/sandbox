-- Client DB, read-only. Inputs: client_rules.json, restrictions.json, security_cid_changes.json, --fix-date. Output: candidates.json (for 05).
-- Trades processed before the fix that missed a restriction on the other CID of their security.
-- One row per affected trade; remediable = true means safe to fix with 05, otherwise review_reason says why not (README: Review).
-- Cost: one pass over the SECURITY_ID rows of bk_txn_extra (no index on the value); everything else is by index or small.
-- is_active IS NOT FALSE: the row is active (true or not set).
-- Result columns:
--   transaction_id, trade_date, security_name - the trade
--   security_id, security_cid, restricted_cid, merge_date - from 02
--   rule_status          - engine result text (RULE_STATUS)
--   processed_at         - when the engine wrote it
--   first_fired_rule_index - first rule that fired then (NULL: no rule fired)
--   disc_id, restriction_deleted, restriction_list_name - the missed restriction
--   would_fire_rule_index - first rule that would have changed the result
--   proposed_status      - status that rule sets (empty: NOT_IN rule)
--   attribute_filter     - the rule's ATTRIBUTE_TYPE: a restriction field must match a value (empty: no such condition)
--   current_status       - status now
--   status_rows          - number of STATUS rows (more than 1: changed after processing)
--   preclear_id          - linked preclear, if any
--   review_reason        - why 05 must not fix it now (empty: safe)
--   remediable           - true: 05 fixes it; false: see review_reason
WITH input AS ( -- inputs set by run.js
    SELECT current_setting('missed_restriction.client_rules')::jsonb         AS client_rules,
           current_setting('missed_restriction.restrictions')::jsonb         AS restrictions,
           current_setting('missed_restriction.security_cid_changes')::jsonb AS security_cid_changes,
           current_setting('missed_restriction.fix_date')::date              AS fix_date),
status_name AS ( -- client status names used below
    SELECT input.client_rules -> 'trade_status_config' ->> 'MATCH_STATUS'         AS matched,
           input.client_rules -> 'trade_status_config' ->> 'PENDING_MATCH_STATUS' AS pending_match,
           input.client_rules -> 'trade_status_config' ->> 'PRECLR_NOT_NEEDED'    AS preclear_not_needed
    FROM input),
cid_changes AS ( -- security_cid_changes.json
    SELECT cid_change.*
    FROM input, jsonb_to_recordset(input.security_cid_changes)
             AS cid_change(security_id text, restricted_cid text, security_cid text, merge_date date)),
client_rules AS ( -- client rules in engine order
    SELECT client_rule.n                                                                 AS rule_index,
           ARRAY(SELECT jsonb_array_elements_text(client_rule.rule -> 'LIST_NAME'))        AS list_patterns,
           input.client_rules -> 'trade_status_config' ->> (client_rule.rule -> 'ACTION' ->> 'IN') AS in_status,
           client_rule.rule -> 'ATTRIBUTE_TYPE'                                                    AS attribute_filter,
           input.client_rules -> 'trade_status_config' ->> (client_rule.rule -> 'ACTION' ->> 'NOT_IN') AS not_in_status
    FROM input, jsonb_array_elements(input.client_rules -> 'restriction_rules') WITH ORDINALITY client_rule(rule, n)),
trades AS ( -- trades of those securities that the engine checked for restrictions before the fix
    SELECT trade.transaction_id, trade.trade_date::date, trade.security_name,
           cid_changes.security_id, cid_changes.security_cid, cid_changes.restricted_cid, cid_changes.merge_date,
           rule_status_row.attribute_value AS rule_status,
           rule_status_row.modified_date AS processed_at, -- created_date is the trade date
           substring(rule_status_row.attribute_value FROM 'RESTRICTION_CHECK_(\d+): true')::int AS first_fired_rule_index -- number of the first rule that fired (NULL: no rule fired, substring found no match)
    FROM input, cid_changes
    JOIN bk_txn_extra security_id_row ON security_id_row.attribute_value = cid_changes.security_id AND security_id_row.is_active IS NOT FALSE
        AND security_id_row.extra_type_id IN (SELECT extra_type_id FROM bk_txn_extra_types WHERE attribute_type = 'SECURITY_ID')
    JOIN bk_txn_extra rule_status_row ON rule_status_row.transaction_id = security_id_row.transaction_id AND rule_status_row.is_active IS NOT FALSE
        AND rule_status_row.extra_type_id IN (SELECT extra_type_id FROM bk_txn_extra_types WHERE attribute_type = 'RULE_STATUS')
        AND rule_status_row.attribute_value LIKE '%RESTRICTION_CHECK_%'
    JOIN bk_txn trade ON trade.transaction_id = security_id_row.transaction_id
    WHERE rule_status_row.modified_date < input.fix_date
      AND NOT EXISTS ( -- a SIC rule set the status after the restriction check: its status wins, a missed restriction changes nothing
            SELECT 1
            FROM regexp_matches(rule_status_row.attribute_value, 'SIC_CHECK:(true|false)', 'g') WITH ORDINALITY sic_check(result, n) -- the n-th SIC_CHECK in RULE_STATUS ...
            JOIN jsonb_array_elements(input.client_rules -> 'sic_rules') WITH ORDINALITY sic_rule(rule, n) USING (n)                 -- ... is the result of the n-th SIC rule
            WHERE input.client_rules -> 'trade_status_config'
                      ->> (sic_rule.rule -> 'ACTION' ->> CASE sic_check.result[1] WHEN 'true' THEN 'IN' ELSE 'NOT_IN' END) IS NOT NULL)), -- its action for that result is a status (not false)
restriction_field AS ( -- one row per field (STATUS, CID, SECURITY_ID, list ID) of each restriction on a changed CID
               -- from live and deleted rows; inactive rows are kept, because the engine reads them too
    SELECT restr.disc_id,restr.cid,restr.restriction_deleted,
           field_type.attribute_type,attr.attribute_value,attr.created_date
    FROM input, jsonb_to_recordset(input.restrictions) AS restr(disc_id text, cid text, restriction_deleted boolean),
         (SELECT attribute_id, attribute_extra_type_id, attribute_value, created_date FROM attribute_extra
          UNION ALL
          SELECT attribute_id, attribute_extra_type_id, attribute_value, created_date FROM migdb.deleted_attribute_extra) attr
    JOIN attribute_extra_types field_type USING (attribute_extra_type_id)
    WHERE attr.attribute_id = restr.disc_id
      AND restr.cid IN (SELECT restricted_cid FROM cid_changes)),
trade_missed_restriction AS ( -- trades with a restriction the engine missed: it was active on the trade date, but stored on the other CID
            -- one row per Active status row, so a pair can repeat (re-activated, soft-deleted); first_would_fire_rule keeps one per trade
    SELECT trades.*, active_status.disc_id, active_status.restriction_deleted
    FROM trades
    JOIN restriction_field active_status ON active_status.cid = trades.restricted_cid
        AND active_status.attribute_type = 'STATUS' AND active_status.attribute_value = 'Active'
        AND active_status.created_date::date <= trades.trade_date -- Active on or before the trade date ...
    WHERE NOT EXISTS ( -- ... and not ended before the trade date
            SELECT 1 FROM restriction_field end_status
            WHERE end_status.disc_id = active_status.disc_id AND end_status.attribute_type = 'STATUS'
              AND end_status.attribute_value IN ('Cleared', 'Inactive')
              AND end_status.created_date >= active_status.created_date AND end_status.created_date < trades.trade_date)
      AND NOT EXISTS ( -- not found by the engine: at processing time no CID / SECURITY_ID row matched what it searched by
            SELECT 1 FROM restriction_field found_by_engine
            WHERE found_by_engine.disc_id = active_status.disc_id AND found_by_engine.created_date <= trades.processed_at
              AND ((found_by_engine.attribute_type = 'CID' AND found_by_engine.attribute_value = trades.security_cid)
                OR (found_by_engine.attribute_type = 'SECURITY_ID' AND found_by_engine.attribute_value = trades.security_id)))),
would_fire_rules AS ( -- rules whose list has the missed restriction and that would have changed the result
    SELECT trade_missed_restriction.*,list.restriction_list_name, client_rules.rule_index AS would_fire_rule_index, client_rules.in_status AS proposed_status, client_rules.attribute_filter
    FROM trade_missed_restriction
    JOIN restriction_field list_id ON list_id.disc_id = trade_missed_restriction.disc_id AND list_id.attribute_type = 'RESTRICTION_LIST_ID'
    JOIN restriction_lists list ON list.restriction_list_id::text = list_id.attribute_value
    JOIN client_rules ON list.restriction_list_name LIKE ANY (client_rules.list_patterns) -- the list name matches one of the rule's LIST_NAME patterns
    WHERE trade_missed_restriction.rule_status NOT LIKE '%RESTRICTION_CHECK_' || client_rules.rule_index || ': false (AUTH0_FALSE)%' -- the rule does not apply to this employee (AUTH0_CHECK_RULE failed), so it could not fire
      AND ((client_rules.in_status IS NOT NULL AND (trade_missed_restriction.first_fired_rule_index IS NULL OR trade_missed_restriction.first_fired_rule_index > client_rules.rule_index)) -- IN rule: no rule fired, or it comes before the rule that fired
        OR trade_missed_restriction.rule_status LIKE '%RESTRICTION_CHECK_' || client_rules.rule_index || ': true (Not on%')), -- NOT_IN rule fired wrongly
first_would_fire_rules AS ( -- the engine stops at the first rule with an action
    SELECT DISTINCT ON (transaction_id) * FROM would_fire_rules ORDER BY transaction_id, would_fire_rule_index, disc_id),
affected AS ( -- only trades whose status would change: drops trades where the rule that would fire gives the same status the trade got
    SELECT first_would_fire_rules.*
    FROM status_name, first_would_fire_rules
    LEFT JOIN client_rules fired_rule ON fired_rule.rule_index = first_would_fire_rules.first_fired_rule_index
    WHERE first_would_fire_rules.proposed_status IS DISTINCT FROM CASE -- like <>, but an empty proposed_status (NOT_IN rule) counts as different; status after the restriction check:
            WHEN first_would_fire_rules.rule_status LIKE '%RESTRICTION_CHECK_' || fired_rule.rule_index || ': true (Not on%' THEN fired_rule.not_in_status -- NOT_IN rule fired
            WHEN fired_rule.rule_index IS NOT NULL THEN fired_rule.in_status -- IN rule fired
            WHEN first_would_fire_rules.rule_status ~ '(PRECLR_NOTNEEDED|PRECLEAR_NOT_NEEDED)_[A-Z_]+:true' THEN status_name.preclear_not_needed -- exempt security
            ELSE status_name.pending_match END), -- no rule fired: the start status
state AS ( -- trade state now
    SELECT affected.*, trade_now.*
    FROM affected,
         LATERAL (
             SELECT string_agg(trade_field.attribute_value, ';') FILTER (WHERE field_type.attribute_type = 'STATUS' AND trade_field.is_active IS NOT FALSE)                AS current_status,
                    count(*) FILTER (WHERE field_type.attribute_type = 'STATUS')                                                                                           AS status_rows,
                    string_agg(trade_field.attribute_value, ';') FILTER (WHERE field_type.attribute_type = 'MATCHING_PRE_CLEAR_ID' AND trade_field.is_active IS NOT FALSE) AS preclear_id
             FROM bk_txn_extra trade_field
             JOIN bk_txn_extra_types field_type USING (extra_type_id)
             WHERE trade_field.transaction_id = affected.transaction_id) trade_now),
reviewed AS (
    SELECT state.*,
           NULLIF(concat_ws(',', -- the reasons that apply, comma-separated; none: empty (NULL)
               CASE WHEN state.attribute_filter IS NOT NULL THEN 'attribute_filter' END,
               CASE WHEN state.preclear_id IS NOT NULL OR state.current_status = status_name.matched THEN 'preclear_linked' END,
               CASE WHEN state.status_rows > 1 THEN 'status_changed_by_user' END,
               CASE WHEN state.proposed_status = status_name.pending_match THEN 'pending_match_action' END,
               CASE WHEN state.proposed_status IS NULL THEN 'not_in_rule' END,
               CASE WHEN state.restriction_deleted THEN 'deleted_restriction' END,
               CASE WHEN state.processed_at < state.merge_date THEN 'processed_before_merge' END), '') AS review_reason
    FROM state, status_name)
SELECT reviewed.*,
       reviewed.review_reason IS NULL AS remediable
FROM reviewed
ORDER BY reviewed.transaction_id;
