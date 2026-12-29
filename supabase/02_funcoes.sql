-- Festa Total: funções (todas security definer, conferem auth.uid() e o papel na festa).

create or replace function public.ft_codigo(n int) returns text language sql volatile set search_path=public as $$
  select string_agg(substr('ABCDEFGHJKMNPQRSTUVWXYZ23456789', 1 + floor(random()*31)::int, 1), '') from generate_series(1,n)
$$;

create or replace function public.ft_nome_usuario() returns text language sql stable security definer set search_path=public as $$
  select coalesce(nullif(u.raw_user_meta_data->>'full_name',''), nullif(u.raw_user_meta_data->>'name',''), split_part(u.email,'@',1), 'Visitante')
  from auth.users u where u.id = auth.uid()
$$;

create or replace function public.ft_membro(p_festa uuid) returns public.ft_membros language sql stable security definer set search_path=public as $$
  select * from public.ft_membros where festa_id = p_festa and user_id = auth.uid()
$$;

create or replace function public.ft_log(p_festa uuid, p_quem text, p_acao text) returns void language sql security definer set search_path=public as $$
  insert into public.ft_atividades(festa_id, user_id, quem, acao) values (p_festa, auth.uid(), p_quem, left(p_acao, 300))
$$;

create or replace function public.ft_quem(m public.ft_membros) returns text language sql stable security definer set search_path=public as $$
  select m.nome || ' (' || case m.papel when 'organizador' then 'organizador'
    when 'barraca' then coalesce((select b.nome from public.ft_barracas b where b.id = m.barraca_id), 'barraca') else 'visitante' end || ')'
$$;

create or replace function public.ft_saldo(p_festa uuid, p_user uuid) returns numeric language sql stable security definer set search_path=public as $$
  select coalesce(sum(valor), 0) from public.ft_movimentos where festa_id = p_festa and user_id = p_user
$$;

-- pedidos prontos que passaram de 20 minutos voltam para o crédito
create or replace function public.ft_expirar(p_festa uuid) returns void language plpgsql security definer set search_path=public as $$
declare r record;
begin
  for r in update public.ft_pedidos set status = 'cancelado', cancelado_em = now()
           where festa_id = p_festa and status = 'pronto' and pronto_em < now() - interval '20 minutes'
           returning id, user_id, senha, total loop
    insert into public.ft_movimentos(festa_id, user_id, valor, descricao) values (p_festa, r.user_id, r.total, 'Pedido ' || r.senha || ' não retirado · estorno');
    insert into public.ft_atividades(festa_id, user_id, quem, acao) values (p_festa, null, 'Sistema', 'Pedido ' || r.senha || ' venceu sem retirada; valor voltou para o crédito');
  end loop;
end $$;

-- ---------- festas ----------
create or replace function public.ft_criar_festa(d jsonb) returns uuid language plpgsql security definer set search_path=public as $$
declare v_id uuid; v_b uuid; b jsonb; p jsonb; i int := 0; j int; v_nome text;
begin
  if auth.uid() is null then raise exception 'Entre com a sua conta'; end if;
  v_nome := coalesce(nullif(trim(d->>'meu_nome'),''), public.ft_nome_usuario());
  insert into public.ft_festas(dono, nome, tipo, cor, logo, data, hora, local, codigo)
  values (auth.uid(), trim(d->>'nome'), coalesce(d->>'tipo','branco'), coalesce(d->>'cor','#145da0'), coalesce(d->>'logo','bandeira'),
          nullif(d->>'data','')::date, d->>'hora', d->>'local', public.ft_codigo(6))
  returning id into v_id;
  insert into public.ft_membros(festa_id, user_id, papel, nome, responsavel, aprovado) values (v_id, auth.uid(), 'organizador', v_nome, true, true);
  for b in select * from jsonb_array_elements(coalesce(d->'barracas','[]'::jsonb)) loop
    i := i + 1;
    insert into public.ft_barracas(festa_id, nome, icone, ordem, convite) values (v_id, trim(b->>'nome'), coalesce(b->>'icone','store'), i, public.ft_codigo(8)) returning id into v_b;
    j := 0;
    for p in select * from jsonb_array_elements(coalesce(b->'produtos','[]'::jsonb)) loop
      j := j + 1;
      insert into public.ft_produtos(festa_id, barraca_id, nome, preco, ordem)
      values (v_id, v_b, trim(p->>'nome'), case when coalesce((p->>'preco')::numeric,0) > 0 then (p->>'preco')::numeric end, j);
    end loop;
  end loop;
  perform public.ft_log(v_id, v_nome || ' (organizador)', 'Criou a festa a partir do modelo ' || coalesce(d->>'modelo_nome', d->>'tipo', ''));
  return v_id;
