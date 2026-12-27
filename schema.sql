-- -------------------------------------------------
-- 1️⃣ EXTENSIONS
-- -------------------------------------------------
CREATE EXTENSION IF NOT EXISTS "pgcrypto";
CREATE EXTENSION IF NOT EXISTS "btree_gin";

-- -------------------------------------------------
-- 2️⃣ TABLES
-- -------------------------------------------------
CREATE TABLE IF NOT EXISTS users (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    email VARCHAR(255) UNIQUE NOT NULL,
    hashed_password VARCHAR(255) NOT NULL,
    is_active BOOLEAN DEFAULT TRUE,
    is_superuser BOOLEAN DEFAULT FALSE,
    theme_preference VARCHAR(10) DEFAULT 'system',
    created_at TIMESTAMPTZ DEFAULT now()
);

CREATE TABLE IF NOT EXISTS roles (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name VARCHAR(80) UNIQUE NOT NULL,
    description TEXT
);

CREATE TABLE IF NOT EXISTS permissions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    codename VARCHAR(80) UNIQUE NOT NULL,
    description TEXT
);

CREATE TABLE IF NOT EXISTS user_roles (
    user_id UUID REFERENCES users(id) ON DELETE CASCADE,
    role_id UUID REFERENCES roles(id) ON DELETE CASCADE,
    PRIMARY KEY (user_id, role_id)
);

CREATE TABLE IF NOT EXISTS role_permissions (
    role_id UUID REFERENCES roles(id) ON DELETE CASCADE,
    permission_id UUID REFERENCES permissions(id) ON DELETE CASCADE,
    PRIMARY KEY (role_id, permission_id)
);

-- Options (the things people vote for)
CREATE TABLE IF NOT EXISTS options (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    title VARCHAR(120) NOT NULL,
    is_active BOOLEAN DEFAULT TRUE,
    deleted_at TIMESTAMPTZ NULL,
    creator_id UUID REFERENCES users(id),
    created_at TIMESTAMPTZ DEFAULT now(),
    tags TEXT NULL
);

-- Votes (one vote per user‑option pair; RLS + DB constraint prevent double‑voting)
CREATE TABLE IF NOT EXISTS votes (
    id SERIAL PRIMARY KEY,
    option_id UUID REFERENCES options(id) ON DELETE CASCADE,
    user_id UUID REFERENCES users(id) ON DELETE CASCADE,
    created_at TIMESTAMPTZ DEFAULT now(),
    reason TEXT NULL,
    ticket_id UUID UNIQUE DEFAULT gen_random_uuid()
);

-- Dashboards (user‑created collections of widgets)
CREATE TABLE IF NOT EXISTS dashboards (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name VARCHAR(120) NOT NULL,
    slug VARCHAR(120) UNIQUE NOT NULL,
    is_public BOOLEAN DEFAULT FALSE,
    owner_id UUID REFERENCES users(id) NOT NULL,
    deleted_at TIMESTAMPTZ NULL,
    created_at TIMESTAMPTZ DEFAULT now()
);

-- Dashboard widgets (KPI, table, chart, line, …)
CREATE TABLE IF NOT EXISTS dashboard_items (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    dashboard_id UUID REFERENCES dashboards(id) ON DELETE CASCADE,
    type VARCHAR(50) NOT NULL,                -- e.g. "kpi","table","chart","line"
    definition JSONB NOT NULL,                -- widget configuration JSON
    "order" INTEGER DEFAULT 0,
    x INTEGER DEFAULT 0,
    y INTEGER DEFAULT 0,
    width INTEGER DEFAULT 250,
    height INTEGER DEFAULT 150,
    created_at TIMESTAMPTZ DEFAULT now()
);

-- Audit log (auto‑populated by triggers)
CREATE TABLE IF NOT EXISTS audit_logs (
    id BIGSERIAL PRIMARY KEY,
    user_id UUID REFERENCES users(id),
    action VARCHAR(10) NOT NULL,             -- INSERT / UPDATE / DELETE
    entity_type VARCHAR(50) NOT NULL,        -- e.g. "options","votes"
    entity_id VARCHAR(255) NOT NULL,
    old_json JSONB NULL,
    new_json JSONB NULL,
    created_at TIMESTAMPTZ DEFAULT now()
);

