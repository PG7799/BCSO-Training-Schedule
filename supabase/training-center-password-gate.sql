-- BCSO Training Operations Center: shared password gate.
-- Run after schema.sql, public-cancellation-migration.sql, and
-- training-overlap-approval-queue.sql in Supabase SQL Editor.
--
-- The password itself is NOT stored in this repository or in browser code.
-- After running this migration, use the separate INSERT statement provided
-- in the setup instructions to store its bcrypt hash in training_center_gate_config.

create table if not exists public.training_center_gate_config (
  id boolean primary key default true check (id is true),
  password_hash text not null,
  updated_at timestamptz not null default now()
);

create table if not exists public.training_center_gate_sessions (
  token_hash text primary key,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null
);

alter table public.training_center_gate_config enable row level security;
alter table public.training_center_gate_sessions enable row level security;
revoke all on table public.training_center_gate_config from public, anon, authenticated;
revoke all on table public.training_center_gate_sessions from public, anon, authenticated;

-- Verify the shared password and issue a random 24-hour bearer session token.
-- Only a one-way SHA-256 hash of that token is stored in the database.
create or replace function public.verify_training_center_password(p_password text)
returns text
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  stored_password_hash text;
  issued_token text;
begin
  select password_hash
    into stored_password_hash
  from public.training_center_gate_config
  where id = true;

  if stored_password_hash is null then
    raise exception 'Training Center password has not been configured. Ask an administrator to finish setup.';
  end if;

  if p_password is null
     or extensions.crypt(p_password, stored_password_hash) <> stored_password_hash then
    raise exception 'Incorrect password. Please try again.'
      using errcode = '42501';
  end if;

  delete from public.training_center_gate_sessions
  where expires_at <= now();

  issued_token := encode(extensions.gen_random_bytes(32), 'hex');

  insert into public.training_center_gate_sessions(token_hash, expires_at)
  values (
    encode(extensions.digest(issued_token, 'sha256'), 'hex'),
    now() + interval '24 hours'
  );

  return issued_token;
end;
$$;

-- Validate a token on page load and before each write operation.
create or replace function public.is_training_center_session(p_token text)
returns boolean
language sql
stable
security definer
set search_path = public, extensions
as $$
  select case
    when p_token is null or length(p_token) <> 64 then false
    else exists (
      select 1
      from public.training_center_gate_sessions s
      where s.token_hash = encode(extensions.digest(p_token, 'sha256'), 'hex')
        and s.expires_at > now()
    )
  end;
$$;

create or replace function public.end_training_center_session(p_token text)
returns boolean
language plpgsql
security definer
set search_path = public, extensions
as $$
begin
  if p_token is null or length(p_token) <> 64 then
    return false;
  end if;

  delete from public.training_center_gate_sessions
  where token_hash = encode(extensions.digest(p_token, 'sha256'), 'hex');

  return true;
end;
$$;

revoke all on function public.verify_training_center_password(text) from public;
revoke all on function public.is_training_center_session(text) from public;
revoke all on function public.end_training_center_session(text) from public;
grant execute on function public.verify_training_center_password(text) to anon, authenticated;
grant execute on function public.is_training_center_session(text) to anon, authenticated;
grant execute on function public.end_training_center_session(text) to anon, authenticated;

-- Retire the old unauthenticated scheduler RPC. The new overload below
-- requires a valid center session token for every new training.
revoke all on function public.create_training_with_cancel_code(
  text, uuid, text, text, timestamptz, timestamptz, text, integer
) from public, anon, authenticated;

create or replace function public.create_training_with_cancel_code(
  training_title text,
  target_division_id uuid,
  training_instructor text,
  training_description text,
  training_starts_at timestamptz,
  training_ends_at timestamptz,
  training_location text,
  training_capacity integer,
  training_gate_token text
)
returns table(training_id uuid, cancellation_code text)
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  new_id uuid;
  new_code text;
