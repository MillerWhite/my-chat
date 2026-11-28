-- OUTSIDE initial schema. Run in Supabase SQL Editor.
create extension if not exists pgcrypto;

create table if not exists public.invitations (
  id uuid primary key default gen_random_uuid(),
  code text unique not null,
  created_at timestamptz not null default now(),
  expires_at timestamptz,
  max_uses integer not null default 1 check (max_uses > 0),
  uses integer not null default 0 check (uses >= 0),
  is_active boolean not null default true
);

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  display_name text not null default 'Пользователь',
  city text not null default 'Москва',
  created_at timestamptz not null default now()
);

create table if not exists public.listings (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  title text not null check (char_length(title) between 3 and 80),
  description text not null check (char_length(description) between 10 and 2000),
  category text not null check (category in ('Красота','Фото и видео','Обучение','Ремонт','Уборка','Уход за животными','Мероприятия','Другое')),
  city text not null check (char_length(city) between 2 and 80),
  district text,
  metro text,
  price_from integer check (price_from is null or price_from >= 0),
  price_to integer check (price_to is null or price_to >= price_from),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists listings_active_created_idx on public.listings (is_active, created_at desc);
create index if not exists listings_city_district_idx on public.listings (city, district);
create index if not exists listings_category_idx on public.listings (category);

create or replace function public.outside_handle_new_user()
returns trigger language plpgsql security definer set search_path = public
as $$
declare invitation_code text;
begin
  invitation_code := upper(trim(coalesce(new.raw_user_meta_data->>'invitation_code','')));
  update public.invitations
     set uses = uses + 1
   where code = invitation_code
     and is_active = true
     and uses < max_uses
     and (expires_at is null or expires_at > now());
  if not found then
    raise exception 'Invalid or expired invitation code';
  end if;
  insert into public.profiles (id, display_name)
  values (new.id, coalesce(nullif(trim(new.raw_user_meta_data->>'display_name'),''), split_part(new.email,'@',1)));
  return new;
end;
$$;

drop trigger if exists outside_on_auth_user_created on auth.users;
create trigger outside_on_auth_user_created
after insert on auth.users
for each row execute procedure public.outside_handle_new_user();

alter table public.invitations enable row level security;
alter table public.profiles enable row level security;
alter table public.listings enable row level security;

drop policy if exists "Public can read active listings" on public.listings;
create policy "Public can read active listings" on public.listings for select to authenticated using (is_active = true or owner_id = auth.uid());
drop policy if exists "Owners create listings" on public.listings;
create policy "Owners create listings" on public.listings for insert to authenticated with check (owner_id = auth.uid());
drop policy if exists "Owners update listings" on public.listings;
create policy "Owners update listings" on public.listings for update to authenticated using (owner_id = auth.uid()) with check (owner_id = auth.uid());
drop policy if exists "Owners delete listings" on public.listings;
create policy "Owners delete listings" on public.listings for delete to authenticated using (owner_id = auth.uid());

drop policy if exists "Users read own profile" on public.profiles;
create policy "Users read own profile" on public.profiles for select to authenticated using (id = auth.uid());
drop policy if exists "Users update own profile" on public.profiles;
create policy "Users update own profile" on public.profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

revoke all on public.invitations from anon, authenticated;
revoke all on public.profiles from anon;
grant select, insert, update, delete on public.listings to authenticated;
grant select, update on public.profiles to authenticated;

-- Create invitation codes from the SQL Editor, not from the public client:
-- insert into public.invitations(code, max_uses) values ('OUTSIDE-CHANGE-ME', 1);


-- Additional OUTSIDE tariff fields (safe migration for an existing database)
alter table public.listings add column if not exists hourly_rate integer check (hourly_rate is null or hourly_rate >= 0);
alter table public.listings add column if not exists two_hour_rate integer check (two_hour_rate is null or two_hour_rate >= 0);
alter table public.listings add column if not exists day_rate integer check (day_rate is null or day_rate >= 0);
alter table public.listings add column if not exists night_rate integer check (night_rate is null or night_rate >= 0);
alter table public.listings add column if not exists extras text[] not null default '{}';
