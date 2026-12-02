// The buyer comes back from Stripe: confirm the payment and show them the gift code (public).
// body: { gift_id, session_id }  — both must match, so only the person who paid sees the code.
const { reply, stripe, db } = require('../lib/shared');
const { markPaid } = require('./stripe-webhook');

exports.handler = async event => {
  if (event.httpMethod === 'OPTIONS') return reply(event, 204, {});
  if (event.httpMethod !== 'POST') return reply(event, 405, { error: 'Use POST' });
  try {
    const { gift_id, session_id } = JSON.parse(event.body || '{}');
    if (!/^[0-9a-f-]{36}$/i.test(gift_id || '') || !/^cs_[A-Za-z0-9_]+$/.test(session_id || '')) return reply(event, 400, { error: 'Missing details.' });
    const rows = await db('gifts?select=*&id=eq.' + gift_id);
    const g = rows && rows[0];
    if (!g || g.stripe_session_id !== session_id) return reply(event, 404, { error: 'Gift not found.' });
    if (g.status === 'pending') {
      const s = await stripe('GET', 'checkout/sessions/' + session_id);
      if (s.payment_status !== 'paid') return reply(event, 200, { paid: false });
      await markPaid(s);
    }
    const fresh = (await db('gifts?select=code,kind,recipient_name,recipient_email,deliver_on,status,sent_at&id=eq.' + gift_id))[0];
    return reply(event, 200, { paid: true, gift: fresh });
  } catch (e) {
    console.error('[gift-status]', e.message);
    return reply(event, e.status || 500, { error: e.message });
  }
};