-- -------------------------------------------------
-- 3️⃣ INDEXES (speed up the most common queries)
-- -------------------------------------------------
CREATE INDEX IF NOT EXISTS idx_users_email ON users(email);
CREATE INDEX IF NOT EXISTS idx_options_is_active ON options(is_active);
CREATE INDEX IF NOT EXISTS idx_options_deleted_at ON options(deleted_at);
CREATE INDEX IF NOT EXISTS idx_votes_user_option ON votes(user_id, option_id);
CREATE INDEX IF NOT EXISTS idx_dashboards_owner ON dashboards(owner_id);
CREATE INDEX IF NOT EXISTS idx_audit_logs_created ON audit_logs(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_options_title_search ON options USING GIN (to_tsvector('english', title));

-- -------------------------------------------------
-- 4️⃣ ROW‑LEVEL SECURITY (RLS) POLICIES
-- -------------------------------------------------
-- Helper function – reads the variable set by the FastAPI middleware
CREATE OR REPLACE FUNCTION current_user_id() RETURNS UUID AS $$
DECLARE
    v UUID;
BEGIN
    SELECT current_setting('app.current_user_id')::UUID INTO v;
    RETURN COALESCE(v, NULL);
END;
$$ LANGUAGE plpgsql;

-- Options: everyone can read active ones; only owner or admin can modify.
CREATE POLICY options_view_all ON options FOR SELECT USING (is_active = TRUE);
CREATE POLICY options_modify ON options
    FOR ALL USING (
        EXISTS (
            SELECT 1 FROM roles r
            JOIN role_permissions pm ON r.id = pm.role_id
            WHERE r.name = 'admin'
              AND pm.permission_codename = 'option_edit'
        )
        OR (creator_id = current_user_id())
    );

-- Votes: a user may only insert a vote if she has not voted for that option yet
CREATE POLICY votes_insert_one_per_user ON votes
    FOR INSERT WITH CHECK (
        NOT EXISTS (
            SELECT 1 FROM votes v
            WHERE v.option_id = NEW.option_id
              AND v.user_id = NEW.user_id
        )
    );

-- Users can only read their own votes
CREATE POLICY votes_view_own ON votes FOR SELECT USING (user_id = current_user_id());

-- Dashboards: public ones are visible to all; owners edit their own.
CREATE POLICY dashboards_view_public ON dashboards FOR SELECT USING (is_public = TRUE);
CREATE POLICY dashboards_modify_owner ON dashboards
    FOR ALL USING (owner_id = current_user_id());

-- Dashboard items inherit the dashboard’s ownership rule
CREATE POLICY dashboard_items_modify ON dashboard_items
    FOR ALL USING (
        EXISTS (
            SELECT 1 FROM dashboards d
            WHERE d.id = dashboard_id
              AND (d.is_public = TRUE OR d.owner_id = current_user_id())
        )
    );

-- Audit logs: only admins may read them
CREATE POLICY audit_logs_view_admin ON audit_logs FOR SELECT USING (
    EXISTS (
        SELECT 1 FROM roles r
        JOIN role_permissions pm ON r.id = pm.role_id
        WHERE r.name = 'admin'
          AND pm.permission_codename = 'audit_view'
    )
);

-- -------------------------------------------------
-- 5️⃣ TRIGGERS – auto‑populate audit_logs
-- -------------------------------------------------
CREATE OR REPLACE FUNCTION audit_trigger()
RETURNS TRIGGER AS $$
BEGIN
    INSERT INTO audit_logs (user_id, action, entity_type, entity_id, old_json, new_json, created_at)
    VALUES (
        current_user_id(),
        CASE WHEN TG_OP = 'DELETE' THEN 'DELETE'
             WHEN TG_OP = 'UPDATE' THEN 'UPDATE'
             ELSE 'INSERT' END,
        TG_TABLE_NAME,
        COALESCE(NEW.id::text, OLD.id::text),
        ROW_to_json(OLD)::text,
        ROW_to_json(NEW)::text,
        NOW()
    );
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER options_audit   AFTER INSERT OR UPDATE OR DELETE ON options     FOR EACH ROW EXECUTE FUNCTION audit_trigger();
CREATE TRIGGER votes_audit     AFTER INSERT OR UPDATE OR DELETE ON votes        FOR EACH ROW EXECUTE FUNCTION audit_trigger();
CREATE TRIGGER dashboards_audit AFTER INSERT OR UPDATE OR DELETE ON dashboards   FOR EACH ROW EXECUTE FUNCTION audit_trigger();
CREATE TRIGGER dashboard_items_audit AFTER INSERT OR UPDATE OR DELETE ON dashboard_items FOR EACH ROW EXECUTE FUNCTION audit_trigger();