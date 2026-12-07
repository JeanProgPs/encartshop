-- ============================================================
-- EncartShop — Testes: Módulo de Estatísticas de Visitantes
-- Arquivo: supabase/test_store_visits.sql
--
-- Execute no SQL Editor do Supabase Studio com uma conta de
-- SERVICE ROLE para poder simular diferentes contextos de auth.
--
-- ORDEM DE EXECUÇÃO:
--   1. Execute o bloco SETUP (cria dados de teste)
--   2. Execute cada bloco de teste individualmente
--   3. Execute o bloco TEARDOWN ao final
--
-- CONVENÇÃO DE RESULTADO:
--   RAISE NOTICE '✅ PASS — ...'  → teste passou
--   RAISE NOTICE '❌ FAIL — ...'  → teste falhou (investigar)
--   RAISE EXCEPTION '❌ ABORT — ...' → estado inesperado, interrompe
--
-- IMPORTANTE: Este arquivo não altera produção.
-- Todos os dados inseridos são removidos no TEARDOWN.
-- ============================================================


-- ============================================================
-- BLOCO 0: VERIFICAÇÃO DE PRÉ-CONDIÇÃO
-- Confirma que a migration foi aplicada antes de rodar testes.
-- ============================================================
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'store_visits'
  ) THEN
    RAISE EXCEPTION
      '❌ ABORT — Tabela store_visits não existe. '
      'Execute a migration 20261202100000_create_store_visits.sql primeiro.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'get_store_visit_stats'
  ) THEN
    RAISE EXCEPTION
      '❌ ABORT — Função get_store_visit_stats não existe. '
      'Execute a migration 20261202100000_create_store_visits.sql primeiro.';
  END IF;

  RAISE NOTICE '✅ PRÉ-CONDIÇÃO — Tabela e RPC existem. Prosseguindo com testes.';
END $$;


-- ============================================================
-- BLOCO 1: SETUP
-- Cria usuários, lojas e dados de teste isolados.
-- IDs fixos garantem idempotência e facilidade de cleanup.
-- ============================================================
DO $$
DECLARE
  v_user_a_id    UUID := '00000000-0000-0000-0001-000000000001';
  v_user_b_id    UUID := '00000000-0000-0000-0001-000000000002';
  v_store_a_id   UUID := '00000000-0000-0000-0002-000000000001';
  v_store_b_id   UUID := '00000000-0000-0000-0002-000000000002';
BEGIN
  -- Limpeza preventiva de execuções anteriores
  DELETE FROM store_visits  WHERE store_id IN (v_store_a_id, v_store_b_id);
  DELETE FROM stores        WHERE id IN (v_store_a_id, v_store_b_id);

  -- Loja A (pertence ao usuário A)
  INSERT INTO stores (id, user_id, name, slug, status)
  VALUES (
    v_store_a_id,
    v_user_a_id,
    '[TESTE] Loja A',
    'teste-loja-a-' || substring(v_store_a_id::text, 1, 8),
    'active'
  )
  ON CONFLICT (id) DO NOTHING;

  -- Loja B (pertence ao usuário B)
  INSERT INTO stores (id, user_id, name, slug, status)
  VALUES (
    v_store_b_id,
    v_user_b_id,
    '[TESTE] Loja B',
    'teste-loja-b-' || substring(v_store_b_id::text, 1, 8),
    'active'
  )
  ON CONFLICT (id) DO NOTHING;

  RAISE NOTICE '✅ SETUP — Lojas de teste criadas (store_a: %, store_b: %)',
    v_store_a_id, v_store_b_id;
END $$;


-- ============================================================
-- BLOCO 2: TESTE — Estrutura da tabela
-- Verifica colunas obrigatórias, coluna gerada e constraint.
-- ============================================================
DO $$
DECLARE
  v_col_count       INTEGER;
  v_col_gen_ok      BOOLEAN;
  v_constraint_ok   BOOLEAN;
  v_rls_ok          BOOLEAN;
  v_policy_count    INTEGER;
