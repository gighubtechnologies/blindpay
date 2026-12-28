# RukaPay integration — implementation notes

Status: sandbox preparation only. No live payment calls or database changes have been made.

## Provider contract verified
- RukaPay documents MTN and Airtel mobile-money collections in UGX.
- Collection mode: PARTNER_COLLECT_MNO.
- Sandbox endpoint: https://dev-api.rukapay.net/api/v1/gateway/process-transfer-sandbox
- Production endpoint: https://api.rukapay.net/api/v1/gateway/process-transfer
- Authentication uses x-api-key; secrets must remain server-side.
- Collections require an HTTPS callbackUrl and a unique partnerReference.
- RukaPay provides status lookup by provider transaction ID or partnerReference.
- Callback payload includes partnerReference, status, transactionId, amount, fee, totalCharged, metadata and timestamp. The reviewed webhook page documents SUCCESS/FAILED callbacks but does not specify a cryptographic signature header.

## Current BlindPay findings
- Supabase project: jnsbqszlefvatxlaxnvm.
- No Edge Functions are currently deployed in this project.
- The live database schema differs materially from supabase/schema.sql in the repository. For example, the live orders table is much smaller and live wallets/transactions have fewer columns than the checked-in schema expects.
- Do not apply the repository schema wholesale to the live project. It could conflict with existing data and application assumptions.

## Proposed responsibility
BlindPay may orchestrate payment sessions and maintain the escrow/order ledger, but this must be confirmed as the single source of truth before implementation. Gighub should call a server-to-server authenticated BlindPay endpoint; the browser must never call RukaPay directly or receive provider secrets.

## Safe lifecycle
1. Gighub requests a payment session for a known job and amount.
2. BlindPay validates the caller/service credential and obtains the canonical job amount from a trusted source.
3. BlindPay creates a pending provider transaction with unique partnerReference and sends a server-side RukaPay sandbox collection request.
4. RukaPay sends a callback to BlindPay.
5. BlindPay queries RukaPay status server-to-server, validates exact reference, amount, currency and status, and idempotently records the confirmed deposit.
6. Escrow state changes only after verified settlement evidence. Job completion/release is a separate authorized action and must not be triggered by the collection callback.
7. Payouts are separately authorized and tested; beneficiary validation is required before a mobile-money or bank payout.

## Required before implementation
- Sandbox API key and partner authentication mode.
- RukaPay test numbers and documented sandbox outcomes.
- Confirmation of callback retry behavior and whether callbacks can be cryptographically authenticated; if not, status lookup is mandatory before state changes.
- Written agreement on partner wallet settlement, fees, settlement timing, reversals/refunds, escrow custody, release authority and marketplace/sub-merchant support.
- Decide whether BlindPay or Gighub owns payment initiation and transaction truth. Avoid duplicate ledgers.
- Reconcile the live database schema with repository migrations before any DDL or data changes.

## Data safety
Do not replace or reset live tables, apply schema.sql wholesale, delete existing provider integrations, or release funds automatically as part of this preparatory branch.