end $$;

create or replace function public.ft_minhas_festas() returns jsonb language sql stable security definer set search_path=public as $$
  select coalesce(jsonb_agg(x order by x->>'criada_em' desc), '[]'::jsonb) from (
    select jsonb_build_object('id', f.id, 'nome', f.nome, 'cor', f.cor, 'logo', f.logo, 'data', f.data, 'hora', f.hora, 'local', f.local,
      'papel', m.papel, 'barraca_id', m.barraca_id, 'aprovado', m.aprovado, 'criada_em', f.criada_em,
      'n_barracas', (select count(*) from public.ft_barracas b where b.festa_id = f.id),
      'vendido', case when m.papel = 'organizador' then
          (select coalesce(sum(total),0) from public.ft_pedidos p where p.festa_id = f.id and p.status <> 'cancelado')
        + (select coalesce(sum(k.preco),0) from public.ft_vouchers v join public.ft_kits k on k.id = v.kit_id where v.festa_id = f.id) end) x
    from public.ft_membros m join public.ft_festas f on f.id = m.festa_id where m.user_id = auth.uid()) t
$$;

create or replace function public.ft_entrar_visitante(p_codigo text, p_nome text) returns uuid language plpgsql security definer set search_path=public as $$
declare v_f public.ft_festas; v_nome text;
begin
  if auth.uid() is null then raise exception 'Entre com a sua conta'; end if;
  select * into v_f from public.ft_festas where codigo = upper(trim(p_codigo));
  if v_f.id is null then raise exception 'Link da festa não encontrado'; end if;
  v_nome := coalesce(nullif(trim(p_nome),''), public.ft_nome_usuario());
  insert into public.ft_membros(festa_id, user_id, papel, nome) values (v_f.id, auth.uid(), 'visitante', left(v_nome,60))
  on conflict (festa_id, user_id) do nothing;
  return v_f.id;
end $$;

create or replace function public.ft_info_convite(p_convite text) returns jsonb language sql stable security definer set search_path=public as $$
  select jsonb_build_object('festa', f.nome, 'barraca', b.nome, 'icone', b.icone, 'cor', f.cor)
  from public.ft_barracas b join public.ft_festas f on f.id = b.festa_id where b.convite = upper(trim(p_convite))
$$;

create or replace function public.ft_entrar_barraca(p_convite text, p_nome text) returns uuid language plpgsql security definer set search_path=public as $$
declare v_b public.ft_barracas; v_m public.ft_membros; v_primeiro boolean; v_nome text;
begin
  if auth.uid() is null then raise exception 'Entre com a sua conta'; end if;
  select * into v_b from public.ft_barracas where convite = upper(trim(p_convite));
  if v_b.id is null then raise exception 'Convite da barraca não encontrado'; end if;
  v_nome := left(coalesce(nullif(trim(p_nome),''), public.ft_nome_usuario()), 60);
  select * into v_m from public.ft_membros where festa_id = v_b.festa_id and user_id = auth.uid();
  if v_m.papel = 'organizador' then return v_b.festa_id; end if;
  v_primeiro := not exists (select 1 from public.ft_membros where barraca_id = v_b.id and aprovado and papel = 'barraca');
  insert into public.ft_membros(festa_id, user_id, papel, barraca_id, nome, responsavel, aprovado)
  values (v_b.festa_id, auth.uid(), 'barraca', v_b.id, v_nome, v_primeiro, v_primeiro)
  on conflict (festa_id, user_id) do update set papel = 'barraca', barraca_id = v_b.id, nome = excluded.nome,
     responsavel = excluded.responsavel, aprovado = excluded.aprovado;
  perform public.ft_log(v_b.festa_id, v_nome || ' (' || v_b.nome || ')',
    case when v_primeiro then 'Entrou como responsável da barraca ' || v_b.nome else 'Pediu para entrar na barraca ' || v_b.nome end);
  return v_b.festa_id;
