-- Nurture emails rewritten for the new RKVR offer (first session free, $99 founding until Feb 2027 then $149,
-- nothing charged until opening, booking opens Feb 1 2027). Updates the five starter templates by name.

update public.email_templates set name = $q$1 · Free session saved$q$, subject = $q$Your free RKVR session is saved$q$, preheader = $q$Booking opens February 1. Here’s what to expect.$q$, mode = 'simple',
  headline = $q$Your first session is on us.$q$, body = $q$Hi {{first_name}},

Thanks for claiming your free session at RKVR {{location}}. It’s saved under this email address.

Here’s how it works:
- **Booking opens February 1, 2027.** We’ll email you that morning.
- **Pick any room:** cryotherapy, red light, compression or the massage chairs.
- **No card needed.** New guests 18+, one per person. You’ll sign a waiver and complete a quick health screening first.

Want unlimited? Founding members get every room, as often as they like, for **$99 a month**, and pay nothing until we open.$q$,
  button_label = $q$See the four rooms$q$, button_url = $q${{services_link}}$q$, updated_at = now()
 where name in ($q$1 · Founding offer$q$, $q$1 · Free session saved$q$);

update public.email_templates set name = $q$2 · Inside the four rooms$q$, subject = $q$Inside RKVR: four rooms, one membership$q$, preheader = $q$Cold, light, pressure and massage.$q$, mode = 'simple',
  headline = $q$Four rooms. One membership.$q$, body = $q$Hi {{first_name}},

Here’s what’s waiting for you at RKVR {{location}}:

- **Whole-body cryotherapy (2–3 minutes).** Dry, sub-zero air, down to −115°F. No ice bath, no water. Gloves, socks and slippers provided.
- **Red light (10–20 minutes).** A private booth between two full-height panels of warm red and near-infrared light. Goggles provided.
- **Compression (20–30 minutes).** Recline in a zero-gravity chair while air boots fill and release in waves. Fully clothed.
- **Massage chairs (15–20 minutes).** Full-body programs for your back, neck, shoulders and legs.

Your free session works in any of them.$q$,
  button_label = $q$Take the tour$q$, button_url = $q${{tour_link}}$q$, updated_at = now()
 where name in ($q$2 · Your first visit$q$, $q$2 · Inside the four rooms$q$);

update public.email_templates set name = $q$3 · How founding membership works$q$, subject = $q$$99 now, $149 later: how founding membership works$q$, preheader = $q$Lock in the founding rate. Pay nothing until we open.$q$, mode = 'simple',
  headline = $q$$99 now. $149 later.$q$, body = $q$Hi {{first_name}},

Founding membership is the best price RKVR will offer:

- **$99 a month, unlimited.** Every room, as often as you like.
- **Pay nothing until we open.** Your first $99 is charged on opening day, then monthly.
- **Your rate stays $99** for as long as your membership stays continuously active.
- **After February 2027,** new members pay $149 a month.
- **Cancel any time** with 30 days’ notice. Cancel within 5 business days of joining, or before your first charge, and you pay nothing.

Come 3 times a week and it works out to about $7.62 a visit.$q$,
  button_label = $q$Lock in $99 a month$q$, button_url = $q${{join_link}}$q$, updated_at = now()
 where name in ($q$3 · How Unlimited works$q$, $q$3 · How founding membership works$q$);

update public.email_templates set name = $q$4 · Not sure about unlimited?$q$, subject = $q$Not sure about unlimited? Start free.$q$, preheader = $q$A free first session, $39 drop-ins and a $69 day pass.$q$, mode = 'simple',
  headline = $q$Try it your way.$q$, body = $q$Hi {{first_name}},

Unlimited isn’t for everyone on day one. Here are the other ways in:

- **First session: free.** Any room, one per person. Yours is already saved.
- **Single session: $39.** One session in the room of your choice.
- **Day pass: $69.** Unlimited sessions in every room for 24 hours. Do all four.

And if you love it, the founding rate of $99 a month is there until February 2027.$q$,
  button_label = $q$See prices and passes$q$, button_url = $q${{join_link}}$q$, updated_at = now()
 where name in ($q$4 · Try one session$q$, $q$4 · Not sure about unlimited?$q$);

update public.email_templates set name = $q$5 · Lock in $99$q$, subject = $q$Lock in $99 before it’s $149$q$, preheader = $q$The founding rate is offered until February 2027.$q$, mode = 'simple',
  headline = $q$The founding rate won’t last.$q$, body = $q$Hi {{first_name}},

A quick reminder: RKVR’s founding rate is **$99 a month** for unlimited recovery, and it’s offered until February 2027. After that, new members pay $149 a month.

Join now and pay nothing until we open. Your rate stays $99 for as long as your membership stays continuously active.$q$,
  button_label = $q$Lock in $99 a month$q$, button_url = $q${{join_link}}$q$, updated_at = now()
 where name in ($q$5 · Last call$q$, $q$5 · Lock in $99$q$);
