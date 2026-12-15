-- Update on iPhone (iOS/AppUpdate.swift): a private bucket, one folder per user ("<user id>/update.json" and the IPA
-- it names). A signed-in user reads only their own folder; nobody else reads anything. Nobody writes from the app:
-- Mac/release.mjs uploads with the project's service key, which bypasses these policies. 50 MB is the free plan's
-- file limit.
insert into storage.buckets (id, name, public, file_size_limit)
values ('updates', 'updates', false, 52428800)
on conflict (id) do nothing;

drop policy if exists "own updates: read" on storage.objects;
create policy "own updates: read" on storage.objects for select to authenticated
  using (bucket_id = 'updates' and (storage.foldername(name))[1] = (select auth.uid())::text);
