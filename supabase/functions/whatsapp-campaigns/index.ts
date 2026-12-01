// Supabase Edge Function: whatsapp-campaigns
// Gerencia início, processamento em lote com throttling, cancelamento e logs
// das campanhas promocionais via WhatsApp utilizando a Evolution API global.

import { serve } from "https://deno.land/std@0.168.0/http/server.ts"
import { createClient } from "https://esm.sh/@supabase/supabase-js@2"

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
}

function jsonResponse(payload: Record<string, unknown>, status = 200) {
  return new Response(JSON.stringify(payload), {
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    status
  })
}

export function cleanPhone(rawPhone: string): string {
  let digits = String(rawPhone || '').replace(/\D/g, '')
  if (!digits) return ''

  if (digits.startsWith('0') && (digits.length === 11 || digits.length === 12)) {
    digits = digits.slice(1)
  }

  if (digits.startsWith('55') && (digits.length === 12 || digits.length === 13)) {
    return digits
  }

  if (digits.length === 10 || digits.length === 11) {
    return '55' + digits
  }

  if (digits.length >= 12 && digits.length <= 15) {
    return digits
  }

  return ''
}

export function sanitizeError(err: unknown, apiKey?: string): string {
  let msg = err instanceof Error ? err.message : String(err || 'Erro desconhecido')
  if (apiKey && apiKey.length > 3) {
    msg = msg.split(apiKey).join('***')
  }
  return msg
}

function sleep(ms: number) {
  return new Promise((resolve) => setTimeout(resolve, ms))
}

export function isWithinBusinessHours(
  date: Date,
  startHour = 8,
  endHour = 20,
  timeZone = 'America/Sao_Paulo'
): boolean {
  const hourStr = new Intl.DateTimeFormat('en-US', {
    timeZone,
    hour: 'numeric',
    hour12: false
  }).format(date)
  const hour = Number(hourStr) % 24
  return hour >= startHour && hour < endHour
}

async function fetchEvolution(
  url: string,
  options: RequestInit & { timeoutMs?: number } = {},
  apiKeyForSanitize?: string
): Promise<{ ok: boolean; status: number; data: any }> {
  const { timeoutMs = 12000, ...fetchOpts } = options
  const controller = new AbortController()
  const timer = setTimeout(() => controller.abort(), timeoutMs)

  try {
    const res = await fetch(url, { ...fetchOpts, signal: controller.signal })
    const rawText = await res.text()
    let data: any = null
    try {
      data = rawText ? JSON.parse(rawText) : {}
    } catch {
      data = { raw: rawText }
    }

    if (res.status === 401 || res.status === 403) {
      throw new Error('API Key da Evolution API inválida ou sem autorização.')
    }

    return { ok: res.ok, status: res.status, data }
  } catch (err: any) {
    if (err?.name === 'AbortError') {
      throw new Error('Tempo limite excedido ao comunicar com a Evolution API.')
    }
    if (err instanceof TypeError) {
      throw new Error('Evolution API indisponível ou URL incorreta.')
    }
    throw new Error(sanitizeError(err, apiKeyForSanitize))
  } finally {
    clearTimeout(timer)
  }
}

async function resolveEvolutionConfig(supabaseAdmin: any) {
  const { data: globalCfg } = await supabaseAdmin
    .from('global_config')
    .select('evolution_api_url, evolution_api_key')
    .limit(1)
    .maybeSingle()

  const envUrl = Deno.env.get('EVOLUTION_API_URL') || ''
  const envKey = Deno.env.get('EVOLUTION_API_KEY') || ''

  const apiUrl = String(globalCfg?.evolution_api_url || envUrl || '').trim().replace(/\/+$/, '')
  const apiKey = String(globalCfg?.evolution_api_key || envKey || '').trim()

  return { apiUrl, apiKey }
}

async function verifyInstanceConnected(apiUrl: string, apiKey: string, instanceName: string) {
  const stateCheck = await fetchEvolution(
    `${apiUrl}/instance/connectionState/${instanceName}`,
    { method: 'GET', headers: { 'apikey': apiKey } },
    apiKey
  )
  const state = stateCheck.data?.instance?.state || stateCheck.data?.state
  return stateCheck.ok && state === 'open'
}

async function logCampaignEvent(
  supabaseAdmin: any,
  campaignId: string,
  storeId: string,
  eventType: 'queued' | 'processing' | 'sent' | 'failed' | 'skipped' | 'cancelled',
  detail: string | null = null,
  recipientId: string | null = null
) {
  try {
    await supabaseAdmin.from('campaign_logs').insert({
      campaign_id: campaignId,
      recipient_id: recipientId,
      store_id: storeId,
      event_type: eventType,
      detail
    })
  } catch (e) {
    console.warn('[whatsapp-campaigns] Falha ao gravar log:', e instanceof Error ? e.message : e)
  }
}

serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders })

  let currentApiKey = ''

  try {
    const authHeader = req.headers.get('Authorization')
    if (!authHeader || !authHeader.startsWith('Bearer ')) {
      return jsonResponse({ success: false, error: 'Não autenticado. Token ausente.' }, 401)
    }

    const token = authHeader.replace('Bearer ', '').trim()

    const supabaseAdmin = createClient(
      Deno.env.get('SUPABASE_URL') ?? '',
      Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? ''
    )

    const { data: { user }, error: authError } = await supabaseAdmin.auth.getUser(token)
    if (authError || !user) {
      return jsonResponse({ success: false, error: 'Sessão inválida ou expirada.' }, 401)
    }

    const body = await req.json().catch(() => ({}))
    const { action, storeId, campaignId } = body

    if (!storeId || typeof storeId !== 'string') {
      return jsonResponse({ success: false, error: 'storeId é obrigatório.' }, 400)
    }
    if (!campaignId || typeof campaignId !== 'string') {
      return jsonResponse({ success: false, error: 'campaignId é obrigatório.' }, 400)
    }

    const { data: store, error: storeErr } = await supabaseAdmin
      .from('stores')
      .select('id, user_id, name, evolution_instance_name, whatsapp_connected')
      .eq('id', storeId)
      .single()

    if (storeErr || !store) {
      return jsonResponse({ success: false, error: 'Loja não encontrada.' }, 404)
    }

    const isSuperAdmin = user.app_metadata?.role === 'SUPER_ADMIN'
    if (store.user_id !== user.id && !isSuperAdmin) {
      return jsonResponse({ success: false, error: 'Sem permissão para operar esta loja.' }, 403)
    }

    const { data: campaign, error: campErr } = await supabaseAdmin
      .from('campaigns')
      .select('*')
      .eq('id', campaignId)
      .eq('store_id', storeId)
      .single()

    if (campErr || !campaign) {
      return jsonResponse({ success: false, error: 'Campanha não encontrada nesta loja.' }, 404)
    }

    const instanceName = store.evolution_instance_name || `loja_${store.id.replace(/-/g, '').slice(0, 12)}`

    // ── AÇÃO: Iniciar / Enfileirar Campanha ──────────────────────
    if (action === 'start') {
      if (campaign.status !== 'draft') {
        return jsonResponse({ success: false, error: `Campanha em status "${campaign.status}" não pode ser iniciada.` }, 400)
      }

      const { count: pendingCount, error: cntErr } = await supabaseAdmin
        .from('campaign_recipients')
        .select('id', { count: 'exact', head: true })
        .eq('campaign_id', campaignId)
        .eq('store_id', storeId)
        .eq('status', 'pending')

      if (cntErr) throw cntErr
      if (!pendingCount || pendingCount <= 0) {
        return jsonResponse({ success: false, error: 'Adicione ao menos um destinatário antes de iniciar a campanha.' }, 400)
      }

      const { apiUrl, apiKey } = await resolveEvolutionConfig(supabaseAdmin)
      currentApiKey = apiKey

      if (!apiUrl || !apiKey) {
        return jsonResponse({
          success: false,
          error: 'Evolution API não configurada. Solicite ao administrador da plataforma.'
        }, 400)
      }

      const isOpen = await verifyInstanceConnected(apiUrl, apiKey, instanceName)
      if (!isOpen) {
        return jsonResponse({
          success: false,
          error: 'WhatsApp da loja não está conectado. Conecte nas configurações antes de disparar.'
        }, 400)
      }

      const nowIso = new Date().toISOString()
      const isFutureSchedule = Boolean(
        campaign.scheduled_at && new Date(campaign.scheduled_at).getTime() > Date.now()
      )

      const { data: updated, error: updErr } = await supabaseAdmin
        .from('campaigns')
        .update({
          status: 'queued',
          started_at: isFutureSchedule ? null : nowIso,
          completed_at: null
        })
        .eq('id', campaignId)
        .eq('store_id', storeId)
        .select('*')
        .single()

      if (updErr) throw updErr

      await logCampaignEvent(
        supabaseAdmin,
        campaignId,
        storeId,
        'queued',
        isFutureSchedule
          ? `Campanha agendada para ${campaign.scheduled_at} com ${pendingCount} destinatário(s).`
          : `Campanha enfileirada com ${pendingCount} destinatário(s).`
      )

      return jsonResponse({
        success: true,
        scheduled: isFutureSchedule,
        campaign: updated
      })
    }

    // ── AÇÃO: Processar Lote da Fila com Throttling ──────────────
    if (action === 'process-batch') {
      if (['completed', 'cancelled', 'failed'].includes(campaign.status)) {
        return jsonResponse({ success: true, done: true, processed: 0, remaining: 0, campaign })
      }
      if (campaign.status === 'draft') {
        return jsonResponse({ success: false, error: 'Inicie a campanha antes de processar os envios.' }, 400)
      }

      if (campaign.scheduled_at && new Date(campaign.scheduled_at).getTime() > Date.now()) {
        return jsonResponse({
          success: true,
          done: false,
          waiting: true,
          waitReason: 'scheduled',
          scheduledAt: campaign.scheduled_at,
          processed: 0,
          campaign
        })
      }

      if (campaign.respect_business_hours !== false) {
        const startH = Number.isFinite(Number(campaign.window_start_hour)) ? Number(campaign.window_start_hour) : 8
        const endH = Number.isFinite(Number(campaign.window_end_hour)) ? Number(campaign.window_end_hour) : 20
        if (!isWithinBusinessHours(new Date(), startH, endH)) {
          return jsonResponse({
            success: true,
            done: false,
            waiting: true,
            waitReason: 'outside_business_hours',
            windowStart: startH,
            windowEnd: endH,
            processed: 0,
            campaign
          })
        }
      }

      const { apiUrl, apiKey } = await resolveEvolutionConfig(supabaseAdmin)
      currentApiKey = apiKey

      if (!apiUrl || !apiKey) {
        return jsonResponse({
          success: false,
          error: 'Evolution API não configurada. Solicite ao administrador da plataforma.'
        }, 400)
      }

      const isOpen = await verifyInstanceConnected(apiUrl, apiKey, instanceName)
      if (!isOpen) {
        return jsonResponse({
          success: false,
          error: 'WhatsApp da loja desconectou. Reconecte nas configurações para continuar o envio.'
        }, 400)
      }

      if (campaign.status === 'queued') {
        await supabaseAdmin
          .from('campaigns')
          .update({
            status: 'processing',
            started_at: campaign.started_at || new Date().toISOString()
          })
          .eq('id', campaignId)
          .eq('store_id', storeId)

        await logCampaignEvent(supabaseAdmin, campaignId, storeId, 'processing', 'Processamento de envios iniciado.')
      }

      const rawLimit = Number(body.batchSize) || 5
      const batchSize = Math.min(5, Math.max(1, Math.floor(rawLimit)))

      const { data: pendingList, error: listErr } = await supabaseAdmin
        .from('campaign_recipients')
        .select('id, recipient_name, recipient_phone, rendered_message, attempts')
        .eq('campaign_id', campaignId)
        .eq('store_id', storeId)
        .eq('status', 'pending')
        .order('created_at', { ascending: true })
        .limit(batchSize)

      if (listErr) throw listErr

      const batch = pendingList || []
      let sentInBatch = 0
      let failedInBatch = 0

      for (let idx = 0; idx < batch.length; idx++) {
        const rec = batch[idx]

        // Claim atômico para evitar envio duplicado em chamadas concorrentes
        const { data: claimed } = await supabaseAdmin
          .from('campaign_recipients')
          .update({ status: 'processing', attempts: (rec.attempts || 0) + 1 })
          .eq('id', rec.id)
          .eq('campaign_id', campaignId)
          .eq('store_id', storeId)
          .eq('status', 'pending')
          .select('id, recipient_phone, rendered_message')
          .maybeSingle()

        if (!claimed) continue

        const targetPhone = cleanPhone(claimed.recipient_phone)
        if (!targetPhone) {
          await supabaseAdmin
            .from('campaign_recipients')
            .update({
              status: 'skipped',
              last_error: 'Telefone inválido.',
              processed_at: new Date().toISOString()
            })
            .eq('id', claimed.id)

          await logCampaignEvent(supabaseAdmin, campaignId, storeId, 'skipped', 'Telefone inválido.', claimed.id)
          continue
        }

        try {
          let sendRes: { ok: boolean; status: number; data: any }

          if (campaign.image_url) {
            sendRes = await fetchEvolution(
              `${apiUrl}/message/sendMedia/${instanceName}`,
              {
                method: 'POST',
                headers: { 'Content-Type': 'application/json', 'apikey': apiKey },
                body: JSON.stringify({
                  number: targetPhone,
                  mediatype: 'image',
                  media: campaign.image_url,
                  caption: claimed.rendered_message
                })
              },
              apiKey
            )
          } else {
            sendRes = await fetchEvolution(
              `${apiUrl}/message/sendText/${instanceName}`,
              {
                method: 'POST',
                headers: { 'Content-Type': 'application/json', 'apikey': apiKey },
                body: JSON.stringify({
                  number: targetPhone,
                  text: claimed.rendered_message,
                  textMessage: { text: claimed.rendered_message }
                })
              },
              apiKey
            )
          }

          if (!sendRes.ok) {
            const errMsg = sanitizeError(
              sendRes.data?.message || sendRes.data?.error || `Falha HTTP ${sendRes.status}`,
              apiKey
            )
            await supabaseAdmin
              .from('campaign_recipients')
              .update({
                status: 'failed',
                last_error: errMsg,
                processed_at: new Date().toISOString()
              })
              .eq('id', claimed.id)

            await logCampaignEvent(supabaseAdmin, campaignId, storeId, 'failed', errMsg, claimed.id)
            failedInBatch++
          } else {
            await supabaseAdmin
              .from('campaign_recipients')
              .update({
                status: 'sent',
                last_error: null,
                processed_at: new Date().toISOString()
              })
              .eq('id', claimed.id)

            await logCampaignEvent(supabaseAdmin, campaignId, storeId, 'sent', `Enviado para ${targetPhone}.`, claimed.id)
            sentInBatch++
          }
        } catch (sendErr) {
          const safeErr = sanitizeError(sendErr, apiKey)
          await supabaseAdmin
            .from('campaign_recipients')
            .update({
              status: 'failed',
              last_error: safeErr,
              processed_at: new Date().toISOString()
            })
            .eq('id', claimed.id)

          await logCampaignEvent(supabaseAdmin, campaignId, storeId, 'failed', safeErr, claimed.id)
          failedInBatch++
        }

        // Controle de velocidade (throttling) entre envios do lote: 2.5s a 4.0s
        if (idx < batch.length - 1) {
          const jitterMs = 2500 + Math.floor(Math.random() * 1500)
          await sleep(jitterMs)
        }
      }

      // Recalcula contadores reais de sent/failed/pending para consistência absoluta
      const [{ count: sentTotal }, { count: failedTotal }, { count: remaining }] = await Promise.all([
        supabaseAdmin
          .from('campaign_recipients')
          .select('id', { count: 'exact', head: true })
          .eq('campaign_id', campaignId)
          .eq('status', 'sent'),
        supabaseAdmin
          .from('campaign_recipients')
          .select('id', { count: 'exact', head: true })
          .eq('campaign_id', campaignId)
          .eq('status', 'failed'),
        supabaseAdmin
          .from('campaign_recipients')
          .select('id', { count: 'exact', head: true })
          .eq('campaign_id', campaignId)
          .eq('status', 'pending')
      ])

      const isDone = (remaining || 0) === 0
      const updatePayload: Record<string, unknown> = {
        sent_count: sentTotal || 0,
        failed_count: failedTotal || 0
      }
      if (isDone) {
        updatePayload.status = 'completed'
        updatePayload.completed_at = new Date().toISOString()
      }

      const { data: updatedCamp, error: updCampErr } = await supabaseAdmin
        .from('campaigns')
        .update(updatePayload)
        .eq('id', campaignId)
        .eq('store_id', storeId)
        .select('*')
        .single()

      if (updCampErr) throw updCampErr

      return jsonResponse({
        success: true,
        done: isDone,
        processed: batch.length,
        sentInBatch,
        failedInBatch,
        remaining: remaining || 0,
        campaign: updatedCamp
      })
    }

    // ── AÇÃO: Cancelar Campanha ──────────────────────────────────
    if (action === 'cancel') {
      if (!['draft', 'queued', 'processing'].includes(campaign.status)) {
        return jsonResponse({ success: false, error: `Campanha em status "${campaign.status}" não pode ser cancelada.` }, 400)
      }

      const { data: updated, error: cancelErr } = await supabaseAdmin
        .from('campaigns')
        .update({
          status: 'cancelled',
          completed_at: new Date().toISOString()
        })
        .eq('id', campaignId)
        .eq('store_id', storeId)
        .select('*')
        .single()

      if (cancelErr) throw cancelErr

      await logCampaignEvent(supabaseAdmin, campaignId, storeId, 'cancelled', 'Campanha cancelada pelo usuário.')
      return jsonResponse({ success: true, campaign: updated })
    }

    return jsonResponse({ success: false, error: `Ação desconhecida: ${action}` }, 400)
  } catch (err) {
    const safeMsg = sanitizeError(err, currentApiKey)
    console.error('[whatsapp-campaigns Error]', safeMsg)
    return jsonResponse({ success: false, error: safeMsg }, 400)
  }
})
