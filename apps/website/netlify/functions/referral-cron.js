// Runs every 15 minutes (netlify.toml): puts referral bonuses that are paid as membership credit
// on the tenant's Stripe balance, retrying any that failed. The Stripe webhook also does this right away.
const { RKVR_ACCOUNT } = require('../lib/shared');
const { applyCredits } = require('../lib/referrals');

exports.handler = async () => {
  try {
    const n = await applyCredits(RKVR_ACCOUNT());
    if (n) console.log('[referral-cron] credited', n);
    return { statusCode: 200, body: JSON.stringify({ credited: n }) };
  } catch (e) {
    console.error('[referral-cron]', e.message);
    return { statusCode: 500, body: e.message };
  }
};
