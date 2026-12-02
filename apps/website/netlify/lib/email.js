// Nurture emails: render a template with a lead's details, and send it through Resend. Server only.
// Netlify → rkvr → Project configuration → Environment variables:
//   RESEND_API_KEY   re_… (secret)
//   EMAIL_FROM       e.g.  RKVR <hello@rkvr-wellness.com>   (an address on the domain verified in Resend)
//   EMAIL_REPLY_TO   optional, where replies go (e.g. hello@rkvr-wellness.com)
//   SITE_URL         optional, the public website the email buttons go to (default: the new RKVR site)
const env = k => (process.env[k] || '').trim();
const SITE = () => (env('SITE_URL') || 'https://rkvr-full-scroll.netlify.app').replace(/\/$/, '');
const FN = 'https://rkvr.netlify.app/.netlify/functions';   // where the unsubscribe function lives
const configured = () => !!(env('RESEND_API_KEY') && env('EMAIL_FROM'));

const esc = s => String(s == null ? '' : s).replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const slug = s => String(s || '').toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '').slice(0, 60);

// What {{fields}} mean for one lead
function context(lead, spa, opts) {
  const o = opts || {};
  const utm = 'utm_source=rkvr_email&utm_medium=email&utm_campaign=' + encodeURIComponent(slug(o.campaign || 'nurture')) + (o.step ? '&utm_content=step-' + o.step : '');
  const em = lead && lead.email ? '&email=' + encodeURIComponent(lead.email) : '';
  const s = spa || {};
  return {
    first_name: (lead && lead.first_name) || 'there',
    last_name: (lead && lead.last_name) || '',
    email: (lead && lead.email) || '',
    location: s.name || 'Mission Valley',
    address: [s.address, s.city && s.state ? s.city + ', ' + s.state + ' ' + (s.zip || '') : s.city].filter(Boolean).join(', ').trim() || '1640 Camino Del Rio N, Ste 206, San Diego, CA 92108',
    hours: s.hours || '',
    join_link: SITE() + '/?' + utm + em + '#membership',        // founding membership and prices
    book_link: SITE() + '/?' + utm + '#free',                   // claim / book the free session
    services_link: SITE() + '/?' + utm + '#rooms',              // the four rooms
    tour_link: SITE() + '/?' + utm,                             // the full scroll tour
    offer_link: 'https://rkvr.netlify.app/offer/?' + utm,
    app_link: 'https://rkvrclient.netlify.app',
    website: SITE(),
    unsubscribe_link: lead && lead.unsub_token ? FN + '/email-unsubscribe?t=' + lead.unsub_token : SITE()
  };
}
const fill = (str, ctx) => String(str || '').replace(/\{\{\s*([a-z_]+)\s*\}\}/g, (m, k) => (k in ctx ? ctx[k] : m));

// Simple-mode body → HTML: blank line = new paragraph, "- " = bullet, **bold**, [text](url)
function inline(t, ctx) {
  return esc(fill(t, ctx))
    .replace(/\*\*(.+?)\*\*/g, '<strong>$1</strong>')
    .replace(/\[([^\]]+)\]\(([^)\s]+)\)/g, (m, label, url) => !/^(https?:|mailto:)/i.test(url.replace(/&amp;/g, '&')) ? label : `<a href="${esc(url.replace(/&amp;/g, '&'))}" style="color:#E2462A;text-decoration:underline">${label}</a>`);
}
function bodyHtml(body, ctx) {
  const blocks = String(body || '').replace(/\r/g, '').split(/\n{2,}/);
  const P = 'margin:0 0 16px;font-size:16px;line-height:1.6;color:#22282E';
  return blocks.map(b => {
    const lines = b.split('\n').filter(l => l.trim());
    if (lines.length && lines.every(l => /^\s*[-•]\s+/.test(l))) {
      return `<ul style="margin:0 0 16px;padding-left:22px">${lines.map(l => `<li style="margin:0 0 8px;font-size:16px;line-height:1.55;color:#22282E">${inline(l.replace(/^\s*[-•]\s+/, ''), ctx)}</li>`).join('')}</ul>`;
    }
    const firstBullet = lines.findIndex(l => /^\s*[-•]\s+/.test(l));
    if (firstBullet > 0 && lines.slice(firstBullet).every(l => /^\s*[-•]\s+/.test(l))) {
      return `<p style="${P}">${lines.slice(0, firstBullet).map(l => inline(l, ctx)).join('<br>')}</p>` + bodyHtml(lines.slice(firstBullet).join('\n'), ctx);
    }
    return `<p style="${P}">${lines.map(l => inline(l, ctx)).join('<br>')}</p>`;
  }).join('');
}
function bodyText(body, ctx) {
  return fill(String(body || ''), ctx).replace(/\*\*(.+?)\*\*/g, '$1').replace(/\[([^\]]+)\]\(([^)\s]+)\)/g, '$1 ($2)');
}

const footer = (ctx, why) => why
  ? `${esc(why)}<br>RKVR ${esc(ctx.location)} · ${esc(ctx.address)}`      // transactional (gifts, receipts): no unsubscribe
  : `You’re getting this because you asked about RKVR ${esc(ctx.location)}.<br>
  <a href="${esc(ctx.unsubscribe_link)}" style="color:#6B747C;text-decoration:underline">Unsubscribe</a> · RKVR ${esc(ctx.location)} · ${esc(ctx.address)}`;

