-- The Moonstone registry an artifact was fetched from (NULL: unknown, stored
-- before this column or from another origin). Store-first resolution only
-- reuses an artifact from a registry the project still uses.
ALTER TABLE artifacts ADD COLUMN registry TEXT;
