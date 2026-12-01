-- ============================================================
-- EncartShop — Módulo Campanhas WhatsApp (Fase 1: Banco de Dados)
-- Migration: 20261201100500_create_whatsapp_campaigns.sql (Revisada)
--
-- Cria exclusivamente:
--   1. campaigns
--   2. campaign_recipients
--   3. campaign_logs
--
-- Não modifica a tabela clientes, whatsapp_notification_logs
-- ou qualquer estrutura existente.
-- ============================================================

-- ============================================================
-- 1. TABELA: campaigns
-- ============================================================
CREATE TABLE IF NOT EXISTS campaigns (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  store_id uuid NOT NULL REFERENCES stores(id) ON DELETE CASCADE,
  name text NOT NULL CHECK (char_length(trim(name)) > 0),
  message_template text NOT NULL CHECK (char_length(trim(message_template)) > 0),
  image_url text,
  include_store_link boolean NOT NULL DEFAULT true,
  status text NOT NULL DEFAULT 'draft' CHECK (
    status IN ('draft', 'queued', 'processing', 'completed', 'cancelled', 'failed')
  ),
  total_recipients integer NOT NULL DEFAULT 0 CHECK (total_recipients >= 0),
  sent_count integer NOT NULL DEFAULT 0 CHECK (sent_count >= 0),
  failed_count integer NOT NULL DEFAULT 0 CHECK (failed_count >= 0),
  created_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  started_at timestamptz,
  completed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),

  -- Chave composta para garantir integridade de store_id nas tabelas filhas
  CONSTRAINT uq_campaigns_id_store UNIQUE (id, store_id)
);

CREATE INDEX IF NOT EXISTS idx_campaigns_store_created
  ON campaigns (store_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_campaigns_store_status
  ON campaigns (store_id, status);

-- Atualiza updated_at automaticamente em campaigns
CREATE OR REPLACE FUNCTION fn_campaigns_set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_campaigns_set_updated_at ON campaigns;
CREATE TRIGGER trg_campaigns_set_updated_at
  BEFORE UPDATE ON campaigns
  FOR EACH ROW
  EXECUTE FUNCTION fn_campaigns_set_updated_at();

-- Protege contadores e campos de controle contra alteração direta pelo frontend (authenticated/anon)
CREATE OR REPLACE FUNCTION fn_campaigns_protect_backend_fields()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  IF current_user IN ('authenticated', 'anon') THEN
    IF TG_OP = 'INSERT' THEN
      NEW.status := 'draft';
      NEW.total_recipients := 0;
      NEW.sent_count := 0;
      NEW.failed_count := 0;
      NEW.started_at := NULL;
      NEW.completed_at := NULL;
    ELSIF TG_OP = 'UPDATE' THEN
      IF NEW.store_id IS DISTINCT FROM OLD.store_id THEN
        RAISE EXCEPTION 'Não é permitido alterar store_id da campanha';
      END IF;
      IF NEW.status NOT IN ('draft', 'cancelled') THEN
        RAISE EXCEPTION 'Apenas o backend pode alterar o status da campanha para %', NEW.status;
      END IF;
      NEW.total_recipients := OLD.total_recipients;
      NEW.sent_count := OLD.sent_count;
      NEW.failed_count := OLD.failed_count;
      NEW.started_at := OLD.started_at;
      NEW.completed_at := OLD.completed_at;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_campaigns_protect_backend_fields ON campaigns;
CREATE TRIGGER trg_campaigns_protect_backend_fields
  BEFORE INSERT OR UPDATE ON campaigns
  FOR EACH ROW
  EXECUTE FUNCTION fn_campaigns_protect_backend_fields();

-- ============================================================
-- 2. TABELA: campaign_recipients
-- ============================================================
CREATE TABLE IF NOT EXISTS campaign_recipients (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  campaign_id uuid NOT NULL,
  store_id uuid NOT NULL REFERENCES stores(id) ON DELETE CASCADE,
  cliente_id uuid REFERENCES clientes(id) ON DELETE SET NULL,
  recipient_name text NOT NULL CHECK (char_length(trim(recipient_name)) > 0),
  recipient_phone text NOT NULL CHECK (char_length(trim(recipient_phone)) >= 10),
  rendered_message text NOT NULL CHECK (char_length(trim(rendered_message)) > 0),
  status text NOT NULL DEFAULT 'pending' CHECK (
    status IN ('pending', 'processing', 'sent', 'failed', 'skipped')
  ),
  attempts integer NOT NULL DEFAULT 0 CHECK (attempts >= 0),
  last_error text,
  processed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),

  -- FK composta: garante no banco que o destinatário pertence à mesma loja da campanha
  CONSTRAINT fk_campaign_recipients_campaign_store
    FOREIGN KEY (campaign_id, store_id)
    REFERENCES campaigns(id, store_id)
    ON DELETE CASCADE,

  -- Chave composta para integridade referencial em campaign_logs
  CONSTRAINT uq_campaign_recipients_id_campaign_store
    UNIQUE (id, campaign_id, store_id)
);

