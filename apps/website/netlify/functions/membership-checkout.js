// Starts RKVR Unlimited sign-up: returns a Stripe Checkout link.
//  • A signed-in client joins for themselves (website, client app).
//  • Spa staff (front-desk iPad, RKVR Pro) can sign someone up: body.for = { name, email, phone, spa_id, visit_id }.
//  • Anyone can join from the landing page without signing in first: body.guest = { name, email, phone }.
//  • body.gift_code: a month gift adds a free month before the first charge.
//    Their RKVR account is made if they don't have one yet.
// Founding rate if they join by the plan's cutoff date (locked in for as long as they stay).
// Before opening day (plan.billing_starts) nothing is charged: Stripe holds the first charge until 7 AM Pacific that day.
const { reply, stripe, db, caller, allowedReturn, isStaffFor, findOrCreateClient, customerFor, withParam, withSession, attribution } = require('../lib/shared');

exports.handler = async event => {
  if (event.httpMethod === 'OPTIONS') return reply(event, 204, {});
  if (event.httpMethod !== 'POST') return reply(event, 405, { error: 'Use POST' });
  try {
    const body = JSON.parse(event.body || '{}');
    const back = allowedReturn(body.return_url) ? body.return_url : 'https://rkvr.netlify.app/';
    const hasAuth = !!(event.headers && (event.headers.authorization || event.headers.Authorization));
    const me = hasAuth || !body.guest ? await caller(event) : null;

    let who = me;
    if (!me) {   // joining from the landing page: make (or find) their RKVR account by email
      const g = body.guest || {};
      const mv = await db('spas?select=id&slug=eq.mission-valley');
      const spaId = mv && mv[0] ? mv[0].id : null;
      who = await findOrCreateClient({ email: g.email, name: String(g.name || '').slice(0, 80), phone: String(g.phone || '').slice(0, 40), spaId });
      if (!who.home_spa_id && spaId) { await db('profiles?id=eq.' + who.id, { method: 'PATCH', body: { home_spa_id: spaId } }); who.home_spa_id = spaId; }
    }
    if (body.for) {
      const f = body.for;
      if (!f.spa_id || !(await isStaffFor(me, f.spa_id))) return reply(event, 403, { error: 'Only staff at this spa can sign someone up.' });
      who = await findOrCreateClient({ email: f.email, name: f.name, phone: f.phone, spaId: f.spa_id });
      if (!who.home_spa_id) { await db('profiles?id=eq.' + who.id, { method: 'PATCH', body: { home_spa_id: f.spa_id } }); who.home_spa_id = f.spa_id; }
      if (f.visit_id) await db('visits?id=eq.' + f.visit_id + '&spa_id=eq.' + f.spa_id + '&client_id=is.null', { method: 'PATCH', body: { client_id: who.id } });
    }

    const live = await db('memberships?select=id,status&client_id=eq.' + who.id + '&status=in.(pending,active,past_due,paused)');
    if (live && live.some(m => m.status !== 'pending')) return reply(event, 409, { error: (body.for ? 'They’re' : 'You’re') + ' already a member.', code: 'already_member' });

    const plans = await db('membership_plans?select=*&id=eq.rkvr');
    const plan = plans && plans[0];
    if (!plan || !plan.active) return reply(event, 400, { error: 'Membership isn’t available right now.' });
    const today = new Date().toISOString().slice(0, 10);
    const founding = !!(plan.founding_price_cents && plan.founding_cutoff && today <= plan.founding_cutoff);
    const rate = founding ? plan.founding_price_cents : plan.price_cents;

    const customer = await customerFor(who);
    // Uses the Stripe prices saved on the plan if there are any; otherwise describes the price here.
    const savedPrice = founding ? plan.stripe_founding_price_id : plan.stripe_price_id;
    const lineItem = savedPrice ? { price: savedPrice, quantity: 1 } : {
      quantity: 1,
      price_data: { currency: 'usd', unit_amount: rate, recurring: { interval: 'month' }, product_data: { name: plan.name + (founding ? ' · founding rate' : '') } }
    };
    const meta = { rkvr_client_id: who.id, rkvr_plan: 'rkvr', rkvr_rate_cents: String(rate), rkvr_founding: founding ? '1' : '0', rkvr_home_spa: who.home_spa_id || '', rkvr_signed_up_by: body.for && me ? me.id : '' };
    // Landing page and ad campaign this join came from (for HQ's campaign results)
    const att = await attribution(body);
    if (att.landing_page_id) meta.rkvr_page = att.landing_page_id;
    if (att.campaign_id) meta.rkvr_campaign = att.campaign_id;

    // A month gift: check it now (it's marked used when the membership starts)
    let gift = null;
    if (body.gift_code) {
      const code = String(body.gift_code).trim().toUpperCase();
      const g = await db('gifts?select=code,kind,status&code=eq.' + encodeURIComponent(code));
      gift = g && g[0];
      if (!gift || !['paid', 'sent'].includes(gift.status)) return reply(event, 400, { error: 'That gift code isn’t valid or has already been used.', code: 'bad_gift' });
      if (gift.kind !== 'month') return reply(event, 400, { error: 'That’s a session gift. Use it when you pay for a session.', code: 'wrong_gift' });
      meta.rkvr_gift = gift.code;
    }

    // Joining before opening day: card saved now, first charge on opening day (Stripe needs it 2+ days out).
    // A month gift pushes the first charge one month later.
    const startAt = plan.billing_starts ? Date.parse(plan.billing_starts + 'T15:00:00Z') : 0;   // 7 AM Pacific
    let freeUntil = startAt > Date.now() + 49 * 3600e3 ? startAt : 0;
    if (gift) { const d = new Date(freeUntil || Date.now()); d.setUTCMonth(d.getUTCMonth() + 1); freeUntil = d.getTime(); }
    const deferred = freeUntil > 0;
    const subData = { metadata: meta };
    if (deferred) { subData.trial_end = String(Math.floor(freeUntil / 1000)); meta.rkvr_billing_starts = new Date(freeUntil).toISOString().slice(0, 10); }
    const params = {
      mode: 'subscription',
      customer,
      client_reference_id: who.id,
      line_items: { 0: lineItem },
      subscription_data: subData,
      metadata: meta,
      allow_promotion_codes: 'true',
      success_url: withSession(withParam(back, 'joined', '1')),
      cancel_url: back
    };
    if (deferred) {
      const day = new Date(freeUntil).toLocaleDateString('en-US', { month: 'long', day: 'numeric', year: 'numeric', timeZone: 'America/Los_Angeles' });
      const msg = gift
        ? `Your gift covers your first month. Nothing is charged today; your first $${rate / 100} is charged on ${day}, then monthly.`
        : `Nothing is charged today. Your first $${rate / 100} is charged on opening day, ${day}, then monthly. Cancel before then and you pay nothing.`;
      params.custom_text = { submit: { message: msg } };
    }
    const session = await stripe('POST', 'checkout/sessions', params);
    return reply(event, 200, { url: session.url });
  } catch (e) {
    return reply(event, e.status || 500, { error: e.message });
  }
};
