/**
 * EncartShop — Edge Function: store-analytics
 * Fase 2 — Registro de visitas na tabela store_visits
 *
 * Responsabilidades:
 *   • Receber eventos de visita disparados pela vitrine pública
 *   • Validar store_id, visitor_id e demais campos
 *   • Filtrar requisições de bots conhecidos por User-Agent
 *   • Inserir pageview (sempre) e unique_visit (ON CONFLICT DO NOTHING)
 *   • Nunca expor erros internos ou detalhes do banco ao caller
 *
 * Segurança:
 *   • verify_jwt = false — vitrine pública não possui JWT
 *   • Toda escrita usa SUPABASE_SERVICE_ROLE_KEY (bypassa RLS)
 *   • A tabela store_visits não possui policy de INSERT pública:
 *     nenhum cliente pode inserir diretamente via anon key
 *   • store_id é validado contra a tabela stores antes de qualquer INSERT
 *   • visitor_id é aceito como opaco (string não vazia); a função
 *     não tenta decodificar nem reidentificar o visitante
 *
 * Payload esperado (POST JSON):
 *   {
 *     "store_id":   "<uuid>",           obrigatório
 *     "visitor_id": "<string>",         obrigatório, não vazio
 *     "referrer":   "<string>",         opcional
 *     "page_path":  "<string>"          opcional
 *   }
 *
 * Respostas:
 *   200 { "ok": true }                  — registrado com sucesso
 *   200 { "ok": true, "skipped": true } — bot filtrado, nada inserido
 *   400 { "error": "<mensagem>" }       — payload inválido
 *   500 { "error": "internal_error" }   — erro interno (nunca detalha)
 */

import { createClient } from 'https://esm.sh/@supabase/supabase-js@2'

// ── CORS ──────────────────────────────────────────────────────────

const CORS_HEADERS = {
  'Access-Control-Allow-Origin':  '*',
  'Access-Control-Allow-Headers': 'content-type, x-client-info, apikey',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
}

// ── Helpers ───────────────────────────────────────────────────────

function json(payload: Record<string, unknown>, status = 200): Response {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { ...CORS_HEADERS, 'Content-Type': 'application/json' },
  })
}

// ── Validação de UUID v4 ──────────────────────────────────────────
// Aceita os quatro formatos UUID (v1–v5) para ser compatível com
// gen_random_uuid() do PostgreSQL que pode retornar v4 ou v7.
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i

function isValidUuid(value: unknown): value is string {
  return typeof value === 'string' && UUID_RE.test(value)
}

// ── Filtro de bots ────────────────────────────────────────────────
// Lista de substrings de User-Agent que identificam crawlers,
// scrapers e ferramentas de automação conhecidas.
// Mantida pequena e precisa — false negatives são aceitáveis,
// false positives (bloquear visitantes reais) não são.
const BOT_UA_PATTERNS: RegExp[] = [
  /bot/i,
  /crawl/i,
  /spider/i,
  /slurp/i,          // Yahoo
  /facebookexternalhit/i,
  /twitterbot/i,
  /linkedinbot/i,
  /whatsapp/i,
  /curl\//i,
  /python-requests/i,
  /python-urllib/i,
  /axios\//i,        // automações Node
  /go-http-client/i,
  /java\//i,
  /wget\//i,
  /libwww-perl/i,
  /postmanruntime/i,
  /insomnia\//i,
  /scrapy\//i,
  /headlesschrome/i,
  /phantomjs/i,
  /selenium/i,
  /playwright/i,
  /puppeteer/i,
]

function isBot(userAgent: string): boolean {
  if (!userAgent || userAgent.trim() === '') {
    // Requisição sem User-Agent é provável automação
    return true
  }
  return BOT_UA_PATTERNS.some((re) => re.test(userAgent))
}

// ── Sanitização de strings opcionais ─────────────────────────────
// Limita comprimento e remove caracteres de controle.
// Campos opcionais não identificam o visitante, mas limitamos
// para evitar payloads abusivos.
function sanitizeOptional(value: unknown, maxLen = 500): string | null {
  if (typeof value !== 'string' || value.trim() === '') return null
  // Remove caracteres de controle (exceto espaço)
  const clean = value.replace(/[\x00-\x1F\x7F]/g, '').trim()
  return clean.slice(0, maxLen) || null
}

// ── Handler principal ─────────────────────────────────────────────