-- Impede destinatário duplicado (mesmo telefone normalizado) na mesma campanha
CREATE UNIQUE INDEX IF NOT EXISTS uq_campaign_recipients_campaign_phone
  ON campaign_recipients (campaign_id, recipient_phone);

CREATE INDEX IF NOT EXISTS idx_campaign_recipients_campaign_status
  ON campaign_recipients (campaign_id, status, created_at ASC);

CREATE INDEX IF NOT EXISTS idx_campaign_recipients_store_id
  ON campaign_recipients (store_id);

-- Normaliza recipient_phone antes de inserir/atualizar para evitar duplicidade por formatação
CREATE OR REPLACE FUNCTION fn_normalize_campaign_recipient_phone()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  v_digits text;
BEGIN
  v_digits := regexp_replace(COALESCE(NEW.recipient_phone, ''), '\D', '', 'g');

  -- Remove zero à esquerda em discagem nacional (ex: 011999999999 -> 11999999999)
  IF left(v_digits, 1) = '0' AND char_length(v_digits) IN (11, 12) THEN
    v_digits := substr(v_digits, 2);
  END IF;

  -- Adiciona DDI 55 para números brasileiros sem código do país (10 ou 11 dígitos)
  IF char_length(v_digits) IN (10, 11) THEN
    v_digits := '55' || v_digits;
  END IF;

  IF char_length(v_digits) < 12 OR char_length(v_digits) > 15 THEN
    RAISE EXCEPTION 'Telefone inválido para campanha: %', NEW.recipient_phone;
  END IF;

  NEW.recipient_phone := v_digits;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_normalize_campaign_recipient_phone ON campaign_recipients;
CREATE TRIGGER trg_normalize_campaign_recipient_phone
  BEFORE INSERT OR UPDATE OF recipient_phone ON campaign_recipients
  FOR EACH ROW
  EXECUTE FUNCTION fn_normalize_campaign_recipient_phone();

-- Garante integridade de cliente_id com store_id mesmo para operações via service_role,
-- sem alterar a estrutura da tabela clientes.
CREATE OR REPLACE FUNCTION fn_validate_campaign_recipient_cliente()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  IF NEW.cliente_id IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1
      FROM public.clientes cl
      WHERE cl.id = NEW.cliente_id
        AND cl.store_id = NEW.store_id
    ) THEN
      RAISE EXCEPTION 'cliente_id % não pertence à loja %', NEW.cliente_id, NEW.store_id;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_validate_campaign_recipient_cliente ON campaign_recipients;
CREATE TRIGGER trg_validate_campaign_recipient_cliente
  BEFORE INSERT OR UPDATE OF cliente_id, store_id ON campaign_recipients
  FOR EACH ROW
  EXECUTE FUNCTION fn_validate_campaign_recipient_cliente();

