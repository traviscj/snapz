ALTER TABLE api_tokens ADD COLUMN parent_id BIGINT NULL, ADD KEY idx_parent (parent_id)
