-- Festa Total: tabelas (prefixo ft_) no projeto compartilhado.
-- Segurança: RLS ligado em todas as tabelas e nenhuma política de leitura/escrita direta.
-- Todo acesso passa pelas funções ft_* (security definer), que conferem quem é a pessoa e o papel dela na festa.

create table if not exists public.ft_festas (
  id uuid primary key default gen_random_uuid(),
  dono uuid not null references auth.users(id) on delete cascade,
  nome text not null check (char_length(nome) between 2 and 80),
  tipo text not null default 'branco',
  cor text not null default '#145da0',
  logo text not null default 'bandeira',
  data date,
  hora text,
  local text,
  sobra_dias int not null default 7,
  codigo text not null unique,
  seq int not null default 0,
  criada_em timestamptz not null default now()
);

create table if not exists public.ft_barracas (
  id uuid primary key default gen_random_uuid(),
  festa_id uuid not null references public.ft_festas(id) on delete cascade,
  nome text not null check (char_length(nome) between 1 and 60),
  icone text not null default 'store',
  ordem int not null default 0,
  convite text not null unique,
  caixa_fechado_em timestamptz,
  caixa_fechado_por text
);
create index if not exists ft_barracas_festa on public.ft_barracas(festa_id);

create table if not exists public.ft_produtos (
  id uuid primary key default gen_random_uuid(),
  festa_id uuid not null references public.ft_festas(id) on delete cascade,
  barraca_id uuid not null references public.ft_barracas(id) on delete cascade,
  nome text not null check (char_length(nome) between 1 and 80),
  preco numeric(10,2) check (preco is null or preco >= 0),
  ordem int not null default 0
);
create index if not exists ft_produtos_barraca on public.ft_produtos(barraca_id);

create table if not exists public.ft_kits (
  id uuid primary key default gen_random_uuid(),
  festa_id uuid not null references public.ft_festas(id) on delete cascade,
  nome text not null check (char_length(nome) between 1 and 60),
  descricao text,
  entrega text,
  preco numeric(10,2) not null check (preco > 0),
  criado_em timestamptz not null default now()
);
create index if not exists ft_kits_festa on public.ft_kits(festa_id);

create table if not exists public.ft_membros (
  festa_id uuid not null references public.ft_festas(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  papel text not null check (papel in ('organizador','barraca','visitante')),
  barraca_id uuid references public.ft_barracas(id) on delete set null,
  nome text not null,
  responsavel boolean not null default false,
  aprovado boolean not null default true,
  criado_em timestamptz not null default now(),
  primary key (festa_id, user_id)
);
create index if not exists ft_membros_user on public.ft_membros(user_id);

create table if not exists public.ft_movimentos (
  id bigint generated always as identity primary key,
  festa_id uuid not null references public.ft_festas(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  valor numeric(10,2) not null,
  descricao text not null,
  criado_em timestamptz not null default now()
);
create index if not exists ft_mov_festa_user on public.ft_movimentos(festa_id, user_id);

create table if not exists public.ft_pedidos (
  id uuid primary key default gen_random_uuid(),
  festa_id uuid not null references public.ft_festas(id) on delete cascade,
  barraca_id uuid not null references public.ft_barracas(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  cliente text not null,
  senha text not null,
  itens jsonb not null,
  total numeric(10,2) not null check (total > 0),
  pago text not null check (pago in ('saldo','pix')),
  status text not null default 'novo' check (status in ('novo','preparando','pronto','entregue','cancelado')),
  criado_em timestamptz not null default now(),
  preparando_em timestamptz,
  pronto_em timestamptz,
  entregue_em timestamptz,
  entregue_por text,
  cancelado_em timestamptz
);
create index if not exists ft_pedidos_festa on public.ft_pedidos(festa_id, status);
create index if not exists ft_pedidos_barraca on public.ft_pedidos(barraca_id, status);
create index if not exists ft_pedidos_user on public.ft_pedidos(user_id);

create table if not exists public.ft_vouchers (
  id uuid primary key default gen_random_uuid(),
  festa_id uuid not null references public.ft_festas(id) on delete cascade,
  kit_id uuid not null references public.ft_kits(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  cliente text not null,
  codigo text not null unique,
  pago text not null check (pago in ('saldo','pix')),
  criado_em timestamptz not null default now(),
  usado_em timestamptz,
  usado_por text
);
create index if not exists ft_vouchers_festa on public.ft_vouchers(festa_id);

create table if not exists public.ft_sobras (
  festa_id uuid not null references public.ft_festas(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  valor numeric(10,2) not null,
  protocolo text not null,
  criado_em timestamptz not null default now(),
  primary key (festa_id, user_id)
);

create table if not exists public.ft_atividades (
  id bigint generated always as identity primary key,
  festa_id uuid not null references public.ft_festas(id) on delete cascade,
  user_id uuid,
  quem text not null,
  acao text not null,
  criado_em timestamptz not null default now()
);
create index if not exists ft_ativ_festa on public.ft_atividades(festa_id, criado_em desc);

do $$
declare t text;
begin
  foreach t in array array['ft_festas','ft_barracas','ft_produtos','ft_kits','ft_membros','ft_movimentos','ft_pedidos','ft_vouchers','ft_sobras','ft_atividades'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
  end loop;
end $$;
