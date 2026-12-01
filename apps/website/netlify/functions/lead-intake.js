// Leads from a marketing partner's ad platforms (Facebook/Instagram, TikTok, Google lead forms), usually via Zapier
// or the platform's webhook. Each partner gets a key in HQ → Marketing → Partners; we store only its hash.
// Send the key as header  X-RKVR-Key: …  or  ?key=…  (Google lead forms: put it in the form's "Key" field).
// Accepts JSON or form fields: email (required), first_name/last_name or full_name, phone, source, utm_*, campaign_name, ad_name.
const crypto = require('crypto');
const { db } = require('../lib/shared');
const { normalize, capture } = require('../lib/leads');

const out = (status, body) => ({ statusCode: status, headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) });

exports.handler = async event => {
  if (event.httpMethod !== 'POST') return out(405, { error: 'Use POST' });
  const raw = event.isBase64Encoded ? Buffer.from(event.body || '', 'base64').toString('utf8') : (event.body || '');
  let body = {};
  const type = String(event.headers['content-type'] || event.headers['Content-Type'] || '');
  try { body = /json/.test(type) || /^\s*[{[]/.test(raw) ? JSON.parse(raw || '{}') : Object.fromEntries(new URLSearchParams(raw)); }
  catch (_) { return out(400, { error: 'Body must be JSON or form fields' }); }
  if (Array.isArray(body)) body = body[0] || {};

  const key = event.headers['x-rkvr-key'] || event.headers['X-RKVR-Key'] || (event.queryStringParameters || {}).key || body.google_key || '';
  if (!key) return out(401, { error: 'Missing key' });
  const hash = crypto.createHash('sha256').update(String(key).trim()).digest('hex');
  try {
    const p = await db('lead_partners?select=id,name,lead_count&revoked_at=is.null&key_hash=eq.' + hash);
    const partner = p && p[0];
    if (!partner) return out(401, { error: 'Unknown or revoked key' });

    const lead = normalize(body);
    if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(lead.email)) return out(422, { error: 'A valid email is required' });
    lead.partner_id = partner.id;
    if (!lead.source) lead.source = 'partner';
    if (body.is_test === true || body.is_test === 'true') lead.utm_campaign = lead.utm_campaign || 'platform-test';
    const r = await capture(lead);
    await db('lead_partners?id=eq.' + partner.id, { method: 'PATCH', prefer: 'return=minimal', body: { last_used_at: new Date().toISOString(), lead_count: partner.lead_count + (r && r.new ? 1 : 0) } });
    return out(200, { ok: true, lead_id: r && r.id, new: !!(r && r.new) });
  } catch (e) {
    console.error('[lead-intake]', e.message);
    return out(500, { error: 'Could not save the lead' });
  }
};
