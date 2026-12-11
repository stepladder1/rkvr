// HQ sign-in alerts. The dashboard (rkvr-dashboard) calls this once for each new sign-in, and it emails
// who signed in, when, how and from where to the addresses in HQ_SIGNIN_ALERT_TO.
// Netlify → rkvr → Project configuration → Environment variables:
//   HQ_SIGNIN_ALERT_TO     where alerts go, one address or several separated by commas
//   HQ_SIGNIN_ALERT_TZ     optional time zone for the time in the alert (default America/New_York)
//   RESEND_API_KEY, EMAIL_FROM   the same Resend settings the nurture emails use
// Only a real, fresh sign-in sends an alert: the caller's token is checked with Supabase, and the
// sign-in it carries must be under 15 minutes old, so reopening the dashboard later doesn't alert again.
const { reply, caller } = require('../lib/shared');
const mail = require('../lib/email');

const FRESH_SECONDS = 15 * 60;
const seen = new Map();   // session id → when we alerted, so a repeat call from the same sign-in sends nothing
const ROLE_NAME = { super_admin: 'Super Admin', hq_admin: 'HQ Staff', operator: 'Spa operator', client: 'Client' };
const HOW = { password: 'Email and password', otp: 'Emailed sign-in link', magiclink: 'Emailed sign-in link', email: 'Emailed sign-in link',
  recovery: 'Password reset link', invite: 'Team invite link', signup: 'Sign-up link', sso: 'Single sign-on', oauth: 'Google or another account' };

const env = k => (process.env[k] || '').trim();
const recipients = () => env('HQ_SIGNIN_ALERT_TO').split(',').map(s => s.trim()).filter(s => /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(s));
const esc = s => String(s == null ? '' : s).replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const header = (event, k) => (event.headers && (event.headers[k] || event.headers[k.toLowerCase()])) || '';

// The token was already checked with Supabase by caller(); this only reads what it says
function claims(event) {
  try {
    const t = header(event, 'authorization').replace(/^Bearer\s+/i, '');
    return JSON.parse(Buffer.from(t.split('.')[1], 'base64url').toString('utf8')) || {};
  } catch (_) { return {}; }
}

// When the person actually signed in (not when the token was last refreshed), and how
function signInOf(c) {
  const amr = Array.isArray(c.amr) ? c.amr.filter(a => a && a.timestamp) : [];
  if (amr.length) {
    const last = amr.reduce((a, b) => (b.timestamp > a.timestamp ? b : a));
    return { at: last.timestamp, method: last.method };
  }
  return { at: c.iat || 0, method: '' };
}

function device(ua) {
  ua = String(ua || '');
  const os = /iPhone/.test(ua) ? 'iPhone' : /iPad/.test(ua) ? 'iPad' : /Android/.test(ua) ? 'Android' : /Mac OS X|Macintosh/.test(ua) ? 'Mac'
    : /Windows/.test(ua) ? 'Windows' : /CrOS/.test(ua) ? 'Chromebook' : /Linux/.test(ua) ? 'Linux' : '';
  const br = /Edg\//.test(ua) ? 'Edge' : /OPR\//.test(ua) ? 'Opera' : /Firefox\/|FxiOS/.test(ua) ? 'Firefox' : /Chrome\/|CriOS/.test(ua) ? 'Chrome' : /Safari\//.test(ua) ? 'Safari' : '';
  return [br, os].filter(Boolean).join(' on ') || 'Unknown device';
}

// Netlify adds the visitor's approximate location as base64 JSON in x-nf-geo
function place(event) {
  try {
    const g = JSON.parse(Buffer.from(header(event, 'x-nf-geo'), 'base64').toString('utf8'));
    return [g.city, g.subdivision && g.subdivision.code, g.country && (g.country.code === 'US' ? '' : g.country.name)].filter(Boolean).join(', ');
  } catch (_) { return ''; }
}

function when(sec) {
  return new Intl.DateTimeFormat('en-US', { timeZone: env('HQ_SIGNIN_ALERT_TZ') || 'America/New_York', weekday: 'short', month: 'short', day: 'numeric',
    hour: 'numeric', minute: '2-digit', timeZoneName: 'short' }).format(new Date(sec * 1000));
}

