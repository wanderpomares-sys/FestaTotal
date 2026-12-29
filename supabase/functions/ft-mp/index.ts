// Mais Festa: integração com o Mercado Pago (servidor).
// acao=cobrar  -> cria a página segura do Mercado Pago (Checkout Pro) para Pix ou cartão de uma cobrança do app
// acao=aviso   -> aviso (webhook) do Mercado Pago: confere o pagamento na API e libera o crédito
// acao=oauth   -> volta da autorização do gestor (Conectar Mercado Pago)
// Tokens ficam só no banco (cofre e tabela sem acesso pelo app); nada sensível é devolvido ao celular.
import { createClient } from "jsr:@supabase/supabase-js@2";

const MP = "https://api.mercadopago.com";
const URL_FN = Deno.env.get("SUPABASE_URL")! + "/functions/v1/ft-mp";
const APP = "https://www.maisfesta.com.br/";
const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-client-info", "Access-Control-Allow-Methods": "GET, POST, OPTIONS" };
const json = (d: unknown, s = 200) => new Response(JSON.stringify(d), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });

async function rpc(fn: string, args: Record<string, unknown>) {
  const { data, error } = await sb.rpc(fn, args);
  if (error) throw new Error(error.message);
  return data;
}

async function cobrar(pixId: string, userId: string, origem: string) {
  const c = await rpc("ft__mp_cobranca", { p_pix: pixId, p_user: userId });
  if (c.mp_link) return { forma: c.forma, link: c.mp_link, teste: c.teste, origem };  // a mesma cobrança não abre duas páginas
  const aviso = `${URL_FN}?acao=aviso&p=${c.id}`;
  const h = { "Content-Type": "application/json", Authorization: `Bearer ${c.token}`, "X-Idempotency-Key": `mf-${c.txid}` };
  const desc = c.fim === "credito" ? `Crédito na festa ${c.festa}` : c.fim === "kit" ? `Kit da festa ${c.festa}` : `Pedido na festa ${c.festa}`;
  const taxa = c.conectada && Number(c.taxa_app) > 0 ? Math.min(Number(c.taxa_app), Number(c.valor) * 0.2) : 0;
  const volta = `${APP}?mp=volta&p=${c.id}`;
  const pref: Record<string, unknown> = {
    items: [{ id: c.txid, title: desc, quantity: 1, unit_price: Number(c.valor), currency_id: "BRL" }],
    payer: c.email ? { email: c.email } : undefined,
    external_reference: c.txid, notification_url: aviso,
    back_urls: { success: volta, failure: volta, pending: volta }, auto_return: "approved",
    // página segura do Mercado Pago: no Pix só aparece o Pix; no cartão, crédito e débito
    payment_methods: c.forma === "pix"
      ? { excluded_payment_types: [{ id: "credit_card" }, { id: "debit_card" }, { id: "prepaid_card" }, { id: "ticket" }, { id: "atm" }], installments: 1 }
      : { excluded_payment_types: [{ id: "ticket" }, { id: "bank_transfer" }, { id: "atm" }], installments: 1 },
    expires: true, expiration_date_to: new Date(c.expira_em).toISOString().replace("Z", "-00:00"),
    statement_descriptor: "MAISFESTA",
  };
  if (taxa) pref.marketplace_fee = Math.round(taxa * 100) / 100;
  const r = await fetch(`${MP}/checkout/preferences`, { method: "POST", headers: { ...h, "X-Idempotency-Key": `mfp-${c.txid}` }, body: JSON.stringify(pref) });
  const p = await r.json();
  if (!r.ok) throw new Error(`Mercado Pago recusou a cobrança (${r.status}${p.message ? ": " + p.message : ""})`);
  const link = c.teste ? (p.sandbox_init_point || p.init_point) : p.init_point;
  await rpc("ft__mp_marcar", { p_pix: c.id, p_pagamento: null, p_link: link });
  return { forma: c.forma, preferencia: p.id, link, teste: c.teste, origem };
}

