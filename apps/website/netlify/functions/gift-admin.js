// HQ → Marketing → Gifts (Super Admins): email a gift again, or void one (refunds are done in Stripe).
//   { resend: gift_id }   { void: gift_id }
const { reply, caller, db } = require('../lib/shared');
const gifts = require('../lib/gifts');

exports.handler = async event => {
  if (event.httpMethod === 'OPTIONS') return reply(event, 204, {});
  if (event.httpMethod !== 'POST') return reply(event, 405, { error: 'Use POST' });
  try {
    const me = await caller(event);
    if (me.role !== 'super_admin') return reply(event, 403, { error: 'Only Super Admins can do this.' });
    const b = JSON.parse(event.body || '{}');
    const id = b.resend || b.void;
    if (!/^[0-9a-f-]{36}$/i.test(id || '')) return reply(event, 400, { error: 'Which gift?' });
    const g = (await db('gifts?select=*&id=eq.' + id))[0];
    if (!g) return reply(event, 404, { error: 'Gift not found.' });
    if (b.void) {
      if (g.status === 'redeemed') return reply(event, 409, { error: 'That gift has already been used.' });
      await db('gifts?id=eq.' + id, { method: 'PATCH', prefer: 'return=minimal', body: { status: 'void' } });
      return reply(event, 200, { ok: true });
    }
    if (!['paid', 'sent'].includes(g.status)) return reply(event, 409, { error: g.status === 'pending' ? 'That gift isn’t paid yet.' : 'That gift can’t be sent: it’s ' + g.status + '.' });
    const r = await gifts.deliver(Object.assign({}, g, { status: 'paid' }));
    return r.ok ? reply(event, 200, { ok: true }) : reply(event, 502, { error: 'Couldn’t send it: ' + r.error });
  } catch (e) {
    return reply(event, e.status || 500, { error: e.message });
  }
};