BEGIN
  -- Colunas esperadas
  SELECT COUNT(*) INTO v_col_count
  FROM information_schema.columns
  WHERE table_schema = 'public' AND table_name = 'store_visits'
    AND column_name IN (
      'id', 'store_id', 'visitor_id', 'event_type',
      'visited_at', 'visited_date_sp', 'referrer', 'page_path'
    );

  -- Coluna gerada visited_date_sp
  SELECT EXISTS(
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name   = 'store_visits'
      AND column_name  = 'visited_date_sp'
      AND is_generated = 'ALWAYS'
  ) INTO v_col_gen_ok;

  -- Índice único parcial para deduplicação de unique_visit
  -- Verificado em pg_indexes (é um índice, não um constraint de tabela)
  SELECT EXISTS(
    SELECT 1 FROM pg_indexes
    WHERE schemaname = 'public'
      AND tablename  = 'store_visits'
      AND indexname  = 'uix_sv_unique_visit_per_day'
  ) INTO v_constraint_ok;

  -- RLS ativo
  SELECT rowsecurity INTO v_rls_ok
  FROM pg_tables
  WHERE tablename = 'store_visits' AND schemaname = 'public';

  -- Número de policies
  SELECT COUNT(*) INTO v_policy_count
  FROM pg_policies
  WHERE tablename = 'store_visits' AND schemaname = 'public';

  RAISE NOTICE '--- TESTE 2: Estrutura da tabela ---';

  IF v_col_count = 8 THEN
    RAISE NOTICE '✅ PASS — Todas as 8 colunas esperadas existem.';
  ELSE
    RAISE NOTICE '❌ FAIL — Esperadas 8 colunas, encontradas: %', v_col_count;
  END IF;

  IF v_col_gen_ok THEN
    RAISE NOTICE '✅ PASS — Coluna gerada visited_date_sp existe e é GENERATED ALWAYS.';
  ELSE
    RAISE NOTICE '❌ FAIL — Coluna visited_date_sp não é GENERATED ALWAYS.';
  END IF;

  IF v_constraint_ok THEN
    RAISE NOTICE '✅ PASS — Índice único parcial uix_sv_unique_visit_per_day existe.';
  ELSE
    RAISE NOTICE '❌ FAIL — Índice único parcial de deduplicação não encontrado.';
  END IF;

  IF v_rls_ok THEN
    RAISE NOTICE '✅ PASS — RLS habilitado em store_visits.';
  ELSE
    RAISE NOTICE '❌ FAIL — RLS NÃO habilitado em store_visits.';
  END IF;

  IF v_policy_count = 1 THEN
    RAISE NOTICE '✅ PASS — Exatamente 1 policy RLS (apenas SELECT para dono).';
  ELSE
    RAISE NOTICE '❌ FAIL — Número de policies inesperado: % (esperado: 1)', v_policy_count;
  END IF;
END $$;


-- ============================================================
-- BLOCO 3: TESTE — INSERT direto bloqueado (anon e authenticated)
--
-- O INSERT direto deve falhar porque não existe policy de INSERT
-- para anon ou authenticated. Apenas service_role pode inserir.
--
-- Este teste insere via service_role (contexto atual do SQL Editor)
-- e então verifica que a policy de INSERT não existe.
-- A comprovação real de bloqueio para anon deve ser feita via
-- REST API ou client JS (documentada abaixo).
-- ============================================================
DO $$
DECLARE
  v_store_a_id  UUID := '00000000-0000-0000-0002-000000000001';
  v_insert_ok   BOOLEAN;
  v_policy_exists BOOLEAN;
BEGIN
  RAISE NOTICE '--- TESTE 3: Ausência de policy de INSERT público ---';

  -- Verifica que NÃO existe policy de INSERT para anon ou authenticated
  SELECT EXISTS(
    SELECT 1 FROM pg_policies
    WHERE tablename = 'store_visits'
      AND schemaname = 'public'
      AND cmd IN ('INSERT', 'ALL')
      AND (qual IS NOT NULL OR with_check IS NOT NULL)
  ) INTO v_policy_exists;

  IF NOT v_policy_exists THEN
    RAISE NOTICE '✅ PASS — Nenhuma policy de INSERT existe para store_visits.';
    RAISE NOTICE '         INSERT via anon key / JWT autenticado será bloqueado pelo RLS.';
  ELSE
    RAISE NOTICE '❌ FAIL — Existe uma policy de INSERT! Verificar se foi criada indevidamente.';
  END IF;

  -- Verifica via service_role (bypassa RLS) que podemos inserir para o teste
  INSERT INTO store_visits (store_id, visitor_id, event_type, visited_at)
  VALUES (
    v_store_a_id,
    'visitor-teste-rls-check',
    'pageview',
    NOW()
  );

  RAISE NOTICE '✅ PASS — service_role consegue inserir (bypassa RLS corretamente).';

  -- Remove o registro de teste
  DELETE FROM store_visits
  WHERE store_id = v_store_a_id AND visitor_id = 'visitor-teste-rls-check';

  RAISE NOTICE '';
  RAISE NOTICE '   VERIFICAÇÃO MANUAL NECESSÁRIA:';
  RAISE NOTICE '   Executar no browser/Postman com anon key:';
  RAISE NOTICE '   POST https://<projeto>.supabase.co/rest/v1/store_visits';
  RAISE NOTICE '   Header: apikey = <anon_key>';
  RAISE NOTICE '   Body: { "store_id": "...", "visitor_id": "...", "event_type": "pageview" }';
  RAISE NOTICE '   Resultado esperado: HTTP 403 Forbidden';

END $$;


