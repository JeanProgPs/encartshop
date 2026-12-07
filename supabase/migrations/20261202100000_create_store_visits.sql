-- ============================================================
-- EncartShop — Módulo de Estatísticas de Visitantes
-- Migration: 20261202100000_create_store_visits.sql
--
-- Fase 1 — Infraestrutura de banco de dados
--
-- ESCOPO:
--   ✅ Cria tabela store_visits
--   ✅ Cria coluna gerada visited_date_sp (fuso America/Sao_Paulo)
--   ✅ Cria índice único parcial para deduplicação de unique_visit
--   ✅ Cria índices de performance
--   ✅ Habilita RLS com SELECT restrito ao proprietário da loja
--   ✅ Bloqueia INSERT público (sem policy para anon/authenticated)
--   ✅ Cria RPC get_store_visit_stats com validação de posse
--   ✅ Cria script de validação pós-criação
--
-- NÃO ALTERA:
--   ❌ Nenhuma tabela existente
--   ❌ Nenhum fluxo existente
--   ❌ Nenhuma função existente
--
-- DEPENDÊNCIAS:
--   • Tabela stores (verificada em pré-condição)
--
-- NOTA SOBRE DEDUPLICAÇÃO:
--   A deduplicação de unique_visit é feita por um ÍNDICE ÚNICO
--   PARCIAL (WHERE event_type = 'unique_visit') sobre as colunas
--   (store_id, visitor_id, visited_date_sp).
--
--   Por que índice único parcial, e não constraint UNIQUE normal:
--     • Um constraint UNIQUE sobre (store_id, visitor_id,
--       visited_date_sp) bloquearia múltiplos pageviews do mesmo
--       visitante no mesmo dia — comportamento indesejado.
--     • Incluir event_type no constraint resolveria o bloqueio de
--       pageviews, mas exigiria ON CONFLICT com cláusula WHERE,
--       que o PostgreSQL só suporta com índices parciais, não com
--       constraints de tabela declarados com UNIQUE(..., event_type).
--     • O índice único parcial é a solução canônica do PostgreSQL
--       para unicidade condicional. Funciona com ON CONFLICT e
--       é mais eficiente: indexa apenas as linhas unique_visit,
--       que são uma fração do volume total.
--
--   A Edge Function (Fase 2) usará:
--     INSERT ... ON CONFLICT (store_id, visitor_id, visited_date_sp)
--     WHERE event_type = 'unique_visit'
--     DO NOTHING
--
--   Coluna gerada visited_date_sp:
--     PostgreSQL não permite índices únicos sobre expressões em
--     conjunto com ON CONFLICT. A coluna gerada STORED resolve
--     isso: o banco calcula a data SP automaticamente na inserção,
--     e o índice opera sobre uma coluna real (não uma expressão).
--
-- Executar no SQL Editor do Supabase Dashboard.
-- NÃO executar em produção sem autorização expressa.
-- ============================================================


-- ============================================================
-- PRÉ-CONDIÇÃO
-- Garante que a tabela stores existe antes de criar a FK.
-- ============================================================
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'stores'
  ) THEN
    RAISE EXCEPTION
      'Tabela stores não encontrada. '
      'Verifique se o banco está inicializado corretamente.';
  END IF;

  IF EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'store_visits'
  ) THEN
    RAISE NOTICE '⚠️  Tabela store_visits já existe. Migration idempotente — ignorando criação.';
  ELSE
    RAISE NOTICE '✅ Pré-condições verificadas. Iniciando criação de store_visits.';
  END IF;
END $$;


-- ============================================================
-- EXTENSÃO: necessária para gen_random_uuid() no PG < 13
-- (PG 17 já tem nativamente, mas o IF NOT EXISTS é inofensivo)
-- ============================================================
CREATE EXTENSION IF NOT EXISTS "pgcrypto";


-- ============================================================
-- TABELA: store_visits
--
-- Objetivo: Registrar cada acesso à vitrine pública de uma
-- loja, distinguindo visualizações de página (pageview) de
-- visitas de visitantes únicos (unique_visit).
--
-- Dois event_types em vez de duas tabelas:
--   • Reduz complexidade de migrations e queries
--   • Permite agregações em uma única varredura de índice
--   • Cada acesso gera no máximo dois registros:
--       1. pageview  — sempre (uma vez por sessão do browser)
--       2. unique_visit — apenas se for a primeira visita do
--          visitor_id naquela loja naquele dia
--
-- DEDUPLICAÇÃO SEGURA CONTRA CONCORRÊNCIA:
--   O constraint UNIQUE(store_id, visitor_id, visited_date_sp)
--   com event_type = 'unique_visit' garante que, mesmo com
--   duas abas abertas simultaneamente enviando requisições
--   paralelas, apenas um registro unique_visit será inserido
--   por (loja, visitante, dia). A Edge Function usará
--   ON CONFLICT DO NOTHING para lidar graciosamente.
--
-- LGPD:
--   visitor_id é um UUID gerado localmente no browser do
--   visitante. Não está vinculado a nome, telefone, e-mail
--   ou IP. Não constitui dado pessoal isoladamente.
-- ============================================================

