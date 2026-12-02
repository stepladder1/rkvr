// The RKVR offer page's form (public). Adds the person as a lead; the nurture emails take it from there.
const { reply } = require('../lib/shared');
const { normalize, capture } = require('../lib/leads');

exports.handler = async event => {
  if (event.httpMethod === 'OPTIONS') return reply(event, 204, {});
  if (event.httpMethod !== 'POST') return reply(event, 405, { error: 'Use POST' });
  let b;
  try { b = JSON.parse(event.body || '{}'); } catch (_) { return reply(event, 400, { error: 'Bad request' }); }
  // Bots: a hidden field people never fill, and forms sent faster than a person can type
  if (b.company || (b.elapsed_ms != null && Number(b.elapsed_ms) < 1500)) return reply(event, 200, { ok: true });
  const lead = normalize(b);
  if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(lead.email)) return reply(event, 400, { error: 'Please enter a valid email address.' });
  if (!lead.source) lead.source = 'website';
  if (b.page) lead.page = String(b.page).toLowerCase().replace(/[^a-z0-9-]/g, '').slice(0, 41);   // which landing page
  try {
    const r = await capture(lead);
    return reply(event, 200, { ok: true, member: r && r.status === 'member' });
  } catch (e) {
    console.error('[lead-capture]', e.message);
    return reply(event, 500, { error: 'Something went wrong. Please try again.' });
  }
};
