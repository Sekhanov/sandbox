-- Client DB, read-only. Inputs: client_rules.json, restrictions.json, security_cid_changes.json, --fix-date. Output: candidates.json (for 05).
-- Trades processed before the fix that missed a restriction on the other entity ID of their security.
-- One row per affected trade; remediable = true means safe to fix with 05, otherwise review_reason says why not (README: Review).
-- Cost: one pass over the SECURITY_ID rows of bk_txn_extra (no index on the value); everything else is by index or small.
-- Result columns:
--   transaction_id, trade_date, security_name - the trade
--   security_id, security_cid, restricted_cid, merge_date - from 02
--   rule_status          - engine result text (RULE_STATUS)
--   processed_at         - when the engine wrote it
--   first_fired_rule     - first rule that fired then (empty: none)
--   disc_id, restriction_deleted, restriction_list_name - the missed restriction
--   rule_index           - first rule that would have changed the result
--   proposed_status      - status that rule sets (empty: NOT_IN rule)
--   employee_filter      - the rule's ATTRIBUTE_TYPE (empty: the rule applies to every employee)
--   current_status       - status now
--   status_rows          - number of STATUS rows (more than 1: changed after processing)
--   preclear_id          - linked preclear, if any
--   review_reason        - why a person must decide (empty: safe)
--   remediable           - true: 05 fixes it; false: a person decides (review_reason), or empty review_reason: status already correct
WITH input AS ( -- inputs set by run.js
    SELECT current_setting('missed_restriction.client_rules')::jsonb         AS client_rules,
           current_setting('missed_restriction.restrictions')::jsonb         AS restrictions,
           current_setting('missed_restriction.security_cid_changes')::jsonb AS security_cid_changes,
           current_setting('missed_restriction.fix_date')::date              AS fix_date),
status_name AS ( -- client status names used below
    SELECT input.client_rules -> 'trade_status_config' ->> 'MATCH_STATUS'         AS matched,
           input.client_rules -> 'trade_status_config' ->> 'PENDING_MATCH_STATUS' AS pending_match
    FROM input),
cid_changes AS ( -- security_cid_changes.json
    SELECT cid_change.*
    FROM input, jsonb_to_recordset(input.security_cid_changes)
             AS cid_change(security_id text, restricted_cid text, security_cid text, merge_date date)),
rules AS ( -- client rules in engine order
    SELECT client_rule.ord                                                                 AS rule_index,
           ARRAY(SELECT jsonb_array_elements_text(client_rule.rule -> 'LIST_NAME'))        AS list_patterns,
           input.client_rules -> 'trade_status_config' ->> (client_rule.rule -> 'ACTION' ->> 'IN') AS proposed_status,
           client_rule.rule -> 'ATTRIBUTE_TYPE'                                                    AS employee_filter
    FROM input, jsonb_array_elements(input.client_rules -> 'restriction_rules') WITH ORDINALITY client_rule(rule, ord)),
trades AS ( -- trades of those securities that the engine checked for restrictions before the fix
    SELECT trade.transaction_id, trade.trade_date::date, trade.security_name,
           cid_changes.security_id, cid_changes.security_cid, cid_changes.restricted_cid, cid_changes.merge_date,
           rule_status.attribute_value AS rule_status,
           rule_status.modified_date AS processed_at, -- created_date is the trade date
           substring(rule_status.attribute_value FROM 'RESTRICTION_CHECK_(\d+): true')::int AS first_fired_rule
    FROM cid_changes
    JOIN bk_txn_extra security_id ON security_id.attribute_value = cid_changes.security_id AND security_id.is_active IS NOT FALSE
        AND security_id.extra_type_id IN (SELECT extra_type_id FROM bk_txn_extra_types WHERE attribute_type = 'SECURITY_ID')
    JOIN bk_txn_extra rule_status ON rule_status.transaction_id = security_id.transaction_id AND rule_status.is_active IS NOT FALSE
        AND rule_status.extra_type_id IN (SELECT extra_type_id FROM bk_txn_extra_types WHERE attribute_type = 'RULE_STATUS')
        AND rule_status.attribute_value LIKE '%RESTRICTION_CHECK_%'
        AND rule_status.modified_date < (SELECT fix_date FROM input)
    JOIN bk_txn trade ON trade.transaction_id = security_id.transaction_id),
changed_cid_restrictions AS ( -- restrictions.json, only those stored on a changed CID
    SELECT restriction.*
    FROM input, jsonb_to_recordset(input.restrictions)
             AS restriction(disc_id text, cid text, restriction_deleted boolean)
    WHERE restriction.cid IN (SELECT restricted_cid FROM cid_changes)),
restriction_attributes AS ( -- all fields of those restrictions, live and deleted (the engine ignores is_active)
    SELECT field.attribute_id, field_type.attribute_type, field.attribute_value, field.created_date
    FROM (SELECT attribute_id, attribute_extra_type_id, attribute_value, created_date FROM attribute_extra
          UNION ALL
          SELECT attribute_id, attribute_extra_type_id, attribute_value, created_date FROM migdb.deleted_attribute_extra) field
    JOIN attribute_extra_types field_type USING (attribute_extra_type_id)
    WHERE field.attribute_id IN (SELECT disc_id FROM changed_cid_restrictions)),
