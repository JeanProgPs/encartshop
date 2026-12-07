/**
 * EncartShop — Subscription Module v2
 *
 * Gerencia dois cenários distintos:
 *   A) Loja PENDING  → nunca ativou (status !== 'active')
 *   B) Loja EXPIRADA → foi ativa, assinatura venceu (expires_at ultrapassado + carência)
 */

const SubscriptionModule = (() => {
  const GRACE_PERIOD_DAYS   = 5;
  const PENDING_EXPIRE_DAYS = 7; // lojas pending expiram após 7 dias

  /**
   * Retorna o status de uma assinatura pelo campo expires_at.
   * Calcula também calendarDaysLeft (dias de calendário até o vencimento).
   */
  function getStatus(expiresAt, referenceNow = new Date()) {
    if (!expiresAt) return { expired: false, blocked: false, daysLeft: 999, calendarDaysLeft: 999, graceDaysLeft: 999 };

    const now        = referenceNow instanceof Date ? referenceNow : new Date(referenceNow);
    const expiry     = new Date(expiresAt);
    const diffMs     = expiry - now;
    const daysLeft   = Math.ceil(diffMs / 86400000);

    const todayStart  = new Date(now.getFullYear(), now.getMonth(), now.getDate());
    const expiryStart = new Date(expiry.getFullYear(), expiry.getMonth(), expiry.getDate());
    const calendarDaysLeft = Math.round((expiryStart - todayStart) / 86400000);

    const graceExpiry = new Date(expiry);
    graceExpiry.setDate(expiry.getDate() + GRACE_PERIOD_DAYS);
    const blocked = now > graceExpiry;

    return {
      expired: now > expiry,
      blocked,
      daysLeft,
      calendarDaysLeft,
      graceDaysLeft: Math.ceil((graceExpiry - now) / 86400000)
    };
  }

  /**
   * Verifica se uma loja pending expirou (criada há mais de PENDING_EXPIRE_DAYS dias).
   * Usada pela loja pública e auth guard.
   */
  function isPendingExpired(store) {
    if (!store || store.status === 'active') return false;
    if (!store.created_at) return false;
    const created = new Date(store.created_at);
    const diffDays = (Date.now() - created.getTime()) / 86400000;
    return diffDays > PENDING_EXPIRE_DAYS;
  }

  /**
   * Verifica se a loja está disponível para o público.
   * Retorna { available: bool, reason: string }
   */
  function getPublicAvailability(store) {
    if (!store) return { available: false, reason: 'not_found' };

    // Loja nunca ativada
    if (store.status === 'pending') {
      if (isPendingExpired(store)) {
        return { available: false, reason: 'pending_expired' };
      }
      return { available: false, reason: 'pending' };
    }

    if (store.status === 'maintenance') {
      return { available: false, reason: 'maintenance' };
    }

    // Loja expirada + carência esgotada
    const subStatus = getStatus(store.expires_at);
    if (subStatus.blocked) {
      return { available: false, reason: 'subscription_expired' };
    }

    return { available: true, reason: 'active' };
  }

  /**
   * Gera o objeto de alerta para o painel admin (exclusivo do Dashboard).
   * Prazos ativos antes do vencimento: 7, 5, 3 dias e hoje (0).
   */
  function getAlert(status, storePending = false) {
    // Alerta especial para lojas pending (nunca pagaram)
    if (storePending) {
      return {
        type: 'warning',
        title: 'Loja Não Publicada',
        message: 'Sua loja ainda não está visível ao público. Finalize o pagamento para ativar.',
        btnText: '💳 Ativar Loja',
        btnUrl: '/admin/pagamento.html'
      };
    }

    if (status.blocked) {
      return {
        type: 'danger',
        title: 'Loja Bloqueada',
        message: 'O período de carência terminou. Regularize seu pagamento para reativar sua loja.',
        btnText: 'Ir para Pagamento',
        btnUrl: '/admin/pagamento.html'
      };
    }

    if (status.expired) {
      return {
        type: 'danger',
        title: 'Assinatura Vencida!',
        message: `Sua loja será bloqueada em ${status.graceDaysLeft} dia(s). Pague agora para evitar interrupção.`,
        btnText: 'Pagar Agora',
        btnUrl: '/admin/pagamento.html'
      };
    }

    const calDays = status.calendarDaysLeft;

    if (calDays === 0) {
      return {
        type: 'danger',
        title: 'Assinatura Vence Hoje',
        message: 'Sua assinatura vence hoje. Renove agora para evitar interrupção do serviço.',
        btnText: 'Renovar Assinatura',
        btnUrl: '/admin/pagamento.html'
      };
    }

    if (calDays === 3) {
      return {
        type: 'danger',
        title: 'Assinatura Vence em 3 Dias',
        message: 'Faltam apenas 3 dias para o vencimento da sua assinatura. Renove para manter sua loja ativa.',
        btnText: 'Renovar Assinatura',
        btnUrl: '/admin/pagamento.html'
      };
    }

    if (calDays === 5) {
      return {
        type: 'warning',
        title: 'Atenção: Vencimento em 5 Dias',
        message: 'Sua assinatura vence em 5 dias. Antecipe a renovação para evitar bloqueios.',
        btnText: 'Renovar Assinatura',
        btnUrl: '/admin/pagamento.html'
      };
    }

    if (calDays === 7) {
      return {
        type: 'info',
        title: 'Aviso Preventivo: Vencimento em 7 Dias',
        message: 'Sua assinatura vence em 7 dias. Você já pode antecipar a renovação.',
        btnText: 'Renovar Assinatura',
        btnUrl: '/admin/pagamento.html'
      };
    }

    return null;
  }

  /**
   * Verifica se a página atual é exclusivamente o Dashboard.
   */
  function isDashboardPage() {
    if (typeof document === 'undefined') return false;
    return document.body?.dataset?.page === 'dashboard';
  }

  /**
   * Injeta banner de alerta exclusivamente no Dashboard.
   */
  function injectAlert(alert) {
    if (!alert) return;
    if (!isDashboardPage()) return;

    const bannerId = 'subscription-alert-banner';
    if (document.getElementById(bannerId)) return;

    const palette = {
      info:    { bg: '#2563eb', icon: 'ℹ️', btnColor: '#1d4ed8' },
      warning: { bg: '#f59e0b', icon: '🔔', btnColor: '#b45309' },
      danger:  { bg: 'var(--danger, #ef4444)', icon: '⚠️', btnColor: '#b91c1c' }
    };
    const style = palette[alert.type] || palette.warning;

    const banner = document.createElement('div');
    banner.id = bannerId;
    banner.style.cssText = `
      position: sticky; top: 0; z-index: 1000;
      background: ${style.bg};
      color: #fff; padding: 12px 24px;
      display: flex; align-items: center; justify-content: space-between; gap: 16px;
      box-shadow: 0 4px 12px rgba(0,0,0,0.15); font-size: 0.875rem; flex-wrap: wrap;
    `;
    const esc = typeof escapeHTML === 'function' ? escapeHTML : (s => String(s || ''));
    banner.innerHTML = `
      <div style="display:flex;align-items:center;gap:12px;">
        <span style="font-size:1.2rem">${style.icon}</span>
        <div>
          <strong style="display:block;font-size:0.75rem;text-transform:uppercase;letter-spacing:0.06em;margin-bottom:2px">${esc(alert.title)}</strong>
          <span>${esc(alert.message)}</span>
        </div>
      </div>
      <a href="${esc(alert.btnUrl)}" style="
        background:#fff;color:${style.btnColor};
        padding:8px 16px;border-radius:8px;font-weight:700;font-size:0.82rem;
        white-space:nowrap;text-decoration:none;flex-shrink:0;
      ">${esc(alert.btnText)}</a>`;

    const target = document.querySelector('.main-content') || document.body;
    target.insertBefore(banner, target.firstChild);
  }

  return { getStatus, getAlert, injectAlert, getPublicAvailability, isPendingExpired, PENDING_EXPIRE_DAYS };
})();

window.SubscriptionModule = SubscriptionModule;