end $$;

create or replace function public.ft_aprovar(p_festa uuid, p_user uuid, p_aprovar boolean) returns void language plpgsql security definer set search_path=public as $$
declare me public.ft_membros; alvo public.ft_membros;
begin
  me := public.ft_membro(p_festa);
  select * into alvo from public.ft_membros where festa_id = p_festa and user_id = p_user;
  if alvo.user_id is null or alvo.papel <> 'barraca' then raise exception 'Pessoa não encontrada'; end if;
  if not (me.papel = 'organizador' or (me.papel = 'barraca' and me.aprovado and me.responsavel and me.barraca_id = alvo.barraca_id)) then
    raise exception 'Só o responsável da barraca ou o organizador aprova a equipe'; end if;
  if p_aprovar then
    update public.ft_membros set aprovado = true where festa_id = p_festa and user_id = p_user;
    perform public.ft_log(p_festa, public.ft_quem(me), 'Aprovou ' || alvo.nome || ' na equipe');
  else
    delete from public.ft_membros where festa_id = p_festa and user_id = p_user;
    perform public.ft_log(p_festa, public.ft_quem(me), 'Recusou ' || alvo.nome || ' na equipe');
  end if;
end $$;

-- ---------- estado da festa (o que cada papel pode ver) ----------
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
                                'sobra_dias', f.sobra_dias, 'codigo', case when org then f.codigo end),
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
        'meu', p.user_id = auth.uid(), 'pago', p.pago) order by p.criado_em), '[]'::jsonb)
      from public.ft_pedidos p where p.festa_id = p_festa and (p.user_id = auth.uid() or org or (bar and p.barraca_id = me.barraca_id))),
    'vouchers', (select coalesce(jsonb_agg(jsonb_build_object('id', vo.id, 'kit_id', vo.kit_id, 'codigo', vo.codigo, 'cliente', vo.cliente,
        'usado_em', vo.usado_em, 'usado_por', vo.usado_por, 'meu', vo.user_id = auth.uid()) order by vo.criado_em), '[]'::jsonb)
      from public.ft_vouchers vo where vo.festa_id = p_festa and (vo.user_id = auth.uid() or org)),
    'equipe', (select coalesce(jsonb_agg(jsonb_build_object('user_id', m.user_id, 'nome', m.nome, 'barraca_id', m.barraca_id,
        'responsavel', m.responsavel, 'aprovado', m.aprovado) order by m.criado_em), '[]'::jsonb)
      from public.ft_membros m where m.festa_id = p_festa and m.papel = 'barraca' and (org or (bar and m.barraca_id = me.barraca_id))),
    'atividades', case when org then (select coalesce(jsonb_agg(jsonb_build_object('t', a.criado_em, 'quem', a.quem, 'acao', a.acao) order by a.id desc), '[]'::jsonb)
      from (select * from public.ft_atividades where festa_id = p_festa order by id desc limit 60) a) else '[]'::jsonb end
  );
  return v;
end $$;

-- ---------- visitante ----------
-- Pix ainda SIMULADO: no app real, este crédito entra quando o banco confirmar o pagamento.
create or replace function public.ft_carregar_credito(p_festa uuid, p_valor numeric) returns numeric language plpgsql security definer set search_path=public as $$
declare me public.ft_membros;
begin
  me := public.ft_membro(p_festa);
  if me.user_id is null then raise exception 'Você não faz parte desta festa'; end if;
  if p_valor is null or p_valor < 5 or p_valor > 1000 then raise exception 'Valor entre R$ 5 e R$ 1.000'; end if;
  insert into public.ft_movimentos(festa_id, user_id, valor, descricao) values (p_festa, auth.uid(), round(p_valor,2), 'Crédito via Pix');
  perform public.ft_log(p_festa, public.ft_quem(me), 'Carregou R$ ' || to_char(p_valor, 'FM999990D00') || ' de crédito via Pix');
  return public.ft_saldo(p_festa, auth.uid());
end $$;

