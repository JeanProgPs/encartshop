-- ============================================================
-- EncartShop — Módulo Campanhas WhatsApp (Agendamento e Janela de Envio)
-- Migration: 20261201153000_add_campaign_scheduling.sql
-- ============================================================

ALTER TABLE public.campaigns
  ADD COLUMN IF NOT EXISTS scheduled_at timestamptz,
  ADD COLUMN IF NOT EXISTS respect_business_hours boolean NOT NULL DEFAULT true,
  ADD COLUMN IF NOT EXISTS window_start_hour smallint NOT NULL DEFAULT 8,
  ADD COLUMN IF NOT EXISTS window_end_hour smallint NOT NULL DEFAULT 20;

ALTER TABLE public.campaigns
  DROP CONSTRAINT IF EXISTS chk_campaigns_window_hours;

ALTER TABLE public.campaigns
  ADD CONSTRAINT chk_campaigns_window_hours
  CHECK (
    window_start_hour BETWEEN 0 AND 23
    AND window_end_hour BETWEEN 1 AND 24
    AND window_end_hour > window_start_hour
  );

CREATE INDEX IF NOT EXISTS idx_campaigns_scheduled_at
  ON public.campaigns (status, scheduled_at)
  WHERE scheduled_at IS NOT NULL;
