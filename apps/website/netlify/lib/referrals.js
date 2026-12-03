// Referral bonuses for Phenix tenants. Server only.
//   chargePaid   – a referred member's membership charge went through: count it and create any bonus it earns
//   applyCredits – put "membership credit" bonuses on the tenant's Stripe balance, so they come off their next charge.
//                  A tenant who is no longer a member is moved to the weekly bank transfer batch instead.
const { stripe, db } = require('./shared');

async function chargePaid(invoice, sub, account) {
  const client = sub && sub.metadata && sub.metadata.rkvr_client_id;
  const paid = Number(invoice && invoice.amount_paid) || 0;
  if (!client || !paid || !invoice.id) return 'no referral charge';
  const made = await db('rpc/referral_charge_paid', { method: 'POST', body: { p_client: client, p_invoice: invoice.id, p_amount: paid } }) || [];
  if (made.some(b => b.method === 'credit')) await applyCredits(account).catch(e => console.error('[referrals] credit', e.message));
  return made.length ? 'referral bonus: ' + made.map(b => b.milestone + ' ' + b.method).join(', ') : 'referral charge counted';
}

async function applyCredits(account) {
  const queue = await db('rpc/referral_credit_queue', { method: 'POST', body: {} }) || [];
  let done = 0;
  for (const q of queue) {
    if (!q.subscription) {
      // Not a member any more: pay this one by bank transfer instead
      await db('referral_bonuses?id=eq.' + q.id + '&status=eq.scheduled', { method: 'PATCH', body: { method: 'cash', status: 'in_batch', error: 'Tenant has no active membership, so this moved to bank transfer' } });
      continue;
    }
    // Claim it first, so two runs can't credit it twice
    const claimed = await db('referral_bonuses?id=eq.' + q.id + '&status=eq.scheduled', { method: 'PATCH', prefer: 'return=representation', body: { status: 'credited', settled_at: new Date().toISOString() } });
    if (!claimed || !claimed.length) continue;
    try {
      const sub = await stripe('GET', 'subscriptions/' + q.subscription, null, account);
      const txn = await stripe('POST', 'customers/' + sub.customer + '/balance_transactions', {
        amount: -Math.abs(q.amount_cents), currency: 'usd',
        description: 'RKVR referral bonus (' + (q.milestone === 'month3' ? 'month 3' : 'sign-up') + ')' + (q.guest ? ' · ' + q.guest : '') + ' · ' + q.code,
        metadata: { rkvr_referral_bonus: q.id }
      }, account);
      await db('referral_bonuses?id=eq.' + q.id, { method: 'PATCH', body: { stripe_txn: txn.id, error: null } });
      done++;
    } catch (e) {
      // Put it back so the next run tries again
      await db('referral_bonuses?id=eq.' + q.id, { method: 'PATCH', body: { status: 'scheduled', settled_at: null, error: String(e.message).slice(0, 300) } }).catch(() => {});
    }
  }
  return done;
}

module.exports = { chargePaid, applyCredits };