create or replace function public.ft_fazer_pedido(p_festa uuid, p_barraca uuid, p_itens jsonb, p_pago text) returns uuid language plpgsql security definer set search_path=public as $$
declare me public.ft_membros; b public.ft_barracas; it jsonb; pr public.ft_produtos; q int; v_itens jsonb := '[]'::jsonb; v_total numeric := 0; v_seq int; v_senha text; v_id uuid;
begin
  me := public.ft_membro(p_festa);
  if me.user_id is null then raise exception 'Você não faz parte desta festa'; end if;
  if p_pago not in ('saldo','pix') then raise exception 'Forma de pagamento inválida'; end if;
  select * into b from public.ft_barracas where id = p_barraca and festa_id = p_festa;
  if b.id is null then raise exception 'Barraca não encontrada'; end if;
  for it in select * from jsonb_array_elements(p_itens) loop
    q := coalesce((it->>'qtd')::int, 0);
    if q < 1 or q > 50 then continue; end if;
    select * into pr from public.ft_produtos where id = (it->>'produto_id')::uuid and barraca_id = p_barraca;
    if pr.id is null or pr.preco is null or pr.preco <= 0 then raise exception 'Produto indisponível'; end if;
    v_itens := v_itens || jsonb_build_array(jsonb_build_object('produto_id', pr.id, 'nome', pr.nome, 'qtd', q, 'preco', pr.preco));
    v_total := v_total + q * pr.preco;
  end loop;
  if v_total <= 0 then raise exception 'Escolha pelo menos 1 item'; end if;
  if p_pago = 'saldo' then
    perform 1 from public.ft_membros where festa_id = p_festa and user_id = auth.uid() for update;
    if public.ft_saldo(p_festa, auth.uid()) < v_total then raise exception 'Crédito insuficiente'; end if;
  end if;
  update public.ft_festas set seq = seq + 1 where id = p_festa returning seq into v_seq;
  v_senha := upper(left(regexp_replace(translate(b.nome,'ÁÀÂÃÉÊÍÓÔÕÚÇáàâãéêíóôõúç','AAAAEEIOOOUCaaaaeeiooouc'), '[^A-Za-z]', '', 'g'), 1)) || v_seq;
  insert into public.ft_pedidos(festa_id, barraca_id, user_id, cliente, senha, itens, total, pago)
  values (p_festa, p_barraca, auth.uid(), me.nome, v_senha, v_itens, v_total, p_pago) returning id into v_id;
  if p_pago = 'saldo' then
    insert into public.ft_movimentos(festa_id, user_id, valor, descricao) values (p_festa, auth.uid(), -v_total, 'Pedido ' || v_senha || ' · ' || b.nome);
  else
    insert into public.ft_movimentos(festa_id, user_id, valor, descricao) values (p_festa, auth.uid(), 0, 'Pedido ' || v_senha || ' pago no Pix');
  end if;
  perform public.ft_log(p_festa, public.ft_quem(me), 'Fez o pedido ' || v_senha || ' na barraca ' || b.nome || ' · R$ ' || to_char(v_total, 'FM999990D00'));
  return v_id;
end $$;

create or replace function public.ft_comprar_kit(p_festa uuid, p_kit uuid, p_pago text) returns uuid language plpgsql security definer set search_path=public as $$
declare me public.ft_membros; k public.ft_kits; v_id uuid; v_cod text;
begin
  me := public.ft_membro(p_festa);
  if me.user_id is null then raise exception 'Você não faz parte desta festa'; end if;
  if p_pago not in ('saldo','pix') then raise exception 'Forma de pagamento inválida'; end if;
  select * into k from public.ft_kits where id = p_kit and festa_id = p_festa;
  if k.id is null then raise exception 'Kit não encontrado'; end if;
  if p_pago = 'saldo' then
    perform 1 from public.ft_membros where festa_id = p_festa and user_id = auth.uid() for update;
    if public.ft_saldo(p_festa, auth.uid()) < k.preco then raise exception 'Crédito insuficiente'; end if;
    insert into public.ft_movimentos(festa_id, user_id, valor, descricao) values (p_festa, auth.uid(), -k.preco, 'Kit ' || k.nome);
  else
    insert into public.ft_movimentos(festa_id, user_id, valor, descricao) values (p_festa, auth.uid(), 0, k.nome || ' pago no Pix');
  end if;
  v_cod := 'K' || public.ft_codigo(1) || '-' || public.ft_codigo(4);
  insert into public.ft_vouchers(festa_id, kit_id, user_id, cliente, codigo, pago) values (p_festa, p_kit, auth.uid(), me.nome, v_cod, p_pago) returning id into v_id;
  perform public.ft_log(p_festa, public.ft_quem(me), 'Comprou o ' || k.nome || ' (voucher ' || v_cod || ')');
  return v_id;
