import { createClient } from "npm:@supabase/supabase-js@2";

const url = Deno.env.get("SUPABASE_URL")!;
const options = { auth: { persistSession: false, autoRefreshToken: false } };
const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, options);

const fail = (code: string, status = 400) => Response.json({ code }, { status });

Deno.serve(async (req) => {
  if (req.method !== "POST") return fail("method_not_allowed", 405);

  const { username, password } = await req.json().catch(() => ({}));
  if (typeof username !== "string" || typeof password !== "string") {
    return fail("invalid_credentials");
  }

  const { data: email, error: lookupError } = await admin.rpc("get_login_email", {
    p_username: username,
  });
  if (lookupError) return fail("server_error", 500);
  if (!email) return fail("invalid_credentials");

  const client = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, options);
  const { data, error } = await client.auth.signInWithPassword({ email, password });
  if (error) return fail(error.code ?? "invalid_credentials");

  return Response.json({ refresh_token: data.session.refresh_token });
});
