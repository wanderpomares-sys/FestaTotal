-- Mais Festa: escolha de quem recebe, caixa da festa, cartão da festa com QR e fechamento por forma de pagamento.
-- Mantém o reforço: saldo só no servidor, lançamentos imutáveis, chave contra cobrança em dobro. Tudo em modo de teste.

-- ---------- quem recebe ----------
alter table public.ft_recebimentos drop constraint if exists ft_recebimentos_provedor_check;
alter table public.ft_recebimentos add constraint ft_recebimentos_provedor_check check (provedor in ('mercadopago','stone','cielo','pagbank','sumup','manual'));
alter table public.ft_recebimentos add column if not exists chave_pix text;

-- ---------- carteiras ----------
alter table public.ft_membros add column if not exists carteira text unique;

create table if not exists public.ft_cartoes (
  id uuid primary key default gen_random_uuid(),
  festa_id uuid not null references public.ft_festas(id) on delete cascade,
  codigo text not null unique,
  nome text,
  criado_por text not null,
  criado_em timestamptz not null default now()
);
create index if not exists ft_cartoes_festa on public.ft_cartoes(festa_id);

alter table public.ft_movimentos alter column user_id drop not null;
alter table public.ft_movimentos add column if not exists cartao_id uuid references public.ft_cartoes(id) on delete cascade;
alter table public.ft_movimentos drop constraint if exists ft_mov_dono_ok;
alter table public.ft_movimentos add constraint ft_mov_dono_ok check ((user_id is null) <> (cartao_id is null));
create index if not exists ft_mov_cartao on public.ft_movimentos(cartao_id) where cartao_id is not null;

alter table public.ft_pedidos add column if not exists cartao_id uuid references public.ft_cartoes(id) on delete cascade;
alter table public.ft_pedidos drop constraint if exists ft_pedidos_pago_check;
alter table public.ft_pedidos add constraint ft_pedidos_pago_check check (pago in ('saldo','pix','caixa','cartao'));
alter table public.ft_vouchers drop constraint if exists ft_vouchers_pago_check;
alter table public.ft_vouchers add constraint ft_vouchers_pago_check check (pago in ('saldo','pix','caixa'));

alter table public.ft_pix add column if not exists forma text not null default 'pix' check (forma in ('pix','cartao'));

-- ---------- operações do caixa da festa ----------
create table if not exists public.ft_caixa (
  id uuid primary key default gen_random_uuid(),
  festa_id uuid not null references public.ft_festas(id) on delete cascade,
  operador uuid not null,
  operador_nome text not null,
  forma text not null check (forma in ('dinheiro','pix','cartao')),
  destino text not null check (destino in ('cliente','cartao_novo','cartao','item','kit')),
  alvo_user uuid,
  cartao_id uuid references public.ft_cartoes(id) on delete cascade,
  dados jsonb not null default '{}'::jsonb,
  valor numeric(10,2) not null check (valor > 0 and valor <= 100000),
  status text not null default 'aguardando' check (status in ('aguardando','aprovado','cancelado')),
  automatico boolean not null default false,
  chave uuid,
  resultado jsonb,
  criado_em timestamptz not null default now(),
  aprovado_em timestamptz,
  aprovado_por text
);
create unique index if not exists ft_caixa_chave on public.ft_caixa(operador, chave) where chave is not null;
create index if not exists ft_caixa_festa on public.ft_caixa(festa_id, status);

create or replace function public.ft_trava_caixa() returns trigger language plpgsql set search_path=public as $$
begin
  if old.status <> 'aguardando' and new.status <> old.status then raise exception 'Operação do caixa já encerrada'; end if;
  if new.valor <> old.valor or new.forma <> old.forma or new.destino <> old.destino or new.dados <> old.dados
     or new.alvo_user is distinct from old.alvo_user or new.operador <> old.operador then
    raise exception 'Operação do caixa não pode ser alterada';
  end if;
  if old.cartao_id is not null and new.cartao_id is distinct from old.cartao_id then raise exception 'Operação do caixa não pode ser alterada'; end if;
  return new;
end $$;
drop trigger if exists ft_caixa_trava on public.ft_caixa;
create trigger ft_caixa_trava before update on public.ft_caixa for each row execute function public.ft_trava_caixa();
drop trigger if exists ft_caixa_apagar on public.ft_caixa;
create trigger ft_caixa_apagar before delete on public.ft_caixa for each row execute function public.ft_trava_imutavel();

