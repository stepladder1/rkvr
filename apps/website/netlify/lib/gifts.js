// Digital gifts: prices, codes, and the emails that carry them. Server only.
const crypto = require('crypto');
const { db } = require('./shared');
const mail = require('./email');

const LANDING = 'https://rkvr.netlify.app/offer/';
const SESSION_CENTS = 3900;

// What a gift costs today: a month at the current membership rate (founding until the cutoff), or one session
async function priceFor(kind) {
  if (kind === 'session') return { cents: SESSION_CENTS, label: 'one RKVR session' };
  const plans = await db('membership_plans?select=price_cents,founding_price_cents,founding_cutoff&id=eq.rkvr');
  const p = (plans && plans[0]) || {};
  const today = new Date().toISOString().slice(0, 10);
  const cents = p.founding_price_cents && p.founding_cutoff && today <= p.founding_cutoff ? p.founding_price_cents : (p.price_cents || 14900);
  return { cents, label: 'a month of RKVR Unlimited' };
}

// RKVR-XXXX-XXXX, no look-alike characters (0/O, 1/I/L)
function newCode() {
  const A = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789', r = crypto.randomBytes(8);
  const s = Array.from(r, b => A[b % A.length]).join('');
  return 'RKVR-' + s.slice(0, 4) + '-' + s.slice(4);
}

const isEmail = v => /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(String(v || '').trim());
const what = g => g.kind === 'month' ? 'a month of RKVR Unlimited' : 'an RKVR session';
// Month gifts: join on the landing page with the code filled in. Session gifts: book on the website (code filled in at payment).
const redeemLink = g => g.kind === 'month' ? LANDING + '?code=' + encodeURIComponent(g.code) + '#join' : 'https://rkvr.netlify.app/?code=' + encodeURIComponent(g.code) + '#book';

function giftEmail(g, spa) {
  const from = (g.buyer_name || '').trim() || 'Someone';
  const how = g.kind === 'month'
    ? `Use it when you join RKVR Unlimited: enter your code at checkout and your first month is free. Booking opens February 1, 2027.`
    : `Use it on any session in any room: cryotherapy, red light, compression or the massage chairs. Enter your code when you pay. Booking opens February 1, 2027.`;
  const t = {
    subject: `${from} sent you ${what(g)}`,
    preheader: g.kind === 'month' ? 'Unlimited cryo, red light, compression and massage for a month.' : 'Cryo, red light, compression or massage: your pick.',
    headline: g.kind === 'month' ? 'A month of recovery, on them.' : 'One session, on them.',
    body: `Hi ${(g.recipient_name || '').trim() || 'there'},\n\n**${from}** sent you ${what(g)} at RKVR {{location}}.` +
      (g.message ? `\n\n“${String(g.message).trim().slice(0, 500)}”` : '') +
      `\n\nYour gift code: **${g.code}**\n\n${how}`,
    button_label: g.kind === 'month' ? 'Join with my gift' : 'Use my gift',
    button_url: redeemLink(g)
  };
  return mail.render(t, { first_name: g.recipient_name, email: g.recipient_email }, spa, { campaign: 'gift', why: 'You’re getting this because someone sent you an RKVR gift.' });
}

function buyerEmail(g, spa) {
  const when = g.deliver_on ? new Date(g.deliver_on + 'T12:00:00Z').toLocaleDateString('en-US', { weekday: 'long', month: 'long', day: 'numeric', timeZone: 'UTC' }) : null;
  const t = {
    subject: `Your RKVR gift for ${(g.recipient_name || g.recipient_email).trim()}`,
    preheader: 'Thanks for gifting RKVR.',
    headline: 'Thanks for gifting RKVR.',
    body: `Hi ${(g.buyer_name || '').trim() || 'there'},\n\nYou sent ${what(g)} to **${(g.recipient_name || '').trim() || g.recipient_email}** (${g.recipient_email}). ` +
      (when ? `We’ll email it to them on **${when}**.` : 'We’ve emailed it to them.') +
      `\n\nGift code: **${g.code}**\n\nKeep this email: if their copy goes missing, you can pass the code on yourself.`,
    button_label: '', button_url: ''
  };
  return mail.render(t, { first_name: g.buyer_name, email: g.buyer_email }, spa, { campaign: 'gift', why: 'You’re getting this because you bought an RKVR gift.' });
}

async function spaInfo() {
  const s = await db('spas?select=name,address,city,state,zip&slug=eq.mission-valley');
  return (s && s[0]) || {};
}

// Email a paid gift to its recipient (and a copy to the buyer). Marks it sent; never throws.
async function deliver(g) {
  if (!mail.configured()) return { ok: false, error: 'Resend not set up' };
  const spa = await spaInfo();
  const m = giftEmail(g, spa);
  const r = await mail.send({ to: g.recipient_email, subject: m.subject, html: m.html, text: m.text });
  if (!r.ok) { await db('gifts?id=eq.' + g.id, { method: 'PATCH', prefer: 'return=minimal', body: { send_error: r.error } }); return r; }
  await db('gifts?id=eq.' + g.id + '&status=eq.paid', { method: 'PATCH', prefer: 'return=minimal', body: { status: 'sent', sent_at: new Date().toISOString(), send_error: null } });
  const b = buyerEmail(g, spa);
  await mail.send({ to: g.buyer_email, subject: b.subject, html: b.html, text: b.text });
  return r;
}

module.exports = { priceFor, newCode, isEmail, deliver, giftEmail, buyerEmail, redeemLink, SESSION_CENTS };