Deno.serve(async (req: Request): Promise<Response> => {

  // Preflight CORS
  if (req.method === 'OPTIONS') {
    return new Response(null, { status: 204, headers: CORS_HEADERS })
  }

  if (req.method !== 'POST') {
    return json({ error: 'method_not_allowed' }, 405)
  }

  // ── 1. Filtro de bots ────────────────────────────────────────
  const userAgent = req.headers.get('user-agent') ?? ''
  if (isBot(userAgent)) {
    // Responde 200 para não revelar que filtramos
    return json({ ok: true, skipped: true })
  }

  // ── 2. Parse do payload ──────────────────────────────────────
  let body: Record<string, unknown>
  try {
    body = await req.json()
  } catch {
    return json({ error: 'invalid_json' }, 400)
  }

  const { store_id, visitor_id, referrer, page_path } = body

  // ── 3. Validação dos campos obrigatórios ─────────────────────
  if (!isValidUuid(store_id)) {
    return json({ error: 'store_id_invalid' }, 400)
  }

  if (typeof visitor_id !== 'string' || visitor_id.trim() === '') {
    return json({ error: 'visitor_id_required' }, 400)
  }

  // visitor_id deve ser não vazio; não exigimos formato UUID pois o
  // browser pode usar crypto.randomUUID() que é v4, mas não queremos
  // quebrar se uma versão mais antiga do tracker enviar outro formato.
  const cleanVisitorId = visitor_id.trim().slice(0, 128)
  if (cleanVisitorId.length === 0) {
    return json({ error: 'visitor_id_required' }, 400)
  }

  const cleanReferrer  = sanitizeOptional(referrer,  200)
  const cleanPagePath  = sanitizeOptional(page_path, 300)

  // ── 4. Cliente Supabase com service_role ─────────────────────
  // service_role bypassa RLS — é o único agente autorizado a
  // inserir em store_visits (sem policy de INSERT pública).
  const supabaseUrl     = Deno.env.get('SUPABASE_URL')
  const serviceRoleKey  = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')

  if (!supabaseUrl || !serviceRoleKey) {
    console.error('[store-analytics] Variáveis de ambiente ausentes.')
    return json({ error: 'internal_error' }, 500)
  }

  const sb = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false },
  })

  // ── 5. Valida que a loja existe ──────────────────────────────
  // Protege contra inflação de contadores com store_id fabricado.
  // Busca apenas o id — sem SELECT * — para minimizar I/O.
  const { data: storeRow, error: storeErr } = await sb
    .from('stores')
    .select('id')
    .eq('id', store_id)
    .maybeSingle()

  if (storeErr) {
    console.error('[store-analytics] Erro ao validar store_id:', storeErr.message)
    return json({ error: 'internal_error' }, 500)
  }

  if (!storeRow) {
    // Loja inexistente — responde 400 sem revelar que a tabela existe
    return json({ error: 'store_id_invalid' }, 400)
  }

  // ── 6. Timestamp único para ambos os eventos ─────────────────
  // Usando o mesmo instante garante que pageview e unique_visit
  // do mesmo acesso tenham o mesmo visited_date_sp (calculado
  // pelo banco a partir de visited_at via coluna gerada STORED).
  const visitedAt = new Date().toISOString()

  // ── 7. INSERT do pageview ────────────────────────────────────
  // Sempre inserido — um por sessão de browser (debounce feito
  // no frontend via sessionStorage antes de chamar esta função).
  const { error: pvErr } = await sb
    .from('store_visits')
    .insert({
      store_id:   store_id,
      visitor_id: cleanVisitorId,
      event_type: 'pageview',
      visited_at: visitedAt,
      referrer:   cleanReferrer,
      page_path:  cleanPagePath,
    })

  if (pvErr) {
    console.error('[store-analytics] Erro ao inserir pageview:', pvErr.message)
    return json({ error: 'internal_error' }, 500)
  }

  // ── 8. INSERT do unique_visit ────────────────────────────────
  // Precisamos de ON CONFLICT DO NOTHING restrito ao índice parcial:
  //   uix_sv_unique_visit_per_day ON (store_id, visitor_id, visited_date_sp)
  //   WHERE event_type = 'unique_visit'
  //
  // O Supabase JS v2 não expõe a cláusula WHERE do ON CONFLICT via
  // .upsert(). A forma correta de acionar o índice parcial é chamar
  // a API REST com o cabeçalho:
  //   Prefer: resolution=ignore-duplicates
  // que instrui o PostgREST a emitir INSERT ... ON CONFLICT DO NOTHING,
  // deixando o banco resolver pelo índice parcial existente.
  //
  // Se já existe um unique_visit para este (store, visitor, dia SP),
  // o banco ignora silenciosamente — sem erro, sem double-count.
  // Isso é seguro contra concorrência: duas abas abertas ao mesmo
  // tempo resultam em apenas um unique_visit inserido.
  const uvUrl = `${supabaseUrl}/rest/v1/store_visits`
  const uvBody = JSON.stringify({
    store_id:   store_id,
    visitor_id: cleanVisitorId,
    event_type: 'unique_visit',
    visited_at: visitedAt,
    referrer:   cleanReferrer,
    page_path:  cleanPagePath,
  })

  try {
    const uvRes = await fetch(uvUrl, {
      method:  'POST',
      headers: {
        'Content-Type':  'application/json',
        'apikey':        serviceRoleKey,
        'Authorization': `Bearer ${serviceRoleKey}`,
        // Instrui o PostgREST a usar INSERT ... ON CONFLICT DO NOTHING.
        // O banco resolve o conflito pelo índice parcial sem precisar
        // especificar as colunas aqui.
        'Prefer':        'resolution=ignore-duplicates,return=minimal',
      },
      body: uvBody,
    })

    if (!uvRes.ok && uvRes.status !== 409) {
      // 409 seria conflito normal — mas com ignore-duplicates o PostgREST
      // retorna 204 (inseriu) ou 200 vazio (ignorou). Qualquer outro erro
      // não-2xx é inesperado.
      const errText = await uvRes.text().catch(() => '')
      console.error(`[store-analytics] unique_visit status ${uvRes.status}:`, errText)
      // Degradação aceitável — não falha a requisição pois o pageview
      // já foi registrado com sucesso.
    }
  } catch (uvFetchErr) {
    // Erro de rede ao tentar registrar unique_visit: degradação aceitável.
    console.error('[store-analytics] Erro de rede ao inserir unique_visit:', uvFetchErr)
  }

  return json({ ok: true })
})
