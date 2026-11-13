-- SMA, read-only. Run once per region.
-- FactSet can replace a company's entity ID (old -> new). It links every old ID to the latest one,
-- so chains (abc -> def -> xyz) must be 0. Safety check.
-- Result columns:
--   chained_changes - number of ID changes whose new ID was changed again
SELECT count(*) AS chained_changes
FROM sym_merged_entity_id id_change
JOIN sym_merged_entity_id next_change ON next_change.merged_factset_entity_id = id_change.to_factset_entity_id -- the new ID was changed again
WHERE id_change.merged_factset_entity_id <> id_change.to_factset_entity_id -- ignore rows where old = new
  AND next_change.merged_factset_entity_id <> next_change.to_factset_entity_id;
