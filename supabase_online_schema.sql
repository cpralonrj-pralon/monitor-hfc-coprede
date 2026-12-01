-- ============================================================================
-- SCHEMA COMPLETO PARA APLICAÇÃO ONLINE: HEADEND TX/RX × INCIDENTES SGO
-- Projeto Supabase: https://xtobkeseyhslxbcphdmf.supabase.co
-- Execute este script inteiro no SQL Editor do Supabase.
-- ============================================================================

-- 1. Tabela de Portas Ópticas Headend TX/RX
-- Chave natural estável: chave_porta = cmts|node|porta|tipo
-- (pois o campo numérico 'id' da fonte muda a cada coleta)
CREATE TABLE IF NOT EXISTS public.headend_tx_rx (
    chave_porta       TEXT PRIMARY KEY,
    id                BIGINT,
    cod_operadora     INTEGER,
    estado            TEXT,
    grupo             TEXT,
    sigla             TEXT,
    cidade            TEXT,
    data_coleta       TEXT,
    cluster           TEXT,
    sigla_grafana     TEXT,
    cmts              TEXT,
    tipo              TEXT,
    node              TEXT,
    porta             TEXT,
    potencia          DOUBLE PRECISION,
    media_potencia    DOUBLE PRECISION,
    status            TEXT,
    status_potencia   TEXT,
    obs               TEXT,
    status_receptores TEXT,
    updated_at        TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_headend_node   ON public.headend_tx_rx(node);
CREATE INDEX IF NOT EXISTS idx_headend_cmts   ON public.headend_tx_rx(cmts);
CREATE INDEX IF NOT EXISTS idx_headend_cidade ON public.headend_tx_rx(cidade);
CREATE INDEX IF NOT EXISTS idx_headend_status ON public.headend_tx_rx(status_receptores, status);

-- 2. Tabela de Incidentes SGO (Realtime Dashboard)
CREATE TABLE IF NOT EXISTS public.sgo_incidentes (
    id                 TEXT PRIMARY KEY,
    tecnologia         TEXT,
    origem_fibra       TEXT,
    cidade             TEXT,
    status_sgo         TEXT,
    tipo               TEXT,
    topologia          TEXT,
    node               TEXT,
    qtd_nodes          INTEGER,
    tempo_aberto       TEXT,
    tempo_aberto_horas DOUBLE PRECISION,
    inicio             TEXT,
    escal_tkt          TEXT,
    log_node           TEXT,
    log_reprog         TEXT,
    causas             TEXT,
    ura_esp            TEXT,
    cr                 TEXT,
    cr_1h              TEXT,
    toa                TEXT,
    status_toa         TEXT,
    escal_task         TEXT,
    sla                TEXT,
    sla_label          TEXT,
    organizacao        TEXT,
    grupo              TEXT,
    cat_prod2          TEXT,
    cat_prod3          TEXT,
    sumario            TEXT,
    updated_at         TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_sgo_cidade ON public.sgo_incidentes(cidade);
CREATE INDEX IF NOT EXISTS idx_sgo_grupo  ON public.sgo_incidentes(grupo);
CREATE INDEX IF NOT EXISTS idx_sgo_status ON public.sgo_incidentes(status_sgo);

-- 3. Tabela de Status / Auditoria da Sincronização
CREATE TABLE IF NOT EXISTS public.sync_status (
    fonte                 TEXT PRIMARY KEY,
    ultima_coleta         TEXT,
    ultima_sincronizacao  TIMESTAMPTZ DEFAULT NOW(),
    total_registros       INTEGER DEFAULT 0,
    status                TEXT DEFAULT 'OK',
    mensagem              TEXT
);

-- ============================================================================
-- PERMISSÕES (Leitura pública segura via Publishable Key; Escrita só Secret Key)
-- ============================================================================
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;

GRANT SELECT ON public.headend_tx_rx  TO anon, authenticated;
GRANT SELECT ON public.sgo_incidentes TO anon, authenticated;
GRANT SELECT ON public.sync_status    TO anon, authenticated;

GRANT ALL ON public.headend_tx_rx  TO service_role;
GRANT ALL ON public.sgo_incidentes TO service_role;
GRANT ALL ON public.sync_status    TO service_role;

-- Habilitar Row Level Security (RLS)
ALTER TABLE public.headend_tx_rx  ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sgo_incidentes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_status    ENABLE ROW LEVEL SECURITY;

-- Políticas de Leitura Pública (Dashboard Online)
DROP POLICY IF EXISTS "Public read headend_tx_rx" ON public.headend_tx_rx;
CREATE POLICY "Public read headend_tx_rx"
    ON public.headend_tx_rx FOR SELECT TO anon, authenticated USING (true);

DROP POLICY IF EXISTS "Public read sgo_incidentes" ON public.sgo_incidentes;
CREATE POLICY "Public read sgo_incidentes"
    ON public.sgo_incidentes FOR SELECT TO anon, authenticated USING (true);

DROP POLICY IF EXISTS "Public read sync_status" ON public.sync_status;
CREATE POLICY "Public read sync_status"
    ON public.sync_status FOR SELECT TO anon, authenticated USING (true);

-- Políticas de Escrita Completa para Service Role (Script PowerShell)
DROP POLICY IF EXISTS "Service full headend_tx_rx" ON public.headend_tx_rx;
CREATE POLICY "Service full headend_tx_rx"
    ON public.headend_tx_rx FOR ALL TO service_role USING (true) WITH CHECK (true);

DROP POLICY IF EXISTS "Service full sgo_incidentes" ON public.sgo_incidentes;
CREATE POLICY "Service full sgo_incidentes"
    ON public.sgo_incidentes FOR ALL TO service_role USING (true) WITH CHECK (true);

DROP POLICY IF EXISTS "Service full sync_status" ON public.sync_status;
CREATE POLICY "Service full sync_status"
    ON public.sync_status FOR ALL TO service_role USING (true) WITH CHECK (true);
