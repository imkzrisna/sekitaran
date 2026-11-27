


SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;


CREATE EXTENSION IF NOT EXISTS "pg_cron" WITH SCHEMA "pg_catalog";






CREATE EXTENSION IF NOT EXISTS "pg_net" WITH SCHEMA "extensions";






COMMENT ON SCHEMA "public" IS 'standard public schema';



CREATE EXTENSION IF NOT EXISTS "pg_stat_statements" WITH SCHEMA "extensions";






CREATE EXTENSION IF NOT EXISTS "pgcrypto" WITH SCHEMA "extensions";






CREATE EXTENSION IF NOT EXISTS "supabase_vault" WITH SCHEMA "vault";






CREATE EXTENSION IF NOT EXISTS "uuid-ossp" WITH SCHEMA "extensions";






CREATE EXTENSION IF NOT EXISTS "vector" WITH SCHEMA "extensions";






CREATE OR REPLACE FUNCTION "public"."add_store_comment"("p_business_id" "uuid", "p_body" "text") RETURNS "uuid"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
DECLARE
    v_uid uuid := auth.uid();
    v_body text := trim(coalesce(p_body, ''));
    v_owner uuid;
    v_id uuid;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'not_authenticated';
    END IF;

    IF char_length(v_body) < 3 THEN
        RAISE EXCEPTION 'comment_too_short';
    END IF;

    IF char_length(v_body) > 300 THEN
        RAISE EXCEPTION 'comment_too_long';
    END IF;

    SELECT b.owner_id
    INTO v_owner
    FROM public.businesses b
    WHERE b.id = p_business_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'shop_not_found';
    END IF;

    IF v_owner = v_uid THEN
        RAISE EXCEPTION 'comment_own_shop';
    END IF;

    -- Maksimal 10 komentar per jam per pengguna.
    IF (
        SELECT COUNT(*)
        FROM public.comments c
        WHERE c.author_id = v_uid
          AND c.created_at > now() - interval '1 hour'
    ) >= 10 THEN
        RAISE EXCEPTION 'comment_rate_limited';
    END IF;

    -- Tolak komentar identik pada toko yang sama dalam 24 jam.
    IF EXISTS (
        SELECT 1
        FROM public.comments c
        WHERE c.author_id = v_uid
          AND c.business_id = p_business_id
          AND c.body = v_body
          AND c.created_at > now() - interval '1 day'
    ) THEN
        RAISE EXCEPTION 'comment_duplicate';
    END IF;

    INSERT INTO public.comments (
        business_id,
        author_id,
        body
    )
    VALUES (
        p_business_id,
        v_uid,
        v_body
    )
    RETURNING id INTO v_id;

    RETURN v_id;
END;
$$;


