-- BCSO Training Operations Center: extend shared gate sessions to 24 hours.
-- Run this in Supabase SQL Editor after training-center-password-gate.sql.
--
-- This updates the password verification function for future logins and
-- extends currently active sessions to 24 hours from their original login.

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

-- Extend all still-valid sessions to 24 hours after their original sign-in.
-- The condition makes this safe to run more than once.
update public.training_center_gate_sessions
set expires_at = created_at + interval '24 hours'
where expires_at > now()
  and expires_at < created_at + interval '24 hours';

notify pgrst, 'reload schema';