end $$;

create or replace function public.ft_pedir_sobra(p_festa uuid) returns jsonb language plpgsql security definer set search_path=public as $$
declare me public.ft_membros; s numeric; prot text;
begin
  me := public.ft_membro(p_festa);
  if me.user_id is null then raise exception 'Você não faz parte desta festa'; end if;
  if exists (select 1 from public.ft_sobras where festa_id = p_festa and user_id = auth.uid()) then raise exception 'Você já pediu a devolução'; end if;
  s := public.ft_saldo(p_festa, auth.uid());
  if s <= 0 then raise exception 'Não há crédito para devolver'; end if;
  prot := 'FT-' || public.ft_codigo(5);
  insert into public.ft_sobras(festa_id, user_id, valor, protocolo) values (p_festa, auth.uid(), s, prot);
  insert into public.ft_movimentos(festa_id, user_id, valor, descricao) values (p_festa, auth.uid(), -s, 'Devolução pedida · protocolo ' || prot);
  perform public.ft_log(p_festa, public.ft_quem(me), 'Pediu a devolução de R$ ' || to_char(s, 'FM999990D00') || ' (protocolo ' || prot || ')');
  return jsonb_build_object('protocolo', prot, 'valor', s);
end $$;

-- ---------- barraca ----------
create or replace function public.ft_pode_barraca(me public.ft_membros, p_barraca uuid) returns boolean language sql stable as $$
  select me.papel = 'organizador' or (me.papel = 'barraca' and me.aprovado and me.barraca_id = p_barraca)
$$;

create or replace function public.ft_status_pedido(p_pedido uuid, p_status text) returns void language plpgsql security definer set search_path=public as $$
declare p public.ft_pedidos; me public.ft_membros;
begin
  select * into p from public.ft_pedidos where id = p_pedido;
  if p.id is null then raise exception 'Pedido não encontrado'; end if;
  me := public.ft_membro(p.festa_id);
  if not coalesce(public.ft_pode_barraca(me, p.barraca_id), false) then raise exception 'Sem acesso a esta barraca'; end if;
  if p_status = 'preparando' and p.status = 'novo' then
    update public.ft_pedidos set status = 'preparando', preparando_em = now() where id = p_pedido;
  elsif p_status = 'pronto' and p.status in ('novo','preparando') then
    update public.ft_pedidos set status = 'pronto', pronto_em = now() where id = p_pedido;
  else
    raise exception 'O pedido já mudou de situação';
  end if;
  perform public.ft_log(p.festa_id, public.ft_quem(me), 'Marcou o pedido ' || p.senha || ' como ' || p_status);
end $$;

-- leitura do QR do pedido (ou da senha digitada)
create or replace function public.ft_ler_pedido(p_festa uuid, p_barraca uuid, p_ref text) returns jsonb language plpgsql security definer set search_path=public as $$
declare me public.ft_membros; p public.ft_pedidos; res text; v_ref text := trim(p_ref);
begin
  me := public.ft_membro(p_festa);
  if not coalesce(public.ft_pode_barraca(me, p_barraca), false) then raise exception 'Sem acesso a esta barraca'; end if;
  perform public.ft_expirar(p_festa);
  if v_ref ~* '^[0-9a-f-]{36}$' then
    select * into p from public.ft_pedidos where id = v_ref::uuid and festa_id = p_festa;
  else
    select * into p from public.ft_pedidos where festa_id = p_festa and upper(senha) = upper(v_ref) order by criado_em desc limit 1;
  end if;
  if p.id is null then return jsonb_build_object('res', 'nao'); end if;
  res := case when p.barraca_id <> p_barraca then 'outra' when p.status = 'entregue' then 'usado' when p.status = 'cancelado' then 'cancelado'
              when p.status = 'pronto' then 'ok' else 'prep' end;
  return jsonb_build_object('res', res, 'pedido', jsonb_build_object('id', p.id, 'senha', p.senha, 'itens', case when res = 'outra' then '[]'::jsonb else p.itens end,
    'cliente', p.cliente, 'entregue_em', p.entregue_em, 'barraca', (select nome from public.ft_barracas where id = p.barraca_id), 'pago', p.pago));