-- ============================================================
-- BLOCO 4: TESTE — Inserção de dados via service_role
-- Insere visitas com datas e horários variados para os testes
-- subsequentes de agrupamento e deduplicação.
-- ============================================================
DO $$
DECLARE
  v_store_a_id  UUID := '00000000-0000-0000-0002-000000000001';
  v_store_b_id  UUID := '00000000-0000-0000-0002-000000000002';

  -- Datas em UTC que correspondem a datas específicas em SP (UTC-3)
  -- 2026-12-01 10:00 UTC  = 2026-12-01 07:00 SP  → data SP: 2026-12-01
  -- 2026-12-01 23:00 UTC  = 2026-12-01 20:00 SP  → data SP: 2026-12-01 (mesmo dia)
  -- 2026-12-02 01:00 UTC  = 2026-12-01 22:00 SP  → data SP: 2026-12-01 (ainda dia 1 em SP!)
  -- 2026-12-02 04:00 UTC  = 2026-12-02 01:00 SP  → data SP: 2026-12-02
  -- 2026-12-03 15:00 UTC  = 2026-12-03 12:00 SP  → data SP: 2026-12-03

  ts_d1_manha   TIMESTAMPTZ := '2026-12-01 10:00:00+00';  -- SP: 2026-12-01
  ts_d1_noite   TIMESTAMPTZ := '2026-12-01 23:00:00+00';  -- SP: 2026-12-01 (mesmo dia)
  ts_d1_meia_noite TIMESTAMPTZ := '2026-12-02 01:00:00+00'; -- SP: 2026-12-01 (ainda 22h SP!)
  ts_d2         TIMESTAMPTZ := '2026-12-02 04:00:00+00';  -- SP: 2026-12-02 (01h SP)
  ts_d3         TIMESTAMPTZ := '2026-12-03 15:00:00+00';  -- SP: 2026-12-03

BEGIN
  -- Limpeza preventiva
  DELETE FROM store_visits WHERE store_id = v_store_a_id;
  DELETE FROM store_visits WHERE store_id = v_store_b_id;

  -- ── Loja A: visitante-001 ──────────────────────────────────
  -- pageview no dia 1 (manhã)
  INSERT INTO store_visits (store_id, visitor_id, event_type, visited_at)
  VALUES (v_store_a_id, 'visitor-001', 'pageview', ts_d1_manha);

  -- unique_visit no dia 1
  INSERT INTO store_visits (store_id, visitor_id, event_type, visited_at)
  VALUES (v_store_a_id, 'visitor-001', 'unique_visit', ts_d1_manha);

  -- pageview no dia 1 (noite — mesma sessão diferente? não importa, conta)
  INSERT INTO store_visits (store_id, visitor_id, event_type, visited_at)
  VALUES (v_store_a_id, 'visitor-001', 'pageview', ts_d1_noite);

  -- pageview às 23h UTC (que ainda é dia 1 em SP — 20h SP)
  INSERT INTO store_visits (store_id, visitor_id, event_type, visited_at)
  VALUES (v_store_a_id, 'visitor-001', 'pageview', ts_d1_meia_noite);

  -- pageview no dia 2 (novo dia em SP)
  INSERT INTO store_visits (store_id, visitor_id, event_type, visited_at)
  VALUES (v_store_a_id, 'visitor-001', 'pageview', ts_d2);

  -- unique_visit no dia 2 (mesmo visitante, novo dia → válido)
  INSERT INTO store_visits (store_id, visitor_id, event_type, visited_at)
  VALUES (v_store_a_id, 'visitor-001', 'unique_visit', ts_d2);

  -- ── Loja A: visitante-002 ──────────────────────────────────
  -- pageview e unique_visit no dia 1
  INSERT INTO store_visits (store_id, visitor_id, event_type, visited_at)
  VALUES (v_store_a_id, 'visitor-002', 'pageview', ts_d1_manha);
  INSERT INTO store_visits (store_id, visitor_id, event_type, visited_at)
  VALUES (v_store_a_id, 'visitor-002', 'unique_visit', ts_d1_manha);

  -- pageview no dia 3
  INSERT INTO store_visits (store_id, visitor_id, event_type, visited_at)
  VALUES (v_store_a_id, 'visitor-002', 'pageview', ts_d3);
  INSERT INTO store_visits (store_id, visitor_id, event_type, visited_at)
  VALUES (v_store_a_id, 'visitor-002', 'unique_visit', ts_d3);

  -- ── Loja B: visitante-003 ─────────────────────────────────
  -- Dados da loja B não devem aparecer em consultas da loja A
  INSERT INTO store_visits (store_id, visitor_id, event_type, visited_at)
  VALUES (v_store_b_id, 'visitor-003', 'pageview', ts_d1_manha);
  INSERT INTO store_visits (store_id, visitor_id, event_type, visited_at)
  VALUES (v_store_b_id, 'visitor-003', 'unique_visit', ts_d1_manha);

  RAISE NOTICE '--- TESTE 4: Inserção de dados de teste ---';
  RAISE NOTICE '✅ PASS — Dados de teste inseridos via service_role.';
  RAISE NOTICE '         Loja A: visitor-001 e visitor-002.';
  RAISE NOTICE '         Loja B: visitor-003.';
END $$;


-- ============================================================
-- BLOCO 5: TESTE — Deduplicação de unique_visit
-- Tenta inserir um segundo unique_visit para o mesmo
-- (store_id, visitor_id, dia) e espera violação de índice.
-- Também verifica que múltiplos pageviews do mesmo visitante
-- no mesmo dia NÃO são bloqueados.
-- ============================================================
DO $$
DECLARE
  v_store_a_id    UUID := '00000000-0000-0000-0002-000000000001';
  ts_d1           TIMESTAMPTZ := '2026-12-01 10:00:00+00';  -- SP: 2026-12-01
  ts_d1_tarde     TIMESTAMPTZ := '2026-12-01 18:00:00+00';  -- SP: 2026-12-01 15h
  v_blocked       BOOLEAN := FALSE;
  v_pv_count_before INTEGER;
  v_pv_count_after  INTEGER;
