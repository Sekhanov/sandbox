-- SMA DEV, read-only. A few real ID changes with a security on the new ID, for the seed data in compliance-rules-engine.
-- The seed puts the restriction on old_cid and the trade on the security.
SELECT id_change.merged_factset_entity_id AS old_cid, id_change.to_factset_entity_id AS new_cid, id_change.merge_date,
       security.fsym_id, security.fsym_security_id, security.security_description, security.ticker, security.isin, security.cusip, security.sedol
FROM sym_merged_entity_id id_change
JOIN all_securities security ON security.entity_id = id_change.to_factset_entity_id AND security.active_flag
WHERE id_change.merged_factset_entity_id <> id_change.to_factset_entity_id
LIMIT 15;