end $$;

create or replace function public.ft_entregar(p_pedido uuid) returns void language plpgsql security definer set search_path=public as $$
declare p public.ft_pedidos; me public.ft_membros;
begin
  select * into p from public.ft_pedidos where id = p_pedido for update;
  if p.id is null then raise exception 'Pedido não encontrado'; end if;
  me := public.ft_membro(p.festa_id);
  if not coalesce(public.ft_pode_barraca(me, p.barraca_id), false) then raise exception 'Sem acesso a esta barraca'; end if;
  if p.status not in ('novo','preparando','pronto') then raise exception 'Este pedido já foi entregue ou cancelado'; end if;
  update public.ft_pedidos set status = 'entregue', entregue_em = now(), pronto_em = coalesce(pronto_em, now()), entregue_por = public.ft_quem(me) where id = p_pedido;
  perform public.ft_log(p.festa_id, public.ft_quem(me), 'Entregou o pedido ' || p.senha);
end $$;

-- ---------- organização ----------
create or replace function public.ft_eh_org(p_festa uuid) returns public.ft_membros language plpgsql stable security definer set search_path=public as $$
declare me public.ft_membros;
begin
  me := public.ft_membro(p_festa);
  if me.papel is distinct from 'organizador' then raise exception 'Só o organizador da festa faz isso'; end if;
  return me;
end $$;

create or replace function public.ft_salvar_precos(p_barraca uuid, p_precos jsonb) returns int language plpgsql security definer set search_path=public as $$
declare b public.ft_barracas; me public.ft_membros; it jsonb; n int := 0; v numeric;
begin
  select * into b from public.ft_barracas where id = p_barraca;
  me := public.ft_eh_org(b.festa_id);
  for it in select * from jsonb_array_elements(p_precos) loop
    v := case when coalesce((it->>'preco')::numeric,0) > 0 then round((it->>'preco')::numeric,2) end;
    update public.ft_produtos set preco = v where id = (it->>'id')::uuid and barraca_id = p_barraca and preco is distinct from v;
    if found then n := n + 1; end if;
  end loop;
  if n > 0 then perform public.ft_log(b.festa_id, public.ft_quem(me), 'Mudou ' || n || ' preço(s) na barraca ' || b.nome); end if;
  return n;
end $$;

create or replace function public.ft_criar_kit(p_festa uuid, p_nome text, p_preco numeric, p_desc text) returns uuid language plpgsql security definer set search_path=public as $$
declare me public.ft_membros; v_id uuid;
begin
  me := public.ft_eh_org(p_festa);
  if coalesce(p_preco,0) <= 0 or coalesce(trim(p_nome),'') = '' then raise exception 'Dê um nome e um preço ao kit'; end if;
  insert into public.ft_kits(festa_id, nome, descricao, entrega, preco) values (p_festa, trim(p_nome), nullif(trim(p_desc),''), coalesce(nullif(trim(p_desc),''), trim(p_nome)), round(p_preco,2)) returning id into v_id;
  perform public.ft_log(p_festa, public.ft_quem(me), 'Criou o kit ' || trim(p_nome));
  return v_id;
end $$;

create or replace function public.ft_usar_voucher(p_festa uuid, p_codigo text) returns jsonb language plpgsql security definer set search_path=public as $$
declare me public.ft_membros; vo public.ft_vouchers; k public.ft_kits; antes boolean;
begin
  me := public.ft_membro(p_festa);
  if not (me.papel = 'organizador' or (me.papel = 'barraca' and me.aprovado)) then raise exception 'Sem acesso à portaria'; end if;
  select * into vo from public.ft_vouchers where festa_id = p_festa and upper(codigo) = upper(trim(p_codigo)) for update;
  if vo.id is null then return jsonb_build_object('res', 'nao'); end if;
  select * into k from public.ft_kits where id = vo.kit_id;
  antes := vo.usado_em is not null;
  if not antes then
    update public.ft_vouchers set usado_em = now(), usado_por = public.ft_quem(me) where id = vo.id returning * into vo;
    perform public.ft_log(p_festa, public.ft_quem(me), 'Deu baixa no voucher ' || vo.codigo);
  end if;
  return jsonb_build_object('res', case when antes then 'usado' else 'ok' end, 'codigo', vo.codigo, 'cliente', vo.cliente,
    'kit', k.nome, 'entrega', coalesce(k.entrega, k.nome), 'usado_em', vo.usado_em, 'usado_por', vo.usado_por);