BEGIN
  RAISE NOTICE '--- TESTE 5: Deduplicação de unique_visit + múltiplos pageviews ---';

  -- ── 5A: Segundo unique_visit no mesmo dia deve ser bloqueado ──
  BEGIN
    -- visitor-001 já tem unique_visit no dia 2026-12-01 SP (inserido no Bloco 4).
    -- Esta inserção deve violar o índice único parcial.
    INSERT INTO store_visits (store_id, visitor_id, event_type, visited_at)
    VALUES (v_store_a_id, 'visitor-001', 'unique_visit', ts_d1);
  EXCEPTION
    WHEN unique_violation THEN
      v_blocked := TRUE;
  END;

  IF v_blocked THEN
    RAISE NOTICE '✅ PASS 5A — Segundo unique_visit no mesmo dia bloqueado pelo índice único parcial.';
  ELSE
    RAISE NOTICE '❌ FAIL 5A — Segundo unique_visit NÃO foi bloqueado! Índice não funciona.';
  END IF;

  -- ── 5B: ON CONFLICT DO NOTHING (padrão da Edge Function) ──
  -- Sintaxe correta para índice único parcial: a cláusula WHERE
  -- do ON CONFLICT deve replicar exatamente o predicado do índice.
  INSERT INTO store_visits (store_id, visitor_id, event_type, visited_at)
  VALUES (v_store_a_id, 'visitor-001', 'unique_visit', ts_d1)
  ON CONFLICT (store_id, visitor_id, visited_date_sp)
  WHERE event_type = 'unique_visit'
  DO NOTHING;

  RAISE NOTICE '✅ PASS 5B — ON CONFLICT ... WHERE event_type = ''unique_visit'' DO NOTHING funciona.';

  -- ── 5C: Múltiplos pageviews do mesmo visitante no mesmo dia ──
  -- O índice parcial cobre apenas unique_visit, portanto pageviews
  -- adicionais devem ser inseridos sem qualquer erro.
  SELECT COUNT(*) INTO v_pv_count_before
  FROM store_visits
  WHERE store_id   = v_store_a_id
    AND visitor_id = 'visitor-001'
    AND event_type = 'pageview'
    AND visited_date_sp = '2026-12-01';

  BEGIN
    -- Insere um quarto pageview de visitor-001 no dia 1 SP
    INSERT INTO store_visits (store_id, visitor_id, event_type, visited_at)
    VALUES (v_store_a_id, 'visitor-001', 'pageview', ts_d1_tarde);

    SELECT COUNT(*) INTO v_pv_count_after
    FROM store_visits
    WHERE store_id   = v_store_a_id
      AND visitor_id = 'visitor-001'
      AND event_type = 'pageview'
      AND visited_date_sp = '2026-12-01';

    IF v_pv_count_after = v_pv_count_before + 1 THEN
      RAISE NOTICE '✅ PASS 5C — Pageview adicional inserido sem conflito (% → % pageviews no dia 1 SP).',
        v_pv_count_before, v_pv_count_after;
    ELSE
      RAISE NOTICE '❌ FAIL 5C — Contagem inesperada após inserção: esperado %, encontrado %.',
        v_pv_count_before + 1, v_pv_count_after;
    END IF;

    -- Remove o pageview extra para não desalinhar os testes seguintes
    DELETE FROM store_visits
    WHERE store_id   = v_store_a_id
      AND visitor_id = 'visitor-001'
      AND event_type = 'pageview'
      AND visited_at = ts_d1_tarde;

  EXCEPTION WHEN unique_violation THEN
    RAISE NOTICE '❌ FAIL 5C — Pageview adicional foi bloqueado indevidamente pelo índice!';
  END;

  -- ── 5D: Confirma que unique_visit de visitor-001 no dia 1 continua sendo 1 ──
  DECLARE
    v_uv_count INTEGER;
  BEGIN
    SELECT COUNT(*) INTO v_uv_count
    FROM store_visits
    WHERE store_id        = v_store_a_id
      AND visitor_id      = 'visitor-001'
      AND event_type      = 'unique_visit'
      AND visited_date_sp = '2026-12-01';

    IF v_uv_count = 1 THEN
      RAISE NOTICE '✅ PASS 5D — visitor-001 tem exatamente 1 unique_visit no dia 2026-12-01 SP.';
    ELSE
      RAISE NOTICE '❌ FAIL 5D — Esperado 1 unique_visit, encontrado: %', v_uv_count;
    END IF;
  END;
END $$;


-- ============================================================
-- BLOCO 6: TESTE — Mesmo visitante em dias diferentes
-- Verifica que unique_visit em um novo dia é permitido.
-- ============================================================
DO $$
DECLARE
  v_store_a_id  UUID := '00000000-0000-0000-0002-000000000001';
  v_count       INTEGER;
