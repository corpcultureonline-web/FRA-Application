-- Identity backfill, part 1 of 2: PREVIEW. Changes nothing in the app's tables.
--
-- The phpMyAdmin version of scripts/backfill-identity.ts, for a server with no
-- Remote MySQL. Run after migration 018. Paste the whole file into the SQL tab
-- of the database and press Go. It builds working tables (bf_*) from the Audit
-- leads, Audits and orders, then shows what part 2 would do. Part 2 applies it
-- and drops the bf_* tables. Re-running this file starts the preview afresh.
--
-- Same rules as the script (Identity handoff, 20 Nov 2026, §5–§7): a person is
-- found by the sha256 of the E.164 phone, else of the lowercased email; the
-- state is the furthest the records support; only NULL person_id is filled.

-- On a first run this may show a "Note: Unknown table" line: harmless, it only
-- means there was no earlier working table to clear.
DROP TABLE IF EXISTS bf_record, bf_contact, bf_order, bf_session, bf_stitch, bf_count;

-- Every lead and every Audit, with its contact hashes.
CREATE TABLE bf_record (
  src           TINYINT      NOT NULL,  -- 1 lead, 2 Audit (the script reads leads first)
  src_id        BIGINT       NOT NULL,
  contact_key   VARCHAR(320) NOT NULL,
  phone_hash    CHAR(64)     NULL,
  email_hash    CHAR(64)     NULL,
  session_id    CHAR(36)     NULL,
  submission_id BIGINT       NULL,
  seen_at       TIMESTAMP(3) NOT NULL,
  INDEX (contact_key),
  INDEX (submission_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

INSERT INTO bf_record (src, src_id, contact_key, phone_hash, email_hash, session_id, submission_id, seen_at)
SELECT src, src_id,
       COALESCE(phone_hash, email_norm),
       phone_hash,
       IF(email_norm = '', NULL, SHA2(email_norm, 256)),
       session_id, submission_id, seen_at
  FROM (
    SELECT n.*,
           SHA2(CASE
                  WHEN LENGTH(digits) = 10 THEN CONCAT('+91', digits)
                  WHEN LENGTH(digits) = 12 AND digits LIKE '91%' THEN CONCAT('+', digits)
                  WHEN LENGTH(digits) = 11 AND digits LIKE '0%' THEN CONCAT('+91', SUBSTRING(digits, 2))
                  WHEN digits <> '' THEN CONCAT('+', digits)
                END, 256) AS phone_hash
      FROM (
        -- CONVERT … COLLATE: audit_submissions predates the explicit collation
        -- the later tables use, so its text is brought to the same one.
        SELECT 1 AS src, id AS src_id, session_id, submission_id, created_at AS seen_at,
               LOWER(TRIM(CONVERT(COALESCE(email, '') USING utf8mb4) COLLATE utf8mb4_unicode_ci)) AS email_norm,
               REGEXP_REPLACE(CONVERT(COALESCE(phone, '') USING utf8mb4) COLLATE utf8mb4_unicode_ci, '[^0-9]', '') AS digits
          FROM audit_leads
        UNION ALL
        SELECT 2, id, NULL, id, created_at,
               LOWER(TRIM(CONVERT(COALESCE(email, '') USING utf8mb4) COLLATE utf8mb4_unicode_ci)),
               REGEXP_REPLACE(CONVERT(COALESCE(phone, '') USING utf8mb4) COLLATE utf8mb4_unicode_ci, '[^0-9]', '')
          FROM audit_submissions
      ) n
  ) h;

-- One row per person-to-be. Hashes come from their first record, as in the script.
CREATE TABLE bf_contact (
  contact_key  VARCHAR(320) NOT NULL PRIMARY KEY,
  phone_hash   CHAR(64)     NULL,
  email_hash   CHAR(64)     NULL,
  first_seen   TIMESTAMP(3) NOT NULL,
  first_src    TINYINT      NOT NULL,
  first_src_id BIGINT       NOT NULL,
  state        VARCHAR(16)  NOT NULL DEFAULT 'user',
  flags        VARCHAR(255) NOT NULL DEFAULT '{}',
  person_id    BIGINT       NULL,
  new_person   TINYINT      NOT NULL DEFAULT 0
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

INSERT INTO bf_contact (contact_key, phone_hash, email_hash, first_seen, first_src, first_src_id)
SELECT contact_key, phone_hash, email_hash, first_seen, src, src_id
  FROM (
    SELECT r.*,
           ROW_NUMBER() OVER (PARTITION BY contact_key ORDER BY src, src_id) AS rn,
           MIN(seen_at) OVER (PARTITION BY contact_key) AS first_seen
      FROM bf_record r
  ) x
 WHERE rn = 1;

-- Their orders.
CREATE TABLE bf_order (
  contact_key VARCHAR(320) NOT NULL,
  order_id    BIGINT       NOT NULL,
  paid        TINYINT      NOT NULL,
  submitted   TINYINT      NOT NULL,
  sent        TINYINT      NOT NULL,
  PRIMARY KEY (contact_key, order_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- The same order or session is met more than once; ON DUPLICATE KEY keeps the
-- first copy without the "Duplicate entry" warnings INSERT IGNORE would print.
INSERT INTO bf_order (contact_key, order_id, paid, submitted, sent)
SELECT r.contact_key, o.id, o.status = 'paid', o.submitted_at IS NOT NULL, o.report_sent_at IS NOT NULL
  FROM bf_record r
  JOIN report_orders o ON o.audit_submission_id = r.submission_id
ON DUPLICATE KEY UPDATE bf_order.order_id = bf_order.order_id;

-- Every session that touched them: the lead's own, and any holding their Audit or order.
CREATE TABLE bf_session (
  contact_key VARCHAR(320) NOT NULL,
  session_id  CHAR(36)     NOT NULL,
  PRIMARY KEY (contact_key, session_id),
  INDEX (session_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

INSERT INTO bf_session (contact_key, session_id)
SELECT contact_key, session_id FROM bf_record WHERE session_id IS NOT NULL
ON DUPLICATE KEY UPDATE bf_session.session_id = bf_session.session_id;

INSERT INTO bf_session (contact_key, session_id)
SELECT r.contact_key, e.session_id
  FROM bf_record r
  JOIN event_log e ON e.submission_id = r.submission_id
ON DUPLICATE KEY UPDATE bf_session.session_id = bf_session.session_id;

INSERT INTO bf_session (contact_key, session_id)
SELECT o.contact_key, e.session_id
  FROM bf_order o
  JOIN event_log e ON e.order_id = o.order_id
ON DUPLICATE KEY UPDATE bf_session.session_id = bf_session.session_id;

-- The furthest state the records support (§5).
UPDATE bf_contact c
   SET c.state = CASE
     WHEN EXISTS (SELECT 1 FROM bf_order o WHERE o.contact_key = c.contact_key AND o.paid = 1 AND o.sent = 1) THEN 'client'
     WHEN EXISTS (SELECT 1 FROM bf_order o WHERE o.contact_key = c.contact_key AND o.paid = 1) THEN 'customer'
     WHEN EXISTS (SELECT 1 FROM bf_record r WHERE r.contact_key = c.contact_key AND r.submission_id IS NOT NULL) THEN 'participant'
     ELSE 'user'
   END;

-- And the flags it leaves open.
UPDATE bf_contact c
   SET c.flags = CASE c.state
     WHEN 'client' THEN '{"paid_questions_incomplete":false}'
     WHEN 'customer' THEN IF(
       EXISTS (SELECT 1 FROM bf_order o WHERE o.contact_key = c.contact_key AND o.paid = 1 AND o.submitted = 1),
       '{"paid_questions_incomplete":false}',
       '{"paid_questions_incomplete":true}')
     WHEN 'participant' THEN IF(
       EXISTS (SELECT 1 FROM bf_session s JOIN event_log e ON e.session_id = s.session_id
                WHERE s.contact_key = c.contact_key AND e.event_type = 'cta_clicked'
                  AND JSON_UNQUOTE(JSON_EXTRACT(e.payload, '$.cta')) = 'tier2_upgrade'),
       '{"upgrade_clicked_unpaid":true}',
       '{}')
     ELSE COALESCE(
       (SELECT CONCAT('{"stalled_at_section":', JSON_UNQUOTE(JSON_EXTRACT(e.payload, '$.furthest_section')) + 0, '}')
          FROM bf_session s JOIN event_log e ON e.session_id = s.session_id
         WHERE s.contact_key = c.contact_key AND e.event_type = 'page_exit'
           AND JSON_EXTRACT(e.payload, '$.furthest_section') IS NOT NULL
         ORDER BY e.id DESC LIMIT 1),
       '{}')
   END;

-- People who already exist (the live site has been creating them since 018 ran).
UPDATE bf_contact c
   SET c.person_id = (SELECT MIN(p.person_id) FROM person p
                       WHERE p.phone_hash = c.phone_hash OR p.email_hash = c.email_hash);

-- What part 2 would do. Check these numbers look sensible before running it.
SELECT
  (SELECT COUNT(*) FROM bf_record WHERE src = 1)                     AS leads,
  (SELECT COUNT(*) FROM bf_record WHERE src = 2)                     AS audits,
  (SELECT COUNT(*) FROM bf_contact)                                  AS people_found,
  (SELECT COUNT(*) FROM bf_contact WHERE person_id IS NOT NULL)      AS already_in_person_table,
  (SELECT COUNT(*) FROM bf_contact WHERE person_id IS NULL)          AS to_create_at_most,
  (SELECT COUNT(DISTINCT e.id) FROM event_log e JOIN bf_session s ON s.session_id = e.session_id
    WHERE e.person_id IS NULL)                                       AS event_rows_to_stitch,
  (SELECT COUNT(*) FROM bf_contact WHERE state = 'user')             AS state_user,
  (SELECT COUNT(*) FROM bf_contact WHERE state = 'participant')      AS state_participant,
  (SELECT COUNT(*) FROM bf_contact WHERE state = 'customer')         AS state_customer,
  (SELECT COUNT(*) FROM bf_contact WHERE state = 'client')           AS state_client;
