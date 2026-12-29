-- Mais Festa: reforço de segurança do crédito e dos pagamentos (29/12/2026)
-- 1. saldo e débito só no servidor, com trava por pessoa (sem corrida entre dois toques)
-- 2. extrato imutável: lançamento não muda nem some; saldo = soma
-- 3. códigos com sorteio criptográfico; pedido/voucher de uso único; pedido pronto vence em 20 min
-- 4. Pix: cobrança criada no servidor; o crédito só entra quando o pagamento é confirmado
--    (no modo teste, pelo botão de teste; no modo real, só pelo aviso do provedor, via service_role)
-- 5. registro de quem fez o quê e chave contra cobrança em dobro

-- ---------- códigos com sorteio forte ----------
create or replace function public.ft_codigo(n int) returns text language sql volatile set search_path=public as $$
  select string_agg(substr('ABCDEFGHJKMNPQRSTUVWXYZ23456789', 1 + (get_byte(decode(replace(gen_random_uuid()::text,'-',''),'hex'), 0) % 31), 1), '')
  from generate_series(1, n)
$$;

-- ---------- colunas novas ----------
alter table public.ft_festas add column if not exists pix_modo text not null default 'teste' check (pix_modo in ('teste','real'));

alter table public.ft_movimentos add column if not exists tipo text not null default 'credito'
  check (tipo in ('credito','compra','estorno','devolucao'));
alter table public.ft_movimentos add column if not exists ref uuid;
alter table public.ft_movimentos drop constraint if exists ft_mov_valor_ok;
alter table public.ft_movimentos add constraint ft_mov_valor_ok check (valor <> 0 and abs(valor) <= 100000);
alter table public.ft_movimentos drop constraint if exists ft_mov_sinal_ok;
alter table public.ft_movimentos add constraint ft_mov_sinal_ok check (
  (tipo in ('credito','estorno') and valor > 0) or (tipo in ('compra','devolucao') and valor < 0));
-- um estorno por pedido, um crédito por cobrança Pix
create unique index if not exists ft_mov_estorno_unico on public.ft_movimentos(ref) where tipo = 'estorno';
create unique index if not exists ft_mov_credito_unico on public.ft_movimentos(ref) where tipo = 'credito' and ref is not null;

alter table public.ft_pedidos add column if not exists chave uuid;
create unique index if not exists ft_pedidos_chave on public.ft_pedidos(user_id, chave) where chave is not null;
alter table public.ft_vouchers add column if not exists chave uuid;
create unique index if not exists ft_vouchers_chave on public.ft_vouchers(user_id, chave) where chave is not null;

