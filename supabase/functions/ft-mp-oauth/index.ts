// Mais Festa: volta da autorização do Mercado Pago (OAuth).
// Troca o code pelo token no servidor e guarda via ft_receber_conectar (só service_role).
// Segredos necessários (Supabase > Edge Functions > Secrets): MP_CLIENT_ID, MP_CLIENT_SECRET, MP_REDIRECT, APP_URL.
import { createClient } from "jsr:@supabase/supabase-js@2";

Deno.serve(async (req) => {
  const u = new URL(req.url);
  const code = u.searchParams.get("code");
  const estado = u.searchParams.get("state");
  const app = Deno.env.get("APP_URL") ?? "https://www.maisfesta.com.br/";
  const volta = (ok: boolean) => Response.redirect(app + "?mp=" + (ok ? "ok" : "erro"), 302);
  if (!code || !estado) return volta(false);
  const r = await fetch("https://api.mercadopago.com/oauth/token", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      client_id: Deno.env.get("MP_CLIENT_ID"),
      client_secret: Deno.env.get("MP_CLIENT_SECRET"),
      grant_type: "authorization_code",
      code,
      redirect_uri: Deno.env.get("MP_REDIRECT"),
      test_token: true,
    }),
  });
  if (!r.ok) return volta(false);
  const t = await r.json();
  const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  let nome: string | null = null;
  try {
    const me = await fetch("https://api.mercadopago.com/users/me", { headers: { Authorization: "Bearer " + t.access_token } });
    if (me.ok) { const j = await me.json(); nome = j.nickname ?? null; }
  } catch (_) { /* nome é opcional */ }
  const { error } = await sb.rpc("ft_receber_conectar", {
    p_estado: estado, p_conta_id: String(t.user_id ?? ""), p_conta_nome: nome,
    p_access: t.access_token, p_refresh: t.refresh_token ?? null, p_expira_seg: t.expires_in ?? 0, p_teste: true,
  });
  return volta(!error);
});