-- Sincroniza total_recipients em campaigns de forma atômica (+1 / -1),
-- evitando perda de contagem em operações concorrentes e ignorando
-- quando a campanha pai já foi removida (ex: ON DELETE CASCADE).
-- Executa como SECURITY DEFINER (current_user = owner), portanto não é
-- bloqueado pela verificação current_user IN ('authenticated', 'anon').
CREATE OR REPLACE FUNCTION fn_sync_campaign_total_recipients()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    UPDATE public.campaigns
       SET total_recipients = total_recipients + 1
     WHERE id = NEW.campaign_id;

    RETURN NULL;
  END IF;

  IF TG_OP = 'DELETE' THEN
    IF NOT EXISTS (SELECT 1 FROM public.campaigns WHERE id = OLD.campaign_id) THEN
      RETURN NULL;
    END IF;

    UPDATE public.campaigns
       SET total_recipients = GREATEST(0, total_recipients - 1)
     WHERE id = OLD.campaign_id;

    RETURN NULL;
  END IF;

  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_sync_campaign_total_recipients ON campaign_recipients;
CREATE TRIGGER trg_sync_campaign_total_recipients
  AFTER INSERT OR DELETE ON campaign_recipients
  FOR EACH ROW
  EXECUTE FUNCTION fn_sync_campaign_total_recipients();

-- ============================================================
-- 3. TABELA: campaign_logs (Auditoria preservada)
-- ============================================================
CREATE TABLE IF NOT EXISTS campaign_logs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  campaign_id uuid NOT NULL,
  recipient_id uuid,
  store_id uuid NOT NULL REFERENCES stores(id) ON DELETE CASCADE,
  event_type text NOT NULL CHECK (
    event_type IN ('queued', 'processing', 'sent', 'failed', 'skipped', 'cancelled')
  ),
  detail text,
  created_at timestamptz NOT NULL DEFAULT now(),

  -- FK composta: garante que o log pertence à mesma loja da campanha;
  -- ON DELETE RESTRICT preserva o histórico se houver logs registrados.
  CONSTRAINT fk_campaign_logs_campaign_store
    FOREIGN KEY (campaign_id, store_id)
    REFERENCES campaigns(id, store_id)
    ON DELETE RESTRICT,

  -- FK composta parcial (PostgreSQL 15+): garante que recipient_id pertence
  -- à campanha e à loja indicadas; ao excluir o destinatário, preserva o log
  -- definindo apenas recipient_id = NULL.
  CONSTRAINT fk_campaign_logs_recipient_campaign_store
    FOREIGN KEY (recipient_id, campaign_id, store_id)
    REFERENCES campaign_recipients(id, campaign_id, store_id)
    ON DELETE SET NULL (recipient_id)
);

