// Runs every 5 minutes (netlify.toml): the nurture drips.
//   1. leads who joined become members and leave their drips; opted-out clients are unsubscribed
//   2. new leads join the active drips they match
//   3. due emails go out, inside each drip's sending hours and days (the location's time zone)
// A step is claimed before it is sent, so nobody gets the same email twice. Paused drips wait.
const { db } = require('../lib/shared');
const mail = require('../lib/email');

const MAX = 40;                          // per run; Resend allows about 2 a second
const sleep = ms => new Promise(r => setTimeout(r, ms));
const localParts = (tz) => {
  const p = new Intl.DateTimeFormat('en-US', { timeZone: tz, hour: 'numeric', hourCycle: 'h23', weekday: 'short' }).formatToParts(new Date());
  const wd = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'].indexOf(p.find(x => x.type === 'weekday').value);
  return { hour: Number(p.find(x => x.type === 'hour').value), day: wd };
};
const inWindow = (d, tz) => { const l = localParts(tz); return l.hour >= d.send_start_hour && l.hour < d.send_end_hour && (d.send_days || []).includes(l.day); };

const SPA = 'name,address,city,state,zip,hours,time_zone';

exports.handler = async () => {
  const done = { synced: 0, enrolled: 0, sent: 0, failed: 0, waiting: 0 };
  try {
    done.synced = await db('rpc/sync_leads', { method: 'POST', body: {} });
    done.enrolled = await db('rpc/enroll_leads', { method: 'POST', body: {} });
    if (!mail.configured()) return { statusCode: 200, body: JSON.stringify(Object.assign(done, { note: 'Resend not set up' })) };

    // Gifts due today (or paid while email wasn't set up yet)
    const today = new Date().toLocaleDateString('en-CA', { timeZone: 'America/Los_Angeles' });
    const dueGifts = await db('gifts?select=*&status=eq.paid&sent_at=is.null&or=(deliver_on.is.null,deliver_on.lte.' + today + ')&order=paid_at&limit=20');
    const earlyMorning = localParts('America/Los_Angeles').hour < 7;   // scheduled gifts land from 7 AM, not at midnight
    for (const g of dueGifts || []) { if (g.deliver_on === today && earlyMorning) continue; const r = await require('../lib/gifts').deliver(g); if (r.ok) done.gifts = (done.gifts || 0) + 1; await sleep(550); }

    const due = await db('drip_enrollments?select=id,step,drip_id,lead_id&status=eq.active&next_at=lte.' + new Date().toISOString() + '&order=next_at&limit=' + (MAX * 3));
    if (!due || !due.length) return { statusCode: 200, body: JSON.stringify(done) };

    const dripIds = [...new Set(due.map(e => e.drip_id))];
    const drips = await db('drips?select=id,name,status,send_start_hour,send_end_hour,send_days,spa:spa_id(' + SPA + '),steps:drip_steps(position,wait_days,template:template_id(*))&id=in.(' + dripIds.join(',') + ')');
    const byDrip = Object.fromEntries((drips || []).map(d => [d.id, d]));
    const leads = await db('leads?select=id,email,first_name,last_name,status,email_opt_in,unsub_token,spa:spa_id(' + SPA + ')&id=in.(' + [...new Set(due.map(e => e.lead_id))].join(',') + ')');
    const byLead = Object.fromEntries((leads || []).map(l => [l.id, l]));

    for (const e of due) {
      if (done.sent + done.failed >= MAX) break;
      const d = byDrip[e.drip_id], lead = byLead[e.lead_id];
      if (!d || !lead) continue;
      if (d.status !== 'active') { done.waiting++; continue; }
      if (!lead.email_opt_in || !['new', 'nurturing'].includes(lead.status)) {
        await db('drip_enrollments?id=eq.' + e.id, { method: 'PATCH', prefer: 'return=minimal', body: { status: 'exited', exit_reason: lead.status } });
        continue;
      }
      const spa = d.spa || lead.spa || {};
      if (!inWindow(d, spa.time_zone || 'America/Los_Angeles')) { done.waiting++; continue; }
      const steps = (d.steps || []).slice().sort((a, b) => a.position - b.position);
      const step = steps.find(s => s.position === e.step);
      if (!step || !step.template) {
        await db('drip_enrollments?id=eq.' + e.id, { method: 'PATCH', prefer: 'return=minimal', body: { status: 'done' } });
        continue;
      }
      const next = steps.find(s => s.position > e.step);
      const patch = next ? { step: next.position, next_at: new Date(Date.now() + next.wait_days * 864e5).toISOString() } : { step: e.step + 1, status: 'done' };
      const claimed = await db('drip_enrollments?id=eq.' + e.id + '&step=eq.' + e.step + '&status=eq.active', { method: 'PATCH', prefer: 'return=representation', body: patch });
      if (!claimed || !claimed.length) continue;

      const m = mail.render(step.template, lead, spa, { campaign: d.name, step: e.step });
      const r = await mail.send({ to: lead.email, subject: m.subject, html: m.html, text: m.text, unsubscribe: m.ctx.unsubscribe_link });
      await db('email_sends', { method: 'POST', prefer: 'return=minimal', body: { kind: 'drip', lead_id: lead.id, drip_id: d.id, template_id: step.template.id, step: e.step, to_email: lead.email, subject: m.subject, status: r.ok ? 'sent' : 'failed', provider_id: r.id || null, error: r.error || null } });
      if (r.ok) done.sent++;
      else {
        done.failed++;
        // Try again in an hour if it was Resend having a moment; otherwise move on
        if (r.retry) await db('drip_enrollments?id=eq.' + e.id, { method: 'PATCH', prefer: 'return=minimal', body: { step: e.step, status: 'active', next_at: new Date(Date.now() + 3600e3).toISOString() } });
      }
      await sleep(550);
    }
  } catch (err) {
    console.error('[email-cron]', err.message);
    return { statusCode: 500, body: err.message };
  }
  if (done.sent || done.failed || done.enrolled) console.log('[email-cron]', JSON.stringify(done));
  return { statusCode: 200, body: JSON.stringify(done) };
};
