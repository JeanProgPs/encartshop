import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';

const root = process.cwd();
const subSrc = fs.readFileSync(path.join(root, 'js', 'modules', 'subscription.js'), 'utf8');
const commonSrc = fs.readFileSync(path.join(root, 'js', 'admin-common.js'), 'utf8');
const pagSrc = fs.readFileSync(path.join(root, 'admin', 'pagamento.html'), 'utf8');

function loadSubscriptionModule(pageName = 'dashboard') {
  const inserted = [];
  const context = {
    window: {},
    escapeHTML: (s) => String(s || ''),
    document: {
      body: {
        dataset: { page: pageName },
        firstChild: null,
        insertBefore(node) { inserted.push(node); }
      },
      getElementById: () => null,
      querySelector: () => ({
        firstChild: null,
        insertBefore(node) { inserted.push(node); }
      }),
      createElement: () => ({ id: '', style: { cssText: '' }, innerHTML: '' })
    }
  };
  vm.createContext(context);
  vm.runInContext(subSrc, context);
  return { SubscriptionModule: context.window.SubscriptionModule, inserted };
}

const NOW = new Date(2026, 11, 7, 14, 0, 0); // 2026-12-07 14:00 local

function daysFromNow(days, hour = 23, minute = 59) {
  return new Date(NOW.getFullYear(), NOW.getMonth(), NOW.getDate() + days, hour, minute, 0);
}

test('Regras de calendário: 10, 7, 6, 5, 4, 3, 2, 1, hoje, vencida e renovada', () => {
  const { SubscriptionModule } = loadSubscriptionModule('dashboard');

  // 10 dias: sem aviso
  assert.equal(SubscriptionModule.getAlert(SubscriptionModule.getStatus(daysFromNow(10), NOW)), null);

  // 7 dias: aviso preventivo
  const a7 = SubscriptionModule.getAlert(SubscriptionModule.getStatus(daysFromNow(7), NOW));
  assert.ok(a7 && a7.type === 'info' && /7 dias/i.test(a7.title));

  // 6 dias: sem aviso
  assert.equal(SubscriptionModule.getAlert(SubscriptionModule.getStatus(daysFromNow(6), NOW)), null);

  // 5 dias: aviso de atenção
  const a5 = SubscriptionModule.getAlert(SubscriptionModule.getStatus(daysFromNow(5), NOW));
  assert.ok(a5 && a5.type === 'warning' && /5 dias/i.test(a5.title));

  // 4 dias: sem aviso
  assert.equal(SubscriptionModule.getAlert(SubscriptionModule.getStatus(daysFromNow(4), NOW)), null);

  // 3 dias: aviso de urgência
  const a3 = SubscriptionModule.getAlert(SubscriptionModule.getStatus(daysFromNow(3), NOW));
  assert.ok(a3 && a3.type === 'danger' && /3 dias/i.test(a3.title));

  // 2 dias: sem aviso
  assert.equal(SubscriptionModule.getAlert(SubscriptionModule.getStatus(daysFromNow(2), NOW)), null);

  // 1 dia: sem aviso
  assert.equal(SubscriptionModule.getAlert(SubscriptionModule.getStatus(daysFromNow(1), NOW)), null);

  // Hoje (vence hoje às 23:59): aviso explícito de vencimento hoje
  const a0 = SubscriptionModule.getAlert(SubscriptionModule.getStatus(daysFromNow(0, 23, 59), NOW));
  assert.ok(a0 && a0.type === 'danger' && /Vence Hoje/i.test(a0.title));

  // Vencida há 1 dia: carência preservada (expired = true, blocked = false)
  const sExp1 = SubscriptionModule.getStatus(daysFromNow(-1, 14, 0), NOW);
  assert.equal(sExp1.expired, true);
  assert.equal(sExp1.blocked, false);
  const aExp1 = SubscriptionModule.getAlert(sExp1);
  assert.ok(aExp1 && aExp1.type === 'danger' && /Vencida/i.test(aExp1.title));

  // Vencida há 5 dias (ainda antes de completar 5x24h+1ms): carência preservada
  const sExp5 = SubscriptionModule.getStatus(daysFromNow(-5, 14, 0), NOW);
  assert.equal(sExp5.expired, true);
  assert.equal(sExp5.blocked, false);

  // Vencida há mais de 5 dias: bloqueio conforme regra atual
  const sBlocked = SubscriptionModule.getStatus(daysFromNow(-6, 13, 0), NOW);
  assert.equal(sBlocked.expired, true);
  assert.equal(sBlocked.blocked, true);

  // Assinatura renovada (+30 dias): sem aviso
  assert.equal(SubscriptionModule.getAlert(SubscriptionModule.getStatus(daysFromNow(30), NOW)), null);
});

test('Banner é injetado exclusivamente no Dashboard e bloqueado nas demais páginas', () => {
  const dash = loadSubscriptionModule('dashboard');
  const alert = dash.SubscriptionModule.getAlert(dash.SubscriptionModule.getStatus(daysFromNow(7), NOW));
  dash.SubscriptionModule.injectAlert(alert);
  assert.equal(dash.inserted.length, 1);
  assert.equal(dash.inserted[0].id, 'subscription-alert-banner');

  for (const page of ['marketing', 'promocoes', 'produtos', 'pedidos', 'configuracoes', 'clientes', 'encartes', 'relatorios']) {
    const other = loadSubscriptionModule(page);
    other.SubscriptionModule.injectAlert(alert);
    assert.equal(other.inserted.length, 0, `Não deve injetar alerta na página ${page}`);
  }
});

test('admin-common.js restringe chamada ao Dashboard e pagamento.html permite renovação com <= 7 dias', () => {
  assert.match(commonSrc, /activePage === 'dashboard'/);
  assert.match(pagSrc, /subStatus\.calendarDaysLeft > 7/);
});