do $$
declare t text;
begin
  foreach t in array array['ft_cartoes','ft_caixa'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
  end loop;
end $$;

-- cobrança vencida pode ser conferida depois pela equipe (modo qualquer banco) ou pelo banco
create or replace function public.ft_trava_pix() returns trigger language plpgsql set search_path=public as $$
begin
  if new.status <> old.status and not (old.status = 'pendente' or (old.status = 'expirado' and new.status = 'pago' and new.origem in ('banco','equipe'))) then
    raise exception 'Cobrança já encerrada';
  end if;
  if new.valor <> old.valor or new.user_id <> old.user_id or new.txid <> old.txid or new.fim <> old.fim or new.dados <> old.dados then
    raise exception 'Cobrança não pode ser alterada';
  end if;
  if old.status <> 'pendente' and new.forma <> old.forma then raise exception 'Cobrança não pode ser alterada'; end if;
  return new;
end $$;

-- ---------- apoio ----------
create or replace function public.ft_saldo_cartao(p_cartao uuid) returns numeric language sql stable security definer set search_path=public as $$
  select coalesce(sum(valor), 0) from public.ft_movimentos where cartao_id = p_cartao
$$;

create or replace function public.ft__auto(p_festa uuid) returns boolean language sql stable security definer set search_path=public as $$
  select coalesce((select provedor = 'mercadopago' and status in ('conectado','teste_ok') from public.ft_recebimentos where festa_id = p_festa), false)
$$;

create or replace function public.ft__provedor(p_festa uuid) returns text language sql stable security definer set search_path=public as $$
  select coalesce((select provedor from public.ft_recebimentos where festa_id = p_festa), 'mercadopago')
$$;

-- pedidos de crédito ou Pix voltam para o crédito; venda do caixa não volta para ninguém (devolver no caixa)
create or replace function public.ft_expirar(p_festa uuid) returns void language plpgsql security definer set search_path=public as $$
declare r record;
begin
  for r in update public.ft_pedidos set status = 'cancelado', cancelado_em = now()
           where festa_id = p_festa and status = 'pronto' and pronto_em < now() - interval '20 minutes'
           returning id, user_id, cartao_id, senha, total, pago loop
    if r.pago in ('saldo','pix') then
      insert into public.ft_movimentos(festa_id, user_id, valor, descricao, tipo, ref)
      values (p_festa, r.user_id, r.total, 'Pedido ' || r.senha || ' não retirado · estorno', 'estorno', r.id)
      on conflict do nothing;
      insert into public.ft_atividades(festa_id, user_id, quem, acao) values (p_festa, null, 'Sistema', 'Pedido ' || r.senha || ' venceu sem retirada; valor voltou para o crédito');
    else
      insert into public.ft_atividades(festa_id, user_id, quem, acao) values (p_festa, null, 'Sistema', 'Pedido ' || r.senha || ' do caixa venceu sem retirada; devolver no caixa se o cliente voltar');
    end if;
  end loop;
  update public.ft_pix set status = 'expirado' where festa_id = p_festa and status = 'pendente' and expira_em < now();
end $$;

create or replace function public.ft__pix_liquidar(p_pix uuid, p_origem text) returns jsonb language plpgsql security definer set search_path=public as $$
declare x public.ft_pix; me public.ft_membros; res jsonb; v_id uuid;
begin
  select * into x from public.ft_pix where id = p_pix for update;
  if x.id is null then raise exception 'Cobrança não encontrada'; end if;
  if x.status = 'pago' then return x.resultado; end if;
  if (x.status = 'expirado' or x.expira_em < now()) and p_origem not in ('banco','equipe') then raise exception 'Cobrança vencida. Gere outra.'; end if;
  perform public.ft_travar(x.festa_id, x.user_id);
  select * into me from public.ft_membros where festa_id = x.festa_id and user_id = x.user_id;
  insert into public.ft_movimentos(festa_id, user_id, valor, descricao, tipo, ref)
  values (x.festa_id, x.user_id, x.valor, case when x.forma = 'cartao' then 'Cartão aprovado' else 'Pix recebido' end, 'credito', x.id);
  perform public.ft_log(x.festa_id, coalesce(public.ft_quem(me), 'Visitante'), case when x.forma = 'cartao' then 'Cartão' else 'Pix' end || ' de R$ '
    || to_char(x.valor, 'FM999990D00') || ' confirmado ('
    || case p_origem when 'banco' then 'pelo banco' when 'equipe' then 'conferido pela equipe' else 'teste' end || ')');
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
    res := jsonb_build_object('fim', 'credito', 'aviso', 'O pedido não pôde ser feito (' || sqlerrm || '). O valor ficou como crédito.');
  end;
  res := res || jsonb_build_object('saldo', public.ft_saldo(x.festa_id, x.user_id));
  update public.ft_pix set status = 'pago', pago_em = now(), origem = p_origem, resultado = res where id = x.id;
  return res;
end $$;

-- ---------- recebimentos ----------
create or replace function public.ft_receber_estado(p_festa uuid) returns jsonb language plpgsql security definer set search_path=public as $$
declare me public.ft_membros; r public.ft_recebimentos; v_cid text; v_estado text;
begin
  me := public.ft_membro(p_festa);
  if me.papel is distinct from 'organizador' then raise exception 'Só a organização vê os recebimentos'; end if;
  insert into public.ft_recebimentos(festa_id) values (p_festa) on conflict do nothing;
  select * into r from public.ft_recebimentos where festa_id = p_festa;
  select valor into v_cid from public.ft_config where chave = 'mp_client_id';
  if v_cid is not null and r.provedor = 'mercadopago' and r.status = 'nao_conectado' then
    delete from public.ft_oauth_estados where criado_em < now() - interval '30 minutes';
    v_estado := public.ft_codigo(32);
    insert into public.ft_oauth_estados(estado, festa_id, user_id) values (v_estado, p_festa, auth.uid());
  end if;
  return jsonb_build_object('provedor', r.provedor, 'tem_conta', r.tem_conta, 'status', r.status, 'conta_nome', r.conta_nome,
    'chave_pix', r.chave_pix, 'conectado_em', r.conectado_em, 'teste_em', r.teste_em,
    'client_id', v_cid, 'estado', v_estado,
    'redirect', (select valor from public.ft_config where chave = 'mp_redirect'),
    'modo', (select valor from public.ft_config where chave = 'mp_modo'));
end $$;

create or replace function public.ft_receber_provedor(p_festa uuid, p_provedor text, p_chave_pix text) returns void language plpgsql security definer set search_path=public as $$
declare me public.ft_membros; v_chave text := nullif(trim(coalesce(p_chave_pix, '')), '');
begin
  me := public.ft_eh_org(p_festa);
  if p_provedor not in ('mercadopago','manual') then raise exception 'Esta integração ainda está chegando. Use Mercado Pago ou Qualquer banco.'; end if;
  if p_provedor = 'manual' and (v_chave is null or length(v_chave) < 5 or length(v_chave) > 120) then raise exception 'Digite a chave Pix da festa'; end if;
  insert into public.ft_recebimentos(festa_id, provedor, chave_pix) values (p_festa, p_provedor, v_chave)
  on conflict (festa_id) do update set provedor = excluded.provedor, chave_pix = coalesce(excluded.chave_pix, public.ft_recebimentos.chave_pix), atualizado_em = now();
  perform public.ft_log(p_festa, public.ft_quem(me), case when p_provedor = 'manual' then 'Escolheu receber em qualquer banco, com confirmação da equipe' else 'Escolheu receber pelo Mercado Pago' end);
end $$;

-- ---------- carteira do visitante ----------
create or replace function public.ft_meu_qr(p_festa uuid) returns text language plpgsql security definer set search_path=public as $$
declare me public.ft_membros; v text;
begin
  me := public.ft_membro(p_festa);
  if me.user_id is null then raise exception 'Você não faz parte desta festa'; end if;
  if me.carteira is not null then return me.carteira; end if;
  v := 'MFV' || public.ft_codigo(12);
  update public.ft_membros set carteira = v where festa_id = p_festa and user_id = auth.uid() and carteira is null;
  return (select carteira from public.ft_membros where festa_id = p_festa and user_id = auth.uid());
end $$;

-- QR lido no caixa ou na barraca: carteira de visitante (MFV...) ou cartão da festa (MFC...)
create or replace function public.ft__alvo(p_festa uuid, p_codigo text) returns jsonb language plpgsql stable security definer set search_path=public as $$
declare v text := upper(trim(coalesce(p_codigo, ''))); m public.ft_membros; c public.ft_cartoes;
begin
  if v like 'MFV%' then
    select * into m from public.ft_membros where festa_id = p_festa and carteira = v;
    if m.user_id is null then raise exception 'QR não é desta festa'; end if;
    return jsonb_build_object('tipo', 'cliente', 'user_id', m.user_id, 'nome', m.nome, 'saldo', public.ft_saldo(p_festa, m.user_id));
  elsif v like 'MFC%' then
    select * into c from public.ft_cartoes where festa_id = p_festa and codigo = v;
    if c.id is null then raise exception 'Cartão não é desta festa'; end if;
    return jsonb_build_object('tipo', 'cartao', 'cartao_id', c.id, 'codigo', c.codigo, 'nome', coalesce(c.nome, 'Cartão ' || right(c.codigo, 4)), 'saldo', public.ft_saldo_cartao(c.id));
  end if;
  raise exception 'QR não reconhecido. Leia o QR da carteira do cliente ou do cartão da festa.';
end $$;

create or replace function public.ft_ler_carteira(p_festa uuid, p_codigo text) returns jsonb language plpgsql security definer set search_path=public as $$
declare me public.ft_membros;
begin
  me := public.ft_membro(p_festa);
  if not (me.papel = 'organizador' or (me.papel = 'barraca' and me.aprovado)) then raise exception 'Sem acesso'; end if;
  return public.ft__alvo(p_festa, p_codigo);
end $$;

-- ---------- caixa da festa ----------
create or replace function public.ft__caixa_liquidar(p_op uuid, p_quem text) returns jsonb language plpgsql security definer set search_path=public as $$
declare o public.ft_caixa; res jsonb; v_cart uuid; v_cod text; v_id uuid; b public.ft_barracas; calc jsonb; v_seq int; v_senha text; k public.ft_kits;
  rotulo text;
begin
  select * into o from public.ft_caixa where id = p_op for update;
  if o.id is null then raise exception 'Operação não encontrada'; end if;
  if o.status = 'aprovado' then return o.resultado; end if;
  if o.status = 'cancelado' then raise exception 'Operação cancelada'; end if;
  rotulo := case o.forma when 'dinheiro' then 'dinheiro' when 'pix' then 'Pix' else 'cartão' end;
  if o.destino = 'cliente' then
    perform public.ft_travar(o.festa_id, o.alvo_user);
    insert into public.ft_movimentos(festa_id, user_id, valor, descricao, tipo, ref)
    values (o.festa_id, o.alvo_user, o.valor, 'Crédito no caixa (' || rotulo || ')', 'credito', o.id);
    res := jsonb_build_object('destino', 'cliente', 'nome', (select nome from public.ft_membros where festa_id = o.festa_id and user_id = o.alvo_user),
      'saldo', public.ft_saldo(o.festa_id, o.alvo_user));
  elsif o.destino in ('cartao_novo','cartao') then
    v_cart := o.cartao_id;
    if v_cart is null then
      v_cod := 'MFC' || public.ft_codigo(12);
      insert into public.ft_cartoes(festa_id, codigo, nome, criado_por) values (o.festa_id, v_cod, nullif(trim(o.dados->>'nome'), ''), p_quem) returning id into v_cart;
      update public.ft_caixa set cartao_id = v_cart where id = o.id;
    end if;
    perform pg_advisory_xact_lock(hashtextextended(o.festa_id::text || ':c:' || v_cart::text, 0));
    insert into public.ft_movimentos(festa_id, cartao_id, valor, descricao, tipo, ref)
    values (o.festa_id, v_cart, o.valor, 'Crédito no caixa (' || rotulo || ')', 'credito', o.id);
    select codigo into v_cod from public.ft_cartoes where id = v_cart;
    res := jsonb_build_object('destino', 'cartao', 'novo', o.destino = 'cartao_novo', 'codigo', v_cod, 'saldo', public.ft_saldo_cartao(v_cart));
  elsif o.destino = 'item' then
    select * into b from public.ft_barracas where id = (o.dados->>'barraca')::uuid and festa_id = o.festa_id;
    calc := public.ft__itens(b.id, o.dados->'itens');
    update public.ft_festas set seq = seq + 1 where id = o.festa_id returning seq into v_seq;
    v_senha := upper(left(regexp_replace(translate(b.nome,'ÁÀÂÃÉÊÍÓÔÕÚÇáàâãéêíóôõúç','AAAAEEIOOOUCaaaaeeiooouc'), '[^A-Za-z]', '', 'g'), 1)) || v_seq;
    insert into public.ft_pedidos(festa_id, barraca_id, user_id, cliente, senha, itens, total, pago, chave)
    values (o.festa_id, b.id, o.operador, 'Caixa da festa', v_senha, calc->'itens', (calc->>'total')::numeric, 'caixa', o.id) returning id into v_id;
    res := jsonb_build_object('destino', 'item', 'pedido_id', v_id, 'senha', v_senha, 'barraca', b.nome, 'itens', calc->'itens');
  elsif o.destino = 'kit' then
    select * into k from public.ft_kits where id = (o.dados->>'kit')::uuid and festa_id = o.festa_id;
    v_cod := 'K' || public.ft_codigo(3) || '-' || public.ft_codigo(5);
    insert into public.ft_vouchers(festa_id, kit_id, user_id, cliente, codigo, pago, chave)
    values (o.festa_id, k.id, o.operador, 'Caixa da festa', v_cod, 'caixa', o.id) returning id into v_id;
    res := jsonb_build_object('destino', 'kit', 'voucher_id', v_id, 'codigo', v_cod, 'kit', k.nome, 'entrega', coalesce(k.entrega, k.nome));
  end if;
  update public.ft_caixa set status = 'aprovado', aprovado_em = now(), aprovado_por = p_quem, resultado = res where id = o.id;
  perform public.ft_log(o.festa_id, p_quem, 'Caixa: ' || case o.destino when 'cliente' then 'crédito para ' || coalesce(res->>'nome', 'cliente')
    when 'cartao_novo' then 'cartão da festa novo ' || right(res->>'codigo', 4) when 'cartao' then 'recarga do cartão ' || right(res->>'codigo', 4)
    when 'item' then 'venda de item, senha ' || (res->>'senha') else 'venda do ' || (res->>'kit') end
    || ' · R$ ' || to_char(o.valor, 'FM999990D00') || ' em ' || rotulo);
  return res;
end $$;

create or replace function public.ft_caixa_iniciar(p_festa uuid, p_forma text, p_destino text, p_alvo text, p_valor numeric, p_dados jsonb, p_chave uuid)
returns jsonb language plpgsql security definer set search_path=public as $$
declare me public.ft_membros; o public.ft_caixa; a jsonb; v_valor numeric; v_dados jsonb := '{}'::jsonb; v_user uuid; v_cart uuid; k public.ft_kits; res jsonb;
begin
  me := public.ft_eh_org(p_festa);
  if p_chave is not null then
    select * into o from public.ft_caixa where operador = auth.uid() and chave = p_chave;
    if o.id is not null then
      return jsonb_build_object('id', o.id, 'status', o.status, 'valor', o.valor, 'forma', o.forma, 'destino', o.destino, 'automatico', o.automatico, 'resultado', o.resultado);
    end if;
  end if;
  if p_forma not in ('dinheiro','pix','cartao') then raise exception 'Forma de pagamento inválida'; end if;
  if p_destino in ('cliente','cartao') then
    a := public.ft__alvo(p_festa, p_alvo);
    if a->>'tipo' = 'cliente' then p_destino := 'cliente'; v_user := (a->>'user_id')::uuid;
    else p_destino := 'cartao'; v_cart := (a->>'cartao_id')::uuid; end if;
  end if;
  if p_destino in ('cliente','cartao','cartao_novo') then
    v_valor := round(p_valor, 2);
    if v_valor is null or v_valor < 1 or v_valor > 2000 then raise exception 'Valor entre R$ 1 e R$ 2.000'; end if;
    if p_destino = 'cartao_novo' then v_dados := jsonb_build_object('nome', left(coalesce(p_dados->>'nome', ''), 40)); end if;
  elsif p_destino = 'item' then
    if not exists (select 1 from public.ft_barracas where id = (p_dados->>'barraca')::uuid and festa_id = p_festa) then raise exception 'Barraca não encontrada'; end if;
    v_valor := (public.ft__itens((p_dados->>'barraca')::uuid, p_dados->'itens')->>'total')::numeric;
    v_dados := jsonb_build_object('barraca', p_dados->>'barraca', 'itens', p_dados->'itens');
  elsif p_destino = 'kit' then
    select * into k from public.ft_kits where id = (p_dados->>'kit')::uuid and festa_id = p_festa;
    if k.id is null then raise exception 'Kit não encontrado'; end if;
    v_valor := k.preco; v_dados := jsonb_build_object('kit', k.id);
  else raise exception 'Operação inválida'; end if;
  insert into public.ft_caixa(festa_id, operador, operador_nome, forma, destino, alvo_user, cartao_id, dados, valor, automatico, chave)
  values (p_festa, auth.uid(), public.ft_quem(me), p_forma, p_destino, v_user, v_cart, v_dados, v_valor,
          p_forma <> 'dinheiro' and public.ft__auto(p_festa), p_chave) returning * into o;
  if p_forma = 'dinheiro' then
    res := public.ft__caixa_liquidar(o.id, public.ft_quem(me));
    return jsonb_build_object('id', o.id, 'status', 'aprovado', 'valor', o.valor, 'forma', o.forma, 'destino', o.destino, 'automatico', false, 'resultado', res);
  end if;
  return jsonb_build_object('id', o.id, 'status', o.status, 'valor', o.valor, 'forma', o.forma, 'destino', o.destino, 'automatico', o.automatico,
    'alvo', a, 'modo', (select pix_modo from public.ft_festas where id = p_festa));
end $$;

-- equipe confirma que o pagamento foi aprovado na maquininha ou que o Pix caiu (modo qualquer banco),
-- ou simula a aprovação no modo de teste. No modo automático real, só o provedor confirma.
create or replace function public.ft_caixa_confirmar(p_op uuid) returns jsonb language plpgsql security definer set search_path=public as $$
declare o public.ft_caixa; me public.ft_membros;
begin
  select * into o from public.ft_caixa where id = p_op;
  if o.id is null then raise exception 'Operação não encontrada'; end if;
  me := public.ft_eh_org(o.festa_id);
  if o.automatico and (select pix_modo from public.ft_festas where id = o.festa_id) <> 'teste' then
    raise exception 'Este pagamento é confirmado sozinho pelo provedor. Aguarde.';
  end if;
  return public.ft__caixa_liquidar(o.id, public.ft_quem(me));
end $$;

create or replace function public.ft_caixa_cancelar(p_op uuid) returns void language plpgsql security definer set search_path=public as $$
declare o public.ft_caixa; me public.ft_membros;
begin
  select * into o from public.ft_caixa where id = p_op for update;
  if o.id is null then raise exception 'Operação não encontrada'; end if;
  me := public.ft_eh_org(o.festa_id);
  if o.status <> 'aguardando' then raise exception 'Esta operação já foi encerrada'; end if;
  update public.ft_caixa set status = 'cancelado' where id = o.id;
  perform public.ft_log(o.festa_id, public.ft_quem(me), 'Caixa: cancelou uma cobrança de R$ ' || to_char(o.valor, 'FM999990D00') || ' antes da aprovação');
end $$;

create or replace function public.ft_caixa_status(p_op uuid) returns jsonb language plpgsql security definer set search_path=public as $$
declare o public.ft_caixa;
begin
  select * into o from public.ft_caixa where id = p_op;
  if o.id is null then raise exception 'Operação não encontrada'; end if;
  perform public.ft_eh_org(o.festa_id);
  return jsonb_build_object('status', o.status, 'resultado', o.resultado);
end $$;

-- conferência manual do Pix feito pelo celular, quando a festa recebe em qualquer banco
create or replace function public.ft_pix_conferir(p_pix uuid) returns jsonb language plpgsql security definer set search_path=public as $$
declare x public.ft_pix;
begin
  select * into x from public.ft_pix where id = p_pix;
  if x.id is null then raise exception 'Cobrança não encontrada'; end if;
  perform public.ft_eh_org(x.festa_id);
  if public.ft__provedor(x.festa_id) <> 'manual' then raise exception 'Esta festa confirma o Pix automaticamente pelo provedor'; end if;
  return public.ft__pix_liquidar(x.id, 'equipe');
end $$;

-- cobrança no celular do visitante: Pix ou cartão (o cartão abre a tela segura do provedor quando estiver conectado)
create or replace function public.ft_cobranca_criar(p_festa uuid, p_fim text, p_dados jsonb, p_chave uuid, p_forma text) returns jsonb
language plpgsql security definer set search_path=public as $$
declare c jsonb; r public.ft_recebimentos;
begin
  if p_forma not in ('pix','cartao') then raise exception 'Forma de pagamento inválida'; end if;
  select * into r from public.ft_recebimentos where festa_id = p_festa;
  if p_forma = 'cartao' and coalesce(r.provedor, 'mercadopago') = 'manual' then
    raise exception 'Nesta festa o cartão é pago no caixa. Pelo celular, use o Pix.';
  end if;
  c := public.ft_pix_criar(p_festa, p_fim, p_dados, p_chave);
  update public.ft_pix set forma = p_forma where id = (c->>'id')::uuid and status = 'pendente' and forma <> p_forma;
  return c || jsonb_build_object('forma', p_forma, 'manual', coalesce(r.provedor, '') = 'manual',
    'chave_pix', case when r.provedor = 'manual' then r.chave_pix end);
end $$;

-- barraca cobra no cartão da festa: debita o cartão e entrega na hora
create or replace function public.ft_cobrar_cartao(p_barraca uuid, p_itens jsonb, p_codigo text, p_chave uuid) returns jsonb
language plpgsql security definer set search_path=public as $$
declare b public.ft_barracas; me public.ft_membros; a jsonb; v_cart uuid; calc jsonb; v_total numeric; v_seq int; v_senha text; v_id uuid; p public.ft_pedidos;
begin
  select * into b from public.ft_barracas where id = p_barraca;
  if b.id is null then raise exception 'Barraca não encontrada'; end if;
  me := public.ft_membro(b.festa_id);
  if not coalesce(public.ft_pode_barraca(me, p_barraca), false) then raise exception 'Sem acesso a esta barraca'; end if;
  if p_chave is not null then
    select * into p from public.ft_pedidos where user_id = auth.uid() and chave = p_chave;
    if p.id is not null then
      return jsonb_build_object('pedido_id', p.id, 'senha', p.senha, 'total', p.total, 'saldo', public.ft_saldo_cartao(p.cartao_id));
    end if;
  end if;
  a := public.ft__alvo(b.festa_id, p_codigo);
  if a->>'tipo' <> 'cartao' then raise exception 'Este QR é de uma carteira no celular. O cliente faz o pedido pelo app.'; end if;
  v_cart := (a->>'cartao_id')::uuid;
  perform pg_advisory_xact_lock(hashtextextended(b.festa_id::text || ':c:' || v_cart::text, 0));
  calc := public.ft__itens(p_barraca, p_itens);
  v_total := (calc->>'total')::numeric;
  if public.ft_saldo_cartao(v_cart) < v_total then raise exception 'Saldo do cartão insuficiente (R$ %)', to_char(public.ft_saldo_cartao(v_cart), 'FM999990D00'); end if;
  update public.ft_festas set seq = seq + 1 where id = b.festa_id returning seq into v_seq;
  v_senha := upper(left(regexp_replace(translate(b.nome,'ÁÀÂÃÉÊÍÓÔÕÚÇáàâãéêíóôõúç','AAAAEEIOOOUCaaaaeeiooouc'), '[^A-Za-z]', '', 'g'), 1)) || v_seq;
  insert into public.ft_pedidos(festa_id, barraca_id, user_id, cartao_id, cliente, senha, itens, total, pago, chave, status, pronto_em, entregue_em, entregue_por)
  values (b.festa_id, p_barraca, auth.uid(), v_cart, a->>'nome', v_senha, calc->'itens', v_total, 'cartao', p_chave, 'entregue', now(), now(), public.ft_quem(me))
  returning id into v_id;
  insert into public.ft_movimentos(festa_id, cartao_id, valor, descricao, tipo, ref)
  values (b.festa_id, v_cart, -v_total, 'Compra ' || v_senha || ' · ' || b.nome, 'compra', v_id);
  perform public.ft_log(b.festa_id, public.ft_quem(me), 'Cobrou R$ ' || to_char(v_total, 'FM999990D00') || ' no cartão da festa ' || right(a->>'codigo', 4) || ' (' || v_senha || ')');
  return jsonb_build_object('pedido_id', v_id, 'senha', v_senha, 'total', v_total, 'itens', calc->'itens', 'saldo', public.ft_saldo_cartao(v_cart));
end $$;

-- fechamento do caixa da festa por forma de pagamento e por atendente
create or replace function public.ft_caixa_resumo(p_festa uuid) returns jsonb language plpgsql security definer set search_path=public as $$
declare me public.ft_membros;
begin
  me := public.ft_eh_org(p_festa);
  perform public.ft_expirar(p_festa);
  return jsonb_build_object(
    'provedor', public.ft__provedor(p_festa), 'automatico', public.ft__auto(p_festa),
    'caixa', (select coalesce(jsonb_object_agg(forma, t), '{}'::jsonb) from (select forma, sum(valor) t from public.ft_caixa where festa_id = p_festa and status = 'aprovado' group by forma) s),
    'app', (select coalesce(jsonb_object_agg(forma, t), '{}'::jsonb) from (select forma, sum(valor) t from public.ft_pix where festa_id = p_festa and status = 'pago' group by forma) s),
    'atendentes', (select coalesce(jsonb_agg(jsonb_build_object('nome', operador_nome, 'qtd', q, 'total', t) order by t desc), '[]'::jsonb)
       from (select operador_nome, count(*) q, sum(valor) t from public.ft_caixa where festa_id = p_festa and status = 'aprovado' group by operador_nome) s),
    'aguardando', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'valor', valor, 'forma', forma, 'destino', destino, 't', criado_em, 'quem', operador_nome) order by criado_em), '[]'::jsonb)
       from public.ft_caixa where festa_id = p_festa and status = 'aguardando'),
    'pix_conferir', case when public.ft__provedor(p_festa) = 'manual' then
       (select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'valor', x.valor, 'txid', right(x.txid, 6), 't', x.criado_em, 'status', x.status,
          'cliente', (select nome from public.ft_membros m where m.festa_id = x.festa_id and m.user_id = x.user_id)) order by x.criado_em desc), '[]'::jsonb)
        from public.ft_pix x where x.festa_id = p_festa and x.status in ('pendente','expirado') and x.criado_em > now() - interval '6 hours')
       else '[]'::jsonb end,
    'cartoes', (select count(*) from public.ft_cartoes where festa_id = p_festa),
    'ultimas', (select coalesce(jsonb_agg(jsonb_build_object('valor', valor, 'forma', forma, 'destino', destino, 't', aprovado_em, 'quem', operador_nome) order by aprovado_em desc), '[]'::jsonb)
       from (select * from public.ft_caixa where festa_id = p_festa and status = 'aprovado' order by aprovado_em desc limit 12) u)
  );