CREATE TABLE IF NOT EXISTS store_visits (
  -- ── Identificação ──────────────────────────────────────────
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),

  -- ── Isolamento multi-tenant ────────────────────────────────
  -- Obrigatório. RLS garante que cada lojista vê apenas seus dados.
  store_id        UUID NOT NULL
    REFERENCES stores(id) ON DELETE CASCADE,

  -- ── Identificador anônimo do visitante ────────────────────
  -- UUID v4 gerado no browser via crypto.randomUUID() e
  -- persistido em localStorage. Nunca contém dados pessoais.
  -- Permite distinguir visitantes únicos de múltiplos acessos.
  visitor_id      TEXT NOT NULL,

  -- ── Tipo do evento ────────────────────────────────────────
  -- 'pageview'     : cada visualização de página (uma por sessão)
  -- 'unique_visit' : primeira visita do visitante nesta loja neste dia
  event_type      TEXT NOT NULL DEFAULT 'pageview'
    CONSTRAINT chk_sv_event_type
      CHECK (event_type IN ('pageview', 'unique_visit')),

  -- ── Timestamp em UTC ──────────────────────────────────────
  -- Armazenado em UTC (padrão Supabase/PostgreSQL).
  -- Conversão para America/Sao_Paulo feita na coluna gerada abaixo.
  visited_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),

  -- ── Data local em America/Sao_Paulo (coluna gerada) ───────
  -- Calculada automaticamente pelo banco na inserção.
  -- Usada no UNIQUE constraint e nos índices de agrupamento diário.
  --
  -- DESIGN: Coluna GENERATED STORED em vez de expressão inline.
  -- PostgreSQL não permite UNIQUE constraints sobre expressões,
  -- apenas sobre colunas. A coluna gerada resolve isso sem
  -- depender de triggers ou código da aplicação.
  --
  -- UTC-3 (horário padrão de Brasília).
  -- O fuso America/Sao_Paulo contempla horário de verão
  -- automaticamente quando aplicável.
  visited_date_sp DATE NOT NULL
    GENERATED ALWAYS AS (
      (visited_at AT TIME ZONE 'America/Sao_Paulo')::date
    ) STORED,

  -- ── Dados contextuais opcionais ───────────────────────────
  -- Não identificam o visitante individualmente.
  -- Úteis para análise de origem de tráfego futura.
  referrer        TEXT,     -- ex: 'whatsapp', 'instagram', 'google', 'direct'
  page_path       TEXT,     -- ex: '/loja/minha-loja' (sem query params)

  -- ── Constraints ───────────────────────────────────────────
  CONSTRAINT chk_sv_visitor_id_not_empty
    CHECK (char_length(trim(visitor_id)) > 0)
);


-- ── Comentários descritivos ────────────────────────────────

COMMENT ON TABLE store_visits IS
  'Registra acessos à vitrine pública de cada loja. '
  'Dois event_types: pageview (toda sessão) e unique_visit (primeira vez do visitante no dia). '
  'visitor_id é UUID anônimo gerado no browser. Sem dados pessoais. '
  'INSERT exclusivo via Edge Function store-analytics (service_role).';

COMMENT ON COLUMN store_visits.visitor_id IS
  'UUID v4 gerado no browser via crypto.randomUUID(), persistido em localStorage. '
  'Não está vinculado a nenhum dado pessoal (nome, telefone, e-mail, IP).';

COMMENT ON COLUMN store_visits.event_type IS
  'pageview: contabiliza visualizações (uma por sessão de browser). '
  'unique_visit: contabiliza visitantes únicos (uma vez por visitor_id por loja por dia).';

COMMENT ON COLUMN store_visits.visited_date_sp IS
  'Data local do acesso em America/Sao_Paulo. '
  'Coluna GENERATED STORED: calculada automaticamente pelo banco. '
  'Usada no índice único parcial de deduplicação e nos índices de agrupamento diário.';

COMMENT ON COLUMN store_visits.referrer IS
  'Origem do tráfego inferida pelo browser (hostname do referrer ou ''direct''). '
  'Não identificador — apenas contexto agregado de canal.';


