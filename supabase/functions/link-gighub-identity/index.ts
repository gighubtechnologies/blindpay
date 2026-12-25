import { createClient } from "npm:@supabase/supabase-js@2.104.1";

const corsHeaders = (origin: string | null, allowedOrigins: string[]) => {
  const headers: Record<string, string> = {
    "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Vary": "Origin",
  };

  if (origin && allowedOrigins.includes(origin)) {
    headers["Access-Control-Allow-Origin"] = origin;
  }

  return headers;
};

const json = (body: Record<string, unknown>, status: number, headers: HeadersInit) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...Object.fromEntries(new Headers(headers).entries()), "Content-Type": "application/json" },
  });

Deno.serve(async (req: Request) => {
  const allowedOrigins = (Deno.env.get("BLINDPAY_ALLOWED_ORIGINS") ?? "")
    .split(",")
    .map((value) => value.trim())
    .filter(Boolean);
  const origin = req.headers.get("origin");
  const headers = corsHeaders(origin, allowedOrigins);

  if (req.method === "OPTIONS") {
    if (origin && !allowedOrigins.includes(origin)) {
      return json({ error: "Origin is not allowed" }, 403, headers);
    }
    return new Response("ok", { status: 204, headers });
  }

  if (req.method !== "POST") {
    return json({ error: "Method not allowed" }, 405, headers);
  }

  if (origin && !allowedOrigins.includes(origin)) {
    return json({ error: "Origin is not allowed" }, 403, headers);
  }

  const blindpayUrl = Deno.env.get("SUPABASE_URL");
  const blindpayServiceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const gighubUrl = Deno.env.get("GIGHUB_SUPABASE_URL");
  const gighubAnonKey = Deno.env.get("GIGHUB_SUPABASE_ANON_KEY");

  if (!blindpayUrl || !blindpayServiceRoleKey || !gighubUrl || !gighubAnonKey || allowedOrigins.length === 0) {
    console.error("Identity-linking function is missing required configuration");
    return json({ error: "Identity linking is not configured" }, 503, headers);
  }

  const authorization = req.headers.get("authorization") ?? "";
  const blindpayToken = authorization.match(/^Bearer\s+(.+)$/i)?.[1];
  if (!blindpayToken) {
    return json({ error: "A BlindPay session is required" }, 401, headers);
  }

  let body: { gighub_access_token?: unknown };
  try {
    const rawBody = await req.text();
    if (rawBody.length > 8192) {
      return json({ error: "Request body is too large" }, 413, headers);
    }
    body = JSON.parse(rawBody);
  } catch {
    return json({ error: "A valid JSON request is required" }, 400, headers);
  }

  const gighubToken = typeof body.gighub_access_token === "string"
    ? body.gighub_access_token.trim()
    : "";
  if (!gighubToken || gighubToken.length > 4096) {
    return json({ error: "A valid Gighub session token is required" }, 400, headers);
  }

  const blindpayAdmin = createClient(blindpayUrl, blindpayServiceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const { data: blindpayAuth, error: blindpayAuthError } =
    await blindpayAdmin.auth.getUser(blindpayToken);

  if (blindpayAuthError || !blindpayAuth.user) {
    return json({ error: "The BlindPay session is invalid or expired" }, 401, headers);
  }

  const { data: blindpayProfile, error: blindpayProfileError } = await blindpayAdmin
    .from("profiles")
    .select("id, role")
    .eq("id", blindpayAuth.user.id)
    .maybeSingle();

  if (blindpayProfileError) {
    console.error("BlindPay profile lookup failed", blindpayProfileError.message);
    return json({ error: "Unable to verify the BlindPay account" }, 503, headers);
  }

  if (!blindpayProfile || blindpayProfile.role !== "customer") {
    return json({ error: "A customer BlindPay account is required for provider linking" }, 403, headers);
  }

  const gighub = createClient(gighubUrl, gighubAnonKey, {
    auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
    global: { headers: { Authorization: `Bearer ${gighubToken}` } },
  });

  const { data: gighubAuth, error: gighubAuthError } = await gighub.auth.getUser(gighubToken);
  if (gighubAuthError || !gighubAuth.user) {
    return json({ error: "The Gighub session is invalid or expired" }, 401, headers);
  }

  // Never accept a provider/profile ID from the browser. Resolve it from the
  // authenticated Gighub user and require the live provider approval flags.
  const { data: providerProfile, error: providerProfileError } = await gighub
    .from("profiles")
    .select("id, user_id, role, user_type, is_approved, is_verified_provider, is_banned, is_deleted")
    .eq("user_id", gighubAuth.user.id)
    .eq("role", "user")
    .eq("user_type", "provider")
    .eq("is_approved", true)
    .eq("is_verified_provider", true)
    .eq("is_banned", false)
    .eq("is_deleted", false)
    .maybeSingle();

  if (providerProfileError) {
    console.error("Gighub provider lookup failed", providerProfileError.message);
    return json({ error: "Unable to verify the Gighub provider account" }, 503, headers);
  }

  if (!providerProfile) {
    return json({ error: "The Gighub account is not an approved, verified provider" }, 403, headers);
  }

  const { data: existingByBlindPay, error: blindPayLinkLookupError } = await blindpayAdmin
    .from("gighub_identity_links")
    .select("id, blindpay_user_id, gighub_auth_user_id, gighub_profile_id")
    .eq("blindpay_user_id", blindpayAuth.user.id)
    .eq("status", "active")
    .maybeSingle();

  const { data: existingByGighub, error: gighubLinkLookupError } = await blindpayAdmin
    .from("gighub_identity_links")
    .select("id, blindpay_user_id, gighub_auth_user_id, gighub_profile_id")
    .eq("gighub_profile_id", providerProfile.id)
    .eq("status", "active")
    .maybeSingle();

  if (blindPayLinkLookupError || gighubLinkLookupError) {
    console.error("Identity link lookup failed");
    return json({ error: "Unable to check existing account links" }, 503, headers);
  }

  if (existingByBlindPay || existingByGighub) {
    const sameLink = existingByBlindPay?.id === existingByGighub?.id
      && existingByBlindPay?.gighub_profile_id === providerProfile.id
      && existingByBlindPay?.gighub_auth_user_id === gighubAuth.user.id
      && existingByBlindPay?.blindpay_user_id === blindpayAuth.user.id;

    if (sameLink) {
      return json({ linked: true, already_linked: true }, 200, headers);
    }

    return json({ error: "This BlindPay or Gighub provider account is already linked to another account" }, 409, headers);
  }

  const { error: insertError } = await blindpayAdmin
    .from("gighub_identity_links")
    .insert({
      blindpay_user_id: blindpayAuth.user.id,
      gighub_auth_user_id: gighubAuth.user.id,
      gighub_profile_id: providerProfile.id,
      status: "active",
    });

  if (insertError) {
    if (insertError.code === "23505") {
      return json({ error: "This account was linked in another request. Refresh and try again." }, 409, headers);
    }
    console.error("Identity link insert failed", insertError.message);
    return json({ error: "Unable to save the account link" }, 503, headers);
  }

  return json({ linked: true, already_linked: false }, 201, headers);
});
