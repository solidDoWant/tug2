-- Localised names (stats_12_names.sql): gg2_stats2's upsert, as RecordLocalisedNames builds it, sent
-- twice like two map changes, the second with changed text. The text is sent as U&'' escapes (plain
-- ASCII statements): BMP characters as \XXXX, others (a surrogate pair in the UTF-16 file) as
-- \+XXXXXX, ' and \ doubled. run.sh then applies discord_bot_grants.sql and checks the bot can read it.
\set ON_ERROR_STOP 1

CREATE TEMP TABLE t_fail (msg text);
CREATE FUNCTION pg_temp.check(ok boolean, msg text) RETURNS void LANGUAGE sql AS
    $$ INSERT INTO t_fail SELECT msg WHERE NOT COALESCE(ok, false) $$;

BEGIN;
INSERT INTO localised_names (token, english, recorded_at) VALUES ('weapon_m4a1',U&'M4A1',now()),('weapon_upgrade_mk211',U&'Mk 211 HEIAP',now()),('squad_cell_fighter',U&'Fighter',now()),('test_quote',U&'Bob''s \\ M\00F6rser \+01F52B',now()) ON CONFLICT (token) DO UPDATE SET english = EXCLUDED.english, recorded_at = EXCLUDED.recorded_at;
COMMIT;
CREATE TEMP TABLE t_first AS SELECT token, recorded_at FROM localised_names;

SELECT pg_temp.check((SELECT count(*) FROM localised_names) = 4, 'four names after the first capture');
SELECT pg_temp.check((SELECT english FROM localised_names WHERE token = 'test_quote') = 'Bob''s \ Mörser 🔫', 'U&'''' escapes decode: quote, backslash, BMP, astral');

SELECT pg_sleep(0.01);
BEGIN;
INSERT INTO localised_names (token, english, recorded_at) VALUES ('weapon_m4a1',U&'M4A1 Carbine',now()),('weapon_upgrade_mk211',U&'Mk 211 HEIAP',now()) ON CONFLICT (token) DO UPDATE SET english = EXCLUDED.english, recorded_at = EXCLUDED.recorded_at;
COMMIT;

SELECT pg_temp.check((SELECT count(*) FROM localised_names) = 4, 'the second capture upserts, adding no rows');
SELECT pg_temp.check((SELECT english FROM localised_names WHERE token = 'weapon_m4a1') = 'M4A1 Carbine', 'changed text replaces the old');
SELECT pg_temp.check((SELECT n.recorded_at > f.recorded_at FROM localised_names n JOIN t_first f USING (token) WHERE token = 'weapon_upgrade_mk211'), 'recorded_at moves on even when the text is the same');
SELECT pg_temp.check((SELECT n.recorded_at = f.recorded_at FROM localised_names n JOIN t_first f USING (token) WHERE token = 'squad_cell_fighter'), 'a token not seen again keeps its text and time');

-- The join the table's comment describes, against a recorded theater (theaters.sql ran first).
SELECT pg_temp.check(EXISTS (SELECT 1 FROM theater_weapons w JOIN localised_names n ON n.token = lower(ltrim(w.print_name, '#')) WHERE w.weapon_name = 'weapon_m4a1'),
                     'theater_weapons.print_name joins to its token');

-- Constraints: tokens are stored lower case without '#', text is never empty.
DO $$ BEGIN
    BEGIN INSERT INTO localised_names VALUES ('#m4a1', 'x', now()); RAISE EXCEPTION 'token with # accepted';
    EXCEPTION WHEN check_violation THEN NULL; END;
    BEGIN INSERT INTO localised_names VALUES ('Weapon_M4A1', 'x', now()); RAISE EXCEPTION 'upper-case token accepted';
    EXCEPTION WHEN check_violation THEN NULL; END;
    BEGIN INSERT INTO localised_names VALUES ('', 'x', now()); RAISE EXCEPTION 'empty token accepted';
    EXCEPTION WHEN check_violation THEN NULL; END;
    BEGIN INSERT INTO localised_names VALUES ('empty_text', '', now()); RAISE EXCEPTION 'empty text accepted';
    EXCEPTION WHEN check_violation THEN NULL; END;
END $$;

-- Every column is described (test.sql checks all v2 tables; this names the new one explicitly).
SELECT pg_temp.check(obj_description('localised_names'::regclass, 'pg_class') IS NOT NULL, 'localised_names has a COMMENT');
SELECT pg_temp.check((SELECT count(*) FROM pg_attribute WHERE attrelid = 'localised_names'::regclass AND attnum > 0 AND NOT attisdropped
                      AND col_description(attrelid, attnum) IS NOT NULL) = 3, 'every localised_names column has a COMMENT');

DO $$ DECLARE f text; BEGIN
    FOR f IN SELECT msg FROM t_fail LOOP RAISE WARNING 'FAIL: %', f; END LOOP;
    IF EXISTS (SELECT 1 FROM t_fail) THEN RAISE EXCEPTION '% localised name check(s) failed', (SELECT count(*) FROM t_fail); END IF;
END $$;