begin
  if not public.is_training_center_session(training_gate_token) then
    raise exception 'Training Center login is required. Please sign in again.'
      using errcode = '42501';
  end if;

  if training_title is null or char_length(trim(training_title)) not between 2 and 120 then
    raise exception 'Training title must be between 2 and 120 characters.';
  end if;
  if training_instructor is null or char_length(trim(training_instructor)) = 0 then
    raise exception 'Instructor is required.';
  end if;
  if training_starts_at is null or training_ends_at is null or training_ends_at <= training_starts_at then
    raise exception 'End time must be later than start time.';
  end if;
  if training_starts_at <= now() then
    raise exception 'Choose a future start time.';
  end if;
  if training_capacity is not null and training_capacity not between 1 and 500 then
    raise exception 'Capacity must be between 1 and 500.';
  end if;
  if not exists (
    select 1 from public.divisions d
    where d.id = target_division_id and d.is_active = true
  ) then
    raise exception 'Select an active division.';
  end if;

  new_code := upper(encode(extensions.gen_random_bytes(4), 'hex'));

  insert into public.trainings (
    division_id, title, description, instructor, starts_at, ends_at,
    location, capacity, status, created_by, conflict_override,
    cancellation_code_hash
  ) values (
    target_division_id, trim(training_title), training_description,
    trim(training_instructor), training_starts_at, training_ends_at,
    training_location, training_capacity, 'scheduled', null, false,
    extensions.crypt(new_code, extensions.gen_salt('bf'))
  ) returning id into new_id;

  return query select new_id, new_code;
end;
$$;

revoke all on function public.create_training_with_cancel_code(
  text, uuid, text, text, timestamptz, timestamptz, text, integer, text
) from public;
grant execute on function public.create_training_with_cancel_code(
  text, uuid, text, text, timestamptz, timestamptz, text, integer, text
) to anon, authenticated;

-- Retire public overlap-request submission without the center gate.
revoke all on function public.submit_training_overlap_request(
  text, uuid, text, text, timestamptz, timestamptz, text, integer, text
) from public, anon, authenticated;

create or replace function public.submit_training_overlap_request(
  p_training_title text,
  p_target_division_id uuid,
  p_training_instructor text,
  p_training_description text,
  p_training_starts_at timestamptz,
  p_training_ends_at timestamptz,
  p_training_location text,
  p_training_capacity integer,
  p_training_gate_token text,
  p_requester_name text default null
)
returns table(request_id uuid, cancellation_code text)
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  new_request_id uuid;
  new_code text;
begin
  if not public.is_training_center_session(p_training_gate_token) then
    raise exception 'Training Center login is required. Please sign in again.'
      using errcode = '42501';
  end if;

  if p_training_title is null
     or char_length(trim(p_training_title)) not between 2 and 120 then
    raise exception 'Training title must be between 2 and 120 characters.';
  end if;
  if p_training_instructor is null
     or char_length(trim(p_training_instructor)) = 0 then
    raise exception 'Instructor is required.';
  end if;
  if p_requester_name is null
     or char_length(trim(p_requester_name)) not between 1 and 100 then
    raise exception 'Your name or callsign is required (100 characters maximum).';
  end if;
  if p_training_starts_at is null
     or p_training_ends_at is null
     or p_training_ends_at <= p_training_starts_at then
    raise exception 'End time must be later than start time.';
  end if;
  if p_training_starts_at <= now() then
    raise exception 'Choose a future start time.';
  end if;
  if p_training_capacity is not null
     and p_training_capacity not between 1 and 500 then
    raise exception 'Capacity must be between 1 and 500.';
  end if;
  if not exists (
    select 1 from public.divisions d
    where d.id = p_target_division_id and d.is_active = true
  ) then
    raise exception 'Select an active division.';
  end if;

  perform pg_advisory_xact_lock(71924501);

  if not exists (
    select 1
    from public.trainings t
    where t.status = 'scheduled'
      and t.starts_at < p_training_ends_at
      and t.ends_at > p_training_starts_at
  ) then
    raise exception 'No scheduled training overlap exists now. Please submit this as a normal training.';
  end if;

  new_code := upper(encode(extensions.gen_random_bytes(4), 'hex'));

  insert into public.training_overlap_requests (
    division_id, title, instructor, requester_name, description,
    starts_at, ends_at, location, capacity, requested_by
  ) values (
    p_target_division_id, trim(p_training_title), trim(p_training_instructor),
    nullif(left(trim(coalesce(p_requester_name, '')), 100), ''),
    nullif(trim(coalesce(p_training_description, '')), ''),
    p_training_starts_at, p_training_ends_at,
    nullif(trim(coalesce(p_training_location, '')), ''),
    p_training_capacity, auth.uid()
  )
  returning id into new_request_id;

  insert into public.training_overlap_request_secrets (
    request_id, cancellation_code_hash
  ) values (
    new_request_id, extensions.crypt(new_code, extensions.gen_salt('bf'))
  );

  return query select new_request_id, new_code;
end;
$$;

revoke all on function public.submit_training_overlap_request(
  text, uuid, text, text, timestamptz, timestamptz, text, integer, text, text
) from public;
grant execute on function public.submit_training_overlap_request(
  text, uuid, text, text, timestamptz, timestamptz, text, integer, text, text
) to anon, authenticated;

notify pgrst, 'reload schema';
