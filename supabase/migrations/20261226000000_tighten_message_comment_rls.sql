drop policy if exists "send message" on public.message;
create policy "send message" on public.message
  for insert to authenticated
  with check (
    user_id = auth.uid()
    and username = (select p.username from public.profiles p where p.id = auth.uid())
  );

-- Komentar hanya boleh lewat RPC add_store_comment (ada rate limit)
drop policy if exists "users comment on others' businesses" on public.comments;

-- Edit pesan hanya boleh mengubah isi, bukan nama pengirim
revoke update on public.message from anon, authenticated;
grant update (message, updated_at) on public.message to authenticated;

-- username dan role terkunci setelah terisi
create or replace function public.lock_profile_identity()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if auth.role() = 'authenticated' then
    if old.username is not null and new.username is distinct from old.username then
      raise exception 'username_locked';
    end if;
    if old.role is not null and new.role is distinct from old.role then
      raise exception 'role_locked';
    end if;
    if new.role is not null and new.role not in ('regular', 'business') then
      raise exception 'invalid_role';
    end if;
  end if;
  return new;
end
$$;

drop trigger if exists lock_profile_identity on public.profiles;
create trigger lock_profile_identity
  before update on public.profiles
  for each row execute function public.lock_profile_identity();
