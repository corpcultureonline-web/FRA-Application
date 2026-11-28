-- Identity backfill, part 2 of 2: APPLY. Run straight after part 1
-- (backfill-identity-1-preview.sql) on the same database, once its numbers
-- look right. Take a phpMyAdmin export first.
--
-- Creates the missing people, moves states forward only, fills person_id on
-- event_log rows where it is NULL, logs one identity_resolved per person
-- stitched, then drops the bf_* working tables. Safe to repeat (parts 1 then
-- 2 again): nobody is created twice and no stitched row is touched again.

-- New people, in the order the script would meet them. A contact whose phone
-- or email already belongs to someone created a moment earlier is skipped
-- here and joins that person below.
SET @before = (SELECT COALESCE(MAX(person_id), 0) FROM person);

INSERT INTO person (phone_hash, email_hash, state, status_flags, first_seen_at)
SELECT phone_hash, email_hash, state, flags, first_seen
  FROM bf_contact
 WHERE person_id IS NULL
 ORDER BY first_src, first_src_id
ON DUPLICATE KEY UPDATE person.person_id = person.person_id;

UPDATE bf_contact c
   SET c.person_id = (SELECT MIN(p.person_id) FROM person p
                       WHERE p.person_id > @before
                         AND (p.phone_hash = c.phone_hash OR p.email_hash = c.email_hash))
 WHERE c.person_id IS NULL;

UPDATE bf_contact c
  JOIN person p ON p.person_id = c.person_id
   SET c.new_person = 1
 WHERE p.person_id > @before AND p.phone_hash <=> c.phone_hash AND p.email_hash <=> c.email_hash;

-- States only move forward (§5): each person takes their furthest contact's
-- state and flags when it is further than the state they have now.
UPDATE person p
  JOIN (
    SELECT person_id, state, flags
      FROM (
        SELECT c.person_id, c.state, c.flags,
               ROW_NUMBER() OVER (PARTITION BY c.person_id
                                  ORDER BY FIELD(c.state, 'user', 'participant', 'customer', 'client') DESC,
                                           c.first_src, c.first_src_id) AS rn
          FROM bf_contact c
         WHERE c.person_id IS NOT NULL
      ) ranked
     WHERE rn = 1
  ) best ON best.person_id = p.person_id
   SET p.state = best.state, p.status_flags = best.flags
 WHERE FIELD(best.state, 'user', 'participant', 'customer', 'client')
     > FIELD(p.state, 'user', 'participant', 'customer', 'client');

-- Each session goes to the first person who touched it.
CREATE TABLE bf_stitch (
  session_id CHAR(36) NOT NULL PRIMARY KEY,
  person_id  BIGINT   NOT NULL
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

INSERT INTO bf_stitch (session_id, person_id)
SELECT session_id, person_id
  FROM (
    SELECT s.session_id, c.person_id,
           ROW_NUMBER() OVER (PARTITION BY s.session_id ORDER BY c.first_src, c.first_src_id) AS rn
      FROM bf_session s
      JOIN bf_contact c ON c.contact_key = s.contact_key
     WHERE c.person_id IS NOT NULL
  ) x
 WHERE rn = 1;

CREATE TABLE bf_count (
  person_id BIGINT NOT NULL PRIMARY KEY,
  n         INT    NOT NULL
) ENGINE=InnoDB;

INSERT INTO bf_count (person_id, n)
SELECT t.person_id, COUNT(*)
  FROM event_log e
  JOIN bf_stitch t ON t.session_id = e.session_id
 WHERE e.person_id IS NULL
 GROUP BY t.person_id;

UPDATE event_log e
  JOIN bf_stitch t ON t.session_id = e.session_id
   SET e.person_id = t.person_id
 WHERE e.person_id IS NULL;

INSERT INTO event_log (session_id, person_id, event_type, payload, is_internal)
SELECT UUID(), k.person_id, 'identity_resolved',
       CONCAT('{"person_id":', k.person_id,
              ',"new_person":', IF(EXISTS (SELECT 1 FROM bf_contact c WHERE c.person_id = k.person_id AND c.new_person = 1), 'true', 'false'),
              ',"rows_stitched":', k.n,
              ',"backfill":true}'),
       FALSE
  FROM bf_count k;

-- The result, then tidy up.
SELECT
  (SELECT COUNT(*) FROM bf_contact WHERE new_person = 1) AS people_created,
  (SELECT COALESCE(SUM(n), 0) FROM bf_count)             AS event_rows_stitched,
  (SELECT COUNT(*) FROM person)                          AS people_in_total;

DROP TABLE IF EXISTS bf_record, bf_contact, bf_order, bf_session, bf_stitch, bf_count;
