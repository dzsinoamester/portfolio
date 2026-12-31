-- Kalla Dzsínó portfólió – Supabase backend
-- Futtasd le a Supabase Dashboard > SQL Editorben (egyszer, az egész fájlt).
-- Utána: Project Settings > API > Project URL -> index.html: SB.url

-- ===== segédek =====
create or replace function public.is_owner() returns boolean
language sql stable as $$
  select coalesce(auth.jwt() ->> 'email', '') = 'dzsinokalla@gmail.com'
$$;

-- ===== naptár: elérhetőség =====
create table if not exists public.availability (
  id int primary key default 1 check (id = 1),
  busy boolean not null default false,
  hours text[] not null default '{15:00,16:00,17:00,18:00,19:00}',
  off date[] not null default '{}'
);
insert into public.availability(id) values (1) on conflict do nothing;

-- ===== naptár: események =====
create table if not exists public.events (
  id uuid primary key default gen_random_uuid(),
  day date not null,
  starts text not null,
  ends text not null,
  title text not null default '',
  cat text not null default 'book',
  note text not null default ''
);

-- ===== oldal tartalma (projektek, GYIK, banner, galéria, árak) =====
create table if not exists public.content (
  key text primary key,
  value jsonb not null,
  updated_at timestamptz not null default now()
);

-- ===== hírek =====
create table if not exists public.news (
  id text primary key,
  hu jsonb not null default '{"t":"","b":""}',
  en jsonb not null default '{"t":"","b":""}',
  tag text not null default '',
  img text not null default '',
  date date not null default current_date,
  pub boolean not null default false,
  pinned boolean not null default false,
  updated_at timestamptz not null default now()
);

-- ===== ügyfélposta: üzenetek =====
create table if not exists public.messages (
  id bigserial primary key,
  client_id text not null,
  client_email text not null,
  thread text not null,
  subject text not null default '',
  body text not null,
  from_owner boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists messages_client_idx on public.messages (client_id, thread);
-- csatolmányok (kép URL-ek) az üzenetekhez
alter table public.messages add column if not exists files jsonb not null default '[]'::jsonb;

-- ===== ügyfélposta: kísérő adatok =====
create table if not exists public.reads (
  client_id text not null,
  thread text not null,
  by_owner boolean not null default false,
  read_at timestamptz,
  primary key (client_id, thread, by_owner)
);
create table if not exists public.progress (
  client_id text not null,
  thread text not null,
  by_owner boolean not null default false,
  step int,
  primary key (client_id, thread, by_owner)
);
create table if not exists public.owner_notes (
  client_id text not null,
  thread text not null,
  by_owner boolean not null default false,
  status text,
  note text,
  due date,
  primary key (client_id, thread, by_owner)
);

-- ===== RLS =====
alter table public.availability enable row level security;
alter table public.events enable row level security;
alter table public.content enable row level security;
alter table public.news enable row level security;
alter table public.messages enable row level security;
alter table public.reads enable row level security;
alter table public.progress enable row level security;
alter table public.owner_notes enable row level security;

drop policy if exists "owner all" on public.availability;
create policy "owner all" on public.availability for all to authenticated
  using (public.is_owner()) with check (public.is_owner());

drop policy if exists "owner all" on public.events;
create policy "owner all" on public.events for all to authenticated
  using (public.is_owner()) with check (public.is_owner());

drop policy if exists "public read" on public.content;
create policy "public read" on public.content for select to anon, authenticated using (true);
drop policy if exists "owner all" on public.content;
create policy "owner all" on public.content for all to authenticated
  using (public.is_owner()) with check (public.is_owner());

drop policy if exists "read published" on public.news;
create policy "read published" on public.news for select to anon, authenticated
  using (pub or public.is_owner());
drop policy if exists "owner all" on public.news;
create policy "owner all" on public.news for all to authenticated
  using (public.is_owner()) with check (public.is_owner());

drop policy if exists "read own or all" on public.messages;
create policy "read own or all" on public.messages for select to authenticated
  using (public.is_owner() or client_id::text = auth.uid()::text);
drop policy if exists "anyone can send" on public.messages;
create policy "anyone can send" on public.messages for insert to anon, authenticated
  with check (from_owner = false);
drop policy if exists "owner send" on public.messages;
create policy "owner send" on public.messages for insert to authenticated
  with check (public.is_owner());
drop policy if exists "owner all" on public.messages;
create policy "owner all" on public.messages for all to authenticated
  using (public.is_owner()) with check (public.is_owner());

-- reads / progress: tulajdonos mindent, ügyfél a sajátját olvassa és írja (by_owner = false)
do $$
declare t text;
begin
  foreach t in array array['reads','progress'] loop
    execute format('drop policy if exists "owner all" on public.%I', t);
    execute format('create policy "owner all" on public.%I for all to authenticated using (public.is_owner()) with check (public.is_owner())', t);
    execute format('drop policy if exists "client read" on public.%I', t);
    execute format('create policy "client read" on public.%I for select to authenticated using (client_id::text = auth.uid()::text)', t);
    execute format('drop policy if exists "client insert" on public.%I', t);
    execute format('create policy "client insert" on public.%I for insert to authenticated with check (client_id::text = auth.uid()::text and by_owner = false)', t);
    execute format('drop policy if exists "client update" on public.%I', t);
    execute format('create policy "client update" on public.%I for update to authenticated using (client_id::text = auth.uid()::text and by_owner = false) with check (client_id::text = auth.uid()::text and by_owner = false)', t);
  end loop;
end $$;

drop policy if exists "owner all" on public.owner_notes;
create policy "owner all" on public.owner_notes for all to authenticated
  using (public.is_owner()) with check (public.is_owner());

-- ===== jogosultságok (a védelem az RLS szabályokban van) =====
grant select on public.content, public.news to anon, authenticated;
grant insert on public.messages to anon;
grant usage, select on sequence public.messages_id_seq to anon, authenticated;
grant all on public.availability, public.events, public.content, public.news, public.messages,
  public.reads, public.progress, public.owner_notes to authenticated;

-- ===== nyilvános naptár (látogatóknak): szabad idők + elfogadott foglalások =======
create or replace function public.public_calendar()
returns jsonb language sql stable security definer set search_path = public as $$
  with a as (select * from public.availability where id = 1),
  ev as (
    select coalesce(jsonb_agg(jsonb_build_object('date', day, 'start', starts, 'end', ends) order by day, starts), '[]'::jsonb) as e
    from public.events
  ),
  ans as (
    select (substring(body from 2))::jsonb as o, created_at
    from public.messages
    where from_owner = false and left(body, 1) = chr(1) and body like '%"k":"ans"%'
  ),
  acc as (
    select coalesce(jsonb_agg(jsonb_build_object(
      'date', to_char(v, 'YYYY-MM-DD'),
      'start', to_char(v, 'HH24:MI'),
      'end', to_char(v + interval '1 hour', 'HH24:MI'))), '[]'::jsonb) as e
    from (
      select (ans.o ->> 'v')::timestamptz as v, (ans.o ->> 'ref')::timestamptz as ref
      from ans
      where (ans.o ->> 'v') ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}'
    ) x
    where exists (
      select 1 from public.messages y
      where y.from_owner = true and left(y.body, 1) = chr(1)
        and body like '%"k":"slots"%'
        and y.created_at = x.ref
    )
  )
  select jsonb_build_object(
    'events', (select e from ev) || (select e from acc),
    'busy', coalesce((select busy from a), false),
    'hours', coalesce((select to_jsonb(hours) from a), '[]'::jsonb),
    'off', coalesce((select to_jsonb(off) from a), '[]'::jsonb)
  )
