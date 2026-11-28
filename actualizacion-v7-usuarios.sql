-- =====================================================================
--  ACTUALIZACIÓN v7: Registro de usuarios y cargos (Admin / Usuario)
--  Ejecuta TODO este archivo en Supabase > SQL Editor > New query > Run
--  Se puede ejecutar más de una vez sin problema.
--
--  Cargos:
--   · pending  → se registró pero aún no tiene acceso (espera aprobación)
--   · user     → Usuario: ve rifas y ventas, revisa/aprueba/rechaza
--                comprobantes y hace ventas manuales
--   · admin    → Admin: todo lo anterior + crear/editar/borrar rifas,
--                cuentas bancarias, elegir ganador y manejar usuarios
-- =====================================================================

-- ---------- Perfiles ----------
create table if not exists public.profiles (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  email      text,
  full_name  text,
  role       text not null default 'pending' check (role in ('pending','user','admin')),
  created_at timestamptz default now()
);
alter table public.profiles enable row level security;

-- Crear el perfil automáticamente cuando alguien se registra
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (user_id, email, full_name, role)
  values (new.id, new.email, nullif(trim(new.raw_user_meta_data->>'full_name'), ''), 'pending')
  on conflict (user_id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- Perfiles para los usuarios que ya existían
insert into public.profiles (user_id, email, full_name, role)
select u.id, u.email, nullif(trim(u.raw_user_meta_data->>'full_name'), ''), 'pending'
from auth.users u
on conflict (user_id) do nothing;

-- Quien ya estaba en la tabla admins queda como Admin
update public.profiles p set role = 'admin'
where exists (select 1 from public.admins a where a.user_id = p.user_id);

-- ---------- Funciones de permisos ----------
create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where user_id = auth.uid() and role = 'admin')
      or exists (select 1 from public.admins   where user_id = auth.uid());
$$;

create or replace function public.is_staff()
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_admin()
      or exists (select 1 from public.profiles where user_id = auth.uid() and role = 'user');
$$;

create or replace function public.my_role()
returns text language sql stable security definer set search_path = public as $$
  select case when public.is_admin() then 'admin'
              else coalesce((select role from public.profiles where user_id = auth.uid()), 'pending') end;
$$;

-- ---------- Manejo de usuarios (solo Admin) ----------
create or replace function public.admin_list_users()
returns table (user_id uuid, email text, full_name text, role text, created_at timestamptz, confirmed boolean)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'No autorizado'; end if;
  return query
    select p.user_id, p.email, p.full_name,
           case when exists (select 1 from public.admins a where a.user_id = p.user_id) then 'admin' else p.role end,
           p.created_at, (u.email_confirmed_at is not null)
    from public.profiles p join auth.users u on u.id = p.user_id
    order by (p.role = 'pending') desc, p.created_at desc;
end $$;

create or replace function public.admin_set_role(p_user_id uuid, p_role text)
returns void language plpgsql security definer set search_path = public as $$
declare v_admins int;
begin
  if not public.is_admin() then raise exception 'No autorizado'; end if;
  if p_role not in ('pending','user','admin') then raise exception 'Cargo no válido'; end if;
  if p_user_id = auth.uid() and p_role <> 'admin' then
    raise exception 'No puedes quitarte tu propio cargo de Admin. Pídeselo a otro Admin.';
  end if;
  if p_role <> 'admin' then
    select count(*) into v_admins from public.profiles where role = 'admin' and user_id <> p_user_id;
    if v_admins = 0 then raise exception 'Debe quedar al menos un Admin.'; end if;
  end if;

  update public.profiles set role = p_role where user_id = p_user_id;
  if not found then raise exception 'Usuario no encontrado'; end if;

  -- Mantener sincronizada la tabla vieja de administradores
  if p_role = 'admin' then
    insert into public.admins (user_id) values (p_user_id) on conflict do nothing;
  else
    delete from public.admins where user_id = p_user_id;
  end if;
end $$;

revoke execute on function public.admin_list_users() from public, anon;
revoke execute on function public.admin_set_role(uuid, text) from public, anon;
grant  execute on function public.admin_list_users() to authenticated;
grant  execute on function public.admin_set_role(uuid, text) to authenticated;
grant  execute on function public.my_role() to authenticated;
grant  execute on function public.is_staff() to authenticated, anon;

-- ---------- Seguridad de perfiles ----------
drop policy if exists "profiles self read" on public.profiles;
create policy "profiles self read" on public.profiles for select
  using (user_id = auth.uid() or public.is_admin());
-- (nadie puede cambiar su cargo directamente: solo con admin_set_role)

-- ---------- Permisos del cargo Usuario ----------
-- Ver rifas en borrador
drop policy if exists "raffles public read" on public.raffles;
create policy "raffles public read" on public.raffles for select
  using (status <> 'draft' or public.is_staff());

-- Ver órdenes (ventas)
drop policy if exists "orders staff read" on public.orders;
create policy "orders staff read" on public.orders for select using (public.is_staff());

-- Ver cuentas bancarias (también las inactivas)
drop policy if exists "bank public read" on public.bank_accounts;
create policy "bank public read" on public.bank_accounts for select using (active or public.is_staff());

-- Ver comprobantes
drop policy if exists "comprobantes staff read" on storage.objects;
create policy "comprobantes staff read" on storage.objects for select
  using (bucket_id = 'comprobantes' and public.is_staff());

-- Aprobar / rechazar comprobantes y venta manual: Admin y Usuario
-- (se reescriben esas funciones cambiando is_admin() por is_staff())
do $$
declare f record; def text;
begin
  for f in
    select p.oid from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname in ('admin_mark_paid', 'admin_reject_order', 'admin_manual_sale')
  loop
    def := pg_get_functiondef(f.oid);
    if position('public.is_admin()' in def) > 0 then
      execute replace(def, 'public.is_admin()', 'public.is_staff()');
    end if;
  end loop;
end $$;

-- ---------- Primer Admin ----------
-- Convierte en Admin la cuenta del spa (cambia el correo si usas otro)
update public.profiles set role = 'admin' where lower(email) = lower('institutobeanice@gmail.com');
insert into public.admins (user_id)
select user_id from public.profiles where lower(email) = lower('institutobeanice@gmail.com')
on conflict do nothing;

-- Refrescar la caché de la API
notify pgrst, 'reload schema';