missed AS ( -- restriction the engine did not find, active on the trade date
    SELECT trades.*, restriction.disc_id, restriction.restriction_deleted
    FROM trades
    JOIN changed_cid_restrictions restriction ON restriction.cid = trades.restricted_cid
    WHERE NOT EXISTS ( -- the engine found it: a CID or SECURITY_ID row it searched by existed at processing time
            SELECT 1 FROM restriction_attributes found
            WHERE found.attribute_id = restriction.disc_id AND found.created_date <= trades.processed_at
              AND ((found.attribute_type = 'CID' AND found.attribute_value = trades.security_cid)
                OR (found.attribute_type = 'SECURITY_ID' AND found.attribute_value = trades.security_id)))
      AND EXISTS ( -- Active by the end of the trade date ...
            SELECT 1 FROM restriction_attributes active_status
            WHERE active_status.attribute_id = restriction.disc_id AND active_status.attribute_type = 'STATUS' AND active_status.attribute_value = 'Active'
              AND active_status.created_date < trades.trade_date + 1
              AND NOT EXISTS ( -- ... and not ended before the trade date
                    SELECT 1 FROM restriction_attributes end_status
                    WHERE end_status.attribute_id = restriction.disc_id AND end_status.attribute_type = 'STATUS'
                      AND end_status.attribute_value IN ('Cleared', 'Inactive')
                      AND end_status.created_date >= active_status.created_date AND end_status.created_date < trades.trade_date))),
hits AS ( -- rules whose list has the missed restriction and that would have changed the result
    SELECT missed.*, list.restriction_list_name, rules.rule_index, rules.proposed_status, rules.employee_filter
    FROM missed
    JOIN restriction_attributes list_id ON list_id.attribute_id = missed.disc_id AND list_id.attribute_type = 'RESTRICTION_LIST_ID'
    JOIN restriction_lists list ON list.restriction_list_id::text = list_id.attribute_value
    JOIN rules ON list.restriction_list_name LIKE ANY (rules.list_patterns)
    WHERE missed.rule_status NOT LIKE '%RESTRICTION_CHECK_' || rules.rule_index || ': false (AUTH0_FALSE)%' -- rule skipped for this employee
      AND ((rules.proposed_status IS NOT NULL AND coalesce(missed.first_fired_rule > rules.rule_index, true)) -- IN rule would have fired first
        OR missed.rule_status LIKE '%RESTRICTION_CHECK_' || rules.rule_index || ': true (Not on%')), -- NOT_IN rule fired wrongly
first_hit AS ( -- the engine stops at the first rule with an action
    SELECT DISTINCT ON (transaction_id) * FROM hits ORDER BY transaction_id, rule_index, disc_id),
affected AS ( -- without trades whose result the missed restriction could not change
    SELECT first_hit.*
    FROM first_hit, input, status_name
    WHERE (first_hit.first_fired_rule IS NOT NULL OR first_hit.proposed_status IS DISTINCT FROM status_name.pending_match
           OR first_hit.rule_status ~ '(PRECLR_NOTNEEDED|PRECLEAR_NOT_NEEDED)_[A-Z_]+:true') -- else: the status was still the start status Pending Match, same result
      AND NOT EXISTS ( -- a SIC rule set the status after the restriction check: its status wins
            SELECT 1
            FROM regexp_matches(first_hit.rule_status, 'SIC_CHECK:(true|false)', 'g') WITH ORDINALITY sic_check(result, n)
            JOIN jsonb_array_elements(input.client_rules -> 'sic_rules') WITH ORDINALITY sic_rule(rule, n) USING (n)
            WHERE input.client_rules -> 'trade_status_config' ? (sic_rule.rule -> 'ACTION' ->> CASE sic_check.result[1] WHEN 'true' THEN 'IN' ELSE 'NOT_IN' END))),
state AS ( -- trade state now
    SELECT affected.*, trade_now.*
    FROM affected,
         LATERAL (
             SELECT string_agg(trade_field.attribute_value, ';') FILTER (WHERE field_type.attribute_type = 'STATUS' AND trade_field.is_active IS NOT FALSE)                AS current_status,
                    count(*) FILTER (WHERE field_type.attribute_type = 'STATUS')                                                                               AS status_rows,
                    string_agg(trade_field.attribute_value, ';') FILTER (WHERE field_type.attribute_type = 'MATCHING_PRE_CLEAR_ID' AND trade_field.is_active IS NOT FALSE) AS preclear_id
             FROM bk_txn_extra trade_field
             JOIN bk_txn_extra_types field_type USING (extra_type_id)
             WHERE trade_field.transaction_id = affected.transaction_id) trade_now),
reviewed AS (
    SELECT state.*,
           NULLIF(concat_ws(',',
               CASE WHEN state.employee_filter IS NOT NULL THEN 'employee_filter' END,
               CASE WHEN state.preclear_id IS NOT NULL OR state.current_status = status_name.matched THEN 'preclear_linked' END,
               CASE WHEN state.status_rows > 1 THEN 'status_changed_by_user' END,
               CASE WHEN state.proposed_status = status_name.pending_match THEN 'pending_match_action' END,
               CASE WHEN state.proposed_status IS NULL THEN 'not_in_rule' END,
               CASE WHEN state.restriction_deleted THEN 'deleted_restriction' END,
               CASE WHEN state.processed_at < state.merge_date THEN 'processed_before_merge' END), '') AS review_reason
    FROM state, status_name)
SELECT reviewed.*,
       reviewed.review_reason IS NULL AND reviewed.current_status IS DISTINCT FROM reviewed.proposed_status AS remediable
FROM reviewed
ORDER BY reviewed.transaction_id;