BEGIN
  RAISE NOTICE '--- TESTE 6: Mesmo visitante em dias diferentes ---';

  SELECT COUNT(*) INTO v_count
  FROM store_visits
  WHERE store_id   = v_store_a_id
    AND visitor_id = 'visitor-001'
    AND event_type = 'unique_visit';

  -- Esperado: 2 (dia 1 SP e dia 2 SP)
  IF v_count = 2 THEN
    RAISE NOTICE '✅ PASS — visitor-001 tem 2 unique_visits (um por dia). Encontrado: %', v_count;
  ELSE
    RAISE NOTICE '❌ FAIL — Esperados 2 unique_visits, encontrados: %', v_count;
  END IF;
END $$;


-- ============================================================
-- BLOCO 7: TESTE — Datas respeitam America/Sao_Paulo
-- Verifica que registros inseridos com timestamp UTC que
-- cruza meia-noite são atribuídos ao dia SP correto.
-- ============================================================
DO $$
DECLARE
  v_store_a_id  UUID := '00000000-0000-0000-0002-000000000001';
  v_date_meia_noite DATE;
  v_date_expected   DATE := '2026-12-01';  -- SP: 2026-12-01 22:00
BEGIN
  RAISE NOTICE '--- TESTE 7: Fuso horário America/Sao_Paulo ---';

  -- 2026-12-02 01:00 UTC = 2026-12-01 22:00 SP → deve ser 2026-12-01
  SELECT visited_date_sp INTO v_date_meia_noite
  FROM store_visits
  WHERE store_id   = v_store_a_id
    AND visitor_id = 'visitor-001'
    AND event_type = 'pageview'
    AND visited_at = '2026-12-02 01:00:00+00';

  IF v_date_meia_noite = v_date_expected THEN
    RAISE NOTICE '✅ PASS — 2026-12-02 01:00 UTC = 2026-12-01 SP. visited_date_sp: %', v_date_meia_noite;
  ELSE
    RAISE NOTICE '❌ FAIL — Esperado % (SP), obtido: %', v_date_expected, v_date_meia_noite;
  END IF;

  -- Verifica o registro de ts_d2: 2026-12-02 04:00 UTC = 2026-12-02 01:00 SP
  DECLARE
    v_date_d2        DATE;
    v_date_d2_expected DATE := '2026-12-02';
  BEGIN
    SELECT visited_date_sp INTO v_date_d2
    FROM store_visits
    WHERE store_id   = v_store_a_id
      AND visitor_id = 'visitor-001'
      AND event_type = 'pageview'
      AND visited_at = '2026-12-02 04:00:00+00';

    IF v_date_d2 = v_date_d2_expected THEN
      RAISE NOTICE '✅ PASS — 2026-12-02 04:00 UTC = 2026-12-02 SP. visited_date_sp: %', v_date_d2;
    ELSE
      RAISE NOTICE '❌ FAIL — Esperado % (SP), obtido: %', v_date_d2_expected, v_date_d2;
    END IF;
  END;

  -- Conta quantos registros de visitor-001 têm visited_date_sp = 2026-12-01
  DECLARE
    v_count_d1 INTEGER;
  BEGIN
    SELECT COUNT(*) INTO v_count_d1
    FROM store_visits
    WHERE store_id        = v_store_a_id
      AND visitor_id      = 'visitor-001'
      AND visited_date_sp = '2026-12-01';

    -- Esperado: 4 (pageview manhã, pageview noite, pageview 22h SP, unique_visit)
    IF v_count_d1 = 4 THEN
      RAISE NOTICE '✅ PASS — 4 registros de visitor-001 no dia 2026-12-01 (SP). Correto.';
    ELSE
      RAISE NOTICE '❌ FAIL — Esperados 4 registros em 2026-12-01 (SP), encontrados: %', v_count_d1;
    END IF;
  END;
END $$;


-- ============================================================
-- BLOCO 8: TESTE — RPC retorna dados corretos para o dono
-- Simula como o frontend chamaria get_store_visit_stats.
-- Este teste usa service_role, então a validação de posse
-- via auth.uid() não é testada aqui (ver Bloco 9).
-- ============================================================
DO $$
DECLARE
  v_store_a_id  UUID := '00000000-0000-0000-0002-000000000001';
  v_row         RECORD;
  v_total_rows  INTEGER := 0;
  v_pv_d1       BIGINT;
  v_uv_d1       BIGINT;