CREATE INDEX IF NOT EXISTS idx_campaign_logs_campaign_created
  ON campaign_logs (campaign_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_campaign_logs_store_created
  ON campaign_logs (store_id, created_at DESC);

-- ============================================================
-- 4. PERMISSÕES EXPLÍCITAS E RLS
-- ============================================================
ALTER TABLE campaigns ENABLE ROW LEVEL SECURITY;
ALTER TABLE campaign_recipients ENABLE ROW LEVEL SECURITY;
ALTER TABLE campaign_logs ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE campaigns FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE campaign_recipients FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE campaign_logs FROM PUBLIC, anon, authenticated;

-- Permissões mínimas para authenticated (o processamento é exclusivo da service_role)
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE campaigns TO authenticated;
GRANT SELECT, INSERT, DELETE ON TABLE campaign_recipients TO authenticated;
GRANT SELECT ON TABLE campaign_logs TO authenticated;

GRANT ALL ON TABLE campaigns TO service_role;
GRANT ALL ON TABLE campaign_recipients TO service_role;
GRANT ALL ON TABLE campaign_logs TO service_role;

-- ── Policies: campaigns ──────────────────────────────────────
DROP POLICY IF EXISTS "campaigns_select_own" ON campaigns;
CREATE POLICY "campaigns_select_own"
  ON campaigns FOR SELECT
  TO authenticated
  USING (
    auth.uid() = (SELECT user_id FROM stores WHERE id = campaigns.store_id LIMIT 1)
  );

DROP POLICY IF EXISTS "campaigns_insert_own" ON campaigns;
CREATE POLICY "campaigns_insert_own"
  ON campaigns FOR INSERT
  TO authenticated
  WITH CHECK (
    auth.uid() = (SELECT user_id FROM stores WHERE id = campaigns.store_id LIMIT 1)
    AND status = 'draft'
    AND total_recipients = 0
    AND sent_count = 0
    AND failed_count = 0
    AND started_at IS NULL
    AND completed_at IS NULL
    AND (created_by IS NULL OR created_by = auth.uid())
  );

DROP POLICY IF EXISTS "campaigns_update_own_draft" ON campaigns;
CREATE POLICY "campaigns_update_own_draft"
  ON campaigns FOR UPDATE
  TO authenticated
  USING (
    auth.uid() = (SELECT user_id FROM stores WHERE id = campaigns.store_id LIMIT 1)
    AND status = 'draft'
  )
  WITH CHECK (
    auth.uid() = (SELECT user_id FROM stores WHERE id = campaigns.store_id LIMIT 1)
    AND status IN ('draft', 'cancelled')
    AND sent_count = 0
    AND failed_count = 0
    AND started_at IS NULL
    AND completed_at IS NULL
  );

DROP POLICY IF EXISTS "campaigns_delete_own_draft" ON campaigns;
CREATE POLICY "campaigns_delete_own_draft"
  ON campaigns FOR DELETE
  TO authenticated
  USING (
    auth.uid() = (SELECT user_id FROM stores WHERE id = campaigns.store_id LIMIT 1)
    AND status IN ('draft', 'cancelled')
  );

-- ── Policies: campaign_recipients ────────────────────────────
DROP POLICY IF EXISTS "campaign_recipients_select_own" ON campaign_recipients;
CREATE POLICY "campaign_recipients_select_own"
  ON campaign_recipients FOR SELECT
  TO authenticated
  USING (
    auth.uid() = (SELECT user_id FROM stores WHERE id = campaign_recipients.store_id LIMIT 1)
    AND EXISTS (
      SELECT 1 FROM campaigns c
      WHERE c.id = campaign_recipients.campaign_id
        AND c.store_id = campaign_recipients.store_id
    )
  );

DROP POLICY IF EXISTS "campaign_recipients_insert_own_draft" ON campaign_recipients;
CREATE POLICY "campaign_recipients_insert_own_draft"
  ON campaign_recipients FOR INSERT
  TO authenticated
  WITH CHECK (
    auth.uid() = (SELECT user_id FROM stores WHERE id = campaign_recipients.store_id LIMIT 1)
    AND status = 'pending'
    AND attempts = 0
    AND last_error IS NULL
    AND processed_at IS NULL
    AND EXISTS (
      SELECT 1 FROM campaigns c
      WHERE c.id = campaign_recipients.campaign_id
        AND c.store_id = campaign_recipients.store_id
        AND c.status = 'draft'
    )
    AND (
      cliente_id IS NULL
      OR EXISTS (
        SELECT 1 FROM clientes cl
        WHERE cl.id = campaign_recipients.cliente_id
          AND cl.store_id = campaign_recipients.store_id
      )
    )
  );

-- Sem GRANT UPDATE nem policy de UPDATE para authenticated em campaign_recipients.

DROP POLICY IF EXISTS "campaign_recipients_delete_own_draft" ON campaign_recipients;
CREATE POLICY "campaign_recipients_delete_own_draft"
  ON campaign_recipients FOR DELETE
  TO authenticated
  USING (
    auth.uid() = (SELECT user_id FROM stores WHERE id = campaign_recipients.store_id LIMIT 1)
    AND status = 'pending'
    AND EXISTS (
      SELECT 1 FROM campaigns c
      WHERE c.id = campaign_recipients.campaign_id
        AND c.store_id = campaign_recipients.store_id
        AND c.status = 'draft'
    )
  );

-- ── Policies: campaign_logs ──────────────────────────────────
DROP POLICY IF EXISTS "campaign_logs_select_own" ON campaign_logs;
CREATE POLICY "campaign_logs_select_own"
  ON campaign_logs FOR SELECT
  TO authenticated
  USING (
    auth.uid() = (SELECT user_id FROM stores WHERE id = campaign_logs.store_id LIMIT 1)
    AND EXISTS (
      SELECT 1 FROM campaigns c
      WHERE c.id = campaign_logs.campaign_id
        AND c.store_id = campaign_logs.store_id
    )
  );

-- Sem GRANT INSERT/UPDATE/DELETE nem policies de escrita para authenticated em campaign_logs.
