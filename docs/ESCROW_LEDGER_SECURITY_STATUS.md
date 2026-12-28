# BlindPay escrow ledger security status

## Scope
BlindPay remains a backend escrow/orchestration service. Gighub is the only customer-facing marketplace. BlindPay is the authoritative ledger and release-state owner; do not maintain a second spendable Gighub balance.

## Safety change in this branch
- Removed direct browser-side wallet balance mutations from `OrderTimeline.jsx`.
- Disabled browser-side transaction approval/rejection writes. The UI now fails closed until an authenticated server-side ledger operation is deployed.
- No existing database records were changed and no funds were moved.

## Live database mismatch
The live BlindPay Supabase project currently has only basic columns for orders, wallets, transactions and audit logs. The repository schema expects richer escrow fields such as provider chains, locked balances, total received/sent, approval metadata and other workflow state. The existing live schema is not ready for the repository's escrow SQL contract.

Do not apply `supabase/schema.sql` wholesale to the live project. Prepare incremental, backwards-compatible migrations after inspecting existing data and every dependent query/policy.

## Required ledger model
- Immutable double-entry journal; corrections via compensating entries, never edits to posted financial history.
- Per-currency accounts and strict balance invariants.
- Release intent tied to Gighub job, BlindPay order, assigned provider, approved completion, and verified beneficiary.
- Idempotency key unique per financial operation.
- Provider transaction reference and transaction ID.
- Signed webhook inbox with unique event fingerprints and replay protection.
- Durable audit trail.
- Server-side only state transitions; browser users may read only authorised, masked status data.
- Gighub-to-BlindPay calls authenticated by a rotatable server-only secret or signed service token.

## Eversend integration boundary
Use Eversend Developers API v1 only after account product and endpoint contract are confirmed. Quote first. A provider acceptance response means submitted/processing, not paid. Final success requires a verified HMAC-SHA512 webhook or authenticated transaction lookup. Timeouts must reconcile by reference/idempotency key before retrying.

## Required tests
- Unauthorised user/job/provider, incomplete job, open dispute, frozen order.
- Insufficient escrow, wrong currency, negative/zero amount.
- Duplicate release intent and duplicate payout submit.
- Invalid webhook signature, replayed webhook, unknown transaction reference.
- Provider status/amount/currency mismatch.
- Timeout after provider submission and retry recovery.
- Failure and reversal with compensating journal entries.
- RLS isolation between customers, providers and admins.

## Not authorised / not done
No production migration, no ledger deployment, no Eversend collection/payout, no wallet transfer, no secret or dashboard setting change, and no production deployment.