// confere na API do Mercado Pago (nunca confia no corpo do aviso) e libera o crédito
async function conferir(pagamentoId: string, pixId: string | null) {
  let pid = pixId;
  let info = pid ? await rpc("ft__mp_token_pix", { p_pix: pid }) : null;
  const token = info?.token ?? (await rpc("ft__segredo", { p_nome: "mp_test_access_token" }));
  if (!token) return { ok: false, motivo: "sem token" };
  const r = await fetch(`${MP}/v1/payments/${encodeURIComponent(pagamentoId)}`, { headers: { Authorization: `Bearer ${token}` } });
  if (!r.ok) return { ok: false, motivo: `pagamento não encontrado (${r.status})` };
  const p = await r.json();
  if (!pid) { pid = await rpc("ft__mp_pix_por_txid", { p_txid: p.external_reference }); if (!pid) return { ok: false, motivo: "cobrança desconhecida" }; info = await rpc("ft__mp_token_pix", { p_pix: pid }); }
  if (p.external_reference !== info.txid) return { ok: false, motivo: "referência diferente" };
  if (p.status !== "approved") return { ok: false, status: p.status };
  const res = await rpc("ft_pix_confirmar", { p_txid: info.txid, p_valor: Number(p.transaction_amount) });
  await rpc("ft__mp_marcar", { p_pix: pid, p_pagamento: String(p.id), p_link: null });
  return { ok: true, resultado: res };
}

async function oauth(u: URL) {
  const code = u.searchParams.get("code"), estado = u.searchParams.get("state");
  if (!code || !estado) return Response.redirect(APP + "?mp=erro", 302);
  const cid = (await sb.from("ft_config").select("valor").eq("chave", "mp_client_id").maybeSingle()).data?.valor;
  const segredo = await rpc("ft__segredo", { p_nome: "mp_client_secret" });
  const modo = (await sb.from("ft_config").select("valor").eq("chave", "mp_modo").maybeSingle()).data?.valor;
  if (!cid || !segredo) return Response.redirect(APP + "?mp=erro", 302);
  const r = await fetch(`${MP}/oauth/token`, { method: "POST", headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ client_id: cid, client_secret: segredo, grant_type: "authorization_code", code, redirect_uri: `${URL_FN}?acao=oauth`, test_token: modo !== "real" }) });
  if (!r.ok) return Response.redirect(APP + "?mp=erro", 302);
  const t = await r.json();
  let nome: string | null = null;
  try { const me = await fetch(`${MP}/users/me`, { headers: { Authorization: `Bearer ${t.access_token}` } }); if (me.ok) nome = (await me.json()).nickname ?? null; } catch (_) { /* opcional */ }
  try {
    await rpc("ft_receber_conectar", { p_estado: estado, p_conta_id: String(t.user_id ?? ""), p_conta_nome: nome, p_access: t.access_token,
      p_refresh: t.refresh_token ?? null, p_expira_seg: t.expires_in ?? 0, p_teste: modo !== "real" });
  } catch (_) { return Response.redirect(APP + "?mp=erro", 302); }
  return Response.redirect(APP + "?mp=ok", 302);
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  const u = new URL(req.url);
  const acao = u.searchParams.get("acao");
  try {
    if (acao === "oauth") return await oauth(u);
    if (acao === "aviso") {
      let id = u.searchParams.get("data.id") || u.searchParams.get("id");
      let tipo = u.searchParams.get("type") || u.searchParams.get("topic");
      if (req.method === "POST") { try { const b = await req.json(); id = b?.data?.id ?? id; tipo = b?.type ?? b?.topic ?? tipo; } catch (_) { /* sem corpo */ } }
      if (tipo && tipo !== "payment") return json({ ok: true, ignorado: tipo });
      if (!id) return json({ ok: true });
      const r = await conferir(String(id), u.searchParams.get("p"));
      return json(r);
    }
    if (acao === "teste") {
      const chave = await rpc("ft__segredo", { p_nome: "mf_teste_chave" });
      if (!chave || u.searchParams.get("k") !== chave) return json({ erro: "não autorizado" }, 403);
      return json({ cobranca: await cobrar(u.searchParams.get("pix")!, u.searchParams.get("u")!, "teste") });
    }
    if (acao === "cobrar" && req.method === "POST") {
      const jwt = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
      const { data: { user } } = await sb.auth.getUser(jwt);
      if (!user) return json({ erro: "Entre com a sua conta" }, 401);
      const b = await req.json();
      return json(await cobrar(String(b.pix), user.id, "app"));
    }
    return json({ erro: "ação inválida" }, 400);
  } catch (e) {
    return json({ erro: (e as Error).message }, 400);
  }
});