end $$;

create or replace function public.ft_fechar_caixa(p_barraca uuid) returns void language plpgsql security definer set search_path=public as $$
declare b public.ft_barracas; me public.ft_membros;
begin
  select * into b from public.ft_barracas where id = p_barraca;
  me := public.ft_eh_org(b.festa_id);
  if b.caixa_fechado_em is not null then raise exception 'O caixa desta barraca já foi fechado'; end if;
  update public.ft_barracas set caixa_fechado_em = now(), caixa_fechado_por = public.ft_quem(me) where id = p_barraca;
  perform public.ft_log(b.festa_id, public.ft_quem(me), 'Fechou o caixa da barraca ' || b.nome);
end $$;

create or replace function public.ft_duplicar_festa(p_festa uuid) returns uuid language plpgsql security definer set search_path=public as $$
declare me public.ft_membros; f public.ft_festas; v_id uuid; b record; v_b uuid;
begin
  me := public.ft_eh_org(p_festa);
  select * into f from public.ft_festas where id = p_festa;
  insert into public.ft_festas(dono, nome, tipo, cor, logo, data, hora, local, sobra_dias, codigo)
  values (auth.uid(), regexp_replace(f.nome, '\s\d{4}$', '') || ' ' || (extract(year from coalesce(f.data, now()::date))::int + 1),
          f.tipo, f.cor, f.logo, (coalesce(f.data, now()::date) + interval '1 year')::date, f.hora, f.local, f.sobra_dias, public.ft_codigo(6))
  returning id into v_id;
  insert into public.ft_membros(festa_id, user_id, papel, nome, responsavel, aprovado) values (v_id, auth.uid(), 'organizador', me.nome, true, true);
  for b in select * from public.ft_barracas where festa_id = p_festa order by ordem loop
    insert into public.ft_barracas(festa_id, nome, icone, ordem, convite) values (v_id, b.nome, b.icone, b.ordem, public.ft_codigo(8)) returning id into v_b;
    insert into public.ft_produtos(festa_id, barraca_id, nome, preco, ordem) select v_id, v_b, nome, preco, ordem from public.ft_produtos where barraca_id = b.id;
  end loop;
  insert into public.ft_kits(festa_id, nome, descricao, entrega, preco) select v_id, nome, descricao, entrega, preco from public.ft_kits where festa_id = p_festa;
  perform public.ft_log(v_id, public.ft_quem(me), 'Duplicou a festa ' || f.nome);
  return v_id;
end $$;

-- ---------- permissões: só as funções do app ficam abertas para quem está logado ----------
do $$
declare r record;
begin
  for r in select p.oid::regprocedure as f from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname like 'ft\_%' loop
    execute format('revoke all on function %s from public, anon, authenticated', r.f);
  end loop;
end $$;
grant execute on function public.ft_criar_festa(jsonb), public.ft_minhas_festas(), public.ft_entrar_visitante(text,text),
  public.ft_info_convite(text), public.ft_entrar_barraca(text,text), public.ft_aprovar(uuid,uuid,boolean), public.ft_estado(uuid),
  public.ft_carregar_credito(uuid,numeric), public.ft_fazer_pedido(uuid,uuid,jsonb,text), public.ft_comprar_kit(uuid,uuid,text),
  public.ft_pedir_sobra(uuid), public.ft_status_pedido(uuid,text), public.ft_ler_pedido(uuid,uuid,text), public.ft_entregar(uuid),
  public.ft_salvar_precos(uuid,jsonb), public.ft_criar_kit(uuid,text,numeric,text), public.ft_usar_voucher(uuid,text),
  public.ft_fechar_caixa(uuid), public.ft_duplicar_festa(uuid) to authenticated;

-- ajuste: search_path fixo
alter function public.ft_pode_barraca(public.ft_membros, uuid) set search_path = public;
