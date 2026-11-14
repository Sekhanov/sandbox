-- Client DB, read-only. Output: restrictions.json (for 02, 04).
-- Every CID the client's restrictions ever had: live, edited (inactive) and deleted
-- (the app copies deleted restrictions to migdb.deleted_* in the same DB).
-- Deleted ones count: a restriction deleted later could still be active on the trade date. Two kinds:
--   hard-deleted (before AWS2609): removed from the live tables, only the migdb copy is left;
--   soft-deleted (since AWS2609): migdb copy + live rows with is_active = false, so they are in both parts.
-- Result columns:
--   disc_id             - the restriction
--   cid                 - company ID on it (FactSet entity ID)
--   restriction_deleted - true: deleted in the app (copy in migdb)
WITH attr_cid_type_id AS (SELECT attribute_extra_type_id FROM attribute_extra_types WHERE attribute_type = 'CID'),
disc_restr_type_id AS (SELECT disc_type_id FROM disclosure_types WHERE disc_type = 'RESTRICTION')
SELECT restriction_cid.disc_id, restriction_cid.cid,
       bool_or(restriction_cid.deleted) AS restriction_deleted -- soft-deleted ones are in both parts
FROM (SELECT cid_attr.attribute_id AS disc_id, cid_attr.attribute_value AS cid, false AS deleted -- live
      FROM attribute_extra cid_attr
      JOIN disclosures disc ON disc.disc_id = cid_attr.attribute_id
      WHERE cid_attr.attribute_extra_type_id IN (SELECT * FROM attr_cid_type_id)
        AND disc.disc_type IN (SELECT * FROM disc_restr_type_id)
      UNION ALL
      SELECT cid_attr.attribute_id, cid_attr.attribute_value, true -- deleted
      FROM migdb.deleted_attribute_extra cid_attr
      JOIN migdb.deleted_disclosures disc ON disc.disc_id = cid_attr.attribute_id
      WHERE cid_attr.attribute_extra_type_id IN (SELECT * FROM attr_cid_type_id)
        AND disc.disc_type IN (SELECT * FROM disc_restr_type_id)) restriction_cid
GROUP BY restriction_cid.disc_id, restriction_cid.cid;