end $$;

-- estado: cartão e caixa não aparecem como "meus" e a festa diz quem recebe
create or replace function public.ft_estado(p_festa uuid) returns jsonb language plpgsql security definer set search_path=public as $$
declare me public.ft_membros; f public.ft_festas; v jsonb; org boolean; bar boolean;
begin
  me := public.ft_membro(p_festa);
  if me.user_id is null then raise exception 'Você não faz parte desta festa'; end if;
  perform public.ft_expirar(p_festa);
  select * into f from public.ft_festas where id = p_festa;
  org := me.papel = 'organizador';
  bar := me.papel = 'barraca' and me.aprovado;
  v := jsonb_build_object(
    'me', jsonb_build_object('papel', me.papel, 'nome', me.nome, 'barraca_id', me.barraca_id, 'aprovado', me.aprovado, 'responsavel', me.responsavel, 'user_id', me.user_id),
    'festa', jsonb_build_object('id', f.id, 'nome', f.nome, 'tipo', f.tipo, 'cor', f.cor, 'logo', f.logo, 'data', f.data, 'hora', f.hora, 'local', f.local,
                                'sobra_dias', f.sobra_dias, 'codigo', case when org then f.codigo end,
                                'receber', (select jsonb_build_object('provedor', r.provedor, 'chave_pix', case when r.provedor = 'manual' then r.chave_pix end) from public.ft_recebimentos r where r.festa_id = f.id)),
    'barracas', (select coalesce(jsonb_agg(jsonb_build_object('id', b.id, 'nome', b.nome, 'icone', b.icone,
        'convite', case when org or (bar and me.barraca_id = b.id) then b.convite end,
        'caixa_fechado_em', b.caixa_fechado_em, 'caixa_fechado_por', b.caixa_fechado_por,
        'fila', (select count(*) from public.ft_pedidos p where p.barraca_id = b.id and p.status in ('novo','preparando')),
        'produtos', (select coalesce(jsonb_agg(jsonb_build_object('id', pr.id, 'nome', pr.nome, 'preco', pr.preco) order by pr.ordem, pr.nome), '[]'::jsonb)
                     from public.ft_produtos pr where pr.barraca_id = b.id)) order by b.ordem, b.nome), '[]'::jsonb)
      from public.ft_barracas b where b.festa_id = p_festa),
    'kits', (select coalesce(jsonb_agg(jsonb_build_object('id', k.id, 'nome', k.nome, 'descricao', k.descricao, 'entrega', k.entrega, 'preco', k.preco) order by k.criado_em), '[]'::jsonb)
      from public.ft_kits k where k.festa_id = p_festa),
    'saldo', public.ft_saldo(p_festa, auth.uid()),
    'extrato', (select coalesce(jsonb_agg(jsonb_build_object('t', m.criado_em, 'desc', m.descricao, 'val', m.valor) order by m.id desc), '[]'::jsonb)
      from (select * from public.ft_movimentos where festa_id = p_festa and user_id = auth.uid() order by id desc limit 60) m),
    'sobra', (select jsonb_build_object('protocolo', s.protocolo, 'valor', s.valor, 't', s.criado_em) from public.ft_sobras s where s.festa_id = p_festa and s.user_id = auth.uid()),
    'pedidos', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'barraca_id', p.barraca_id, 'itens', p.itens, 'total', p.total, 'senha', p.senha,
        'status', p.status, 'criado', p.criado_em, 'pronto_em', p.pronto_em, 'entregue_em', p.entregue_em, 'cliente', p.cliente,
        'meu', p.user_id = auth.uid() and p.pago in ('saldo','pix'), 'pago', p.pago) order by p.criado_em), '[]'::jsonb)
      from public.ft_pedidos p where p.festa_id = p_festa and (p.user_id = auth.uid() or org or (bar and p.barraca_id = me.barraca_id))),
    'vouchers', (select coalesce(jsonb_agg(jsonb_build_object('id', vo.id, 'kit_id', vo.kit_id, 'codigo', vo.codigo, 'cliente', vo.cliente,
        'usado_em', vo.usado_em, 'usado_por', vo.usado_por, 'meu', vo.user_id = auth.uid() and vo.pago <> 'caixa') order by vo.criado_em), '[]'::jsonb)
      from public.ft_vouchers vo where vo.festa_id = p_festa and (vo.user_id = auth.uid() or org)),
    'equipe', (select coalesce(jsonb_agg(jsonb_build_object('user_id', m.user_id, 'nome', m.nome, 'barraca_id', m.barraca_id,
        'responsavel', m.responsavel, 'aprovado', m.aprovado) order by m.criado_em), '[]'::jsonb)
      from public.ft_membros m where m.festa_id = p_festa and m.papel = 'barraca' and (org or (bar and m.barraca_id = me.barraca_id))),
    'atividades', case when org then (select coalesce(jsonb_agg(jsonb_build_object('t', a.criado_em, 'quem', a.quem, 'acao', a.acao) order by a.id desc), '[]'::jsonb)
      from (select * from public.ft_atividades where festa_id = p_festa order by id desc limit 60) a) else '[]'::jsonb end
  );
  return v;