-- ---------- cobranças Pix ----------
create table if not exists public.ft_pix (
  id uuid primary key default gen_random_uuid(),
  festa_id uuid not null references public.ft_festas(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  fim text not null check (fim in ('credito','pedido','kit')),
  dados jsonb not null default '{}'::jsonb,
  valor numeric(10,2) not null check (valor > 0 and valor <= 100000),
  txid text not null unique,
  chave uuid,
  status text not null default 'pendente' check (status in ('pendente','pago','expirado')),
  origem text,
  resultado jsonb,
  criado_em timestamptz not null default now(),
  expira_em timestamptz not null default now() + interval '15 minutes',
  pago_em timestamptz
);
create unique index if not exists ft_pix_chave on public.ft_pix(user_id, chave) where chave is not null;
create index if not exists ft_pix_festa on public.ft_pix(festa_id, status);
alter table public.ft_pix enable row level security;
revoke all on public.ft_pix from anon, authenticated;

-- ---------- extrato e registro imutáveis ----------
create or replace function public.ft_trava_imutavel() returns trigger language plpgsql set search_path=public as $$
begin
  if tg_op = 'UPDATE' then raise exception 'Lançamento não pode ser alterado'; end if;
  -- apagar só quando a festa inteira foi apagada (exclusão em cascata)
  if exists (select 1 from public.ft_festas where id = old.festa_id) then raise exception 'Lançamento não pode ser apagado'; end if;
  return old;
end $$;
drop trigger if exists ft_mov_imutavel on public.ft_movimentos;
create trigger ft_mov_imutavel before update or delete on public.ft_movimentos for each row execute function public.ft_trava_imutavel();
drop trigger if exists ft_ativ_imutavel on public.ft_atividades;
create trigger ft_ativ_imutavel before update or delete on public.ft_atividades for each row execute function public.ft_trava_imutavel();

-- pedido: valor, itens, dono e forma de pagamento não mudam; entregue/cancelado é final
create or replace function public.ft_trava_pedido() returns trigger language plpgsql set search_path=public as $$
begin
  if new.total <> old.total or new.itens <> old.itens or new.user_id <> old.user_id or new.pago <> old.pago
     or new.barraca_id <> old.barraca_id or new.festa_id <> old.festa_id or new.senha <> old.senha then
    raise exception 'Pedido não pode ser alterado';
  end if;
  if old.status in ('entregue','cancelado') and new.status <> old.status then raise exception 'Pedido já encerrado'; end if;
  return new;
end $$;
drop trigger if exists ft_pedido_trava on public.ft_pedidos;
create trigger ft_pedido_trava before update on public.ft_pedidos for each row execute function public.ft_trava_pedido();

-- voucher: baixa é uma só
create or replace function public.ft_trava_voucher() returns trigger language plpgsql set search_path=public as $$
begin
  if old.usado_em is not null and (new.usado_em is distinct from old.usado_em or new.usado_por is distinct from old.usado_por) then
    raise exception 'Voucher já usado';
  end if;
  if new.kit_id <> old.kit_id or new.user_id <> old.user_id or new.codigo <> old.codigo then raise exception 'Voucher não pode ser alterado'; end if;
  return new;
end $$;
drop trigger if exists ft_voucher_trava on public.ft_vouchers;
create trigger ft_voucher_trava before update on public.ft_vouchers for each row execute function public.ft_trava_voucher();

-- cobrança paga não volta atrás
create or replace function public.ft_trava_pix() returns trigger language plpgsql set search_path=public as $$
begin
  -- pendente -> pago/expirado; expirado -> pago só se o banco confirmar que o dinheiro entrou
  if new.status <> old.status and not (old.status = 'pendente' or (old.status = 'expirado' and new.status = 'pago' and new.origem = 'banco')) then
    raise exception 'Cobrança já encerrada';
  end if;
  if new.valor <> old.valor or new.user_id <> old.user_id or new.txid <> old.txid or new.fim <> old.fim or new.dados <> old.dados then
    raise exception 'Cobrança não pode ser alterada';
  end if;
  return new;
end $$;
drop trigger if exists ft_pix_trava on public.ft_pix;
create trigger ft_pix_trava before update on public.ft_pix for each row execute function public.ft_trava_pix();

-- ---------- trava por pessoa (um movimento de dinheiro por vez) ----------
create or replace function public.ft_travar(p_festa uuid, p_user uuid) returns void language sql set search_path=public as $$
  select pg_advisory_xact_lock(hashtextextended(p_festa::text || ':' || p_user::text, 0))
$$;

-- ---------- vencimentos ----------
create or replace function public.ft_expirar(p_festa uuid) returns void language plpgsql security definer set search_path=public as $$
declare r record;
begin
  for r in update public.ft_pedidos set status = 'cancelado', cancelado_em = now()
           where festa_id = p_festa and status = 'pronto' and pronto_em < now() - interval '20 minutes'
           returning id, user_id, senha, total loop
    insert into public.ft_movimentos(festa_id, user_id, valor, descricao, tipo, ref)
    values (p_festa, r.user_id, r.total, 'Pedido ' || r.senha || ' não retirado · estorno', 'estorno', r.id)
    on conflict do nothing;
    insert into public.ft_atividades(festa_id, user_id, quem, acao) values (p_festa, null, 'Sistema', 'Pedido ' || r.senha || ' venceu sem retirada; valor voltou para o crédito');
  end loop;
  update public.ft_pix set status = 'expirado' where festa_id = p_festa and status = 'pendente' and expira_em < now();
end $$;

-- ---------- núcleo interno (não liberado ao app) ----------
create or replace function public.ft__itens(p_barraca uuid, p_itens jsonb) returns jsonb language plpgsql stable security definer set search_path=public as $$
declare it jsonb; pr public.ft_produtos; q int; v_itens jsonb := '[]'::jsonb; v_total numeric := 0;
begin
  if jsonb_typeof(p_itens) <> 'array' or jsonb_array_length(p_itens) > 40 then raise exception 'Pedido inválido'; end if;
  for it in select * from jsonb_array_elements(p_itens) loop
    q := coalesce((it->>'qtd')::int, 0);
    if q < 1 or q > 50 then continue; end if;
    select * into pr from public.ft_produtos where id = (it->>'produto_id')::uuid and barraca_id = p_barraca;
    if pr.id is null or pr.preco is null or pr.preco <= 0 then raise exception 'Produto indisponível'; end if;
    v_itens := v_itens || jsonb_build_array(jsonb_build_object('produto_id', pr.id, 'nome', pr.nome, 'qtd', q, 'preco', pr.preco));
    v_total := v_total + q * pr.preco;
  end loop;
  if v_total <= 0 then raise exception 'Escolha pelo menos 1 item'; end if;
  return jsonb_build_object('itens', v_itens, 'total', v_total);
end $$;

-- cria o pedido debitando do crédito (o Pix vira crédito antes)
create or replace function public.ft__criar_pedido(p_festa uuid, p_user uuid, p_barraca uuid, p_itens jsonb, p_pago text, p_chave uuid) returns uuid
language plpgsql security definer set search_path=public as $$
declare me public.ft_membros; b public.ft_barracas; calc jsonb; v_total numeric; v_seq int; v_senha text; v_id uuid;
begin
  perform public.ft_travar(p_festa, p_user);
  if p_chave is not null then
    select id into v_id from public.ft_pedidos where user_id = p_user and chave = p_chave;
    if v_id is not null then return v_id; end if;
  end if;
  select * into me from public.ft_membros where festa_id = p_festa and user_id = p_user;
  if me.user_id is null then raise exception 'Você não faz parte desta festa'; end if;
  select * into b from public.ft_barracas where id = p_barraca and festa_id = p_festa;
  if b.id is null then raise exception 'Barraca não encontrada'; end if;
  calc := public.ft__itens(p_barraca, p_itens);
  v_total := (calc->>'total')::numeric;
  if public.ft_saldo(p_festa, p_user) < v_total then raise exception 'Crédito insuficiente'; end if;
  update public.ft_festas set seq = seq + 1 where id = p_festa returning seq into v_seq;
  v_senha := upper(left(regexp_replace(translate(b.nome,'ÁÀÂÃÉÊÍÓÔÕÚÇáàâãéêíóôõúç','AAAAEEIOOOUCaaaaeeiooouc'), '[^A-Za-z]', '', 'g'), 1)) || v_seq;
  insert into public.ft_pedidos(festa_id, barraca_id, user_id, cliente, senha, itens, total, pago, chave)
  values (p_festa, p_barraca, p_user, me.nome, v_senha, calc->'itens', v_total, p_pago, p_chave) returning id into v_id;
  insert into public.ft_movimentos(festa_id, user_id, valor, descricao, tipo, ref)
  values (p_festa, p_user, -v_total, 'Pedido ' || v_senha || ' · ' || b.nome, 'compra', v_id);
  perform public.ft_log(p_festa, public.ft_quem(me), 'Fez o pedido ' || v_senha || ' na barraca ' || b.nome || ' · R$ ' || to_char(v_total, 'FM999990D00')
    || case when p_pago = 'pix' then ' (Pix)' else '' end);
  return v_id;
end $$;

create or replace function public.ft__criar_voucher(p_festa uuid, p_user uuid, p_kit uuid, p_pago text, p_chave uuid) returns uuid
language plpgsql security definer set search_path=public as $$
declare me public.ft_membros; k public.ft_kits; v_id uuid; v_cod text;
begin
  perform public.ft_travar(p_festa, p_user);
  if p_chave is not null then
    select id into v_id from public.ft_vouchers where user_id = p_user and chave = p_chave;
    if v_id is not null then return v_id; end if;
  end if;
  select * into me from public.ft_membros where festa_id = p_festa and user_id = p_user;
  if me.user_id is null then raise exception 'Você não faz parte desta festa'; end if;
  select * into k from public.ft_kits where id = p_kit and festa_id = p_festa;
  if k.id is null then raise exception 'Kit não encontrado'; end if;
  if public.ft_saldo(p_festa, p_user) < k.preco then raise exception 'Crédito insuficiente'; end if;
  v_cod := 'K' || public.ft_codigo(3) || '-' || public.ft_codigo(5);
  insert into public.ft_vouchers(festa_id, kit_id, user_id, cliente, codigo, pago, chave)
  values (p_festa, p_kit, p_user, me.nome, v_cod, p_pago, p_chave) returning id into v_id;
  insert into public.ft_movimentos(festa_id, user_id, valor, descricao, tipo, ref)
  values (p_festa, p_user, -k.preco, 'Kit ' || k.nome || ' · voucher ' || v_cod, 'compra', v_id);
  perform public.ft_log(p_festa, public.ft_quem(me), 'Comprou o ' || k.nome || ' (voucher ' || v_cod || ')' || case when p_pago = 'pix' then ' pelo Pix' else '' end);
  return v_id;
end $$;

-- liquida uma cobrança paga: o dinheiro vira crédito e, se for pedido ou kit, é usado na hora
create or replace function public.ft__pix_liquidar(p_pix uuid, p_origem text) returns jsonb language plpgsql security definer set search_path=public as $$
declare x public.ft_pix; me public.ft_membros; res jsonb; v_id uuid;
begin
  select * into x from public.ft_pix where id = p_pix for update;
  if x.id is null then raise exception 'Cobrança não encontrada'; end if;
  if x.status = 'pago' then return x.resultado; end if;              -- aviso repetido não credita de novo
  if (x.status = 'expirado' or x.expira_em < now()) and p_origem <> 'banco' then raise exception 'Cobrança vencida. Gere outra.'; end if;
  perform public.ft_travar(x.festa_id, x.user_id);
  select * into me from public.ft_membros where festa_id = x.festa_id and user_id = x.user_id;
  insert into public.ft_movimentos(festa_id, user_id, valor, descricao, tipo, ref)
  values (x.festa_id, x.user_id, x.valor, 'Pix recebido', 'credito', x.id);
  perform public.ft_log(x.festa_id, coalesce(public.ft_quem(me), 'Visitante'), 'Pix de R$ ' || to_char(x.valor, 'FM999990D00') || ' confirmado ('
    || case when p_origem = 'banco' then 'pelo banco' else 'teste' end || ')');
  res := jsonb_build_object('fim', x.fim);
  begin
    if x.fim = 'pedido' then
      v_id := public.ft__criar_pedido(x.festa_id, x.user_id, (x.dados->>'barraca')::uuid, x.dados->'itens', 'pix', x.id);
      res := res || jsonb_build_object('pedido_id', v_id);
    elsif x.fim = 'kit' then
      v_id := public.ft__criar_voucher(x.festa_id, x.user_id, (x.dados->>'kit')::uuid, 'pix', x.id);
      res := res || jsonb_build_object('voucher_id', v_id);
    end if;
  exception when others then
    -- o dinheiro já entrou: se o pedido não puder ser feito, o valor fica como crédito
    res := jsonb_build_object('fim', 'credito', 'aviso', 'O pedido não pôde ser feito (' || sqlerrm || '). O valor ficou como crédito.');
  end;
  res := res || jsonb_build_object('saldo', public.ft_saldo(x.festa_id, x.user_id));
  update public.ft_pix set status = 'pago', pago_em = now(), origem = p_origem, resultado = res where id = x.id;
  return res;
end $$;

-- ---------- funções do app ----------
drop function if exists public.ft_carregar_credito(uuid, numeric);
drop function if exists public.ft_fazer_pedido(uuid, uuid, jsonb, text);
drop function if exists public.ft_comprar_kit(uuid, uuid, text);

create or replace function public.ft_fazer_pedido(p_festa uuid, p_barraca uuid, p_itens jsonb, p_chave uuid) returns uuid
language plpgsql security definer set search_path=public as $$
begin
  if (public.ft_membro(p_festa)).user_id is null then raise exception 'Você não faz parte desta festa'; end if;
  return public.ft__criar_pedido(p_festa, auth.uid(), p_barraca, p_itens, 'saldo', p_chave);
end $$;

create or replace function public.ft_comprar_kit(p_festa uuid, p_kit uuid, p_chave uuid) returns uuid
language plpgsql security definer set search_path=public as $$
begin
  if (public.ft_membro(p_festa)).user_id is null then raise exception 'Você não faz parte desta festa'; end if;
  return public.ft__criar_voucher(p_festa, auth.uid(), p_kit, 'saldo', p_chave);
end $$;

-- cria a cobrança; o valor é sempre calculado aqui, nunca vem do celular (exceto o crédito livre, com limite)
create or replace function public.ft_pix_criar(p_festa uuid, p_fim text, p_dados jsonb, p_chave uuid) returns jsonb
language plpgsql security definer set search_path=public as $$
declare me public.ft_membros; x public.ft_pix; v_valor numeric; v_dados jsonb; k public.ft_kits;
begin
  me := public.ft_membro(p_festa);
  if me.user_id is null then raise exception 'Você não faz parte desta festa'; end if;
  perform public.ft_expirar(p_festa);
  if p_chave is not null then
    select * into x from public.ft_pix where user_id = auth.uid() and chave = p_chave;
    if x.id is not null and x.status <> 'expirado' then
      return jsonb_build_object('id', x.id, 'valor', x.valor, 'txid', x.txid, 'status', x.status, 'expira_em', x.expira_em, 'modo', (select pix_modo from public.ft_festas where id = p_festa));
    end if;
    if x.id is not null then p_chave := null; end if;
  end if;
  if p_fim = 'credito' then
    v_valor := round((p_dados->>'valor')::numeric, 2);
    if v_valor is null or v_valor < 5 or v_valor > 1000 then raise exception 'Valor entre R$ 5 e R$ 1.000'; end if;
    v_dados := jsonb_build_object('valor', v_valor);
  elsif p_fim = 'pedido' then
    if not exists (select 1 from public.ft_barracas where id = (p_dados->>'barraca')::uuid and festa_id = p_festa) then raise exception 'Barraca não encontrada'; end if;
    v_dados := public.ft__itens((p_dados->>'barraca')::uuid, p_dados->'itens');
    v_valor := (v_dados->>'total')::numeric;
    v_dados := jsonb_build_object('barraca', p_dados->>'barraca', 'itens', p_dados->'itens');
  elsif p_fim = 'kit' then
    select * into k from public.ft_kits where id = (p_dados->>'kit')::uuid and festa_id = p_festa;
    if k.id is null then raise exception 'Kit não encontrado'; end if;
    v_valor := k.preco; v_dados := jsonb_build_object('kit', k.id);
  else raise exception 'Cobrança inválida'; end if;
  insert into public.ft_pix(festa_id, user_id, fim, dados, valor, txid, chave)
  values (p_festa, auth.uid(), p_fim, v_dados, v_valor, 'MF' || public.ft_codigo(28), p_chave) returning * into x;
  perform public.ft_log(p_festa, public.ft_quem(me), 'Gerou cobrança Pix de R$ ' || to_char(v_valor, 'FM999990D00'));
  return jsonb_build_object('id', x.id, 'valor', x.valor, 'txid', x.txid, 'status', x.status, 'expira_em', x.expira_em,
    'modo', (select pix_modo from public.ft_festas where id = p_festa));
end $$;

-- modo teste: o botão de teste faz o papel do banco. No modo real esta função recusa.
create or replace function public.ft_pix_simular(p_pix uuid) returns jsonb language plpgsql security definer set search_path=public as $$
declare x public.ft_pix;
begin
  select * into x from public.ft_pix where id = p_pix;
  if x.id is null or x.user_id <> auth.uid() then raise exception 'Cobrança não encontrada'; end if;
  if (select pix_modo from public.ft_festas where id = x.festa_id) <> 'teste' then raise exception 'Esta festa recebe Pix de verdade; aguarde a confirmação do banco'; end if;
  return public.ft__pix_liquidar(p_pix, 'teste');
end $$;

-- aviso do provedor de pagamento (webhook): só o servidor (service_role) pode chamar
create or replace function public.ft_pix_confirmar(p_txid text, p_valor numeric) returns jsonb language plpgsql security definer set search_path=public as $$
declare x public.ft_pix;
begin
  select * into x from public.ft_pix where txid = p_txid;
  if x.id is null then raise exception 'Cobrança não encontrada'; end if;
  if round(p_valor, 2) <> x.valor then raise exception 'Valor pago diferente da cobrança'; end if;
  return public.ft__pix_liquidar(x.id, 'banco');
end $$;

create or replace function public.ft_pix_status(p_pix uuid) returns jsonb language plpgsql security definer set search_path=public as $$
declare x public.ft_pix;
begin
  select * into x from public.ft_pix where id = p_pix and user_id = auth.uid();
  if x.id is null then raise exception 'Cobrança não encontrada'; end if;
  perform public.ft_expirar(x.festa_id);
  select * into x from public.ft_pix where id = p_pix;
  return jsonb_build_object('status', x.status, 'resultado', x.resultado, 'expira_em', x.expira_em);
end $$;

create or replace function public.ft_pedir_sobra(p_festa uuid) returns jsonb language plpgsql security definer set search_path=public as $$
declare me public.ft_membros; s numeric; prot text;
begin
  me := public.ft_membro(p_festa);
  if me.user_id is null then raise exception 'Você não faz parte desta festa'; end if;
  perform public.ft_travar(p_festa, auth.uid());
  if exists (select 1 from public.ft_sobras where festa_id = p_festa and user_id = auth.uid()) then raise exception 'Você já pediu a devolução'; end if;
  s := public.ft_saldo(p_festa, auth.uid());
  if s <= 0 then raise exception 'Não há crédito para devolver'; end if;
  prot := 'MF-' || public.ft_codigo(6);
  insert into public.ft_sobras(festa_id, user_id, valor, protocolo) values (p_festa, auth.uid(), s, prot);
  insert into public.ft_movimentos(festa_id, user_id, valor, descricao, tipo) values (p_festa, auth.uid(), -s, 'Devolução pedida · protocolo ' || prot, 'devolucao');
  perform public.ft_log(p_festa, public.ft_quem(me), 'Pediu a devolução de R$ ' || to_char(s, 'FM999990D00') || ' (protocolo ' || prot || ')');
  return jsonb_build_object('protocolo', prot, 'valor', s);
end $$;

create or replace function public.ft_entregar(p_pedido uuid) returns void language plpgsql security definer set search_path=public as $$
declare p public.ft_pedidos; me public.ft_membros;
begin
  select * into p from public.ft_pedidos where id = p_pedido;
  if p.id is null then raise exception 'Pedido não encontrado'; end if;
  me := public.ft_membro(p.festa_id);
  if not coalesce(public.ft_pode_barraca(me, p.barraca_id), false) then raise exception 'Sem acesso a esta barraca'; end if;
  perform public.ft_expirar(p.festa_id);                 -- pronto há mais de 20 min já foi estornado
  select * into p from public.ft_pedidos where id = p_pedido for update;
  if p.status not in ('novo','preparando','pronto') then raise exception 'Este pedido já foi entregue ou cancelado'; end if;
  update public.ft_pedidos set status = 'entregue', entregue_em = now(), pronto_em = coalesce(pronto_em, now()), entregue_por = public.ft_quem(me) where id = p_pedido;
  perform public.ft_log(p.festa_id, public.ft_quem(me), 'Entregou o pedido ' || p.senha);
end $$;

-- ---------- permissões ----------
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname like 'ft\_%' loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
  end loop;
end $$;
grant execute on function public.ft_criar_festa(jsonb), public.ft_minhas_festas(), public.ft_entrar_visitante(text,text),
  public.ft_info_convite(text), public.ft_entrar_barraca(text,text), public.ft_aprovar(uuid,uuid,boolean), public.ft_estado(uuid),
  public.ft_fazer_pedido(uuid,uuid,jsonb,uuid), public.ft_comprar_kit(uuid,uuid,uuid),
  public.ft_pix_criar(uuid,text,jsonb,uuid), public.ft_pix_simular(uuid), public.ft_pix_status(uuid),
  public.ft_pedir_sobra(uuid), public.ft_status_pedido(uuid,text), public.ft_ler_pedido(uuid,uuid,text), public.ft_entregar(uuid),
  public.ft_salvar_precos(uuid,jsonb), public.ft_criar_kit(uuid,text,numeric,text), public.ft_usar_voucher(uuid,text),
  public.ft_fechar_caixa(uuid), public.ft_duplicar_festa(uuid) to authenticated;
grant execute on function public.ft_pix_confirmar(text, numeric) to service_role;