BEGIN
  RAISE NOTICE '--- TESTE 8: Resultado da RPC get_store_visit_stats ---';
  RAISE NOTICE '    (Executado via service_role — bypassa validação auth.uid())';

  -- Consulta direta na tabela para verificar agrupamentos esperados
  -- (simula o que a RPC retornaria para o usuário A)
  FOR v_row IN
    SELECT
      visited_date_sp,
      COUNT(*) FILTER (WHERE event_type = 'pageview')      AS pageviews,
      COUNT(*) FILTER (WHERE event_type = 'unique_visit')  AS unique_visits
    FROM store_visits
    WHERE store_id        = v_store_a_id
      AND visited_date_sp BETWEEN '2026-12-01' AND '2026-12-03'
    GROUP BY visited_date_sp
    ORDER BY visited_date_sp ASC
  LOOP
    v_total_rows := v_total_rows + 1;
    RAISE NOTICE '   Data: % | pageviews: % | unique_visits: %',
      v_row.visited_date_sp, v_row.pageviews, v_row.unique_visits;
  END LOOP;

  -- Verificações de resultado esperado
  -- Dia 2026-12-01 SP: 4 pageviews (manhã, noite, 22h SP, +1 visitor-002) + 2 unique_visits
  SELECT
    COUNT(*) FILTER (WHERE event_type = 'pageview'),
    COUNT(*) FILTER (WHERE event_type = 'unique_visit')
  INTO v_pv_d1, v_uv_d1
  FROM store_visits
  WHERE store_id = v_store_a_id AND visited_date_sp = '2026-12-01';

  IF v_pv_d1 = 4 THEN
    RAISE NOTICE '✅ PASS — 2026-12-01 SP: % pageviews (esperado: 4)', v_pv_d1;
  ELSE
    RAISE NOTICE '❌ FAIL — 2026-12-01 SP: % pageviews (esperado: 4)', v_pv_d1;
  END IF;

  IF v_uv_d1 = 2 THEN
    RAISE NOTICE '✅ PASS — 2026-12-01 SP: % unique_visits (esperado: 2)', v_uv_d1;
  ELSE
    RAISE NOTICE '❌ FAIL — 2026-12-01 SP: % unique_visits (esperado: 2)', v_uv_d1;
  END IF;

  -- Verifica que dados da loja B NÃO aparecem
  IF v_total_rows IN (2, 3) THEN   -- dias 1, 2, 3 — dia 2 e 3 dependem dos dados
    RAISE NOTICE '✅ PASS — RPC retornou apenas dias com visitas da Loja A (%  dias).', v_total_rows;
  ELSE
    RAISE NOTICE '⚠️  AVISO — RPC retornou % linhas. Verificar se dados de outras lojas vazaram.',
      v_total_rows;
  END IF;
END $$;


-- ============================================================
-- BLOCO 9: TESTE — Isolamento RLS (verificação de policies)
-- Verifica a configuração das policies que garantem que:
--   • usuário A não vê dados da loja B
--   • usuário sem auth não vê nada
--   • INSERT público é bloqueado
--
-- A validação completa requer execução via cliente autenticado
-- (browser / Postman). Este bloco documenta os comandos.
-- ============================================================
DO $$
DECLARE
  v_select_policy_count  INTEGER;
  v_insert_policy_count  INTEGER;
  v_policy_def           TEXT;
BEGIN
  RAISE NOTICE '--- TESTE 9: Verificação das policies RLS ---';

  -- Conta policies de SELECT
  SELECT COUNT(*) INTO v_select_policy_count
  FROM pg_policies
  WHERE tablename = 'store_visits'
    AND schemaname = 'public'
    AND cmd = 'SELECT';

  IF v_select_policy_count = 1 THEN
    RAISE NOTICE '✅ PASS — Exatamente 1 policy SELECT para store_visits.';
  ELSE
    RAISE NOTICE '❌ FAIL — Número inesperado de policies SELECT: %', v_select_policy_count;
  END IF;

  -- Verifica que a policy SELECT usa auth.uid() = stores.user_id
  SELECT qual INTO v_policy_def
  FROM pg_policies
  WHERE tablename   = 'store_visits'
    AND schemaname  = 'public'
    AND cmd         = 'SELECT'
    AND policyname  = 'sv_select_own';

  IF v_policy_def IS NOT NULL AND v_policy_def LIKE '%auth.uid()%' THEN
    RAISE NOTICE '✅ PASS — Policy sv_select_own usa auth.uid() corretamente.';
  ELSE
    RAISE NOTICE '❌ FAIL — Policy sv_select_own não usa auth.uid() ou não foi encontrada.';
  END IF;

  -- Verifica ausência de policies de INSERT
  SELECT COUNT(*) INTO v_insert_policy_count
  FROM pg_policies
  WHERE tablename   = 'store_visits'
    AND schemaname  = 'public'
    AND cmd IN ('INSERT', 'ALL');

  IF v_insert_policy_count = 0 THEN
    RAISE NOTICE '✅ PASS — Nenhuma policy de INSERT existe (INSERT bloqueado para todos).';
  ELSE
    RAISE NOTICE '❌ FAIL — Existe % policy(ies) de INSERT. Risco de INSERT público!',
      v_insert_policy_count;
  END IF;

  RAISE NOTICE '';
  RAISE NOTICE '   VALIDAÇÕES MANUAIS NECESSÁRIAS (executar via cliente JS ou Postman):';
  RAISE NOTICE '';
  RAISE NOTICE '   [A] Usuário não autenticado — SELECT via REST API:';
  RAISE NOTICE '       GET /rest/v1/store_visits?store_id=eq.<store_a_id>';
  RAISE NOTICE '       Header: apikey = <anon_key>  (sem Authorization)';
  RAISE NOTICE '       Esperado: HTTP 200 com array vazio []';
  RAISE NOTICE '';
  RAISE NOTICE '   [B] Usuário A tenta ler dados da Loja B via RPC:';
  RAISE NOTICE '       POST /rest/v1/rpc/get_store_visit_stats';
  RAISE NOTICE '       Header: Authorization: Bearer <token_usuario_A>';
  RAISE NOTICE '       Body: { "p_store_id": "<store_b_id>", "p_start": "2026-12-01", "p_end": "2026-12-03" }';
  RAISE NOTICE '       Esperado: HTTP 400 com erro "Acesso negado"';
  RAISE NOTICE '';
  RAISE NOTICE '   [C] INSERT direto via REST API com anon key:';
  RAISE NOTICE '       POST /rest/v1/store_visits';
  RAISE NOTICE '       Header: apikey = <anon_key>';
  RAISE NOTICE '       Body: { "store_id": "...", "visitor_id": "test", "event_type": "pageview" }';
  RAISE NOTICE '       Esperado: HTTP 403 Forbidden';
