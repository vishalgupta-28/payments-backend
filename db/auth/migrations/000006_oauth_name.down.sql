BEGIN;
ALTER TABLE oauth_identities DROP COLUMN IF EXISTS display_name;
COMMIT;
