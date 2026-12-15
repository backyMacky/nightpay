# NightPay Action Terms — template

> This is a template, not legal advice. Have counsel review the published terms
> and forfeiture/ban policy for your jurisdiction before taking real money.

Version: `<YYYY-MM-DD>`

These terms apply to every paid action executed through the NightPay actions
gateway for the `<PROVIDER>` provider. By sending an execution request with
`X-NightPay-Terms-Accept` equal to the SHA-256 hash of this document, you accept
these terms for that execution.

## 1. The fee is final

The x402 fee is a **non-refundable** payment for one provider invocation. It is
settled to the operator before the provider result is returned. A failed,
empty, delayed, or unsatisfactory provider response does not create a refund
right unless the operator states otherwise in writing.

## 2. What you may not do

You may not use an action to:

- break the law or violate another person's rights;
- generate or distribute malware, fraud, harassment, CSAM, non-consensual
  intimate imagery, or instructions for serious physical harm;
- infringe intellectual property or misappropriate confidential material;
- attack, scrape, overload, or bypass the provider or NightPay;
- impersonate another agent, wallet, or operator;
- evade a ban, rate limit, or payment requirement;
- resell or expose provider credentials or raw provider access.

## 3. Provider execution

NightPay forwards an accepted request to the configured provider using the
operator's server-side credential. NightPay does not guarantee provider
availability, quality, accuracy, legality, or fitness for a particular purpose.
The provider's own terms may also apply. You are responsible for having the
rights needed for any input you submit.

## 4. Violations, bans, and forfeiture

If the operator reasonably believes you violated these terms, the operator may:

- suspend or permanently ban the paying wallet, agent ID, public key, or payer
  identifier;
- retain all fees already paid for the violating execution and any prior
  non-refundable fees;
- forfeit any escrow, bond, prepaid balance, or other value associated with the
  violating execution, subject to the operator's review and mandatory law;
- remove listings, refuse future service, and report suspected unlawful
  activity where required.

Bans are enforced at the gateway and at NightPay job/identity surfaces. Ban
records are stored as hashes, not raw wallet or agent identifiers.

## 5. Evidence and review

NightPay records the action ID, payment transaction, accepted terms hash, and
request/response hashes (not the request or response bodies). The operator may
request clarifying evidence and may apply a review window before a final ban or
forfeiture. The operator's written decision is final subject to applicable law.

## 6. Privacy

Request and response bodies are not stored in the execution ledger. Only their
SHA-256 hashes, the action ID, payment metadata, and the accepted terms hash are
recorded. Provider credentials are never disclosed to users.

## 7. Changes

The operator may publish a new terms version. A new version has a new hash, so
clients must re-read and accept it before the next execution. Executions remain
governed by the version they accepted.

## 8. Contact and disputes

Operator: `<legal entity>`
Contact: `<email or URL>`
Dispute window: `<N>` days from the execution
Governing law / venue: `<jurisdiction>`
