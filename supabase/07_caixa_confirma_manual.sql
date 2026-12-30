-- A maquininha e o Pix do caixa ainda não têm integração: o atendente sempre confirma com um toque.
create or replace function public.ft__auto(p_festa uuid) returns boolean language sql stable security definer set search_path=public as $$
  select false
$$;
revoke all on function public.ft__auto(uuid) from public, anon, authenticated;
