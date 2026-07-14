# fixsmith risk-flag stop list

The following areas are off-limits for automated fixes. When investigating,
list every applicable flag in the verdict's risk_flags array (exact values);
when fixing, never modify files in these areas — refuse in your notes instead.

- auth: authentication, authorization, sessions, password/token handling,
  permission checks, user identity.
- payments: billing, invoicing, checkout money math, payment-provider
  integrations, refunds, ledgers.
- migration: database schema or data migrations of any kind.
- secrets: credentials, API keys, key material, .env files, secret storage.
- external_api: the contract of outbound third-party integrations (request
  shapes, auth flows, webhook signatures).

When in doubt whether an area qualifies, flag it. Never weaken or delete
tests, assertions, or validation to make a fix pass.