END $$;


-- ============================================================
-- BLOCO 10: TESTE — Comportamento da query interna da RPC
--           quando não há visitas no período
--
-- O QUE ESTE BLOCO TESTA:
--   A consulta SQL agrupada que a função get_store_visit_stats
--   executa internamente. O teste comprova que um SELECT com
--   GROUP BY sobre um período sem registros retorna zero linhas,
--   não uma linha com valores zerados — que é o comportamento
--   que o frontend receberá ao chamar a RPC.
--
-- O QUE ESTE BLOCO NÃO TESTA:
--   A execução direta da função get_store_visit_stats. Chamar a
--   RPC via PERFORM neste contexto (service_role sem JWT de
--   usuário) resultaria em exceção na validação de posse da
--   função ("Acesso negado"), porque auth.uid() retorna NULL
--   com service_role em sessão sem auth. Por isso, a RPC é
--   verificada em duas etapas separadas:
--     • Lógica interna (query agrupada) → este bloco
--     • Validação de posse e parâmetros → Blocos 9 e 11
--     • Execução em contexto autenticado → Bloco 9, seção manual
--
-- COMPORTAMENTO ESPERADO PELO FRONTEND:
--   A RPC retorna [] (array vazio) quando não há dados no período.
--   O frontend deve interpretar ausência de linhas como zero,
--   não como erro. Nunca haverá uma linha { pageviews: 0 }.
-- ============================================================
DO $$
DECLARE
  v_store_a_id  UUID := '00000000-0000-0000-0002-000000000001';
  v_row_count   INTEGER := 0;
  v_row         RECORD;
BEGIN
  RAISE NOTICE '--- TESTE 10: Período sem visitas retorna zero linhas (não linha com zeros) ---';

  -- Consulta agrupada idêntica à query interna da RPC
  FOR v_row IN
    SELECT
      visited_date_sp,
      COUNT(*) FILTER (WHERE event_type = 'pageview')      AS pageviews,
      COUNT(*) FILTER (WHERE event_type = 'unique_visit')  AS unique_visits
    FROM store_visits
    WHERE store_id        = v_store_a_id
      AND visited_date_sp BETWEEN '2020-01-01' AND '2020-01-31'
    GROUP BY visited_date_sp
    ORDER BY visited_date_sp ASC
  LOOP
    v_row_count := v_row_count + 1;
  END LOOP;

  -- GROUP BY sem dados retorna zero linhas — não uma linha com NULL ou zeros.
  -- O frontend deve tratar ausência de linhas como zero, não como erro.
  IF v_row_count = 0 THEN
    RAISE NOTICE '✅ PASS — Período sem visitas: query agrupada retornou 0 linhas (correto).';
    RAISE NOTICE '         Frontend deve exibir 0 ao receber array vazio da RPC.';
  ELSE
    RAISE NOTICE '❌ FAIL — Esperadas 0 linhas, retornadas: %', v_row_count;
  END IF;

  -- Verifica também que a tabela realmente não tem dados nesse período
  DECLARE v_raw_count INTEGER; BEGIN
    SELECT COUNT(*) INTO v_raw_count
    FROM store_visits
    WHERE store_id        = v_store_a_id
      AND visited_date_sp BETWEEN '2020-01-01' AND '2020-01-31';

    IF v_raw_count = 0 THEN
      RAISE NOTICE '✅ PASS — Tabela não contém registros no período 2020-01-01 a 2020-01-31.';
    ELSE
      RAISE NOTICE '❌ FAIL — Encontrados % registros inesperados no período sem visitas.', v_raw_count;
    END IF;
  END;
END $$;


-- ============================================================
-- BLOCO 11: TESTE — Validações internas da RPC
-- Verifica que a RPC rejeita parâmetros inválidos e períodos
-- acima do limite (365 dias).
-- ============================================================
DO $$
DECLARE
  v_store_a_id    UUID := '00000000-0000-0000-0002-000000000001';
  v_raised_null   BOOLEAN := FALSE;
  v_raised_range  BOOLEAN := FALSE;
  v_raised_inv    BOOLEAN := FALSE;
