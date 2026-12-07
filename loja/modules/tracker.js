/**
 * EncartShop — Loja Pública / VisitorTracker
 * Fase 3 — Rastreamento anônimo de visitas
 *
 * Responsabilidades:
 *   • Gerar e persistir um visitor_id anônimo no localStorage
 *   • Garantir que cada sessão de browser seja contada uma única vez (sessionStorage)
 *   • Disparar o registro para a Edge Function store-analytics de forma
 *     assíncrona e silenciosa — sem bloquear o carregamento da loja
 *
 * Privacidade / LGPD:
 *   • visitor_id é um UUID v4 gerado localmente via crypto.randomUUID()
 *   • Não está vinculado a nome, telefone, e-mail ou IP
 *   • Não realiza fingerprinting (sem canvas, WebGL ou análise de fontes)
 *   • Não cruza dados entre lojas — cada loja vê apenas seus registros via RLS
 *   • Pode ser apagado pelo visitante limpando o localStorage do browser
 *
 * Integração:
 *   • Chamado por StoreContext.init() após activeStore ser resolvido
 *   • Nenhuma dependência de outros módulos da vitrine
 */

window.VisitorTracker = (() => {

  // Chave de armazenamento do visitor_id — compartilhada entre todas as lojas
  // do mesmo domínio (encartshop.com). Isso é intencional: o RLS garante que
  // cada loja vê apenas seus próprios registros; o visitor_id cruzado não
  // identifica a pessoa e não é usado fora do contexto de cada loja.
  const VISITOR_KEY = '_esv'

  // Chave de sessão por loja — evita registrar a mesma sessão duas vezes
  // se o visitante recarregar a página. sessionStorage é zerado ao fechar a aba.
  const sessionKey = (storeId) => `_est_${storeId}`

  // URL da Edge Function. Usa a URL canônica do projeto Supabase.
  // Não contém secrets — a função aceita requisições públicas e valida
  // internamente o store_id contra a tabela stores.
  const ANALYTICS_URL =
    'https://mhlxxxzuyfllnauhewnb.supabase.co/functions/v1/store-analytics'

  // ── visitor_id ──────────────────────────────────────────────────

  /**
   * Retorna o visitor_id persistido ou gera um novo.
   * Fallback para timestamp+random se crypto.randomUUID() não estiver disponível
   * (browsers muito antigos ou contextos HTTP sem TLS).
   */
  function getOrCreateVisitorId() {
    try {
      let vid = localStorage.getItem(VISITOR_KEY)
      if (!vid || vid.trim() === '') {
        vid = typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
          ? crypto.randomUUID()
          : `${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`
        localStorage.setItem(VISITOR_KEY, vid)
      }
      return vid
    } catch (_) {
      // localStorage bloqueado (Safari privado, iframe sandboxado, etc.)
      // Gera um ID efêmero para esta sessão — não será persistido.
      return typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
        ? crypto.randomUUID()
        : `${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`
    }
  }

  // ── Debounce de sessão ──────────────────────────────────────────

  /**
   * Retorna true apenas na primeira chamada para este storeId nesta sessão.
   * Recarregar a página na mesma aba não contabiliza uma nova visita.
   * Abrir a mesma loja em uma nova aba contabiliza (sessionStorage é por aba).
   */
  function shouldTrack(storeId) {
    try {
      const key = sessionKey(storeId)
      if (sessionStorage.getItem(key)) return false
      sessionStorage.setItem(key, '1')
      return true
    } catch (_) {
      // sessionStorage indisponível: rastreia sempre (pior caso, contagem levemente inflada)
      return true
    }
  }

  // ── Inferência de referrer ──────────────────────────────────────

  /**
   * Extrai o hostname do document.referrer ou retorna 'direct'.
   * Nunca expõe a URL completa — apenas o domínio de origem.
   */
  function getReferrer() {
    try {
      if (!document.referrer || document.referrer.trim() === '') return 'direct'
      const url = new URL(document.referrer)
      return url.hostname || 'direct'
    } catch (_) {
      return 'direct'
    }
  }

  // ── track ───────────────────────────────────────────────────────

  /**
   * Registra a visita na Edge Function store-analytics.
   *
   * @param {string} storeId — UUID da loja (vem do StoreContext após resolução)
   *
   * Comportamento:
   *   • Fire-and-forget: não bloqueia o carregamento da loja
   *   • keepalive: true — garante envio mesmo se a aba fechar logo após o load
   *   • Silencioso em caso de falha — analytics nunca deve quebrar a vitrine
   *   • Chamado apenas uma vez por sessão por loja (shouldTrack)
   */
  function track(storeId) {
    if (!storeId || typeof storeId !== 'string') return
    if (!shouldTrack(storeId)) return

    const visitorId = getOrCreateVisitorId()

    const payload = {
      store_id:   storeId,
      visitor_id: visitorId,
      referrer:   getReferrer(),
      page_path:  window.location.pathname,
    }

    try {
      fetch(ANALYTICS_URL, {
        method:    'POST',
        headers:   { 'Content-Type': 'application/json' },
        body:      JSON.stringify(payload),
        keepalive: true,   // sobrevive ao fechamento imediato da aba
      }).catch(() => {
        // Falha de rede silenciosa — não propaga erro para o console do visitante
      })
    } catch (_) {
      // fetch indisponível ou bloqueado por extensão — ignora silenciosamente
    }
  }

  // ── API pública ─────────────────────────────────────────────────

  return { track }

})()
