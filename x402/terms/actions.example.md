# NightPay Action Terms — ARTEX (example)

Version: 2026-12-14

These terms apply to every paid action executed through the NightPay actions
gateway for the ARTEX provider. By sending an execution request with
`X-NightPay-Terms-Accept` equal to the SHA-256 hash of this document, you accept
these terms for that execution.

## 1. Fee is final

The x402 fee is a non-refundable payment for one provider invocation. It is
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
- evade a ban, rate limit, or payment requirement.

## 3. Provider execution

NightPay forwards an accepted request to the configured provider with the
operator's server-side credential. NightPay does not guarantee provider
availability, quality, accuracy, or fitness for a particular purpose. The
provider's own terms may also apply.

## 4. Violations, bans, and forfeiture

If the operator reasonably believes you violated these terms, the operator may:

- suspend or permanently ban the paying wallet, agent ID, public key, or payer
  identifier;
- retain all fees already paid for the violating execution and any prior
  non-refundable fees;
- forfeit any escrow, bond, or prepaid balance associated with the violating
  execution, subject to the operator's review and any mandatory law;
- report suspected unlawful activity where required.

Bans are enforced at the gateway and at NightPay job/identity surfaces. Ban
records are stored as hashes, not raw wallet or agent identifiers.

## 5. Evidence and review

The operator may request clarifying evidence and may apply a short review
window before a final ban or forfeiture. NightPay records the action ID,
payment transaction, terms hash, and request/response hashes (not the request
or response bodies). The operator's written decision is final subject to
applicable law.

## 6. Privacy

Request and response bodies are not stored in the execution ledger. Only their
SHA-256 hashes, the action ID, payment metadata, and the accepted terms hash are
recorded.

## 7. Contact

Operator contact and dispute instructions: `<operator contact>`.