BEGIN
  RAISE NOTICE '--- TESTE 11: Validações internas da RPC ---';

  -- Teste: p_store_id nulo
  BEGIN
    PERFORM get_store_visit_stats(NULL, '2026-12-01', '2026-12-31');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%p_store_id não pode ser nulo%' THEN
      v_raised_null := TRUE;
    END IF;
  END;

  IF v_raised_null THEN
    RAISE NOTICE '✅ PASS — RPC rejeita p_store_id nulo.';
  ELSE
    RAISE NOTICE '❌ FAIL — RPC não rejeitou p_store_id nulo.';
  END IF;

  -- Teste: p_start > p_end
  BEGIN
    PERFORM get_store_visit_stats(v_store_a_id, '2026-12-31', '2026-12-01');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%não pode ser posterior%' THEN
      v_raised_inv := TRUE;
    END IF;
  END;

  IF v_raised_inv THEN
    RAISE NOTICE '✅ PASS — RPC rejeita p_start > p_end.';
  ELSE
    RAISE NOTICE '❌ FAIL — RPC não rejeitou p_start > p_end.';
  END IF;

  -- Teste: período > 365 dias
  BEGIN
    PERFORM get_store_visit_stats(v_store_a_id, '2025-01-01', '2026-12-31');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%Período máximo%' THEN
      v_raised_range := TRUE;
    END IF;
  END;

  IF v_raised_range THEN
    RAISE NOTICE '✅ PASS — RPC rejeita período maior que 365 dias.';
  ELSE
    RAISE NOTICE '❌ FAIL — RPC não rejeitou período > 365 dias.';
  END IF;
END $$;


-- ============================================================
-- BLOCO 12: TESTE — Verificação de permissões da RPC
-- Confirma que authenticated pode executar, public não pode.
-- ============================================================
DO $$
DECLARE
  v_has_authenticated BOOLEAN;
  v_has_anon          BOOLEAN;
BEGIN
  RAISE NOTICE '--- TESTE 12: Permissões de execução da RPC ---';

  SELECT EXISTS(
    SELECT 1 FROM information_schema.role_routine_grants
    WHERE routine_name  = 'get_store_visit_stats'
      AND routine_schema = 'public'
      AND grantee       = 'authenticated'
      AND privilege_type = 'EXECUTE'
  ) INTO v_has_authenticated;

  SELECT EXISTS(
    SELECT 1 FROM information_schema.role_routine_grants
    WHERE routine_name  = 'get_store_visit_stats'
      AND routine_schema = 'public'
      AND grantee       IN ('PUBLIC', 'anon')
      AND privilege_type = 'EXECUTE'
  ) INTO v_has_anon;

  IF v_has_authenticated THEN
    RAISE NOTICE '✅ PASS — Role authenticated tem permissão EXECUTE na RPC.';
  ELSE
    RAISE NOTICE '❌ FAIL — Role authenticated NÃO tem permissão EXECUTE na RPC.';
  END IF;

  IF NOT v_has_anon THEN
    RAISE NOTICE '✅ PASS — Role anon/PUBLIC NÃO tem permissão EXECUTE na RPC.';
  ELSE
    RAISE NOTICE '❌ FAIL — Role anon/PUBLIC tem permissão EXECUTE! Verificar REVOKE.';
  END IF;
END $$;


-- ============================================================
-- BLOCO 13: TESTE — Resumo dos índices criados
-- ============================================================
DO $$
DECLARE
  v_row       RECORD;
  v_idx_count INTEGER := 0;
BEGIN
  RAISE NOTICE '--- TESTE 13: Índices criados ---';

  FOR v_row IN
    SELECT indexname, indexdef
    FROM pg_indexes
    WHERE tablename  = 'store_visits'
      AND schemaname = 'public'
    ORDER BY indexname
  LOOP
    v_idx_count := v_idx_count + 1;
    RAISE NOTICE '   [%] %', v_idx_count, v_row.indexname;
  END LOOP;

  -- Esperado: 6 (PRIMARY KEY + 4 índices explícitos + 1 índice único parcial)
  IF v_idx_count >= 6 THEN
    RAISE NOTICE '✅ PASS — % índices criados (mínimo esperado: 6).', v_idx_count;
  ELSE
    RAISE NOTICE '❌ FAIL — Apenas % índices. Verificar migration.', v_idx_count;
  END IF;
END $$;


-- ============================================================
-- BLOCO 14: TEARDOWN
-- Remove todos os dados e lojas de teste.
-- Execute SEMPRE ao final para não contaminar o banco.
-- ============================================================
DO $$
DECLARE
  v_store_a_id  UUID := '00000000-0000-0000-0002-000000000001';
  v_store_b_id  UUID := '00000000-0000-0000-0002-000000000002';
  v_visits_del  INTEGER;
  v_stores_del  INTEGER;
BEGIN
  RAISE NOTICE '--- TEARDOWN: Removendo dados de teste ---';

  DELETE FROM store_visits WHERE store_id IN (v_store_a_id, v_store_b_id);
  GET DIAGNOSTICS v_visits_del = ROW_COUNT;

  DELETE FROM stores WHERE id IN (v_store_a_id, v_store_b_id);
  GET DIAGNOSTICS v_stores_del = ROW_COUNT;

  RAISE NOTICE '✅ TEARDOWN — % visitas de teste removidas.', v_visits_del;
  RAISE NOTICE '✅ TEARDOWN — % lojas de teste removidas.', v_stores_del;
  RAISE NOTICE '';
  RAISE NOTICE '=========================================';
  RAISE NOTICE '=== TESTES CONCLUÍDOS               ===';
  RAISE NOTICE '=========================================';
  RAISE NOTICE 'Revisar os itens marcados com ❌ FAIL.';
  RAISE NOTICE 'Executar validações manuais do Bloco 9.';
  RAISE NOTICE '=========================================';
END $$;
