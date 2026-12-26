drop policy if exists "send message" on public.message;
create policy "send message" on public.message
  for insert to authenticated
  with check (
    user_id = auth.uid()
    and username = (select p.username from public.profiles p where p.id = auth.uid())
  );

-- Komentar hanya boleh lewat RPC add_store_comment (ada rate limit)
drop policy if exists "users comment on others' businesses" on public.comments;
