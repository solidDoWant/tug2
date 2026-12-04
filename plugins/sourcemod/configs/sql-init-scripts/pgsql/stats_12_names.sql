-- =====================================================
-- Stats v2 (issue #44), part 12: the English text players see for theater items.
-- Needs nothing from the other stats files; listed after them.
--
-- The theater_* tables (stats_11_theaters.sql) hold each item's print_name, a localisation token
-- such as #M4A1. The text the game shows for it lives in the localisation files the server mounts
-- (resource/insurgency_english.txt in the stock VPKs, and workshop/mod files such as
-- resource/ui/tug_english_modern.txt). At each theater capture gg2_stats2 looks up every token the
-- theater it recorded uses and upserts it here, so readers (the Discord bot) need no copy of the
-- game's text.
--
-- One row per token, not per theater version: the text can change without the theater changing,
-- and what readers want is the current text. A token the files stop defining keeps its last text.
-- =====================================================

CREATE TABLE IF NOT EXISTS localised_names (
    token       TEXT PRIMARY KEY CHECK (token <> '' AND token = lower(token) AND left(token, 1) <> '#'),
    english     TEXT NOT NULL CHECK (english <> ''),
    recorded_at TIMESTAMPTZ NOT NULL
);

COMMENT ON TABLE localised_names IS 'English display text of the localisation tokens theater items use, as the game server''s localisation files defined them the last time it recorded its theater. Join with lower(ltrim(print_name, ''#'')) = token from theater_weapons, theater_upgrades, theater_gear or theater_classes. Current text only, not history; a token missing here has no English text on the server.';
COMMENT ON COLUMN localised_names.token IS 'The token, lower case and without its leading #: print_name #M4A1 is m4a1.';
COMMENT ON COLUMN localised_names.english IS 'Its English text, as players see it (e.g. M4A1).';
COMMENT ON COLUMN localised_names.recorded_at IS 'When a server last read this text from its files.';
