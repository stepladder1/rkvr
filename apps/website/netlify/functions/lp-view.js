// Counts a visit to a landing page (public). body: { page, utm_campaign, source, visitor }
// One row per visitor per page per day at most, so refreshes don't inflate the numbers.
const { reply, db, attribution } = require('../lib/shared');

exports.handler = async event => {
  if (event.httpMethod === 'OPTIONS') return reply(event, 204, {});
  if (event.httpMethod !== 'POST') return reply(event, 405, { error: 'Use POST' });
  try {
    const b = JSON.parse(event.body || '{}');
    const visitor = String(b.visitor || '').replace(/[^a-zA-Z0-9-]/g, '').slice(0, 40);
    if (!visitor) return reply(event, 200, { ok: true });
    const att = await attribution(b);
    if (!att.landing_page_id) return reply(event, 200, { ok: true });
    const since = new Date(Date.now() - 864e5).toISOString();
    const seen = await db('page_views?select=id&landing_page_id=eq.' + att.landing_page_id + '&visitor=eq.' + visitor + '&created_at=gte.' + since + '&limit=1');
    if (!seen || !seen.length) await db('page_views', { method: 'POST', prefer: 'return=minimal', body: { landing_page_id: att.landing_page_id, campaign_id: att.campaign_id, source: String(b.source || '').slice(0, 40) || null, visitor } });
    return reply(event, 200, { ok: true });
  } catch (e) {
    console.error('[lp-view]', e.message);
    return reply(event, 200, { ok: true });   // never bother the visitor about counting
  }
};
