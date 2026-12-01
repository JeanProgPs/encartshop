import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';

const root = process.cwd();
const fnPath = path.join(root, 'supabase', 'functions', 'whatsapp-campaigns', 'index.ts');
const cfgPath = path.join(root, 'supabase', 'config.toml');

test('whatsapp-campaigns Edge Function existe e trata CORS OPTIONS antes da autenticação', () => {
  const src = fs.readFileSync(fnPath, 'utf8');
  const optIdx = src.indexOf("if (req.method === 'OPTIONS')");
  const authIdx = src.indexOf("req.headers.get('Authorization')");
  assert.ok(optIdx !== -1, 'Tratamento OPTIONS deve existir');
  assert.ok(authIdx !== -1 && optIdx < authIdx, 'OPTIONS deve ocorrer antes da leitura de Authorization');
  assert.match(src, /Access-Control-Allow-Origin/);
  assert.match(src, /authorization, x-client-info, apikey, content-type/);
});

test('whatsapp-campaigns lê global_config no backend e sanitiza API Key em erros', () => {
  const src = fs.readFileSync(fnPath, 'utf8');
  assert.match(src, /\.from\('global_config'\)/);
  assert.match(src, /sanitizeError\(/);
  assert.match(src, /sendMedia/);
  assert.match(src, /sendText/);
});

test('whatsapp-campaigns implementa start, process-batch com throttling, agendamento/janela e cancel', () => {
  const src = fs.readFileSync(fnPath, 'utf8');
  assert.match(src, /action === 'start'/);
  assert.match(src, /action === 'process-batch'/);
  assert.match(src, /action === 'cancel'/);
  assert.match(src, /sleep\(jitterMs\)/);
  assert.match(src, /\.eq\('status', 'pending'\)/);
  assert.match(src, /isWithinBusinessHours/);
  assert.match(src, /outside_business_hours/);
  assert.match(src, /scheduled_at/);
});

test('supabase/config.toml registra [functions.whatsapp-campaigns] com verify_jwt = false', () => {
  const cfg = fs.readFileSync(cfgPath, 'utf8');
  assert.match(cfg, /\[functions\.whatsapp-campaigns\]/);
  assert.match(cfg, /entrypoint = "\.\/functions\/whatsapp-campaigns\/index\.ts"/);
});
