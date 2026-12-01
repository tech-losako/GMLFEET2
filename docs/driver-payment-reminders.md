# Driver payment reminders (brief for Codex)

Requested by Benito, 6 November 2026. Build in GM Fleet (GMLFEET2). Reuse what exists:
the SMS queue (`sms_dispatches` + `sms-dispatch` worker, Africa's Talking), the driver
payment page (`payer.html` + `araka-payments`, actions `driver-lookup`, `context`, `pay`),
the contract calendar already used for "Retard selon le calendrier réel", and the
proposed WhatsApp template `gml_rappel_versement_fr` (#30 in the template pack).

## Goal

Remind every active driver, before the money is due, how much to pay and give a link to pay
digitally. Two programmes, two rhythms.

### 1. Fleet management cars (PARTNER_DRIVER on a managed owner car)

- Rule (contract): $31 per working day, Monday–Friday. Not due on an excused day
  (sick with proof within 48 h, breakdown without repair agreement). Missed or short amounts
  are paid on Saturday before the driver works for himself.
- **Send every working day at 18:00 Kinshasa**, only if today's amount is not yet fully
  recorded (cash or verified digital), the day is not excused, and the contract is active.
  Deadline stated in the message: **21:00 today**.
- Amount = today's unpaid part + any earlier unpaid balance (state both).
- **Saturday 08:00**: if a balance is still open from the week, one reminder with the
  total to settle before working for himself.

### 2. Drive to own (DRIVE_TO_OWN)

- **Send the day before each weekly due date at 18:00 Kinshasa** (after the 6th working day
  of the cycle / the day before the contractual weekly payment), with the full amount due
  tomorrow = weekly instalment + any arrears (state both) + the due date.
- If tomorrow is not a collection day, send the day before the actual due date.

## Message (SMS now; WhatsApp only after Meta approves the template)

Keep under 2 SMS segments. French. Example, fleet management:

```
GM Fleet : bonjour {prénom}, votre versement du jour ({date}) est de {montant} USD{, dont {arriéré} USD d'arriéré}. À régler avant 21h. Payer en ligne : {lien}
```

Drive to own:

```
GM Fleet : bonjour {prénom}, votre paiement hebdomadaire de {montant} USD{, dont {arriéré} USD d'arriéré} est dû demain {date}. Préparez le montant complet. Payer en ligne : {lien}
```

- WhatsApp policy (see `whatsapp-notification-coverage.fr.md`): reminders **before** the due
  date may be submitted as a utility template (`gml_rappel_versement_fr`, add the link as a
  button/variable). Anything about **overdue** money stays SMS only.

## Payment link

- Personal, short, no login: opens `payer.html` already on this driver's contract with the
  amount pre-filled (driver can still pay a different amount if allowed today).
- Single-purpose token tied to the contract, expires after 48 h, cannot read anything except
  that driver's payment context. Reuse the existing driver access mechanism
  (`issue_driver_plate_access` / `driver-lookup`) rather than a new one.
- Never put the phone number, name or amount in the URL.

## Rules

- Idempotent: one reminder per driver per due date per kind (`event_key` like
  `pay_reminder:{contract}:{date}`); re-running the job never double-sends.
- Recheck "already paid" immediately before sending (payment may arrive between 17:59 and 18:00).
- Skip: suspended/ended contracts, excused days, drivers without a valid +243 number,
  numbers opted out.
- Respect the existing SMS pause switch (`config.enabled`).
- Times are Africa/Kinshasa (UTC+1); schedule the jobs in UTC accordingly.

## Admin

- New section "Rappels de paiement": on/off per programme, send time, today's list
  (who will get one, amount, why skipped), last 7 days with SMS status, and a "send test to
  my number" button.
- Staff can pause reminders for one driver (with a reason).

## Done when

- Tested on staging data: a paid day sends nothing; an unpaid day sends one SMS with the right
  amount and a working link; an excused day sends nothing; Saturday catch-up shows the week's
  balance; DTO reminder arrives the evening before the weekly due date.
- No duplicate on re-run. The link expires after 48 h.

Not in scope: changing amounts or contract rules, overdue/collection messages on WhatsApp.


## Implementation — 6 November 2026

The brief above is implemented in `driver-payment-reminders.js`, the private migration
`20261106095452_driver_payment_reminders.sql`, the existing `sms-dispatch` worker and
`_shared/driver-payment-reminders.ts`.

### Administration

Open **Paramètres → Rappels de paiement**, or **Administration → Rappels de paiement**.
Administrators and super administrators can see today's recipients/skips, change each
programme's enable switch and send time, inspect the last seven days, pause an individual
driver with a recorded reason, register a number's opt-out and send an example only to
their own stored staff number. History is displayed incrementally in groups of 50.
Changes use request IDs and the existing audit/finance event journals; they do not move money.

Both programme switches initially allow reminders, subject to the existing global SMS
switch. Default times remain 18:00 Kinshasa (17:00 UTC), and Saturday 08:00 Kinshasa
(07:00 UTC). The minute-based scheduler evaluates the configured local times explicitly,
so changing a setting does not require editing the cron schedule. A delayed daily reminder
is cancelled at 21:00; a delayed Saturday reminder is cancelled at noon; a weekly reminder
never goes out after its pre-due calendar day. Dispatch is performed by the existing SMS
worker, not by the browser.

### Calendar and exclusions

Amounts come from repayment rows minus signed payment allocations: verified cash and
digital payments both count, as do their reversals. Repair additions already included in
GML repayment rows are retained. No rates, fee splits, repayment rows or contract dates are
changed. Saturday shows this week's unpaid amount plus older arrears. Weekly due dates
use the existing Sunday settlement rule, not an invented collection date.

The production audit found two Drive to Own contracts with **daily** cadence. They are
listed as incompatible with the requested weekly reminder and are not silently changed.
Recorded `excluded_dates` are respected. This feature does not adjudicate illness,
proof submission within 48 hours or breakdown eligibility, and does not create an excuse
or waive a contractual debt. Staff must record exclusions through the existing contract
process; pausing reminders alone does not excuse a payment.

### Queue and payment access

A reminder's event key is `pay_reminder:{contract}:{due_date}:{kind}`. The queue also enforces
one linked reminder per driver, due date and kind, including across contract replacement.
Existing accepted/unknown attempts are never automatically resent. The worker atomically
claims the SMS and rereads payments, contract/driver status, settings, phone and opt-outs
immediately before dispatch. A payment recorded before that final read cancels a reminder
that is no longer due. A payment recorded after the provider call cannot recall an SMS
already in transit.

The short route is `/p#token=...`, served by the existing `payer.html`. It reuses
`private.driver_plate_access`, scoped to the current contract, normalized phone and plate.
Only a cryptographic token hash is saved; the SMS body and raw capability are not stored
in the dispatch journal. Each reminder capability expires 48 hours after preparation.
The URL contains no name, phone or amount. The existing payment-context authorization
remains in force. Suggested amounts are recalculated from live balances and capped by the
remaining contract balance. The page never initiates a debit automatically and shows an
already-paid notice instead of suggesting the reminder amount again.

Messages are ASCII French, checked against the 306-character two-segment GSM limit,
and contain the current amount, arrears, total and link. All reminders stay **SMS only**;
no WhatsApp collection flow or template is enabled.

### Validation

- `node tests/driver-payment-reminders-database.cjs`: actual SQL migration with isolated
  PostgreSQL fixtures; paid/partial/excused days, repairs, Saturday, weekly cadence,
  timezone boundaries, duplicate jobs, pauses, opt-outs, late-payment cancellation,
  reversals, scoped 48-hour links, expiry and authorization.
- `node tests/driver-payment-reminders-edge.cjs`: provider mocked; text length,
  current/arrears split, random token/hash separation, atomic claims, cancellation and
  fail-closed database errors. No real SMS sent.
- `node tests/driver-payment-reminders-browser.cjs`: admin controls and mobile layout,
  own-number test request, payment-link prefill, paid reminders and no automatic debit.
- Existing SMS Edge, weekly-payment and admin-workspace regression checks remain applicable.


### Production verification

The migration and SMS worker version 6 are deployed. Both programme switches and the
existing SMS switch are enabled. The live preview identifies the managed driver's
31 USD for 6 November, the two daily-cadence DTO contracts as skipped, and no weekly
collection on 7 November for the weekly contract. No reminder was queued or test SMS
sent during deployment. The authenticated service endpoint rejects unauthenticated
reminder-test requests (HTTP 401); public/authenticated database roles cannot prepare
payment capabilities. Production cron is active.


## Weekly reconciliation update — 1 December 2026

Car na ngai uses weekly settlement and six chargeable days (Monday–Saturday).
`weekly_due_day` explicitly chooses the contractual deadline; Sunday is never a
chargeable service day. The due date is fixed by agreement, not moved whenever a
partial or late payment arrives. Reminders use that same date and run at 18:00
Kinshasa on the preceding day. They describe the upcoming instalment only.

Marcel's agreed deadline is Friday, next payment 4 December. His correction uses
an audited reversal/replacement of the mistaken 25 USD receipt with the confirmed
225 USD receipt dated 27 November, followed by an explicitly separate non-cash
calendar reconciliation through that date. Original receipts, reversed allocations,
original signed totals and the prior schedule snapshot are retained. A reconciliation
is not another cash receipt or a bank deposit.

The live calendar is shared by cashier balances, driver payment context and
reminders. A current unfinished week is labelled upcoming, not overdue. Quiet
background checks never rebuild the payment page; changed records show a fixed
update button without moving the scroll position.

Confirmed cash and verified digital payments enqueue confirmations after allocation
has completed, so the GML amount is the final recorded split. Technical correction
reversals in a reconciliation do not send contradictory cancellation alerts.

Weekly WhatsApp reminders use `gml_rappel_versement_hebdomadaire_fr` only when
Meta approves its exact catalogue body and the recipient has recorded consent.
Otherwise SMS is used. A definite WhatsApp failure creates one SMS fallback; an
unknown provider outcome is not resent automatically. Runtime payment links are
encrypted for fallback and expire after the reminder day. The body in the existing
WhatsApp reminder template document is preserved; no Meta template is edited by
this deployment.


## Separate first weekly due date — 1 December 2026

`first_payment_date` remains the daily charge start. `first_weekly_due_date` is the
first actual weekly deadline (normally seven calendar days later). Daily repayment
rows are grouped in blocks of six; `settlement_on` records their shared deadline.
The next block begins with the seventh chargeable row. No short opening week is
made overdue merely because Sunday passed. Daily row dates, amounts, allocations
and receipts remain unchanged.

The cashier's activation and calendar editor show both dates separately. An admin
can record explicit bank-plan shifts by instalment number, for example
`8=2026-12-26` and `9=2027-01-02` from Henock's supplied LOLC plan. These shift
deadlines only, not daily rates, capital or interest. The audited calendar RPC is
`set_weekly_payment_calendar`; it rejects dates before their chargeable block ends.

Aristote's daily charges start 25 November; the first six are 25–28 November and
30 November–1 December. They are due 2 December (213 USD); the next six are due
9 December. His reminder is 1 December at 18:00 Kinshasa. Existing recorded
account reconciliations preserve their paid-through boundary and subsequent
agreed due dates; Marcel's pending real receipt and 4 December payment are kept.

Validation: `first-weekly-due-database.cjs`, `first-weekly-due-browser.cjs` and
the activation/calendar editor browser check. No payment is inserted or reversed
by the calendar update.


## Read-only paid-ahead visibility — 1 December 2026

Versements now includes **Réglés d’avance**. The same summary appears in the
driver file and contract: money already allocated to future deadlines, fully
covered future periods, the end of the last continuously settled service period,
and the next unpaid deadline with its remaining amount. A partial future
instalment states both the allocated amount and the remainder.

The summary uses integer cents, recorded signed allocations and the shared
settlement dates. It excludes instalments due today from the *future* advance
amount, accounts for reversals and does not treat zero-value calendar adjustments
as paid-ahead cash. Old arrears remain separate and prevent a misleading
continuously-paid-through date. This is allocated payment coverage, not a wallet
balance. No amount, allocation, due date or notification rule is changed.

Fictional examples as of 1 December: 426 USD covers the deadlines of 2 and
9 December, with 213 USD next due 16 December; 300 USD covers the first deadline
and 87 USD of the second, leaving 126 USD due 9 December. The driver-file query
is scoped to the existing contract and its schedule IDs using existing staff
read access. Verification: `payment-advance-model.cjs` and
`payment-advance-browser.cjs`, including unchanged payment/allocation fixtures.