ALTER FUNCTION "public"."add_store_comment"("p_business_id" "uuid", "p_body" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."business_comments"("p_business_id" "uuid", "p_limit" integer DEFAULT 20, "p_offset" integer DEFAULT 0) RETURNS TABLE("id" "uuid", "author_masked" "text", "body" "text", "created_at" timestamp with time zone, "is_read" boolean)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
  select c.id, public.mask_name(p.username), c.body, c.created_at, c.read_at is not null
  from public.comments c
  join public.businesses b on b.id = c.business_id
  join public.profiles p on p.id = c.author_id
  where c.business_id = p_business_id and b.owner_id = auth.uid()
    and c.read_at is not null
  order by c.read_at desc, c.id desc
  limit least(greatest(p_limit, 1), 50)
  offset greatest(p_offset, 0);
$$;


ALTER FUNCTION "public"."business_comments"("p_business_id" "uuid", "p_limit" integer, "p_offset" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."business_overview"("p_business_id" "uuid") RETURNS TABLE("listed_items" bigint, "comment_count" bigint, "unread_count" bigint)
    LANGUAGE "sql" STABLE
    SET "search_path" TO ''
    AS $$
  select
    (select count(*) from public.items
       where business_id = p_business_id and is_active)
    +
    (select count(*) from public.exchange_rates
       where business_id = p_business_id),
    (select count(*) from public.comments where business_id = p_business_id),
    (select count(*) from public.comments
       where business_id = p_business_id and read_at is null);
$$;


ALTER FUNCTION "public"."business_overview"("p_business_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."comments_embedding_webhook_trigger"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
begin
  perform public.dispatch_comment_embedding(
    new.id,
    new.body,
    tg_op
  );
  return new;
exception
  when others then
    -- Do not fail a customer comment write because the asynchronous embedding
    -- service is temporarily unavailable; null embeddings are backfillable.
    raise warning 'Could not queue comment embedding for comment %: %',
      new.id, sqlerrm;
    return new;
end
$$;


ALTER FUNCTION "public"."comments_embedding_webhook_trigger"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_business"("p_name" "text", "p_category" "text", "p_latitude" double precision, "p_longitude" double precision, "p_items" "jsonb" DEFAULT '[]'::"jsonb", "p_rates" "jsonb" DEFAULT '[]'::"jsonb") RETURNS "uuid"
    LANGUAGE "plpgsql"
    SET "search_path" TO ''
    AS $$
declare v_id uuid;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if p_category not in ('warung_makan','toko_sembako','penukaran_uang') then
    raise exception 'invalid category';
  end if;
  if p_latitude not between -90 and 90 or p_longitude not between -180 and 180 then
    raise exception 'invalid coordinates';
  end if;

  insert into public.businesses (owner_id, name, category, latitude, longitude)
  values (auth.uid(), trim(p_name), p_category, p_latitude, p_longitude)
  returning id into v_id;

  insert into public.items (business_id, name, kind, price)
  select v_id, trim(i.name), 'product', i.price
  from jsonb_to_recordset(p_items) as i(name text, price numeric);

  insert into public.exchange_rates (business_id, currency_code, unit_amount, rate_idr, service_fee_idr)
  select v_id, upper(trim(r.currency_code)), coalesce(r.unit_amount, 1), r.rate_idr, coalesce(r.service_fee_idr, 0)
  from jsonb_to_recordset(p_rates) as r(currency_code text, unit_amount numeric, rate_idr numeric, service_fee_idr numeric);

  return v_id;
end;
$$;


ALTER FUNCTION "public"."create_business"("p_name" "text", "p_category" "text", "p_latitude" double precision, "p_longitude" double precision, "p_items" "jsonb", "p_rates" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_store"("p_name" "text", "p_category" "text", "p_latitude" double precision, "p_longitude" double precision, "p_items" "jsonb" DEFAULT '[]'::"jsonb", "p_rates" "jsonb" DEFAULT '[]'::"jsonb") RETURNS "uuid"
    LANGUAGE "plpgsql"
    SET "search_path" TO ''
    AS $$
declare v_id uuid;
begin
  if p_category = 'money_changer' and jsonb_array_length(p_items) > 0 then
    raise exception 'Money changer tidak memiliki item';
  end if;
  if p_category <> 'money_changer' and jsonb_array_length(p_rates) > 0 then
    raise exception 'Kurs hanya untuk money changer';
  end if;

  insert into public.businesses (owner_id, name, category, latitude, longitude)
  values (auth.uid(), trim(p_name), p_category, p_latitude, p_longitude)
  returning id into v_id;

  insert into public.items (business_id, name, kind, price)
  select v_id, trim(i->>'name'),
         coalesce(nullif(i->>'kind', ''), 'product'),
         nullif(i->>'price', '')::numeric
  from jsonb_array_elements(p_items) i;

  insert into public.exchange_rates
    (business_id, currency_code, foreign_amount, idr_amount, service_fee_idr)
  select v_id, upper(trim(r->>'currency_code')),
         coalesce(nullif(r->>'foreign_amount', '')::numeric, 1),
         (r->>'idr_amount')::numeric,
         nullif(r->>'service_fee_idr', '')::numeric
  from jsonb_array_elements(p_rates) r;

  return v_id;
end $$;


ALTER FUNCTION "public"."create_store"("p_name" "text", "p_category" "text", "p_latitude" double precision, "p_longitude" double precision, "p_items" "jsonb", "p_rates" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."dispatch_comment_embedding"("p_comment_id" "uuid", "p_comment_body" "text", "p_event_type" "text") RETURNS bigint
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
declare
  v_secret text;
  v_request_id bigint;
begin
  if p_event_type not in ('INSERT', 'UPDATE') then
    raise exception 'unsupported_comment_event';
  end if;

  select decrypted_secret
    into v_secret
    from vault.decrypted_secrets
   where name = 'embedding_webhook_secret'
   limit 1;

  if v_secret is null then
    raise exception 'embedding_webhook_secret_missing';
  end if;

  select net.http_post(
    url := 'https://jiyvwjzzirszsypsfsvj.supabase.co/functions/v1/embed-comment',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-webhook-secret', v_secret
    ),
    body := jsonb_build_object(
      'type', p_event_type,
      'table', 'comments',
      'schema', 'public',
      'record', jsonb_build_object(
        'id', p_comment_id,
        'body', p_comment_body
      ),
      'old_record', null
    ),
    timeout_milliseconds := 20000
  )
    into v_request_id;

  return v_request_id;
end
$$;


ALTER FUNCTION "public"."dispatch_comment_embedding"("p_comment_id" "uuid", "p_comment_body" "text", "p_event_type" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_all_business_comments_for_assistant"("p_offset" integer DEFAULT 0, "p_limit" integer DEFAULT 250) RETURNS TABLE("comment_id" "uuid", "business_id" "uuid", "business_name" "text", "body" "text", "created_at" timestamp with time zone)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
declare
  v_uid uuid := auth.uid();
  v_request_count integer;
begin
  if v_uid is null then
    raise exception 'not_authenticated';
  end if;

  if not exists (
    select 1
      from public.profiles p
     where p.id = v_uid
       and p.role = 'regular'
  ) then
    raise exception 'not_authorized';
  end if;

  insert into public.business_assistant_request_limits
    (user_id, window_started_at, request_count)
  values
    (v_uid, date_trunc('minute', now()), 1)
  on conflict (user_id) do update
    set window_started_at = case
          when public.business_assistant_request_limits.window_started_at
               < date_trunc('minute', now())
            then date_trunc('minute', now())
          else public.business_assistant_request_limits.window_started_at
        end,
        request_count = case
          when public.business_assistant_request_limits.window_started_at
               < date_trunc('minute', now())
            then 1
          else public.business_assistant_request_limits.request_count + 1
        end
  returning request_count into v_request_count;

  if v_request_count > 10 then
    raise exception 'assistant_rate_limited';
  end if;

  return query
    select c.id, b.id, b.name, c.body, c.created_at
      from public.comments c
      join public.businesses b on b.id = c.business_id
     order by c.created_at desc, c.id desc
     limit least(greatest(coalesce(p_limit, 250), 1), 250)
    offset greatest(coalesce(p_offset, 0), 0);
end
$$;


ALTER FUNCTION "public"."get_all_business_comments_for_assistant"("p_offset" integer, "p_limit" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_business_comments_for_assistant"("p_business_id" "uuid") RETURNS TABLE("comment_id" "uuid", "business_id" "uuid", "business_name" "text", "body" "text", "created_at" timestamp with time zone)
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    raise exception 'not_authenticated';
  end if;

  if not exists (
    select 1
      from public.profiles p
     where p.id = v_uid
       and p.role = 'regular'
  ) then
    raise exception 'not_authorized';
  end if;

  if not exists (
    select 1
      from public.businesses b
     where b.id = p_business_id
  ) then
    raise exception 'store_not_found';
  end if;

  return query
    select c.id, b.id, b.name, c.body, c.created_at
      from public.comments c
      join public.businesses b on b.id = c.business_id
     where b.id = p_business_id
     order by c.created_at desc, c.id;
end
$$;


ALTER FUNCTION "public"."get_business_comments_for_assistant"("p_business_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_login_email"("p_username" "text") RETURNS "text"
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
  select u.email
  from public.profiles p
  join auth.users u on u.id = p.id
  where lower(p.username) = lower(trim(p_username))
  limit 1;
$$;


ALTER FUNCTION "public"."get_login_email"("p_username" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."handle_new_user"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
BEGIN
    INSERT INTO public.profiles (
        id,
        username,
        full_name
    )
    VALUES (
        NEW.id,
        NULLIF(NEW.raw_user_meta_data ->> 'username', ''),
        NULLIF(NEW.raw_user_meta_data ->> 'full_name', '')
    );

    RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."handle_new_user"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."handle_updated_at"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO ''
    AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."handle_updated_at"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_username_available"("p_username" "text") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
  select not exists (
    select 1 from public.profiles
    where lower(username) = lower(trim(p_username))
  );
$$;


ALTER FUNCTION "public"."is_username_available"("p_username" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."mark_comment_read"("p_comment_id" "uuid") RETURNS boolean
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
declare v_rows int;
begin
  update public.comments c
     set read_at = coalesce(c.read_at, now())
    from public.businesses b
   where c.id = p_comment_id
     and b.id = c.business_id
     and b.owner_id = auth.uid();
  get diagnostics v_rows = row_count;
  return v_rows > 0;
end $$;


ALTER FUNCTION "public"."mark_comment_read"("p_comment_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."mark_comments_read"("p_business_id" "uuid") RETURNS "void"
    LANGUAGE "sql" SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
  update public.comments c set read_at = now()
  from public.businesses b
  where c.business_id = b.id and b.id = p_business_id
    and b.owner_id = auth.uid() and c.read_at is null;
$$;


ALTER FUNCTION "public"."mark_comments_read"("p_business_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."mask_name"("p" "text") RETURNS "text"
    LANGUAGE "sql" IMMUTABLE
    SET "search_path" TO ''
    AS $$
  select case
    when p is null or char_length(p) = 0 then 'Anonymous'
    when char_length(p) <= 3 then left(p, 1) || '***'
    else left(p, 3) || '***' || right(p, 1)
  end;
$$;


ALTER FUNCTION "public"."mask_name"("p" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."match_business_comments"("query_embedding" "extensions"."vector", "match_count" integer DEFAULT 20) RETURNS TABLE("comment_id" "uuid", "business_id" "uuid", "business_name" "text", "body" "text", "created_at" timestamp with time zone, "similarity" real)
    LANGUAGE "sql" STABLE
    SET "search_path" TO ''
    AS $$
  select
    c.id,
    b.id,
    b.name,
    c.body,
    c.created_at,
    (
      1 - (
        c.embedding operator(extensions.<=>) query_embedding
      )
    )::real as similarity
  from public.comments c
  join public.businesses b on b.id = c.business_id
  where c.embedding is not null
  order by c.embedding operator(extensions.<=>) query_embedding
  limit least(greatest(match_count, 1), 50);
$$;


ALTER FUNCTION "public"."match_business_comments"("query_embedding" "extensions"."vector", "match_count" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."notify_comment_webhook"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
DECLARE
    v_secret text;
BEGIN
    -- Mengambil webhook secret dari Supabase Vault.
    SELECT decrypted_secret
    INTO v_secret
    FROM vault.decrypted_secrets
    WHERE name = 'notify_webhook_secret'
    LIMIT 1;

    IF v_secret IS NULL THEN
        RAISE WARNING 'Notification webhook secret is missing.';
        RETURN NEW;
    END IF;

    -- Mengirim event komentar ke Edge Function.
    PERFORM net.http_post(
        url := 'https://jiyvwjzzirszsypsfsvj.supabase.co/functions/v1/notify-comment',

        headers := jsonb_build_object(
            'Content-Type', 'application/json',
            'x-webhook-secret', v_secret
        ),

        body := jsonb_build_object(
            'type', 'INSERT',
            'table', 'comments',
            'schema', 'public',
            'record', to_jsonb(NEW),
            'old_record', NULL
        ),

        timeout_milliseconds := 20000
    );

    RETURN NEW;

EXCEPTION
    WHEN OTHERS THEN
        RAISE WARNING 'Could not queue comment notification: %', SQLERRM;
        RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."notify_comment_webhook"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."recent_comments"("p_business_id" "uuid", "p_limit" integer DEFAULT 20) RETURNS TABLE("id" "uuid", "author_masked" "text", "body" "text", "created_at" timestamp with time zone, "is_read" boolean)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
  select c.id, public.mask_name(p.username), c.body, c.created_at, c.read_at is not null
  from public.comments c
  join public.businesses b on b.id = c.business_id
  join public.profiles p on p.id = c.author_id
  where c.business_id = p_business_id and b.owner_id = auth.uid()
  order by c.created_at desc
  limit least(greatest(p_limit, 1), 50);
$$;


ALTER FUNCTION "public"."recent_comments"("p_business_id" "uuid", "p_limit" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."register_device_token"("p_token" "text", "p_platform" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  insert into public.device_tokens (token, user_id, platform, updated_at)
  values (p_token, auth.uid(), p_platform, now())
  on conflict (token) do update
    set user_id = excluded.user_id, platform = excluded.platform, updated_at = now();
end $$;


ALTER FUNCTION "public"."register_device_token"("p_token" "text", "p_platform" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rls_auto_enable"() RETURNS "event_trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog'
    AS $$
DECLARE
  cmd record;
  tbl name;
BEGIN
  FOR cmd IN
    SELECT *
    FROM pg_event_trigger_ddl_commands()
    WHERE command_tag IN ('CREATE TABLE', 'CREATE TABLE AS', 'SELECT INTO')
      AND object_type IN ('table','partitioned table')
  LOOP
     IF cmd.schema_name IS NOT NULL AND cmd.schema_name IN ('public') AND cmd.schema_name NOT IN ('pg_catalog','information_schema') AND cmd.schema_name NOT LIKE 'pg_toast%' AND cmd.schema_name NOT LIKE 'pg_temp%' THEN
      BEGIN
        SELECT c.relname INTO tbl FROM pg_catalog.pg_class c WHERE c.oid = cmd.objid;
        EXECUTE format('alter table if exists %I.%I enable row level security', cmd.schema_name, tbl);
        RAISE LOG 'rls_auto_enable: enabled RLS on %', cmd.object_identity;
      EXCEPTION
        WHEN OTHERS THEN
          RAISE LOG 'rls_auto_enable: failed to enable RLS on %', cmd.object_identity;
      END;
     ELSE
        RAISE LOG 'rls_auto_enable: skip % (either system schema or not in enforced list: %.)', cmd.object_identity, cmd.schema_name;
     END IF;
  END LOOP;
END;
$$;


ALTER FUNCTION "public"."rls_auto_enable"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."save_store"("p_business_id" "uuid", "p_name" "text", "p_items" "jsonb" DEFAULT '[]'::"jsonb", "p_rates" "jsonb" DEFAULT '[]'::"jsonb") RETURNS "void"
    LANGUAGE "plpgsql"
    SET "search_path" TO ''
    AS $$
declare v_category text;
begin
  update public.businesses
     set name = trim(p_name), updated_at = now()
   where id = p_business_id and owner_id = auth.uid()
  returning category into v_category;

  if not found then
    raise exception 'Toko tidak ditemukan' using errcode = 'P0002';
  end if;

  if v_category = 'money_changer' then
    if jsonb_array_length(p_items) > 0 then
      raise exception 'Money changer tidak memiliki item';
    end if;

    delete from public.exchange_rates where business_id = p_business_id;

    insert into public.exchange_rates
      (business_id, currency_code, foreign_amount, idr_amount, service_fee_idr, created_at)
    select p_business_id,
           upper(trim(r.v->>'currency_code')),
           coalesce(nullif(r.v->>'foreign_amount', '')::numeric, 1),
           (r.v->>'idr_amount')::numeric,
           nullif(r.v->>'service_fee_idr', '')::numeric,
           now() + r.n * interval '1 millisecond'   -- menjaga urutan baris
      from jsonb_array_elements(p_rates) with ordinality as r(v, n);
  else
    if jsonb_array_length(p_rates) > 0 then
      raise exception 'Kurs hanya untuk money changer';
    end if;

    delete from public.items i
     where i.business_id = p_business_id and i.is_active
       and not exists (
         select 1 from jsonb_array_elements(p_items) as x(v)
          where nullif(x.v->>'id', '')::uuid = i.id);

    update public.items i
       set name = trim(x.v->>'name'),
           price = nullif(x.v->>'price', '')::numeric,
           updated_at = now()
      from jsonb_array_elements(p_items) as x(v)
     where i.business_id = p_business_id
       and i.id = nullif(x.v->>'id', '')::uuid;

    insert into public.items (business_id, name, kind, price, created_at)
    select p_business_id,
           trim(x.v->>'name'),
           'product',
           nullif(x.v->>'price', '')::numeric,
           now() + x.n * interval '1 millisecond'
      from jsonb_array_elements(p_items) with ordinality as x(v, n)
     where nullif(x.v->>'id', '') is null;
  end if;
end $$;


ALTER FUNCTION "public"."save_store"("p_business_id" "uuid", "p_name" "text", "p_items" "jsonb", "p_rates" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."search_business_comments"("search_query" "text", "match_count" integer DEFAULT 20) RETURNS TABLE("comment_id" "uuid", "business_id" "uuid", "business_name" "text", "body" "text", "created_at" timestamp with time zone, "relevance" real)
    LANGUAGE "sql" STABLE
    SET "search_path" TO ''
    AS $$
  with input as (
    select pg_catalog.lower(coalesce(search_query, '')) as query_text
    where pg_catalog.length(pg_catalog.btrim(coalesce(search_query, '')))
      between 1 and 1000
  ),
  tokens as (
    select distinct term
    from input
    cross join lateral pg_catalog.regexp_split_to_table(
      input.query_text,
      '[^[:alnum:]]+'
    ) as split(term)
    where pg_catalog.length(split.term) > 1
  ),
  terms as (
    select pg_catalog.string_agg(term, ' | ') as query_text
    from tokens
  ),
  parsed_query as (
    select case
      when query_text is null then null
      else pg_catalog.to_tsquery('simple'::regconfig, query_text)
    end as query
    from terms
  ),
  ranked_comments as (
    select
      c.id as comment_id,
      b.id as business_id,
      b.name as business_name,
      c.body,
      c.created_at,
      pg_catalog.ts_rank_cd(
        pg_catalog.to_tsvector('simple'::regconfig, coalesce(c.body, '')),
        parsed_query.query
      )::real as relevance
    from public.comments c
    join public.businesses b on b.id = c.business_id
    cross join parsed_query
    where parsed_query.query is not null
      and pg_catalog.to_tsvector(
        'simple'::regconfig,
        coalesce(c.body, '')
      ) @@ parsed_query.query
  )
  select
    ranked_comments.comment_id,
    ranked_comments.business_id,
    ranked_comments.business_name,
    ranked_comments.body,
    ranked_comments.created_at,
    ranked_comments.relevance
  from ranked_comments
  order by ranked_comments.relevance desc, ranked_comments.created_at desc
  limit least(greatest(coalesce(match_count, 20), 1), 20);
$$;


ALTER FUNCTION "public"."search_business_comments"("search_query" "text", "match_count" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."search_business_comments_full_text"("search_query" "text", "match_count" integer DEFAULT 20) RETURNS TABLE("comment_id" "uuid", "business_id" "uuid", "business_name" "text", "body" "text", "created_at" timestamp with time zone, "relevance" real)
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    raise exception 'not_authenticated';
  end if;

  if not exists (
    select 1
      from public.profiles p
     where p.id = v_uid
       and p.role = 'regular'
  ) then
    raise exception 'not_authorized';
  end if;

  return query
    with input as (
      select pg_catalog.lower(coalesce(search_query, '')) as query_text
      where pg_catalog.length(
        pg_catalog.btrim(coalesce(search_query, ''))
      ) between 1 and 1000
    ),
    tokens as (
      select distinct split.term
        from input
        cross join lateral pg_catalog.regexp_split_to_table(
          input.query_text,
          '[^[:alnum:]]+'
        ) as split(term)
       where pg_catalog.length(split.term) > 1
    ),
    terms as (
      select pg_catalog.string_agg(term, ' | ') as query_text
        from tokens
    ),
    parsed_query as (
      select case
        when query_text is null then null
        else pg_catalog.to_tsquery('simple'::regconfig, query_text)
      end as query
        from terms
    ),
    ranked_comments as (
      select
        c.id as comment_id,
        b.id as business_id,
        b.name as business_name,
        c.body,
        c.created_at,
        pg_catalog.ts_rank_cd(
          pg_catalog.to_tsvector('simple'::regconfig, coalesce(c.body, '')),
          parsed_query.query
        )::real as relevance
        from public.comments c
        join public.businesses b on b.id = c.business_id
        cross join parsed_query
       where parsed_query.query is not null
         and pg_catalog.to_tsvector(
           'simple'::regconfig,
           coalesce(c.body, '')
         ) @@ parsed_query.query
    )
    select
      ranked_comments.comment_id,
      ranked_comments.business_id,
      ranked_comments.business_name,
      ranked_comments.body,
      ranked_comments.created_at,
      ranked_comments.relevance
      from ranked_comments
     order by ranked_comments.relevance desc, ranked_comments.created_at desc
     limit least(greatest(coalesce(match_count, 20), 1), 20);
end
$$;


ALTER FUNCTION "public"."search_business_comments_full_text"("search_query" "text", "match_count" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."shop_detail"("p_business_id" "uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    raise exception 'not_authenticated';
  end if;

  if not exists (select 1 from public.businesses b where b.id = p_business_id) then
    raise exception 'shop_not_found';
  end if;

  return jsonb_build_object(
    'items', coalesce((
      select jsonb_agg(
               jsonb_build_object('id', i.id, 'name', i.name, 'price', i.price)
               order by i.created_at, i.id)
        from public.items i
       where i.business_id = p_business_id and i.is_active
    ), '[]'::jsonb),

    'rates', coalesce((
      select jsonb_agg(
               jsonb_build_object(
                 'currency_code', r.currency_code,
                 'foreign_amount', r.foreign_amount,
                 'idr_amount', r.idr_amount,
                 'service_fee_idr', r.service_fee_idr)
               order by r.created_at)
        from public.exchange_rates r
       where r.business_id = p_business_id
    ), '[]'::jsonb),

    'comments', coalesce((
      select jsonb_agg(
               jsonb_build_object(
                 'id', x.id, 'author', x.author, 'body', x.body,
                 'avatar_url', x.avatar_url,
                 'created_at', x.created_at, 'mine', x.mine,
                 'like_count', x.like_count, 'liked', x.liked)
               order by x.created_at desc)
        from (
          select c.id,
                 public.mask_name(p.username) as author,
                 p.avatar_url as avatar_url,
                 c.body,
                 c.created_at,
                 (c.author_id = v_uid) as mine,
                 (select count(*) from public.comment_likes l
                   where l.comment_id = c.id)::int as like_count,
                 exists (select 1 from public.comment_likes l
                          where l.comment_id = c.id and l.user_id = v_uid) as liked
            from public.comments c
            join public.profiles p on p.id = c.author_id
           where c.business_id = p_business_id
           order by c.created_at desc
           limit 30
        ) x
    ), '[]'::jsonb)
  );
end
$$;


ALTER FUNCTION "public"."shop_detail"("p_business_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."toggle_comment_like"("p_comment_id" "uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
declare
  v_uid uuid := auth.uid();
  v_liked boolean;
  v_count int;
begin
  if v_uid is null then
    raise exception 'not_authenticated';
  end if;

  if not exists (select 1 from public.comments c where c.id = p_comment_id) then
    raise exception 'comment_not_found';
  end if;

  if exists (select 1 from public.comment_likes l
              where l.comment_id = p_comment_id and l.user_id = v_uid) then
    delete from public.comment_likes l
     where l.comment_id = p_comment_id and l.user_id = v_uid;
    v_liked := false;
  else
    insert into public.comment_likes (comment_id, user_id)
    values (p_comment_id, v_uid)
    on conflict do nothing;
    v_liked := true;
  end if;

  select count(*) into v_count
    from public.comment_likes l
   where l.comment_id = p_comment_id;

  return jsonb_build_object('liked', v_liked, 'like_count', v_count);
end
$$;


ALTER FUNCTION "public"."toggle_comment_like"("p_comment_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."unregister_device_token"("p_token" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
begin
  delete from public.device_tokens where token = p_token and user_id = auth.uid();
end $$;


ALTER FUNCTION "public"."unregister_device_token"("p_token" "text") OWNER TO "postgres";

SET default_tablespace = '';

SET default_table_access_method = "heap";


CREATE TABLE IF NOT EXISTS "public"."block" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "hash" "text",
    "data" "text",
    "previous_hash" "text",
    "nonce" bigint
);


ALTER TABLE "public"."block" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."blockchain_transaction" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "transaction_date" timestamp with time zone DEFAULT "now"() NOT NULL,
    "transaction_amount" double precision,
    "giver_address" "text",
    "receiver_address" "text",
    "memo" "text",
    "status" "text"
);


ALTER TABLE "public"."blockchain_transaction" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."blockchain_wallet" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" DEFAULT "gen_random_uuid"(),
    "address" "text"
);


ALTER TABLE "public"."blockchain_wallet" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."business_assistant_request_limits" (
    "user_id" "uuid" NOT NULL,
    "window_started_at" timestamp with time zone NOT NULL,
    "request_count" integer DEFAULT 0 NOT NULL
);


ALTER TABLE "public"."business_assistant_request_limits" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."businesses" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "owner_id" "uuid" NOT NULL,
    "name" "text" NOT NULL,
    "category" "text",
    "address" "text",
    "latitude" double precision,
    "longitude" double precision,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "businesses_category_check" CHECK (("category" = ANY (ARRAY['restaurant'::"text", 'grocery'::"text", 'money_changer'::"text"]))),
    CONSTRAINT "businesses_lat_check" CHECK ((("latitude" >= ('-90'::integer)::double precision) AND ("latitude" <= (90)::double precision))),
    CONSTRAINT "businesses_lng_check" CHECK ((("longitude" >= ('-180'::integer)::double precision) AND ("longitude" <= (180)::double precision))),
    CONSTRAINT "businesses_name_check" CHECK ((("char_length"(TRIM(BOTH FROM "name")) >= 2) AND ("char_length"(TRIM(BOTH FROM "name")) <= 80)))
);


ALTER TABLE "public"."businesses" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."comment_likes" (
    "comment_id" "uuid" NOT NULL,
    "user_id" "uuid" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."comment_likes" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."comments" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "author_id" "uuid" NOT NULL,
    "body" "text" NOT NULL,
    "read_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "embedding" "extensions"."vector"(384),
    CONSTRAINT "comments_body_check" CHECK ((("char_length"(TRIM(BOTH FROM "body")) >= 1) AND ("char_length"(TRIM(BOTH FROM "body")) <= 500)))
);


ALTER TABLE "public"."comments" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."currencies" (
    "code" "text" NOT NULL,
    "name" "text" NOT NULL,
    "name_id" "text",
    "country" "text" NOT NULL,
    "symbol" "text",
    "sort_order" integer DEFAULT 100 NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    CONSTRAINT "currencies_code_check" CHECK (("code" ~ '^[A-Z]{3}$'::"text"))
);


ALTER TABLE "public"."currencies" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."device_tokens" (
    "token" "text" NOT NULL,
    "user_id" "uuid" NOT NULL,
    "platform" "text",
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."device_tokens" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."exchange_rates" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "currency_code" "text" NOT NULL,
    "foreign_amount" numeric(14,4) DEFAULT 1 NOT NULL,
    "idr_amount" numeric(16,2) NOT NULL,
    "service_fee_idr" numeric(14,2),
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "exchange_rates_currency_code_check" CHECK (("currency_code" ~ '^[A-Z]{3}$'::"text")),
    CONSTRAINT "exchange_rates_foreign_amount_check" CHECK (("foreign_amount" > (0)::numeric)),
    CONSTRAINT "exchange_rates_idr_amount_check" CHECK (("idr_amount" > (0)::numeric)),
    CONSTRAINT "exchange_rates_service_fee_idr_check" CHECK (("service_fee_idr" >= (0)::numeric))
);


ALTER TABLE "public"."exchange_rates" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."items" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "name" "text" NOT NULL,
    "kind" "text" NOT NULL,
    "price" numeric(14,2),
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "items_kind_check" CHECK (("kind" = ANY (ARRAY['product'::"text", 'service'::"text"]))),
    CONSTRAINT "items_name_check" CHECK ((("char_length"(TRIM(BOTH FROM "name")) >= 1) AND ("char_length"(TRIM(BOTH FROM "name")) <= 100))),
    CONSTRAINT "items_price_check" CHECK (("price" >= (0)::numeric))
);


ALTER TABLE "public"."items" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."message" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "message" "text",
    "username" "text",
    "updated_at" timestamp with time zone,
    "user_id" "uuid",
    "avatar_url" "text"
);


ALTER TABLE "public"."message" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."profiles" (
    "id" "uuid" NOT NULL,
    "username" "text",
    "avatar_url" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "full_name" "text",
    "role" "text",
    CONSTRAINT "profiles_role_check" CHECK (("role" = ANY (ARRAY['regular'::"text", 'business'::"text"])))
);


ALTER TABLE "public"."profiles" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."wordle_answer" (
    "id" bigint NOT NULL,
    "answer" "text"
);


ALTER TABLE "public"."wordle_answer" OWNER TO "postgres";


ALTER TABLE "public"."wordle_answer" ALTER COLUMN "id" ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME "public"."wordle_answer_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



ALTER TABLE ONLY "public"."block"
    ADD CONSTRAINT "Block_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."blockchain_transaction"
    ADD CONSTRAINT "blockchain_transaction_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."blockchain_wallet"
    ADD CONSTRAINT "blockchain_wallet_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."business_assistant_request_limits"
    ADD CONSTRAINT "business_assistant_request_limits_pkey" PRIMARY KEY ("user_id");



ALTER TABLE ONLY "public"."businesses"
    ADD CONSTRAINT "businesses_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."comment_likes"
    ADD CONSTRAINT "comment_likes_pkey" PRIMARY KEY ("comment_id", "user_id");



ALTER TABLE ONLY "public"."comments"
    ADD CONSTRAINT "comments_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."currencies"
    ADD CONSTRAINT "currencies_pkey" PRIMARY KEY ("code");



ALTER TABLE ONLY "public"."device_tokens"
    ADD CONSTRAINT "device_tokens_pkey" PRIMARY KEY ("token", "user_id");



ALTER TABLE ONLY "public"."exchange_rates"
    ADD CONSTRAINT "exchange_rates_business_id_currency_code_key" UNIQUE ("business_id", "currency_code");



ALTER TABLE ONLY "public"."exchange_rates"
    ADD CONSTRAINT "exchange_rates_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."items"
    ADD CONSTRAINT "items_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."message"
    ADD CONSTRAINT "message_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."profiles"
    ADD CONSTRAINT "profiles_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."profiles"
    ADD CONSTRAINT "profiles_username_key" UNIQUE ("username");



ALTER TABLE ONLY "public"."wordle_answer"
    ADD CONSTRAINT "wordle_answer_pkey" PRIMARY KEY ("id");



CREATE INDEX "businesses_owner_id_idx" ON "public"."businesses" USING "btree" ("owner_id");



CREATE INDEX "comment_likes_comment_idx" ON "public"."comment_likes" USING "btree" ("comment_id");



CREATE INDEX "comments_author_created_idx" ON "public"."comments" USING "btree" ("author_id", "created_at" DESC);



CREATE INDEX "comments_business_created_idx" ON "public"."comments" USING "btree" ("business_id", "created_at" DESC);



CREATE INDEX "comments_business_id_created_at_idx" ON "public"."comments" USING "btree" ("business_id", "created_at" DESC);



CREATE INDEX "comments_embedding_hnsw_idx" ON "public"."comments" USING "hnsw" ("embedding" "extensions"."vector_cosine_ops");



CREATE INDEX "comments_search_vector_idx" ON "public"."comments" USING "gin" ("to_tsvector"('"simple"'::"regconfig", COALESCE("body", ''::"text")));



CREATE INDEX "device_tokens_user_idx" ON "public"."device_tokens" USING "btree" ("user_id");



CREATE INDEX "items_business_id_idx" ON "public"."items" USING "btree" ("business_id");



CREATE OR REPLACE TRIGGER "comments_embedding_webhook" AFTER INSERT OR UPDATE OF "body" ON "public"."comments" FOR EACH ROW EXECUTE FUNCTION "public"."comments_embedding_webhook_trigger"();



CREATE OR REPLACE TRIGGER "notify_comment_trigger" AFTER INSERT ON "public"."comments" FOR EACH ROW EXECUTE FUNCTION "public"."notify_comment_webhook"();



CREATE OR REPLACE TRIGGER "on_profile_updated" BEFORE UPDATE ON "public"."profiles" FOR EACH ROW EXECUTE FUNCTION "public"."handle_updated_at"();



ALTER TABLE ONLY "public"."blockchain_wallet"
    ADD CONSTRAINT "blockchain_wallet_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."business_assistant_request_limits"
    ADD CONSTRAINT "business_assistant_request_limits_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."businesses"
    ADD CONSTRAINT "businesses_owner_id_fkey" FOREIGN KEY ("owner_id") REFERENCES "public"."profiles"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."comment_likes"
    ADD CONSTRAINT "comment_likes_comment_id_fkey" FOREIGN KEY ("comment_id") REFERENCES "public"."comments"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."comment_likes"
    ADD CONSTRAINT "comment_likes_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."comments"
    ADD CONSTRAINT "comments_author_id_fkey" FOREIGN KEY ("author_id") REFERENCES "public"."profiles"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."comments"
    ADD CONSTRAINT "comments_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."device_tokens"
    ADD CONSTRAINT "device_tokens_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."exchange_rates"
    ADD CONSTRAINT "exchange_rates_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."exchange_rates"
    ADD CONSTRAINT "exchange_rates_currency_fkey" FOREIGN KEY ("currency_code") REFERENCES "public"."currencies"("code");



ALTER TABLE ONLY "public"."items"
    ADD CONSTRAINT "items_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."message"
    ADD CONSTRAINT "message_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."profiles"
    ADD CONSTRAINT "profiles_id_fkey" FOREIGN KEY ("id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



CREATE POLICY "Users can create own profile" ON "public"."profiles" FOR INSERT TO "authenticated" WITH CHECK (("auth"."uid"() = "id"));



CREATE POLICY "Users can delete own device tokens" ON "public"."device_tokens" FOR DELETE TO "authenticated" USING (("user_id" = ( SELECT "auth"."uid"() AS "uid")));



CREATE POLICY "Users can insert own device tokens" ON "public"."device_tokens" FOR INSERT TO "authenticated" WITH CHECK (("user_id" = ( SELECT "auth"."uid"() AS "uid")));



CREATE POLICY "Users can update own device tokens" ON "public"."device_tokens" FOR UPDATE TO "authenticated" USING (("user_id" = ( SELECT "auth"."uid"() AS "uid"))) WITH CHECK (("user_id" = ( SELECT "auth"."uid"() AS "uid")));



CREATE POLICY "Users can update own profile" ON "public"."profiles" FOR UPDATE TO "authenticated" USING (("auth"."uid"() = "id")) WITH CHECK (("auth"."uid"() = "id"));



CREATE POLICY "Users can view own device tokens" ON "public"."device_tokens" FOR SELECT TO "authenticated" USING (("user_id" = ( SELECT "auth"."uid"() AS "uid")));



CREATE POLICY "Users can view own profile" ON "public"."profiles" FOR SELECT TO "authenticated" USING (("auth"."uid"() = "id"));



CREATE POLICY "author deletes own comment" ON "public"."comments" FOR DELETE TO "authenticated" USING (("author_id" = "auth"."uid"()));



ALTER TABLE "public"."block" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."blockchain_transaction" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."blockchain_wallet" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."business_assistant_request_limits" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."businesses" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "businesses readable" ON "public"."businesses" FOR SELECT TO "authenticated" USING (true);



ALTER TABLE "public"."comment_likes" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."comments" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "comments visible to author or owner" ON "public"."comments" FOR SELECT TO "authenticated", "service_role" USING ((("author_id" = "auth"."uid"()) OR (EXISTS ( SELECT 1
   FROM "public"."businesses" "b"
  WHERE (("b"."id" = "comments"."business_id") AND ("b"."owner_id" = "auth"."uid"()))))));



ALTER TABLE "public"."currencies" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "currencies readable" ON "public"."currencies" FOR SELECT TO "authenticated" USING (true);



ALTER TABLE "public"."device_tokens" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "everyone can read the wordle guess answer" ON "public"."wordle_answer" FOR SELECT TO "anon" USING (true);



ALTER TABLE "public"."exchange_rates" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."items" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "items readable" ON "public"."items" FOR SELECT TO "authenticated" USING (true);



ALTER TABLE "public"."message" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "owner deletes business" ON "public"."businesses" FOR DELETE TO "authenticated" USING (("owner_id" = "auth"."uid"()));



CREATE POLICY "owner inserts business" ON "public"."businesses" FOR INSERT TO "authenticated" WITH CHECK (("owner_id" = "auth"."uid"()));



CREATE POLICY "owner updates business" ON "public"."businesses" FOR UPDATE TO "authenticated" USING (("owner_id" = "auth"."uid"())) WITH CHECK (("owner_id" = "auth"."uid"()));



CREATE POLICY "owner writes items" ON "public"."items" TO "authenticated" USING ((EXISTS ( SELECT 1
   FROM "public"."businesses" "b"
  WHERE (("b"."id" = "items"."business_id") AND ("b"."owner_id" = "auth"."uid"()))))) WITH CHECK ((EXISTS ( SELECT 1
   FROM "public"."businesses" "b"
  WHERE (("b"."id" = "items"."business_id") AND ("b"."owner_id" = "auth"."uid"())))));



CREATE POLICY "owner writes rates" ON "public"."exchange_rates" TO "authenticated" USING ((EXISTS ( SELECT 1
   FROM "public"."businesses" "b"
  WHERE (("b"."id" = "exchange_rates"."business_id") AND ("b"."owner_id" = "auth"."uid"()))))) WITH CHECK ((EXISTS ( SELECT 1
   FROM "public"."businesses" "b"
  WHERE (("b"."id" = "exchange_rates"."business_id") AND ("b"."owner_id" = "auth"."uid"())))));



ALTER TABLE "public"."profiles" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "rates readable" ON "public"."exchange_rates" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "read messages" ON "public"."message" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "send message" ON "public"."message" FOR INSERT TO "authenticated" WITH CHECK (true);



CREATE POLICY "user can create a new transaction" ON "public"."blockchain_transaction" FOR INSERT TO "authenticated" WITH CHECK (true);



CREATE POLICY "user can delete owned messages" ON "public"."message" FOR DELETE TO "authenticated" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "user can mine new block" ON "public"."block" FOR INSERT TO "authenticated" WITH CHECK (true);



CREATE POLICY "user can regsiter their own wallet" ON "public"."blockchain_wallet" FOR INSERT TO "authenticated" WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "user can see blocks" ON "public"."block" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "user can update owned messages" ON "public"."message" FOR UPDATE TO "authenticated" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "user can update transaction data" ON "public"."blockchain_transaction" FOR UPDATE TO "authenticated" USING (true);



CREATE POLICY "user can view other people's wallet address" ON "public"."blockchain_wallet" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "user can view transaction" ON "public"."blockchain_transaction" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "users comment on others' businesses" ON "public"."comments" FOR INSERT TO "authenticated" WITH CHECK ((("author_id" = "auth"."uid"()) AND (NOT (EXISTS ( SELECT 1
   FROM "public"."businesses" "b"
  WHERE (("b"."id" = "comments"."business_id") AND ("b"."owner_id" = "auth"."uid"())))))));



ALTER TABLE "public"."wordle_answer" ENABLE ROW LEVEL SECURITY;




ALTER PUBLICATION "supabase_realtime" OWNER TO "postgres";






ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."message";









GRANT USAGE ON SCHEMA "public" TO "postgres";
GRANT USAGE ON SCHEMA "public" TO "anon";
GRANT USAGE ON SCHEMA "public" TO "authenticated";
GRANT USAGE ON SCHEMA "public" TO "service_role";

































































































































































































































































































































































































































































































































REVOKE ALL ON FUNCTION "public"."add_store_comment"("p_business_id" "uuid", "p_body" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."add_store_comment"("p_business_id" "uuid", "p_body" "text") TO "authenticated";



REVOKE ALL ON FUNCTION "public"."business_comments"("p_business_id" "uuid", "p_limit" integer, "p_offset" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."business_comments"("p_business_id" "uuid", "p_limit" integer, "p_offset" integer) TO "authenticated";



REVOKE ALL ON FUNCTION "public"."comments_embedding_webhook_trigger"() FROM PUBLIC;



REVOKE ALL ON FUNCTION "public"."create_business"("p_name" "text", "p_category" "text", "p_latitude" double precision, "p_longitude" double precision, "p_items" "jsonb", "p_rates" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."create_business"("p_name" "text", "p_category" "text", "p_latitude" double precision, "p_longitude" double precision, "p_items" "jsonb", "p_rates" "jsonb") TO "authenticated";



REVOKE ALL ON FUNCTION "public"."create_store"("p_name" "text", "p_category" "text", "p_latitude" double precision, "p_longitude" double precision, "p_items" "jsonb", "p_rates" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."create_store"("p_name" "text", "p_category" "text", "p_latitude" double precision, "p_longitude" double precision, "p_items" "jsonb", "p_rates" "jsonb") TO "authenticated";



REVOKE ALL ON FUNCTION "public"."dispatch_comment_embedding"("p_comment_id" "uuid", "p_comment_body" "text", "p_event_type" "text") FROM PUBLIC;



REVOKE ALL ON FUNCTION "public"."get_all_business_comments_for_assistant"("p_offset" integer, "p_limit" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_all_business_comments_for_assistant"("p_offset" integer, "p_limit" integer) TO "authenticated";



REVOKE ALL ON FUNCTION "public"."get_business_comments_for_assistant"("p_business_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_business_comments_for_assistant"("p_business_id" "uuid") TO "authenticated";



REVOKE ALL ON FUNCTION "public"."get_login_email"("p_username" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_login_email"("p_username" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."get_login_email"("p_username" "text") TO "authenticated";



REVOKE ALL ON FUNCTION "public"."is_username_available"("p_username" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."is_username_available"("p_username" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."is_username_available"("p_username" "text") TO "authenticated";



REVOKE ALL ON FUNCTION "public"."mark_comment_read"("p_comment_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."mark_comment_read"("p_comment_id" "uuid") TO "authenticated";



REVOKE ALL ON FUNCTION "public"."mark_comments_read"("p_business_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."mark_comments_read"("p_business_id" "uuid") TO "authenticated";



REVOKE ALL ON FUNCTION "public"."recent_comments"("p_business_id" "uuid", "p_limit" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."recent_comments"("p_business_id" "uuid", "p_limit" integer) TO "authenticated";



REVOKE ALL ON FUNCTION "public"."register_device_token"("p_token" "text", "p_platform" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."register_device_token"("p_token" "text", "p_platform" "text") TO "authenticated";



REVOKE ALL ON FUNCTION "public"."save_store"("p_business_id" "uuid", "p_name" "text", "p_items" "jsonb", "p_rates" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."save_store"("p_business_id" "uuid", "p_name" "text", "p_items" "jsonb", "p_rates" "jsonb") TO "authenticated";



REVOKE ALL ON FUNCTION "public"."search_business_comments_full_text"("search_query" "text", "match_count" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."search_business_comments_full_text"("search_query" "text", "match_count" integer) TO "authenticated";



REVOKE ALL ON FUNCTION "public"."shop_detail"("p_business_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."shop_detail"("p_business_id" "uuid") TO "authenticated";



REVOKE ALL ON FUNCTION "public"."toggle_comment_like"("p_comment_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."toggle_comment_like"("p_comment_id" "uuid") TO "authenticated";



REVOKE ALL ON FUNCTION "public"."unregister_device_token"("p_token" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."unregister_device_token"("p_token" "text") TO "authenticated";




































GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."block" TO "anon";
GRANT SELECT,INSERT,REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."block" TO "authenticated";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."block" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."blockchain_transaction" TO "anon";
GRANT SELECT,INSERT,REFERENCES,TRIGGER,TRUNCATE,MAINTAIN,UPDATE ON TABLE "public"."blockchain_transaction" TO "authenticated";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."blockchain_transaction" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."blockchain_wallet" TO "anon";
GRANT SELECT,INSERT,REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."blockchain_wallet" TO "authenticated";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."blockchain_wallet" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."business_assistant_request_limits" TO "service_role";



GRANT MAINTAIN ON TABLE "public"."businesses" TO "anon";
GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."businesses" TO "authenticated";
GRANT SELECT,REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."businesses" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."comment_likes" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."comment_likes" TO "authenticated";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."comment_likes" TO "service_role";



GRANT MAINTAIN ON TABLE "public"."comments" TO "anon";
GRANT SELECT,MAINTAIN ON TABLE "public"."comments" TO "authenticated";
GRANT SELECT,REFERENCES,TRIGGER,TRUNCATE,MAINTAIN,UPDATE ON TABLE "public"."comments" TO "service_role";



GRANT MAINTAIN ON TABLE "public"."currencies" TO "anon";
GRANT SELECT,MAINTAIN ON TABLE "public"."currencies" TO "authenticated";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."currencies" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."device_tokens" TO "anon";
GRANT ALL ON TABLE "public"."device_tokens" TO "authenticated";
GRANT SELECT,REFERENCES,DELETE,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."device_tokens" TO "service_role";



GRANT MAINTAIN ON TABLE "public"."exchange_rates" TO "anon";
GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."exchange_rates" TO "authenticated";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."exchange_rates" TO "service_role";



GRANT MAINTAIN ON TABLE "public"."items" TO "anon";
GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."items" TO "authenticated";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."items" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."message" TO "anon";
GRANT ALL ON TABLE "public"."message" TO "authenticated";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."message" TO "service_role";



GRANT MAINTAIN ON TABLE "public"."profiles" TO "anon";
GRANT SELECT,INSERT,MAINTAIN,UPDATE ON TABLE "public"."profiles" TO "authenticated";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."profiles" TO "service_role";



GRANT SELECT("id") ON TABLE "public"."profiles" TO "service_role";



GRANT SELECT("username") ON TABLE "public"."profiles" TO "service_role";



GRANT SELECT,REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."wordle_answer" TO "anon";
GRANT SELECT,REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."wordle_answer" TO "authenticated";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."wordle_answer" TO "service_role";









ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "postgres";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "postgres";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLES TO "service_role";



































revoke references on table "public"."business_assistant_request_limits" from "anon";

revoke trigger on table "public"."business_assistant_request_limits" from "anon";

revoke truncate on table "public"."business_assistant_request_limits" from "anon";

revoke references on table "public"."business_assistant_request_limits" from "authenticated";

revoke trigger on table "public"."business_assistant_request_limits" from "authenticated";

revoke truncate on table "public"."business_assistant_request_limits" from "authenticated";

revoke references on table "public"."businesses" from "anon";

revoke trigger on table "public"."businesses" from "anon";

revoke truncate on table "public"."businesses" from "anon";

revoke references on table "public"."businesses" from "authenticated";

revoke trigger on table "public"."businesses" from "authenticated";

revoke truncate on table "public"."businesses" from "authenticated";

revoke references on table "public"."comments" from "anon";

revoke trigger on table "public"."comments" from "anon";

revoke truncate on table "public"."comments" from "anon";

revoke references on table "public"."comments" from "authenticated";

revoke trigger on table "public"."comments" from "authenticated";

revoke truncate on table "public"."comments" from "authenticated";

revoke references on table "public"."currencies" from "anon";

revoke trigger on table "public"."currencies" from "anon";

revoke truncate on table "public"."currencies" from "anon";

revoke references on table "public"."currencies" from "authenticated";

revoke trigger on table "public"."currencies" from "authenticated";

revoke truncate on table "public"."currencies" from "authenticated";

revoke references on table "public"."exchange_rates" from "anon";

revoke trigger on table "public"."exchange_rates" from "anon";

revoke truncate on table "public"."exchange_rates" from "anon";

revoke references on table "public"."exchange_rates" from "authenticated";

revoke trigger on table "public"."exchange_rates" from "authenticated";

revoke truncate on table "public"."exchange_rates" from "authenticated";

revoke references on table "public"."items" from "anon";

revoke trigger on table "public"."items" from "anon";

revoke truncate on table "public"."items" from "anon";

revoke references on table "public"."items" from "authenticated";

revoke trigger on table "public"."items" from "authenticated";

revoke truncate on table "public"."items" from "authenticated";

revoke references on table "public"."profiles" from "anon";

revoke trigger on table "public"."profiles" from "anon";

revoke truncate on table "public"."profiles" from "anon";

revoke references on table "public"."profiles" from "authenticated";

revoke trigger on table "public"."profiles" from "authenticated";

revoke truncate on table "public"."profiles" from "authenticated";


  create policy "avatars owner delete"
  on "storage"."objects"
  as permissive
  for delete
  to authenticated
using (((bucket_id = 'avatars'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text)));



  create policy "avatars owner insert"
  on "storage"."objects"
  as permissive
  for insert
  to authenticated
with check (((bucket_id = 'avatars'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text)));



  create policy "avatars owner select"
  on "storage"."objects"
  as permissive
  for select
  to authenticated
using (((bucket_id = 'avatars'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text)));



