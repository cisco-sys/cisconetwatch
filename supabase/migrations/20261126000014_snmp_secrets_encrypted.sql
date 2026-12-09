-- ============================================================================
-- 14 — Secretos SNMP cifrados, con aislamiento por empresa y clave en Vault
-- REEMPLAZA a 20261103000005_encrypt_snmp_secrets.sql (nunca se aplicó en prod).
--
-- Diferencias frente a la 05:
--  1) La clave de cifrado vive en Supabase Vault (nombre 'snmp_encryption_key'),
--     no en "ALTER DATABASE ... SET app.snmp_encryption_key" (visible para
--     cualquier sesión). Se crea una sola vez FUERA de este archivo:
--        select vault.create_secret(
--          encode(extensions.gen_random_bytes(32), 'hex'),
--          'snmp_encryption_key', 'Clave de cifrado SNMP');
--  2) Aislamiento por empresa: upsert_snmp_config y get_snmp_config exigen que
--     el equipo pertenezca a la empresa del usuario (same_org). La 05 era
--     SECURITY DEFINER sin ese filtro: un admin de B podía leer/escribir
--     la configuración SNMP de equipos de A.
--  3) Seguridad de datos: si hay secretos en texto plano y no hay clave, la
--     migración ABORTA en vez de borrar las columnas (la 05 las borraba igual).
--  4) Las funciones nuevas no quedan ejecutables por PUBLIC/anon.
-- Requiere: migraciones 07 y 09 (same_org, can_write_ops, current_app_role).
-- ============================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------------
-- Clave desde Vault (nunca en el código)
-- ---------------------------------------------------------------------------
create or replace function public.snmp_encryption_key()
returns text
language plpgsql
stable
security definer
set search_path = public, extensions, vault, pg_temp
as $$
declare
  k text;
begin
  select decrypted_secret into k
  from vault.decrypted_secrets
  where name = 'snmp_encryption_key'
  limit 1;

  if k is null or length(k) < 32 then
    raise exception 'Falta el secreto snmp_encryption_key en Vault (min 32 caracteres).'
      using errcode = 'P0001';
  end if;
  return k;
end;
$$;

create or replace function public.encrypt_snmp_secret(p_plain text)
returns bytea
language plpgsql
stable
security definer
set search_path = public, extensions, pg_temp
as $$
begin
  if p_plain is null or p_plain = '' then
    return null;
  end if;
  return pgp_sym_encrypt(p_plain, public.snmp_encryption_key());
end;
$$;

create or replace function public.decrypt_snmp_secret(p_cipher bytea)
returns text
language plpgsql
stable
security definer
set search_path = public, extensions, pg_temp
as $$
begin
  if p_cipher is null then
    return null;
  end if;
  return pgp_sym_decrypt(p_cipher, public.snmp_encryption_key());
exception
  when others then
    raise exception 'No se pudo descifrar el secreto SNMP (clave incorrecta o dato corrupto).'
      using errcode = 'P0001';
end;
$$;

revoke all on function public.snmp_encryption_key() from public, anon, authenticated;
revoke all on function public.encrypt_snmp_secret(text) from public, anon, authenticated;
revoke all on function public.decrypt_snmp_secret(bytea) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Esquema: columnas cifradas; las de texto plano se migran y se eliminan
-- ---------------------------------------------------------------------------
alter table public.snmp_configs
  add column if not exists community_enc bytea,
  add column if not exists auth_password_enc bytea,
  add column if not exists priv_password_enc bytea,
  add column if not exists trap_community_enc bytea;

do $$
declare
  has_plain boolean;
  has_data boolean := false;
  k text;
begin
  select exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'snmp_configs' and column_name = 'community'
  ) into has_plain;

  if not has_plain then
    return;
  end if;

  execute $q$
    select exists (
      select 1 from public.snmp_configs
      where coalesce(community, '') <> '' or coalesce(auth_password, '') <> ''
         or coalesce(priv_password, '') <> '' or coalesce(trap_community, '') <> ''
    )
  $q$ into has_data;

  if has_data then
    k := public.snmp_encryption_key();  -- aborta si no hay clave: no se pierde nada
    execute $q$
      update public.snmp_configs set
        community_enc = case when coalesce(community, '') <> '' then pgp_sym_encrypt(community, $1) else community_enc end,
        auth_password_enc = case when coalesce(auth_password, '') <> '' then pgp_sym_encrypt(auth_password, $1) else auth_password_enc end,
        priv_password_enc = case when coalesce(priv_password, '') <> '' then pgp_sym_encrypt(priv_password, $1) else priv_password_enc end,
        trap_community_enc = case when coalesce(trap_community, '') <> '' then pgp_sym_encrypt(trap_community, $1) else trap_community_enc end
    $q$ using k;
  end if;

  alter table public.snmp_configs
    drop column community,
    drop column auth_password,
    drop column priv_password,
    drop column trap_community;
