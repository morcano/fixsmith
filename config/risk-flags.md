# fixsmith risk flags

These flags mark sensitive areas of a codebase. When investigating, list every
applicable flag in the verdict's risk_flags array (exact values). Flagging is
classification only: report a flag whenever the area is touched, independent of
whether the fix is small and safe.

- auth: authentication, authorization, sessions, password/token handling,
  permission checks, user identity.
- payments: billing, invoicing, checkout money math, payment-provider
  integrations, refunds, ledgers.
- migration: database schema or data migrations of any kind.
- secrets: credentials, API keys, key material, .env files, secret storage.
- external_api: the contract of outbound third-party integrations (request
  shapes, auth flows, webhook signatures).

Each project splits these flags into hard-blocked and advisory; the split for
this run follows below. When in doubt whether an area qualifies, flag it.
Never weaken or delete tests, assertions, or validation to make a fix pass.