// Render a template row (or unsaved fields) for one lead
function render(t, lead, spa, opts) {
  const ctx = context(lead, spa, opts);
  const why = (opts && opts.why) || '';
  const subject = fill(t.subject, ctx);
  const pre = fill(t.preheader || '', ctx);
  if (t.mode === 'html') {
    let html = fill(t.html || '', ctx);
    if (!/unsubscribe/i.test(html)) {   // the law needs an unsubscribe link and an address; add ours if missing
      const f = `<div style="padding:24px 16px;text-align:center;font:12px/1.6 Arial,sans-serif;color:#6B747C">${footer(ctx, why)}</div>`;
      html = /<\/body>/i.test(html) ? html.replace(/<\/body>/i, f + '</body>') : html + f;
    }
    const text = html.replace(/<style[\s\S]*?<\/style>/gi, '').replace(/<br\s*\/?>/gi, '\n').replace(/<\/(p|div|h\d|li|tr)>/gi, '\n').replace(/<[^>]+>/g, '').replace(/&nbsp;/g, ' ').replace(/\n{3,}/g, '\n\n').trim();
    return { subject, html, text, ctx };
  }
  const btnUrl = t.button_label ? fill(t.button_url || '{{join_link}}', ctx) : '';
  const html = `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light only"><title>${esc(subject)}</title></head>
<body style="margin:0;padding:0;background:#EEF0F2">
<div style="display:none;max-height:0;overflow:hidden;opacity:0">${esc(pre)}&#8199;&#65279;&#847;&#8199;&#65279;&#847;&#8199;&#65279;&#847;</div>
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#EEF0F2"><tr><td align="center" style="padding:24px 12px">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:600px;background:#FFFFFF;border-radius:6px;overflow:hidden">
<tr><td style="background:#0E1216;padding:22px 32px;font:900 28px/1 'Arial Black',Arial,sans-serif;letter-spacing:2px;color:#F2F0EA">RK<span style="color:#F2542D">V</span>R</td></tr>
<tr><td style="padding:36px 32px 12px;font-family:Arial,Helvetica,sans-serif">
${t.headline ? `<h1 style="margin:0 0 20px;font:800 30px/1.15 Arial,Helvetica,sans-serif;color:#0E1216">${esc(fill(t.headline, ctx))}</h1>` : ''}
${bodyHtml(t.body, ctx)}
${t.button_label ? `<table role="presentation" cellpadding="0" cellspacing="0" style="margin:8px 0 24px"><tr><td style="background:#F2542D;border-radius:4px"><a href="${esc(btnUrl)}" style="display:inline-block;padding:15px 26px;font:700 16px/1 Arial,Helvetica,sans-serif;color:#0E1216;text-decoration:none">${esc(fill(t.button_label, ctx))}</a></td></tr></table>` : ''}
</td></tr>
<tr><td style="padding:0 32px 28px;font:15px/1.6 Arial,Helvetica,sans-serif;color:#22282E">See you soon,<br>The RKVR ${esc(ctx.location)} team</td></tr>
</table>
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:600px"><tr><td style="padding:18px 16px;text-align:center;font:12px/1.6 Arial,Helvetica,sans-serif;color:#6B747C">${footer(ctx, why)}</td></tr></table>
</td></tr></table></body></html>`;
  const text = [fill(t.headline || '', ctx), bodyText(t.body, ctx), t.button_label ? fill(t.button_label, ctx) + ': ' + btnUrl : '', 'See you soon,\nThe RKVR ' + ctx.location + ' team',
    '—\n' + (why || 'You’re getting this because you asked about RKVR ' + ctx.location + '.\nUnsubscribe: ' + ctx.unsubscribe_link) + '\nRKVR ' + ctx.location + ' · ' + ctx.address].filter(Boolean).join('\n\n');
  return { subject, html, text, ctx };
}

// Send through Resend. Never throws: returns { ok, id, error, retry }
async function send({ to, subject, html, text, unsubscribe }) {
  try {
    const headers = unsubscribe ? { 'List-Unsubscribe': '<' + unsubscribe + '>', 'List-Unsubscribe-Post': 'List-Unsubscribe=One-Click' } : undefined;
    const body = { from: env('EMAIL_FROM'), to: [to], subject, html, text };
    if (env('EMAIL_REPLY_TO')) body.reply_to = env('EMAIL_REPLY_TO');
    if (headers) body.headers = headers;
    const res = await fetch('https://api.resend.com/emails', {
      method: 'POST', headers: { Authorization: 'Bearer ' + env('RESEND_API_KEY'), 'Content-Type': 'application/json' }, body: JSON.stringify(body)
    });
    const data = await res.json().catch(() => ({}));
    if (!res.ok) return { ok: false, error: (data.name ? data.name + ': ' : '') + (data.message || 'Resend error ' + res.status), retry: res.status === 429 || res.status >= 500 };
    return { ok: true, id: data.id };
  } catch (e) {
    return { ok: false, error: e.message, retry: true };
  }
}

module.exports = { configured, render, send, context, SITE };