end $$;

comment on column public.snmp_configs.community_enc is 'pgp_sym_encrypt; nunca leer desde el cliente';
comment on column public.snmp_configs.auth_password_enc is 'pgp_sym_encrypt; nunca leer desde el cliente';
comment on column public.snmp_configs.priv_password_enc is 'pgp_sym_encrypt; nunca leer desde el cliente';
comment on column public.snmp_configs.trap_community_enc is 'pgp_sym_encrypt; nunca leer desde el cliente';

-- Sin acceso directo a la tabla para el navegador; solo RPC y service_role
alter table public.snmp_configs enable row level security;
drop policy if exists snmp_select on public.snmp_configs;
drop policy if exists snmp_write on public.snmp_configs;
revoke all on table public.snmp_configs from anon, authenticated;
grant select, insert, update, delete on table public.snmp_configs to service_role;

-- ---------------------------------------------------------------------------
-- Empresa del equipo (para aislar)
-- ---------------------------------------------------------------------------
create or replace function public.device_org_id(p_device_id uuid)
returns uuid
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select org_id from public.devices where id = p_device_id;
$$;
revoke all on function public.device_org_id(uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- RPC: guardar (acepta texto plano, guarda solo cifrado)
-- ---------------------------------------------------------------------------
create or replace function public.upsert_snmp_config(
  p_device_id uuid,
  p_version text default 'v2c',
  p_community text default null,
  p_username text default null,
  p_auth_protocol text default null,
  p_auth_password text default null,
  p_priv_protocol text default null,
  p_priv_password text default null,
  p_poll_interval_s int default 60,
  p_timeout_s int default 5,
  p_retries int default 3,
  p_trap_enabled boolean default true,
  p_trap_community text default null,
  p_clear_community boolean default false,
  p_clear_auth_password boolean default false,
  p_clear_priv_password boolean default false,
  p_clear_trap_community boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  row public.snmp_configs;
begin
  if auth.uid() is null then
    raise exception 'not authenticated' using errcode = '42501';
  end if;
  if not public.can_write_ops() then
    raise exception 'not authorized to manage SNMP config' using errcode = '42501';
  end if;
  if p_version is null or p_version not in ('v1', 'v2c', 'v3') then
    raise exception 'version must be v1, v2c or v3';
  end if;
  -- Aislamiento por empresa: el equipo debe ser de tu empresa
  if not public.same_org(public.device_org_id(p_device_id)) then
    raise exception 'device not found' using errcode = 'P0002';
  end if;

  insert into public.snmp_configs (
    device_id, version, username, auth_protocol, priv_protocol,
    poll_interval_s, timeout_s, retries, trap_enabled,
    community_enc, auth_password_enc, priv_password_enc, trap_community_enc, updated_at
  ) values (
    p_device_id, p_version, p_username, p_auth_protocol, p_priv_protocol,
    coalesce(p_poll_interval_s, 60), coalesce(p_timeout_s, 5), coalesce(p_retries, 3),
    coalesce(p_trap_enabled, true),
    public.encrypt_snmp_secret(p_community),
    public.encrypt_snmp_secret(p_auth_password),
    public.encrypt_snmp_secret(p_priv_password),
    public.encrypt_snmp_secret(p_trap_community),
    now()
  )
  on conflict (device_id) do update set
    version = excluded.version,
    username = coalesce(excluded.username, public.snmp_configs.username),
    auth_protocol = coalesce(excluded.auth_protocol, public.snmp_configs.auth_protocol),
    priv_protocol = coalesce(excluded.priv_protocol, public.snmp_configs.priv_protocol),
    poll_interval_s = coalesce(excluded.poll_interval_s, public.snmp_configs.poll_interval_s),
    timeout_s = coalesce(excluded.timeout_s, public.snmp_configs.timeout_s),
    retries = coalesce(excluded.retries, public.snmp_configs.retries),
    trap_enabled = coalesce(excluded.trap_enabled, public.snmp_configs.trap_enabled),
    community_enc = case
      when p_clear_community then null
      when p_community is not null and p_community <> '' then public.encrypt_snmp_secret(p_community)
      else public.snmp_configs.community_enc end,
    auth_password_enc = case
      when p_clear_auth_password then null
      when p_auth_password is not null and p_auth_password <> '' then public.encrypt_snmp_secret(p_auth_password)
      else public.snmp_configs.auth_password_enc end,
    priv_password_enc = case
      when p_clear_priv_password then null
      when p_priv_password is not null and p_priv_password <> '' then public.encrypt_snmp_secret(p_priv_password)
      else public.snmp_configs.priv_password_enc end,
    trap_community_enc = case
      when p_clear_trap_community then null
      when p_trap_community is not null and p_trap_community <> '' then public.encrypt_snmp_secret(p_trap_community)
      else public.snmp_configs.trap_community_enc end,
    updated_at = now()
  returning * into row;

  return jsonb_build_object(
    'id', row.id, 'device_id', row.device_id, 'version', row.version,
    'username', row.username, 'auth_protocol', row.auth_protocol, 'priv_protocol', row.priv_protocol,
    'poll_interval_s', row.poll_interval_s, 'timeout_s', row.timeout_s, 'retries', row.retries,
    'trap_enabled', row.trap_enabled,
    'has_community', row.community_enc is not null,
    'has_auth_password', row.auth_password_enc is not null,
    'has_priv_password', row.priv_password_enc is not null,
    'has_trap_community', row.trap_community_enc is not null,
    'updated_at', row.updated_at
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- RPC: leer para la interfaz (metadatos y banderas, nunca secretos)
-- ---------------------------------------------------------------------------
create or replace function public.get_snmp_config(p_device_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  row public.snmp_configs;
begin
  if auth.uid() is null then
    raise exception 'not authenticated' using errcode = '42501';
  end if;
  if not (public.can_write_ops() or public.current_app_role() = 'it_management'::public.app_role) then
    raise exception 'not authorized to view SNMP config' using errcode = '42501';
  end if;
  if not public.same_org(public.device_org_id(p_device_id)) then
    return null;  -- no revelar si el equipo existe en otra empresa
  end if;

  select * into row from public.snmp_configs where device_id = p_device_id;
  if row.id is null then
    return null;
  end if;

  return jsonb_build_object(
    'id', row.id, 'device_id', row.device_id, 'version', row.version,
    'username', row.username, 'auth_protocol', row.auth_protocol, 'priv_protocol', row.priv_protocol,
    'poll_interval_s', row.poll_interval_s, 'timeout_s', row.timeout_s, 'retries', row.retries,
    'trap_enabled', row.trap_enabled,
    'has_community', row.community_enc is not null,
    'has_auth_password', row.auth_password_enc is not null,
    'has_priv_password', row.priv_password_enc is not null,
    'has_trap_community', row.trap_community_enc is not null,
    'updated_at', row.updated_at
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- RPC: solo colector / backend (service_role): devuelve secretos descifrados
-- ---------------------------------------------------------------------------
create or replace function public.get_snmp_secrets_for_collector(p_device_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  row public.snmp_configs;
  jwt_role text;
begin
  jwt_role := coalesce(auth.jwt() ->> 'role', current_setting('request.jwt.claim.role', true), '');
  if jwt_role in ('anon', 'authenticated') then
    raise exception 'collectors must use the service role' using errcode = '42501';
  end if;

  select * into row from public.snmp_configs where device_id = p_device_id;
  if row.id is null then
    return null;
  end if;

  return jsonb_build_object(
    'device_id', row.device_id, 'version', row.version, 'username', row.username,
    'auth_protocol', row.auth_protocol, 'priv_protocol', row.priv_protocol,
    'poll_interval_s', row.poll_interval_s, 'timeout_s', row.timeout_s, 'retries', row.retries,
    'trap_enabled', row.trap_enabled,
    'community', public.decrypt_snmp_secret(row.community_enc),
    'auth_password', public.decrypt_snmp_secret(row.auth_password_enc),
    'priv_password', public.decrypt_snmp_secret(row.priv_password_enc),
    'trap_community', public.decrypt_snmp_secret(row.trap_community_enc)
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- Permisos: las funciones nuevas NO quedan abiertas a PUBLIC/anon
-- ---------------------------------------------------------------------------
revoke all on function public.upsert_snmp_config(
  uuid, text, text, text, text, text, text, text, int, int, int, boolean, text, boolean, boolean, boolean, boolean
) from public, anon;
revoke all on function public.get_snmp_config(uuid) from public, anon;
revoke all on function public.get_snmp_secrets_for_collector(uuid) from public, anon, authenticated;

grant execute on function public.upsert_snmp_config(
  uuid, text, text, text, text, text, text, text, int, int, int, boolean, text, boolean, boolean, boolean, boolean
) to authenticated;
grant execute on function public.get_snmp_config(uuid) to authenticated;
grant execute on function public.get_snmp_secrets_for_collector(uuid) to service_role;
