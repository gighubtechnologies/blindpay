# Gighub ↔ BlindPay identity linking

## Purpose

A BlindPay account may be linked to exactly one active Gighub provider profile, and a Gighub provider profile may be linked to exactly one active BlindPay account. The link is established only when the user proves control of both sessions.

## IDs are intentionally separate

- `gighub_auth_user_id`: the authenticated row in Gighub `auth.users`.
- `gighub_profile_id`: the Gighub `profiles.id` referenced by `jobs.provider_id`.
- `blindpay_user_id`: the authenticated row in BlindPay `auth.users`.

Never substitute one ID for another or accept any of these IDs from the browser as authority.

## Link request

The signed-in BlindPay client calls `POST /functions/v1/link-gighub-identity` with its BlindPay access token in `Authorization: Bearer ...` and JSON body:

```json
{ "gighub_access_token": "<current Gighub access token>" }
```

The function verifies the BlindPay token against BlindPay Auth and the Gighub token against Gighub Auth. It then resolves the Gighub profile using the authenticated Gighub user ID and requires:

- `role = user`
- `user_type = provider`
- `is_approved = true`
- `is_verified_provider = true`
- `is_banned = false`
- `is_deleted = false`

The BlindPay profile must exist and have `role = customer`. The function inserts the association using the server-derived IDs. The browser cannot select another provider or overwrite an existing association.

## Required Edge Function configuration

Set these values in the BlindPay Supabase Edge Function environment. Do not add them to Vite variables or commit credentials:

- `GIGHUB_SUPABASE_URL`
- `GIGHUB_SUPABASE_ANON_KEY`
- `BLINDPAY_ALLOWED_ORIGINS`: comma-separated exact origins that may call the function (include the production BlindPay web origin and the approved local development origin).

The BlindPay platform supplies `SUPABASE_URL` and `SUPABASE_SERVICE_ROLE_KEY` to the function runtime. Keep JWT verification enabled for this function. The Gighub access token is sent only in the HTTPS request body and is never logged or persisted.

## Safety and release gates

- The identity-link table is service-role-only with RLS enabled and no client policies or grants.
- The link function does not create a beneficiary, release intent, escrow journal entry, wallet transfer, or payment.
- No provider API is called and no money moves.
- Beneficiary registration must use the active identity link server-side; it must not accept an arbitrary `provider_user_ref`.
- Unlink/relink should be an audited admin workflow, not a client-side delete or reassignment.

## Verification matrix before deployment

1. Missing BlindPay token → 401.
2. Invalid/expired BlindPay token → 401.
3. Missing/invalid Gighub token → 400/401.
4. Gighub client account → 403.
5. Gighub provider not approved or not verified → 403.
6. Banned/deleted Gighub provider → 403.
7. BlindPay profile missing or not a customer → 403.
8. Same two accounts submitted twice → idempotent 200.
9. BlindPay account already linked to a different provider → 409.
10. Gighub provider already linked to another BlindPay account → 409.
11. Concurrent duplicate link attempts → unique-index conflict 409.
12. Direct anon/authenticated access to the table → denied by grants/RLS.

This change is not ready for production until the migration is applied in an isolated environment, the Edge Function secrets are configured, and the verification matrix passes. It must not be deployed with missing configuration.
