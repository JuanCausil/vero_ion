create table if not exists public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  full_name text not null,
  email text,
  farm_name text not null,
  legacy_imported_at timestamptz,
  created_at timestamptz not null default now()
);

create table if not exists public.ponds (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references public.profiles (id) on delete cascade,
  name text not null,
  species text not null,
  fish_count integer not null check (fish_count >= 0),
  created_at timestamptz not null default now(),
  import_key text not null default gen_random_uuid()::text,
  constraint ponds_owner_import_key_unique unique (owner_id, import_key)
);

create table if not exists public.measurements (
  id uuid primary key default gen_random_uuid(),
  pond_id uuid not null references public.ponds (id) on delete cascade,
  ph double precision,
  ec double precision,
  temperature double precision,
  mode text,
  measured_at timestamptz not null default now(),
  import_key text not null default gen_random_uuid()::text,
  constraint measurements_pond_import_key_unique unique (pond_id, import_key)
);

create index if not exists ponds_owner_id_idx on public.ponds (owner_id);
create index if not exists measurements_pond_measured_at_idx
  on public.measurements (pond_id, measured_at desc);

alter table public.profiles enable row level security;
alter table public.ponds enable row level security;
alter table public.measurements enable row level security;

drop policy if exists "profiles_select_own" on public.profiles;
create policy "profiles_select_own"
  on public.profiles for select to authenticated
  using ((select auth.uid()) = id);

drop policy if exists "profiles_update_own" on public.profiles;
create policy "profiles_update_own"
  on public.profiles for update to authenticated
  using ((select auth.uid()) = id)
  with check ((select auth.uid()) = id);

drop policy if exists "ponds_manage_own" on public.ponds;
create policy "ponds_manage_own"
  on public.ponds for all to authenticated
  using ((select auth.uid()) = owner_id)
  with check ((select auth.uid()) = owner_id);

drop policy if exists "measurements_manage_own_ponds" on public.measurements;
create policy "measurements_manage_own_ponds"
  on public.measurements for all to authenticated
  using (
    exists (
      select 1
      from public.ponds
      where ponds.id = measurements.pond_id
        and ponds.owner_id = (select auth.uid())
    )
  )
  with check (
    exists (
      select 1
      from public.ponds
      where ponds.id = measurements.pond_id
        and ponds.owner_id = (select auth.uid())
    )
  );

grant usage on schema public to authenticated;
grant select, update on public.profiles to authenticated;
grant select, insert, update, delete on public.ponds to authenticated;
grant select, insert, update, delete on public.measurements to authenticated;

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, full_name, email, farm_name)
  values (
    new.id,
    coalesce(nullif(new.raw_user_meta_data ->> 'full_name', ''), split_part(new.email, '@', 1)),
    new.email,
    coalesce(nullif(new.raw_user_meta_data ->> 'farm_name', ''), 'Mi finca')
  )
  on conflict (id) do update set email = excluded.email;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute procedure public.handle_new_user();
