// Turning whatever a form or ad platform sends into one RKVR lead. Server only.
const { db } = require('./shared');

const SOURCES = ['tiktok', 'facebook', 'instagram', 'google', 'youtube', 'website', 'partner', 'referral', 'email', 'other'];

// tiktok / fb / ig / meta / gclid… → one of SOURCES
function normSource(v, clickIds) {
  const s = String(v || '').toLowerCase();
  if (/tiktok|^tt$/.test(s)) return 'tiktok';
  if (/insta|^ig$/.test(s)) return 'instagram';
  if (/facebook|^fb$|meta/.test(s)) return 'facebook';
  if (/youtube|^yt$/.test(s)) return 'youtube';
  if (/google|adwords|^gads$/.test(s)) return 'google';
  if (/refer/.test(s)) return 'referral';
  if (/mail/.test(s)) return 'email';
  const c = clickIds || {};
  if (c.ttclid) return 'tiktok';
  if (c.fbclid) return 'facebook';
  if (c.gclid || c.gbraid || c.wbraid) return 'google';
  return SOURCES.includes(s) ? s : (s ? 'other' : '');
}

// Field names differ by platform: email / Email / email_address / "E-mail"…
function pick(obj, names) {
  const keys = Object.keys(obj || {});
  for (const n of names) {
    const k = keys.find(x => x.toLowerCase().replace(/[^a-z]/g, '') === n);
    if (k && obj[k] != null && String(obj[k]).trim()) return String(obj[k]).trim();
  }
  return '';
}

// Google Ads lead forms send { user_column_data: [{ column_id: 'EMAIL', string_value }] }
function flattenGoogle(b) {
  if (!Array.isArray(b.user_column_data)) return b;
  const out = Object.assign({}, b);
  for (const c of b.user_column_data) {
    const id = String(c.column_id || c.column_name || '').toLowerCase();
    out[id] = c.string_value;
  }
  out.source = out.source || 'google';
  if (b.campaign_id && !out.utm_campaign) out.utm_campaign = 'google-' + b.campaign_id;
  return out;
}

function normalize(raw) {
  const b = flattenGoogle(raw || {});
  let first = pick(b, ['firstname', 'first', 'givenname', 'fname']);
  let last = pick(b, ['lastname', 'last', 'surname', 'familyname', 'lname']);
  const full = pick(b, ['fullname', 'name', 'yourname']);
  if (!first && full) { const p = full.split(/\s+/); first = p.shift(); last = last || p.join(' '); }
  const clickIds = { ttclid: pick(b, ['ttclid']), fbclid: pick(b, ['fbclid']), gclid: pick(b, ['gclid', 'gclid']), gbraid: pick(b, ['gbraid']), wbraid: pick(b, ['wbraid']) };
  const yes = v => /^(1|true|yes|on|y)$/i.test(String(v || ''));
  return {
    email: pick(b, ['email', 'emailaddress', 'useremail', 'workemail']),
    first_name: first, last_name: last,
    phone: pick(b, ['phone', 'phonenumber', 'mobile', 'mobilephone', 'cell', 'tel']),
    spa: pick(b, ['spa', 'location']) || 'mission-valley',
    sms_opt_in: yes(pick(b, ['smsoptin', 'textoptin'])),
    email_opt_in: pick(b, ['emailoptin']) ? yes(pick(b, ['emailoptin'])) : true,
    source: normSource(pick(b, ['source', 'platform', 'utmsource', 'channel']), clickIds),
    utm_source: pick(b, ['utmsource']), utm_medium: pick(b, ['utmmedium']),
    utm_campaign: pick(b, ['utmcampaign', 'campaign', 'campaignname']),
    utm_content: pick(b, ['utmcontent', 'adname', 'ad', 'creative']), utm_term: pick(b, ['utmterm', 'adsetname', 'adgroup', 'keyword']),
    landing_url: pick(b, ['landingurl', 'pageurl', 'url'])
  };
}

async function capture(lead) {
  const r = await db('rpc/capture_lead', { method: 'POST', body: { p: lead } });
  return r;   // { id, new, status }
}

module.exports = { normalize, normSource, capture, SOURCES };
