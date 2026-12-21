-- Pre-v2 links have no verifier. They can be revoked, never played anonymously.
ALTER TABLE videos ADD COLUMN password_tag TEXT;
ALTER TABLE videos ADD COLUMN ttl_seconds INTEGER;
ALTER TABLE videos ADD COLUMN attempt_window INTEGER NOT NULL DEFAULT 0;
ALTER TABLE videos ADD COLUMN attempts INTEGER NOT NULL DEFAULT 0;