-- ============================================================
-- ÍNDICE ÚNICO PARCIAL: deduplicação de unique_visit
--
-- Garante que existe no máximo um registro unique_visit por
-- combinação (loja, visitante, dia em SP), mesmo sob acessos
-- concorrentes (duas abas abertas ao mesmo tempo).
--
-- Por que índice parcial e não constraint UNIQUE normal:
--   • Um UNIQUE sobre (store_id, visitor_id, visited_date_sp)
--     sem a cláusula WHERE bloquearia também múltiplos pageviews
--     do mesmo visitante no mesmo dia.
--   • Um UNIQUE sobre (..., event_type) permitiria múltiplos
--     pageviews, mas o ON CONFLICT com WHERE exige índice parcial
--     — o PostgreSQL não aceita ON CONFLICT com cláusula WHERE
--     apontando para um constraint de tabela declarado por UNIQUE.
--   • O índice parcial é a forma canônica do PostgreSQL para
--     unicidade condicional. É mais eficiente: indexa somente
--     as linhas unique_visit, que são uma fração do volume total.
--
-- A Edge Function (Fase 2) usará exatamente:
--   INSERT INTO store_visits (..., event_type, ...)
--   VALUES (..., 'unique_visit', ...)
--   ON CONFLICT (store_id, visitor_id, visited_date_sp)
--   WHERE event_type = 'unique_visit'
--   DO NOTHING
--
-- pageviews não são afetados por este índice: podem ser inseridos
-- múltiplas vezes para o mesmo (store_id, visitor_id, dia).
-- A deduplicação de pageview é responsabilidade do browser
-- via sessionStorage (uma vez por sessão).
-- ============================================================

CREATE UNIQUE INDEX IF NOT EXISTS uix_sv_unique_visit_per_day
  ON store_visits (store_id, visitor_id, visited_date_sp)
  WHERE event_type = 'unique_visit';


-- ============================================================
-- ÍNDICES: store_visits
-- ============================================================

-- ── Índice primário de dashboard ──────────────────────────
-- Consultas por loja + período (filtro mais comum no painel).
-- Cobre: SELECT ... WHERE store_id = ? AND visited_at BETWEEN ? AND ?
CREATE INDEX IF NOT EXISTS idx_sv_store_period
  ON store_visits (store_id, visited_at DESC);

-- ── Índice de agrupamento diário ──────────────────────────
-- Consultas que agrupam por data local (relatórios diários).
-- Cobre: GROUP BY store_id, visited_date_sp
-- Usado pela RPC get_store_visit_stats.
CREATE INDEX IF NOT EXISTS idx_sv_store_date_sp
  ON store_visits (store_id, visited_date_sp DESC);

-- ── Índice de event_type ──────────────────────────────────
-- Permite filtrar rapidamente por tipo sem varrer todas as linhas.
-- Cobre: WHERE store_id = ? AND event_type = ? AND visited_date_sp BETWEEN ? AND ?
CREATE INDEX IF NOT EXISTS idx_sv_store_event_date
  ON store_visits (store_id, event_type, visited_date_sp DESC);

-- ── Índice de limpeza (retenção futura) ───────────────────
-- Suporta a futura rotina de DELETE de registros antigos via pg_cron.
-- O critério de retenção (ex: 90 dias) é aplicado na consulta da
-- rotina de limpeza, não aqui — predicados de índices parciais
-- exigem expressões imutáveis; NOW() é volátil e seria rejeitado
-- pelo PostgreSQL com ERROR: functions in index predicate must be
-- marked IMMUTABLE.
CREATE INDEX IF NOT EXISTS idx_sv_visited_at_cleanup
  ON store_visits (visited_at);


-- ============================================================
-- RLS: store_visits
--
-- REGRAS:
--   SELECT : somente o proprietário da loja (auth.uid() = stores.user_id)
--   INSERT : bloqueado para anon e authenticated
--            → toda gravação via Edge Function com service_role
--            → service_role bypassa RLS (comportamento padrão do Supabase)
--   UPDATE : bloqueado (registros são imutáveis)
--   DELETE : bloqueado (limpeza futura via pg_cron com service_role)
--
-- Por que não ter policy de INSERT pública:
--   Ter INSERT público (como em orders) exporia a tabela à inflação
--   artificial de contadores via REST API com a anon key.
--   A Edge Function é o único ponto de entrada e aplica validações
--   adicionais (rate-limit, filtro de bots, validação de store_id).
-- ============================================================

ALTER TABLE store_visits ENABLE ROW LEVEL SECURITY;

