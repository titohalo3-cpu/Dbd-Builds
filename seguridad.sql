-- Dbd Builds · repaso de seguridad y rendimiento (2026-12-02)
-- Ejecutar en el SQL Editor de Supabase DESPUÉS de schema.sql y generales.sql. Es idempotente.
-- Las tablas killers y admins y el bucket killers no están en ningún .sql del repo:
-- este script les asegura RLS y políticas sin tocar los triggers que ya tengan.
-- (No se publica en Vercel: .vercelignore excluye *.sql.)

-- 0. Diagnóstico: ejecuta esto primero y revisa que no haya políticas viejas demasiado abiertas
--    (por ejemplo, update/delete con using (true) en killers o en storage.objects).
--    Las políticas se suman con OR: si hay una abierta, las de abajo no la cierran; bórrala a mano.
select tablename, rowsecurity from pg_tables where schemaname = 'public' order by tablename;
select schemaname, tablename, policyname, cmd, roles, qual, with_check
  from pg_policies where schemaname in ('public', 'storage') order by 1, 2, 3;

-- 1. RLS en todas las tablas que usa la web
alter table public.builds  enable row level security;
alter table public.killers enable row level security;
alter table public.admins  enable row level security;

-- 2. killers: todos leen; solo el dueño crea, edita y borra los suyos.
--    Cada política se crea solo si la tabla aún no tiene una para esa operación.
do $$
begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'killers' and cmd in ('SELECT', 'ALL')) then
    create policy "killers_select" on public.killers for select to anon, authenticated using (true);
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'killers' and cmd in ('INSERT', 'ALL')) then
    create policy "killers_insert" on public.killers for insert to authenticated with check (user_id = auth.uid());
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'killers' and cmd in ('UPDATE', 'ALL')) then
    create policy "killers_update" on public.killers for update to authenticated
      using (user_id = auth.uid()) with check (user_id = auth.uid());
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'killers' and cmd in ('DELETE', 'ALL')) then
    create policy "killers_delete" on public.killers for delete to authenticated using (user_id = auth.uid());
  end if;
end $$;

-- 3. admins: cada usuario solo puede ver su propia fila (app.js comprueba si es admin);
--    nadie la escribe desde la API, solo desde el SQL Editor.
revoke insert, update, delete on public.admins from anon, authenticated;
do $$
begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'admins' and cmd in ('SELECT', 'ALL')) then
    create policy "admins_select_propio" on public.admins for select to authenticated using (user_id = auth.uid());
  end if;
end $$;

-- 4. Validación en killers (not valid: solo se comprueba en filas nuevas o editadas).
--    img_path tiene que estar en la carpeta del propio usuario (app.js sube a <user_id>/<killer>-<fecha>.jpg).
alter table public.killers drop constraint if exists killers_datos_check;
alter table public.killers add constraint killers_datos_check check (
  char_length(id) between 4 and 200 and id ~ '^kc-[a-z0-9-]+$'
  and char_length(name) between 1 and 80
  and (author is null or char_length(author) <= 30)
  and (img_path is null or (split_part(img_path, '/', 1) = user_id::text and img_path ~ '^[^/]+/[^/]+\.jpg$'))
) not valid;

-- 5. Storage (bucket killers): las imágenes son públicas por URL, pero solo el dueño
--    sube o borra archivos dentro de su carpeta <user_id>/.
drop policy if exists "killers_img_select" on storage.objects;
drop policy if exists "killers_img_insert" on storage.objects;
drop policy if exists "killers_img_delete" on storage.objects;
create policy "killers_img_select" on storage.objects for select to authenticated
  using (bucket_id = 'killers' and (storage.foldername(name))[1] = auth.uid()::text);
create policy "killers_img_insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'killers' and (storage.foldername(name))[1] = auth.uid()::text);
create policy "killers_img_delete" on storage.objects for delete to authenticated
  using (bucket_id = 'killers' and (storage.foldername(name))[1] = auth.uid()::text);

-- Solo JPEG de hasta 2 MB (app.js redimensiona a 1200 px y sube image/jpeg).
update storage.buckets
  set file_size_limit = 2097152, allowed_mime_types = array['image/jpeg']
  where id = 'killers';

-- 6. Índices para las consultas de app.js
create index if not exists builds_created_idx  on public.builds (created_at desc);  -- lista ordenada por fecha
create index if not exists killers_user_idx    on public.killers (user_id);         -- políticas y update por user_id
create index if not exists killers_created_idx on public.killers (created_at);      -- lista ordenada por fecha
