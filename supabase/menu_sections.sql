-- 1) Kolom kategori barang (opsional, maksimal 40 karakter)
alter table public.items add column if not exists section_name text;

alter table public.items drop constraint if exists items_section_len;
alter table public.items add constraint items_section_len
  check (section_name is null or char_length(section_name) between 1 and 40);

-- 2) create_store: simpan kategori, jaga urutan, validasi dasar
create or replace function public.create_store(
  p_name text,
  p_category text,
  p_latitude double precision,
  p_longitude double precision,
  p_items jsonb default '[]'::jsonb,
  p_rates jsonb default '[]'::jsonb
)
returns uuid
language plpgsql
set search_path = ''
as $$
declare
  v_id uuid;
begin
  if auth.uid() is null then
    raise exception 'not_authenticated';
  end if;
  if char_length(trim(coalesce(p_name, ''))) not between 1 and 120 then
    raise exception 'invalid_name';
  end if;
  if p_category is null
     or p_category not in ('restaurant', 'grocery', 'money_changer') then
    raise exception 'invalid_category';
  end if;
  if p_latitude is null or p_longitude is null
     or p_latitude not between -90 and 90
     or p_longitude not between -180 and 180 then
    raise exception 'invalid_coordinates';
  end if;
  if jsonb_typeof(p_items) is distinct from 'array'
     or jsonb_typeof(p_rates) is distinct from 'array' then
    raise exception 'invalid_payload';
  end if;
  if jsonb_array_length(p_items) > 100 or jsonb_array_length(p_rates) > 50 then
    raise exception 'too_many_entries';
  end if;

  if p_category = 'money_changer' and jsonb_array_length(p_items) > 0 then
    raise exception 'Money changer tidak memiliki item';
  end if;
  if p_category <> 'money_changer' and jsonb_array_length(p_rates) > 0 then
    raise exception 'Kurs hanya untuk money changer';
  end if;

  insert into public.businesses (owner_id, name, category, latitude, longitude)
  values (auth.uid(), trim(p_name), p_category, p_latitude, p_longitude)
  returning id into v_id;

  insert into public.items (business_id, name, kind, price, section_name, created_at)
  select v_id,
         trim(x.v->>'name'),
         coalesce(nullif(x.v->>'kind', ''), 'product'),
         nullif(x.v->>'price', '')::numeric,
         nullif(left(trim(coalesce(x.v->>'section', '')), 40), ''),
         now() + x.n * interval '1 millisecond'
    from jsonb_array_elements(p_items) with ordinality as x(v, n);

  insert into public.exchange_rates
    (business_id, currency_code, foreign_amount, idr_amount, service_fee_idr)
  select v_id,
         upper(trim(r->>'currency_code')),
         coalesce(nullif(r->>'foreign_amount', '')::numeric, 1),
         (r->>'idr_amount')::numeric,
         nullif(r->>'service_fee_idr', '')::numeric
    from jsonb_array_elements(p_rates) r;

  return v_id;
end
$$;

-- 3) shop_detail: sertakan kategori tiap barang
create or replace function public.shop_detail(p_business_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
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
               jsonb_build_object(
                 'id', i.id, 'name', i.name, 'price', i.price,
                 'section', i.section_name)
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
                 'created_at', x.created_at, 'mine', x.mine)
               order by x.created_at desc)
        from (
          select c.id,
                 public.mask_name(p.username) as author,
                 c.body,
                 c.created_at,
                 (c.author_id = v_uid) as mine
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
