BEGIN;
ALTER TABLE users ALTER COLUMN password_hash DROP NOT NULL;
CREATE TABLE oauth_identities (
    provider text NOT NULL,
    provider_user_id text NOT NULL,
    user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    email citext NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (provider, provider_user_id)
);
COMMIT;
