// Buy a digital gift (public: no RKVR account needed). Returns a Stripe Checkout link.
// body: { kind: 'month' | 'session', buyer_name, buyer_email, recipient_name, recipient_email, message, deliver_on: 'YYYY-MM-DD' | null, return_url }
// The gift is made "pending" now; Stripe's payment marks it paid, and it's emailed on deliver_on (or right away).
const { reply, stripe, db, allowedReturn, withParam, withSession, attribution } = require('../lib/shared');
const gifts = require('../lib/gifts');

exports.handler = async event => {
  if (event.httpMethod === 'OPTIONS') return reply(event, 204, {});
  if (event.httpMethod !== 'POST') return reply(event, 405, { error: 'Use POST' });
  try {
    const b = JSON.parse(event.body || '{}');
    if (!['month', 'session'].includes(b.kind)) return reply(event, 400, { error: 'Pick a gift.' });
    if (!gifts.isEmail(b.buyer_email)) return reply(event, 400, { error: 'Enter your email address.' });
    if (!gifts.isEmail(b.recipient_email)) return reply(event, 400, { error: 'Enter their email address.' });
    let deliver = null;
    if (b.deliver_on) {
      if (!/^\d{4}-\d{2}-\d{2}$/.test(b.deliver_on)) return reply(event, 400, { error: 'Pick a delivery date.' });
      const today = new Date().toLocaleDateString('en-CA', { timeZone: 'America/Los_Angeles' });
      if (b.deliver_on > today) deliver = b.deliver_on;
      if (b.deliver_on > '2027-12-31') return reply(event, 400, { error: 'Pick a delivery date within the next year.' });
    }
    const back = allowedReturn(b.return_url) ? b.return_url : 'https://rkvr.netlify.app/offer/';
    const price = await gifts.priceFor(b.kind);
    const spa = await db('spas?select=id&slug=eq.mission-valley');
    const att = await attribution(b);
    const clean = (v, n) => String(v || '').trim().slice(0, n) || null;

    let row;
    for (let i = 0; i < 3 && !row; i++) {   // a code clash is very unlikely; try again if it happens
      try {
        const r = await db('gifts', { method: 'POST', prefer: 'return=representation', body: {
          code: gifts.newCode(), kind: b.kind, amount_cents: price.cents,
          buyer_name: clean(b.buyer_name, 80), buyer_email: String(b.buyer_email).trim().toLowerCase(),
          recipient_name: clean(b.recipient_name, 80), recipient_email: String(b.recipient_email).trim().toLowerCase(),
          message: clean(b.message, 500), deliver_on: deliver, spa_id: spa && spa[0] ? spa[0].id : null, landing_page_id: att.landing_page_id, campaign_id: att.campaign_id } });
        row = r && r[0];
      } catch (e) { if (!/duplicate|unique/i.test(e.message)) throw e; }
    }
    const meta = { rkvr_kind: 'gift', rkvr_id: row.id };
    const name = b.kind === 'month' ? 'RKVR gift · one month of RKVR Unlimited' : 'RKVR gift · one session';
    const session = await stripe('POST', 'checkout/sessions', {
      mode: 'payment',
      customer_email: row.buyer_email,
      line_items: { 0: { quantity: 1, price_data: { currency: 'usd', unit_amount: price.cents, product_data: { name, description: 'For ' + (row.recipient_name || row.recipient_email) + '. Emailed with a gift code' + (deliver ? ' on ' + deliver : '') + '.' } } } },
      metadata: meta,
      payment_intent_data: { metadata: meta, description: name },
      success_url: withSession(withParam(back, 'gift', row.id)),
      cancel_url: back
    });
    await db('gifts?id=eq.' + row.id, { method: 'PATCH', prefer: 'return=minimal', body: { stripe_session_id: session.id } });
    return reply(event, 200, { url: session.url });
  } catch (e) {
    console.error('[gift-checkout]', e.message);
    return reply(event, e.status || 500, { error: e.message });
  }
};
