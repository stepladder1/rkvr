// HQ → Marketing (Super Admins): is Resend set up, preview a template, send a test.
//   { status: true }
//   { preview: template }              template fields (saved or not) → { subject, html }
//   { test: { template, to } }         sends it to one address (works while drips are off)
const { reply, caller, db } = require('../lib/shared');
const mail = require('../lib/email');

exports.handler = async event => {
  if (event.httpMethod === 'OPTIONS') return reply(event, 204, {});
  if (event.httpMethod !== 'POST') return reply(event, 405, { error: 'Use POST' });
  try {
    const me = await caller(event);
    if (!['super_admin', 'hq_admin'].includes(me.role)) return reply(event, 403, { error: 'Only RKVR Wellness HQ can do this.' });
    const b = JSON.parse(event.body || '{}');
    const spas = await db('spas?select=name,address,city,state,zip,hours,time_zone&slug=eq.mission-valley');
    const spa = (spas && spas[0]) || {};
    const sample = { email: me.email, first_name: (me.full_name || 'Alex').split(/\s+/)[0], unsub_token: '00000000-0000-0000-0000-000000000000' };

    if (b.status) return reply(event, 200, { configured: mail.configured(), from: (process.env.EMAIL_FROM || '').trim() || null, site: mail.SITE() });
    if (b.preview) { const m = mail.render(b.preview, sample, spa, { campaign: 'preview' }); return reply(event, 200, { subject: m.subject, html: m.html }); }
    if (b.test) {
      if (me.role !== 'super_admin') return reply(event, 403, { error: 'Only Super Admins can send test emails.' });
      if (!mail.configured()) return reply(event, 400, { error: 'Resend isn’t connected yet.' });
      const to = String(b.test.to || '').trim();
      if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(to)) return reply(event, 400, { error: 'Enter a valid email address.' });
      const m = mail.render(b.test.template, Object.assign({}, sample, { email: to }), spa, { campaign: 'test' });
      const r = await mail.send({ to, subject: '[Test] ' + m.subject, html: m.html, text: m.text });
      await db('email_sends', { method: 'POST', prefer: 'return=minimal', body: { kind: 'test', template_id: b.test.template.id || null, to_email: to, subject: m.subject, status: r.ok ? 'sent' : 'failed', provider_id: r.id || null, error: r.error || null } });
      return r.ok ? reply(event, 200, { sent: true }) : reply(event, 502, { error: 'Resend didn’t send it: ' + r.error });
    }
    return reply(event, 400, { error: 'Nothing to do' });
  } catch (e) {
    return reply(event, e.status || 500, { error: e.message });
  }
};