-- SELECT: proprietário da loja lê apenas suas estatísticas
DROP POLICY IF EXISTS "sv_select_own" ON store_visits;
CREATE POLICY "sv_select_own"
  ON store_visits FOR SELECT
  USING (
    store_id IN (
      SELECT id FROM stores WHERE user_id = auth.uid()
    )
  );

-- Nenhuma policy de INSERT, UPDATE ou DELETE para usuários autenticados.
-- O único agente autorizado a gravar é a Edge Function via service_role.
-- Tentativas de INSERT direto pelo cliente (anon key ou JWT de lojista)
-- serão bloqueadas pela ausência de policy permissiva.


-- ============================================================
-- RPC: get_store_visit_stats
--
-- Retorna visitantes únicos e visualizações de página por dia
-- para uma loja, em um período definido, com datas no fuso
-- America/Sao_Paulo.
--
-- SEGURANÇA:
--   • SECURITY DEFINER com SET search_path: impede hijacking
--   • Valida que p_store_id pertence a auth.uid() antes de
--     retornar qualquer linha (isolamento duplo: RLS + RPC)
--   • Usuário não autenticado (auth.uid() = NULL) não obtém dados
--
-- PARÂMETROS:
--   p_store_id  UUID   — ID da loja a consultar
--   p_start     DATE   — data de início do período (inclusive), em SP
--   p_end       DATE   — data de fim do período (inclusive), em SP
--
-- RETORNO:
--   visit_date     DATE    — data local em America/Sao_Paulo
--   pageviews      BIGINT  — visualizações de página no dia
--   unique_visits  BIGINT  — visitantes únicos no dia
--
-- Dias sem visitas NÃO aparecem no resultado (sem geração de série
-- de datas). O frontend deve tratar ausência como zero.
--
-- PERÍODO VAZIO:
--   Retorna zero linhas se não houver visitas no período.
--   O frontend deve exibir "0" em vez de erro.
-- ============================================================

DROP FUNCTION IF EXISTS get_store_visit_stats(UUID, DATE, DATE);

