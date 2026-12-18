BEGIN;
UPDATE users SET password_hash = 'oauth-no-password' WHERE password_hash IS NULL;
ALTER TABLE users ALTER COLUMN password_hash SET NOT NULL;
COMMIT;