$$;

-- ===== nyilvános értékelések =====
create or replace function public.public_reviews()
returns table (stars int, name text, text text, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  with parsed as (
    select m.created_at, (substring(m.body from 2))::jsonb as o
    from public.messages m
    where m.from_owner = false and left(m.body, 1) = chr(1) and m.body like '%"k":"review"%'
  )
  select (p.o ->> 'stars')::int, coalesce(p.o ->> 'name', ''), coalesce(p.o ->> 'text', ''), p.created_at
  from parsed p
  where (p.o ->> 'ok')::boolean is true and length(coalesce(p.o ->> 'text', '')) > 0
  order by p.created_at desc
  limit 50
$$;

grant execute on function public.public_calendar() to anon, authenticated;
grant execute on function public.public_reviews() to anon, authenticated;
grant execute on function public.is_owner() to anon, authenticated;

-- ===== tárhely a képeknek =====
insert into storage.buckets (id, name, public) values ('media', 'media', true)
on conflict (id) do update set public = true;

drop policy if exists "media public read" on storage.objects;
create policy "media public read" on storage.objects for select to anon, authenticated
  using (bucket_id = 'media');
drop policy if exists "media owner write" on storage.objects;
create policy "media owner write" on storage.objects for insert to authenticated
  with check (bucket_id = 'media' and public.is_owner());
drop policy if exists "media owner update" on storage.objects;
create policy "media owner update" on storage.objects for update to authenticated
  using (bucket_id = 'media' and public.is_owner()) with check (bucket_id = 'media' and public.is_owner());
drop policy if exists "media owner delete" on storage.objects;
create policy "media owner delete" on storage.objects for delete to authenticated
  using (bucket_id = 'media' and public.is_owner());

-- ===== tárhely a posta csatolmányainak (bejelentkezett ügyfél is tölthet fel) =====
insert into storage.buckets (id, name, public) values ('chat', 'chat', true)
on conflict (id) do update set public = true;
drop policy if exists "chat public read" on storage.objects;
create policy "chat public read" on storage.objects for select to anon, authenticated
  using (bucket_id = 'chat');
drop policy if exists "chat upload" on storage.objects;
create policy "chat upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'chat');
drop policy if exists "chat owner delete" on storage.objects;
create policy "chat owner delete" on storage.objects for delete to authenticated
  using (bucket_id = 'chat' and public.is_owner());

-- ===== valós idejű frissítés (ügyfélposta) =====
do $$
declare t text;
begin
  foreach t in array array['messages','reads','progress','owner_notes'] loop
    begin
      execute format('alter publication supabase_realtime add table public.%I', t);
    exception when duplicate_object then null;
    end;
  end loop;
end $$;
