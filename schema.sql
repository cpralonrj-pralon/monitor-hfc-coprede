-- Script DDL para criação da tabela no Supabase (SQL Editor)
-- Ajuste os nomes das colunas de acordo com as propriedades retornadas pela API.

CREATE TABLE IF NOT EXISTS public.dashboard_realtime_data (
    -- ID como chave primária obrigatória (impede duplicidade)
    id TEXT PRIMARY KEY,
    
    -- Exemplo de campos que podem vir da API (o script envia como JSON key:value)
    -- Caso a estrutura varie muito, você também pode ter colunas específicas ou armazenar o payload:
    dados_completos JSONB,
    
    -- Campos de controle de auditoria / sincronização
    status TEXT DEFAULT 'ATIVO',
    created_at TIMESTAMPTZ DEFAULT NOW(),
    updated_at TIMESTAMPTZ DEFAULT NOW()
);

-- Índices recomendados
CREATE INDEX IF NOT EXISTS idx_dashboard_realtime_status ON public.dashboard_realtime_data(status);
CREATE INDEX IF NOT EXISTS idx_dashboard_realtime_updated_at ON public.dashboard_realtime_data(updated_at);

-- Conceder permissões para as roles do Supabase
GRANT ALL ON public.dashboard_realtime_data TO service_role;
GRANT ALL ON public.dashboard_realtime_data TO anon;
GRANT ALL ON public.dashboard_realtime_data TO authenticated;

-- Habilitar RLS (Row Level Security) se necessário
ALTER TABLE public.dashboard_realtime_data ENABLE ROW LEVEL SECURITY;

-- Política de acesso completo para Service Role (usada pelo script PowerShell)
CREATE POLICY "Full access for service role" 
ON public.dashboard_realtime_data 
FOR ALL 
TO service_role 
USING (true) 
WITH CHECK (true);
