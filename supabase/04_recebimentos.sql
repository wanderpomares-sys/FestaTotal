-- Mais Festa: conta que recebe o dinheiro de cada festa (Mercado Pago, conexão por autorização)
-- O dinheiro cai direto na conta Mercado Pago do gestor; o Mais Festa nunca recebe o valor da venda.
-- Os tokens do provedor ficam só no servidor (sem acesso pelo app).

create table if not exists public.ft_recebimentos (
  festa_id uuid primary key references public.ft_festas(id) on delete cascade,
  provedor text not null default 'mercadopago' check (provedor in ('mercadopago')),
  tem_conta boolean not null default false,
  status text not null default 'nao_conectado' check (status in ('nao_conectado','conectado','teste_ok')),
  conta_nome text,
  conectado_em timestamptz,
  teste_em timestamptz,
  atualizado_em timestamptz not null default now()
);

create table if not exists public.ft_provedor_tokens (
  festa_id uuid primary key references public.ft_festas(id) on delete cascade,
  provedor text not null default 'mercadopago',
  conta_id text,
  access_token text not null,
  refresh_token text,
  expira_em timestamptz,
  teste boolean not null default true,
  criado_em timestamptz not null default now()
);

create table if not exists public.ft_oauth_estados (
  estado text primary key,
  festa_id uuid not null references public.ft_festas(id) on delete cascade,
  user_id uuid not null,
  criado_em timestamptz not null default now()
);

-- configuração pública do app (sem segredos): id da aplicação no provedor e modo
create table if not exists public.ft_config (
  chave text primary key,
  valor text not null
);
insert into public.ft_config(chave, valor) values ('mp_modo', 'teste') on conflict do nothing;

do $$
declare t text;
begin
  foreach t in array array['ft_recebimentos','ft_provedor_tokens','ft_oauth_estados','ft_config'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
  end loop;
end $$;

-- estado da tela de Recebimentos (só o organizador)
create or replace function public.ft_receber_estado(p_festa uuid) returns jsonb language plpgsql security definer set search_path=public as $$
declare me public.ft_membros; r public.ft_recebimentos; v_cid text; v_estado text;
begin
  me := public.ft_membro(p_festa);
  if me.papel is distinct from 'organizador' then raise exception 'Só a organização vê os recebimentos'; end if;
  insert into public.ft_recebimentos(festa_id) values (p_festa) on conflict do nothing;
  select * into r from public.ft_recebimentos where festa_id = p_festa;
  select valor into v_cid from public.ft_config where chave = 'mp_client_id';
  if v_cid is not null and r.status = 'nao_conectado' then
    delete from public.ft_oauth_estados where criado_em < now() - interval '30 minutes';
    v_estado := public.ft_codigo(32);
    insert into public.ft_oauth_estados(estado, festa_id, user_id) values (v_estado, p_festa, auth.uid());
  end if;
  return jsonb_build_object('provedor', r.provedor, 'tem_conta', r.tem_conta, 'status', r.status, 'conta_nome', r.conta_nome,
    'conectado_em', r.conectado_em, 'teste_em', r.teste_em,
    'client_id', v_cid, 'estado', v_estado,
    'redirect', (select valor from public.ft_config where chave = 'mp_redirect'),
    'modo', (select valor from public.ft_config where chave = 'mp_modo'));
end $$;

create or replace function public.ft_receber_tem_conta(p_festa uuid, p_tem boolean) returns void language plpgsql security definer set search_path=public as $$
declare me public.ft_membros;
begin
  me := public.ft_membro(p_festa);
  if me.papel is distinct from 'organizador' then raise exception 'Só a organização mexe nos recebimentos'; end if;
  insert into public.ft_recebimentos(festa_id, tem_conta) values (p_festa, p_tem)
  on conflict (festa_id) do update set tem_conta = excluded.tem_conta, atualizado_em = now();
end $$;

-- chamada só pelo servidor (função de borda) depois que o gestor autoriza no Mercado Pago
create or replace function public.ft_receber_conectar(p_estado text, p_conta_id text, p_conta_nome text, p_access text, p_refresh text, p_expira_seg int, p_teste boolean)
returns uuid language plpgsql security definer set search_path=public as $$
declare e public.ft_oauth_estados;
begin
  delete from public.ft_oauth_estados where estado = p_estado and criado_em > now() - interval '30 minutes' returning * into e;
  if e.estado is null then raise exception 'Autorização vencida. Tente conectar de novo.'; end if;
  insert into public.ft_provedor_tokens(festa_id, conta_id, access_token, refresh_token, expira_em, teste)
  values (e.festa_id, p_conta_id, p_access, p_refresh, now() + make_interval(secs => coalesce(p_expira_seg, 0)), p_teste)
  on conflict (festa_id) do update set conta_id = excluded.conta_id, access_token = excluded.access_token, refresh_token = excluded.refresh_token,
    expira_em = excluded.expira_em, teste = excluded.teste, criado_em = now();
  insert into public.ft_recebimentos(festa_id, tem_conta, status, conta_nome, conectado_em) values (e.festa_id, true, 'conectado', p_conta_nome, now())
  on conflict (festa_id) do update set tem_conta = true, status = 'conectado', conta_nome = excluded.conta_nome, conectado_em = now(), atualizado_em = now();
  insert into public.ft_atividades(festa_id, user_id, quem, acao) values (e.festa_id, e.user_id, 'Organização', 'Conectou a conta Mercado Pago que recebe o dinheiro da festa');
  return e.festa_id;
end $$;

create or replace function public.ft_receber_desconectar(p_festa uuid) returns void language plpgsql security definer set search_path=public as $$
declare me public.ft_membros;
begin
  me := public.ft_membro(p_festa);
  if me.papel is distinct from 'organizador' then raise exception 'Só a organização mexe nos recebimentos'; end if;
  delete from public.ft_provedor_tokens where festa_id = p_festa;
  update public.ft_recebimentos set status = 'nao_conectado', conta_nome = null, conectado_em = null, teste_em = null, atualizado_em = now() where festa_id = p_festa;
  perform public.ft_log(p_festa, public.ft_quem(me), 'Desconectou a conta que recebe o dinheiro');
end $$;

revoke all on function public.ft_receber_estado(uuid), public.ft_receber_tem_conta(uuid, boolean), public.ft_receber_desconectar(uuid),
  public.ft_receber_conectar(text, text, text, text, text, int, boolean) from public, anon, authenticated;
grant execute on function public.ft_receber_estado(uuid), public.ft_receber_tem_conta(uuid, boolean), public.ft_receber_desconectar(uuid) to authenticated;
grant execute on function public.ft_receber_conectar(text, text, text, text, text, int, boolean) to service_role;