end $$;

-- permissões das funções novas
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in ('ft_saldo_cartao','ft__auto','ft__provedor','ft__alvo','ft__caixa_liquidar','ft_trava_caixa',
             'ft_receber_provedor','ft_meu_qr','ft_ler_carteira','ft_caixa_iniciar','ft_caixa_confirmar','ft_caixa_cancelar','ft_caixa_status',
             'ft_pix_conferir','ft_cobranca_criar','ft_cobrar_cartao','ft_caixa_resumo','ft_expirar','ft__pix_liquidar','ft_receber_estado','ft_trava_pix') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
  end loop;
end $$;
grant execute on function public.ft_receber_estado(uuid), public.ft_receber_provedor(uuid, text, text), public.ft_meu_qr(uuid),
  public.ft_ler_carteira(uuid, text), public.ft_caixa_iniciar(uuid, text, text, text, numeric, jsonb, uuid), public.ft_caixa_confirmar(uuid),
  public.ft_caixa_cancelar(uuid), public.ft_caixa_status(uuid), public.ft_pix_conferir(uuid), public.ft_cobranca_criar(uuid, text, jsonb, uuid, text),
  public.ft_cobrar_cartao(uuid, jsonb, text, uuid), public.ft_caixa_resumo(uuid) to authenticated;