exports.handler = async event => {
  if (event.httpMethod === 'OPTIONS') return reply(event, 204, {});
  if (event.httpMethod !== 'POST') return reply(event, 405, { error: 'Use POST' });
  try {
    const me = await caller(event);   // 401 unless the token is a real, current RKVR sign-in
    const c = claims(event);
    const s = signInOf(c);
    const now = Math.floor(Date.now() / 1000);
    if (!s.at || now - s.at > FRESH_SECONDS) return reply(event, 200, { sent: false, reason: 'not a new sign-in' });
    const key = c.session_id || (me.id + ':' + s.at);
    for (const [k, t] of seen) if (now - t > FRESH_SECONDS) seen.delete(k);
    if (seen.has(key)) return reply(event, 200, { sent: false, reason: 'already sent' });

    const to = recipients();
    if (!to.length || !mail.configured()) {
      console.warn('[hq-signin-alert] not set up: HQ_SIGNIN_ALERT_TO, RESEND_API_KEY or EMAIL_FROM is missing');
      return reply(event, 200, { sent: false, reason: 'not set up' });
    }
    seen.set(key, now);

    const name = me.full_name || me.email || 'Someone';
    const hq = me.role === 'super_admin' || me.role === 'hq_admin';
    const role = ROLE_NAME[me.role] || me.role || 'No role';
    const ip = header(event, 'x-nf-client-connection-ip') || String(header(event, 'x-forwarded-for')).split(',')[0].trim();
    const rows = [
      ['Who', name + (me.full_name && me.email ? ' (' + me.email + ')' : '')],
      ['Role', hq ? role : role + ', so the dashboard showed them no HQ data'],
      ['When', when(s.at)],
      ['How', HOW[s.method] || s.method || 'Unknown'],
      ['Device', device(header(event, 'user-agent'))],
      ['Where', [place(event), ip ? 'IP ' + ip : ''].filter(Boolean).join(' · ') || 'Unknown']
    ];
    const subject = (hq ? 'RKVR HQ sign-in: ' : 'RKVR HQ sign-in (no HQ access): ') + name;
    const html = `<!doctype html><html><body style="margin:0;padding:24px;background:#EEF0F2;font-family:Arial,Helvetica,sans-serif">
<table role="presentation" cellpadding="0" cellspacing="0" style="max-width:560px;width:100%;background:#fff;border-radius:6px">
<tr><td style="padding:24px 28px 8px"><h1 style="margin:0 0 6px;font-size:20px;color:#0E1216">${esc(name)} signed in to RKVR Wellness HQ</h1>
<p style="margin:0 0 16px;font-size:14px;color:#6B747C">rkvr-dashboard.netlify.app</p></td></tr>
<tr><td style="padding:0 28px 24px"><table role="presentation" cellpadding="0" cellspacing="0" style="width:100%;font-size:15px;color:#22282E">
${rows.map(([k, v]) => `<tr><td style="padding:6px 16px 6px 0;color:#6B747C;vertical-align:top;white-space:nowrap">${esc(k)}</td><td style="padding:6px 0">${esc(v)}</td></tr>`).join('')}
</table>
<p style="margin:18px 0 0;font-size:13px;color:#6B747C">If you don’t recognize this sign-in, remove the person or change their role in HQ → Team.</p></td></tr>
</table></body></html>`;
    const text = name + ' signed in to RKVR Wellness HQ (rkvr-dashboard.netlify.app)\n\n' + rows.map(([k, v]) => k + ': ' + v).join('\n')
      + '\n\nIf you don’t recognize this sign-in, remove the person or change their role in HQ → Team.';

    const results = await Promise.all(to.map(addr => mail.send({ to: addr, subject, html, text })));
    const failed = results.filter(r => !r.ok);
    if (failed.length) {
      console.error('[hq-signin-alert]', failed.map(r => r.error).join('; '));
      if (failed.length === results.length) { seen.delete(key); return reply(event, 502, { sent: false, error: 'The alert email didn’t send.' }); }
    }
    return reply(event, 200, { sent: true });
  } catch (e) {
    return reply(event, e.status || 500, { error: e.message });
  }
};
