// The "Unsubscribe" link in every nurture email. GET shows a confirm button; POST (the button, or the
// mail app's one-click unsubscribe) takes the person off every RKVR marketing email.
const { db } = require('../lib/shared');

const page = (title, msg, form) => ({ statusCode: 200, headers: { 'Content-Type': 'text/html; charset=utf-8' }, body: `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>${title} · RKVR</title>
<style>body{margin:0;background:#0E1216;color:#F2F0EA;font:16px/1.55 system-ui,-apple-system,'Segoe UI',sans-serif;display:grid;place-items:center;min-height:100vh;padding:24px;box-sizing:border-box}
main{max-width:440px}.logo{font:900 30px/1 'Arial Black',Arial,sans-serif;letter-spacing:2px;margin-bottom:28px}.logo span{color:#F2542D}h1{font-size:26px;margin:0 0 10px}p{color:#A9B1B8;margin:0 0 22px}
button{background:#F2542D;color:#0E1216;border:0;border-radius:4px;padding:14px 22px;font:700 16px system-ui,sans-serif;cursor:pointer}a{color:#F2F0EA}</style></head>
<body><main><div class="logo">RK<span>V</span>R</div><h1>${title}</h1><p>${msg}</p>${form || ''}</main></body></html>` });

exports.handler = async event => {
  const q = event.queryStringParameters || {};
  const t = String(q.t || '');
  if (!/^[0-9a-f-]{36}$/i.test(t)) return page('Link not recognized', 'This unsubscribe link looks incomplete. Reply to any RKVR email and we’ll take you off the list.');
  if (event.httpMethod === 'POST') {
    try {
      const email = await db('rpc/unsubscribe_lead', { method: 'POST', body: { p_token: t } });
      if (!email) return page('Link not recognized', 'We couldn’t find that subscription. Reply to any RKVR email and we’ll take you off the list.');
      return page('You’re unsubscribed', 'You won’t get any more RKVR marketing emails. Booking confirmations and receipts still arrive if you book with us.', '<p><a href="https://rkvr.netlify.app">Visit RKVR</a></p>');
    } catch (e) {
      console.error('[email-unsubscribe]', e.message);
      return page('Something went wrong', 'Please try again in a moment.');
    }
  }
  return page('Unsubscribe from RKVR emails?', 'You’ll stop getting RKVR offers and news by email.', `<form method="post"><button type="submit">Unsubscribe</button></form>`);
};
