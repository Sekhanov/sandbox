-- SMA DEV, read-only. A few real ID changes with a security on the new ID, for the seed data in compliance-rules-engine.
-- The seed puts the restriction on old_cid and the trade on the security.
-- ticker set: listed securities, so no agency pools (one company with thousands of securities makes 02 slow).
SELECT id_change.merged_factset_entity_id AS old_cid, id_change.to_factset_entity_id AS new_cid, id_change.merge_date,
       security.fsym_id, security.security_description, security.ticker
FROM sym_merged_entity_id id_change
JOIN all_securities security ON security.entity_id = id_change.to_factset_entity_id
    AND security.active_flag AND security.ticker IS NOT NULL
WHERE id_change.merged_factset_entity_id <> id_change.to_factset_entity_id
LIMIT 15;
