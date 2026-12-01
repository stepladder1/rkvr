// Ad tracking for the RKVR offer page. Empty until the marketing firm gives us their pixel/tag IDs.
// Paste their Meta Pixel, TikTok Pixel and Google tag snippets' setup here (or ask Claude to add them).
// When someone sends the form, the page calls rkvrTrackLead(), which reports a "Lead" to whichever are loaded.
window.rkvrTrackLead = function () {
  try { if (window.fbq) window.fbq('track', 'Lead'); } catch (_) {}
  try { if (window.ttq && window.ttq.track) window.ttq.track('SubmitForm'); } catch (_) {}
  try { if (window.gtag) window.gtag('event', 'generate_lead', { currency: 'USD', value: 99 }); } catch (_) {}
};