CREATE OR REPLACE FUNCTION get_store_visit_stats(
  p_store_id  UUID,
  p_start     DATE,
  p_end       DATE
)
RETURNS TABLE (
  visit_date     DATE,
  pageviews      BIGINT,
  unique_visits  BIGINT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  -- ── Validação de parâmetros ──────────────────────────────
  IF p_store_id IS NULL THEN
    RAISE EXCEPTION 'p_store_id não pode ser nulo.';
  END IF;

  IF p_start IS NULL OR p_end IS NULL THEN
    RAISE EXCEPTION 'p_start e p_end não podem ser nulos.';
  END IF;

  IF p_start > p_end THEN
    RAISE EXCEPTION
      'p_start (%) não pode ser posterior a p_end (%).',
      p_start, p_end;
  END IF;

  IF (p_end - p_start) > 365 THEN
    RAISE EXCEPTION
      'Período máximo de consulta é 365 dias. Período solicitado: % dias.',
      (p_end - p_start);
  END IF;

  -- ── Validação de posse ────────────────────────────────────
  -- Garante que o usuário autenticado é o proprietário da loja.
  -- auth.uid() retorna NULL para usuários não autenticados,
  -- fazendo o NOT EXISTS falhar e levantar a exceção abaixo.
  IF NOT EXISTS (
    SELECT 1 FROM stores
    WHERE id = p_store_id
      AND user_id = auth.uid()
  ) THEN
    RAISE EXCEPTION
      'Acesso negado: loja não encontrada ou não pertence ao usuário autenticado.';
  END IF;

  -- ── Query principal ───────────────────────────────────────
  -- Agrupa por visited_date_sp (já em America/Sao_Paulo).
  -- FILTER(WHERE) é mais eficiente que dois subqueries separados
  -- pois faz uma única varredura da tabela.
  RETURN QUERY
    SELECT
      sv.visited_date_sp                                            AS visit_date,
      COUNT(*)  FILTER (WHERE sv.event_type = 'pageview')          AS pageviews,
      COUNT(*)  FILTER (WHERE sv.event_type = 'unique_visit')      AS unique_visits
    FROM store_visits sv
    WHERE sv.store_id    = p_store_id
      AND sv.visited_date_sp BETWEEN p_start AND p_end
    GROUP BY sv.visited_date_sp
    ORDER BY sv.visited_date_sp ASC;

END;
$$;

COMMENT ON FUNCTION get_store_visit_stats(UUID, DATE, DATE) IS
  'Retorna visitantes únicos e visualizações de página por dia para uma loja. '
  'Datas são retornadas no fuso America/Sao_Paulo (coluna visited_date_sp). '
  'Validação de posse: apenas o proprietário da loja pode consultar seus dados. '
  'Usuários não autenticados recebem exceção de acesso negado. '
  'Período máximo: 365 dias.';


-- ============================================================
-- PERMISSÕES DA FUNÇÃO RPC
-- Garante que usuários autenticados podem chamar a função.
-- A validação interna de posse (store_id = auth.uid()) protege
-- contra acesso indevido a dados de outras lojas.
-- ============================================================
REVOKE ALL ON FUNCTION get_store_visit_stats(UUID, DATE, DATE) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION get_store_visit_stats(UUID, DATE, DATE) TO authenticated;


-- ============================================================
-- VALIDAÇÃO PÓS-CRIAÇÃO
-- ============================================================

DO $$
DECLARE
  v_tbl_ok        BOOLEAN;
  v_rls_ok        BOOLEAN;
  v_policy_count  INTEGER;
  v_idx_count     INTEGER;
  v_fn_ok         BOOLEAN;
  v_col_gen_ok    BOOLEAN;
  v_constraint_ok BOOLEAN;
BEGIN
  -- Tabela criada?
  SELECT EXISTS(
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'store_visits'
  ) INTO v_tbl_ok;

  -- RLS habilitado?
  SELECT rowsecurity INTO v_rls_ok
  FROM pg_tables
  WHERE tablename = 'store_visits' AND schemaname = 'public';

  -- Quantas policies foram criadas?
  SELECT COUNT(*) INTO v_policy_count
  FROM pg_policies
  WHERE tablename = 'store_visits' AND schemaname = 'public';

  -- Quantos índices foram criados?
  SELECT COUNT(*) INTO v_idx_count
  FROM pg_indexes
  WHERE tablename = 'store_visits' AND schemaname = 'public';

  -- Função RPC existe?
  SELECT EXISTS(
    SELECT 1 FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'get_store_visit_stats'
  ) INTO v_fn_ok;

  -- Coluna gerada visited_date_sp existe?
  SELECT EXISTS(
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name   = 'store_visits'
      AND column_name  = 'visited_date_sp'
      AND is_generated = 'ALWAYS'
  ) INTO v_col_gen_ok;

  -- Constraint UNIQUE existe?
  -- O índice único parcial aparece em pg_indexes, não em
  -- information_schema.table_constraints (pois é um índice, não um constraint).
  SELECT EXISTS(
    SELECT 1 FROM pg_indexes
    WHERE schemaname = 'public'
      AND tablename  = 'store_visits'
      AND indexname  = 'uix_sv_unique_visit_per_day'
  ) INTO v_constraint_ok;

  RAISE NOTICE '=========================================';
  RAISE NOTICE '=== VALIDAÇÃO: store_visits           ===';
  RAISE NOTICE '=========================================';
  RAISE NOTICE 'Tabela store_visits criada : %', CASE WHEN v_tbl_ok        THEN '✅' ELSE '❌ FALHA' END;
  RAISE NOTICE 'RLS habilitado             : %', CASE WHEN v_rls_ok        THEN '✅' ELSE '❌ FALHA' END;
  RAISE NOTICE 'Policies criadas           : % (esperado: 1)', v_policy_count;
  RAISE NOTICE 'Índices criados            : % (esperado: 6)', v_idx_count;
  RAISE NOTICE 'RPC get_store_visit_stats  : %', CASE WHEN v_fn_ok         THEN '✅' ELSE '❌ FALHA' END;
  RAISE NOTICE 'Coluna gerada visited_date_sp : %', CASE WHEN v_col_gen_ok THEN '✅' ELSE '❌ FALHA' END;
  RAISE NOTICE 'Índice único parcial (unique_visit) : %', CASE WHEN v_constraint_ok THEN '✅' ELSE '❌ FALHA' END;
  RAISE NOTICE '=========================================';
  RAISE NOTICE 'IMPORTANTE: Nenhuma tabela existente foi alterada.';
  RAISE NOTICE 'INSERT direto bloqueado (sem policy pública).';
  RAISE NOTICE 'Gravação exclusiva via Edge Function (service_role).';
  RAISE NOTICE '=========================================';

  -- Levanta erro se algo crítico falhou
  IF NOT v_tbl_ok OR NOT v_rls_ok OR NOT v_fn_ok OR NOT v_col_gen_ok OR NOT v_constraint_ok THEN
    RAISE EXCEPTION 'Migration incompleta. Verifique os itens marcados com ❌ acima.';
  END IF;
END $$;
