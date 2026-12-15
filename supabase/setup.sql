create table if not exists public.app_profiles (
    user_id uuid primary key references auth.users (id) on delete cascade,
    role text not null check (role in ('admin', 'empleado')),
    created_at timestamptz not null default now()
);

create table if not exists public.app_license (
    id smallint primary key default 1 check (id = 1),
    enabled boolean not null default true,
    updated_at timestamptz not null default now()
);

insert into public.app_license (id, enabled)
values (1, true)
on conflict (id) do nothing;

alter table public.app_license enable row level security;
revoke all on public.app_license from anon, authenticated;

alter table public.app_profiles enable row level security;
revoke all on public.app_profiles from anon, authenticated;
grant select on public.app_profiles to authenticated;

drop policy if exists "Users can read their own app profile" on public.app_profiles;
create policy "Users can read their own app profile"
    on public.app_profiles
    for select
    to authenticated
    using (user_id = (select auth.uid()));

create table if not exists public.business_state (
    id smallint primary key default 1 check (id = 1),
    data jsonb not null,
    revision bigint not null default 1,
    updated_at timestamptz not null default now()
);

alter table public.business_state
    add column if not exists revision bigint not null default 1;
alter table public.business_state enable row level security;
revoke all on public.business_state from anon, authenticated;

create or replace function public.app_current_role()
returns text
language sql
stable
security definer
set search_path = ''
as $$
    select p.role
    from public.app_profiles as p
    where p.user_id = (select auth.uid())
    and exists (
        select 1
        from public.app_license as l
        where l.id = 1 and l.enabled
    )
$$;

create or replace function public.app_client_state(p_state jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
    v_products jsonb;
begin
    if public.app_current_role() is null then
        raise insufficient_privilege using message = 'Application account required.';
    end if;
    if public.app_current_role() = 'admin' then
        return p_state;
    end if;

    select coalesce(
        jsonb_agg(p.value - 'cost' order by p.ordinality),
        '[]'::jsonb
    )
    into v_products
    from jsonb_array_elements(p_state -> 'products')
        with ordinality as p(value, ordinality);

    return jsonb_set(p_state, '{products}', v_products, true);
end;
$$;

create or replace function public.app_load_state()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_state jsonb;
begin
    if public.app_current_role() is null then
        raise insufficient_privilege using message = 'Account has no application role.';
    end if;

    select s.data into v_state
    from public.business_state as s
    where s.id = 1;

    if v_state is null then
        raise no_data_found using message = 'Business state has not been initialized.';
    end if;

    return public.app_client_state(v_state);
end;
$$;

create or replace function public.app_initialize_state(p_state jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_state jsonb;
begin
    if public.app_current_role() is distinct from 'admin' then
        raise insufficient_privilege using message = 'Administrator access required.';
    end if;
    if p_state is null
        or jsonb_typeof(p_state) is distinct from 'object'
        or jsonb_typeof(p_state -> 'products') is distinct from 'array'
        or jsonb_typeof(p_state -> 'hotels') is distinct from 'array'
        or jsonb_typeof(p_state -> 'movements') is distinct from 'array'
        or jsonb_typeof(p_state -> 'history') is distinct from 'array'
        or p_state ? 'auth' then
        raise invalid_parameter_value using message = 'Invalid application state.';
    end if;

    v_state := jsonb_set(p_state, '{revision}', '1'::jsonb, true);
    insert into public.business_state (id, data, revision)
    values (1, v_state, 1)
    on conflict (id) do nothing;

    select s.data into v_state
    from public.business_state as s
    where s.id = 1;
    return public.app_client_state(v_state);
end;
$$;

create or replace function public.app_save_admin_state(p_state jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_state jsonb;
    v_expected_revision bigint;
    v_next_revision bigint;
begin
    if public.app_current_role() is distinct from 'admin' then
        raise insufficient_privilege using message = 'Administrator access required.';
    end if;
    if p_state is null
        or jsonb_typeof(p_state) is distinct from 'object'
        or jsonb_typeof(p_state -> 'products') is distinct from 'array'
        or jsonb_typeof(p_state -> 'hotels') is distinct from 'array'
        or jsonb_typeof(p_state -> 'movements') is distinct from 'array'
        or jsonb_typeof(p_state -> 'history') is distinct from 'array'
        or p_state ? 'auth' then
        raise invalid_parameter_value using message = 'Invalid application state.';
    end if;

    v_expected_revision := (p_state ->> 'revision')::bigint;
    if v_expected_revision is null then
        raise invalid_parameter_value using message = 'Application state revision is required.';
    end if;
    v_next_revision := v_expected_revision + 1;
    v_state := jsonb_set(p_state, '{revision}', to_jsonb(v_next_revision), true);

    update public.business_state
    set data = v_state, revision = v_next_revision, updated_at = now()
    where id = 1 and revision = v_expected_revision
    returning data into v_state;

    if v_state is null then
        raise serialization_failure using message = 'Application data changed in another session. Reload and retry.';
    end if;
    return public.app_client_state(v_state);
end;
$$;

create or replace function public.app_record_sale(p_items jsonb, p_method text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_state jsonb;
    v_products jsonb;
    v_item jsonb;
    v_product jsonb;
    v_id text;
    v_name text;
    v_qty integer;
    v_stock integer;
    v_price numeric;
    v_total numeric := 0;
    v_descriptions text[] := array[]::text[];
    v_description text;
    v_movement jsonb;
    v_time timestamptz := clock_timestamp();
begin
    if coalesce(public.app_current_role(), '') not in ('admin', 'empleado') then
        raise insufficient_privilege using message = 'Application account required.';
    end if;
    if p_method is null or p_method not in ('Efectivo', 'Tarjeta/Transf')
        or p_items is null or jsonb_typeof(p_items) is distinct from 'array' then
        raise invalid_parameter_value using message = 'Invalid sale.';
    end if;
    if jsonb_array_length(p_items) = 0 then
        raise invalid_parameter_value using message = 'Invalid sale.';
    end if;

    select s.data into v_state
    from public.business_state as s
    where s.id = 1
    for update;
    if v_state is null then
        raise no_data_found using message = 'Business state has not been initialized.';
    end if;
    v_products := v_state -> 'products';

    for v_item in select value from jsonb_array_elements(p_items)
    loop
        v_id := v_item ->> 'id';
        v_qty := (v_item ->> 'qty')::integer;
        if v_qty is null or v_qty < 1 then
            raise invalid_parameter_value using message = 'Invalid sale quantity.';
        end if;

        if v_id like 'libre\_%' escape '\' then
            if v_qty <> 1
                or length(btrim(coalesce(v_item ->> 'name', ''))) < 1
                or length(v_item ->> 'name') > 120 then
                raise invalid_parameter_value using message = 'Invalid manual sale item.';
            end if;
            v_name := btrim(v_item ->> 'name');
            v_price := (v_item ->> 'price')::numeric;
            if v_price is null or v_price <= 0 or v_price > 10000000 then
                raise invalid_parameter_value using message = 'Invalid manual sale amount.';
            end if;
        else
            select p.value into v_product
            from jsonb_array_elements(v_products) as p(value)
            where p.value ->> 'id' = v_id;
            if v_product is null then
                raise no_data_found using message = 'Product not found.';
            end if;

            v_stock := coalesce((v_product ->> 'stock')::integer, 0);
            if v_stock < v_qty then
                raise check_violation using message = 'Insufficient stock.';
            end if;
            v_name := v_product ->> 'name';
            v_price := (v_product ->> 'price')::numeric;
            if v_price is null or v_price <= 0 then
                raise check_violation using message = 'Product price is invalid.';
            end if;

            select jsonb_agg(
                case
                    when p.value ->> 'id' = v_id
                        then jsonb_set(p.value, '{stock}', to_jsonb(v_stock - v_qty), true)
                    else p.value
                end
                order by p.ordinality
            )
            into v_products
            from jsonb_array_elements(v_products) with ordinality as p(value, ordinality);
        end if;

        v_total := v_total + (v_price * v_qty);
        v_descriptions := array_append(v_descriptions, format('%sx %s', v_qty, v_name));
    end loop;

    v_description := array_to_string(v_descriptions, ', ');
    v_movement := jsonb_build_object(
        'id', floor(extract(epoch from v_time) * 1000)::bigint,
        'time', to_char(timezone('America/Santo_Domingo', v_time), 'HH12:MI AM'),
        'user', coalesce(auth.jwt() ->> 'email', 'Usuario'),
        'area', 'Colmado',
        'method', p_method,
        'amount', v_total,
        'desc', v_description
    );
    v_state := jsonb_set(v_state, '{products}', v_products, true);
    v_state := jsonb_set(
        v_state,
        '{movements}',
        jsonb_build_array(v_movement) || coalesce(v_state -> 'movements', '[]'::jsonb),
        true
    );

    update public.business_state
    set data = jsonb_set(v_state, '{revision}', to_jsonb(revision + 1), true),
        revision = revision + 1,
        updated_at = now()
    where id = 1
    returning data into v_state;
    return public.app_client_state(v_state);
end;
$$;

create or replace function public.app_check_in(
    p_hotel_idx integer,
    p_room_idx integer,
    p_guest text,
    p_mode text,
    p_units integer,
    p_rate numeric,
    p_paid numeric,
    p_method text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_state jsonb;
    v_hotel jsonb;
    v_room jsonb;
    v_hotels jsonb;
    v_path text[];
    v_total numeric;
    v_movement jsonb;
    v_time timestamptz := clock_timestamp();
begin
    if coalesce(public.app_current_role(), '') not in ('admin', 'empleado') then
        raise insufficient_privilege using message = 'Application account required.';
    end if;
    if p_hotel_idx is null or p_room_idx is null
        or p_hotel_idx < 0 or p_room_idx < 0
        or length(btrim(coalesce(p_guest, ''))) < 1 or length(p_guest) > 120
        or p_mode is null or p_mode not in ('Noche', 'Hora')
        or p_units is null or p_units < 1 or p_units > 100
        or p_rate is null or p_rate <= 0 or p_rate > 10000000
        or p_paid is null or p_paid < 0
        or p_method is null or p_method not in ('Efectivo', 'Tarjeta/Transf') then
        raise invalid_parameter_value using message = 'Invalid check-in details.';
    end if;

    select s.data into v_state
    from public.business_state as s
    where s.id = 1
    for update;
    if v_state is null then
        raise no_data_found using message = 'Business state has not been initialized.';
    end if;

    v_hotels := v_state -> 'hotels';
    v_hotel := v_hotels -> p_hotel_idx;
    v_room := v_hotel -> 'rooms' -> p_room_idx;
    if v_hotel is null or v_room is null then
        raise no_data_found using message = 'Room not found.';
    end if;
    if v_room ->> 'status' <> 'libre' then
        raise check_violation using message = 'Room is not available.';
    end if;

    v_total := p_rate * p_units;
    if p_paid > v_total then
        raise check_violation using message = 'Initial payment exceeds room total.';
    end if;

    v_room := v_room || jsonb_build_object(
        'status', 'ocupada',
        'guest', btrim(p_guest),
        'mode', p_mode,
        'units', p_units,
        'rate', p_rate,
        'paid', p_paid
    );
    v_path := array['hotels', p_hotel_idx::text, 'rooms', p_room_idx::text];
    v_state := jsonb_set(v_state, v_path, v_room, false);

    if p_paid > 0 then
        v_movement := jsonb_build_object(
            'id', floor(extract(epoch from v_time) * 1000)::bigint,
            'time', to_char(timezone('America/Santo_Domingo', v_time), 'HH12:MI AM'),
            'user', coalesce(auth.jwt() ->> 'email', 'Usuario'),
            'area', v_hotel ->> 'name',
            'method', p_method,
            'amount', p_paid,
            'desc', format('Abono Hab. %s (%s)', v_room ->> 'num', btrim(p_guest))
        );
        v_state := jsonb_set(
            v_state,
            '{movements}',
            jsonb_build_array(v_movement) || coalesce(v_state -> 'movements', '[]'::jsonb),
            true
        );
    end if;

    update public.business_state
    set data = jsonb_set(v_state, '{revision}', to_jsonb(revision + 1), true),
        revision = revision + 1,
        updated_at = now()
    where id = 1
    returning data into v_state;
    return public.app_client_state(v_state);
end;
$$;

create or replace function public.app_check_out(
    p_hotel_idx integer,
    p_room_idx integer,
    p_method text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_state jsonb;
    v_hotel jsonb;
    v_room jsonb;
    v_path text[];
    v_total numeric;
    v_due numeric;
    v_movement jsonb;
    v_time timestamptz := clock_timestamp();
begin
    if coalesce(public.app_current_role(), '') not in ('admin', 'empleado') then
        raise insufficient_privilege using message = 'Application account required.';
    end if;
    if p_hotel_idx is null or p_room_idx is null
        or p_hotel_idx < 0 or p_room_idx < 0
        or p_method is null or p_method not in ('Efectivo', 'Tarjeta/Transf') then
        raise invalid_parameter_value using message = 'Invalid check-out request.';
    end if;

    select s.data into v_state
    from public.business_state as s
    where s.id = 1
    for update;
    if v_state is null then
        raise no_data_found using message = 'Business state has not been initialized.';
    end if;

    v_hotel := v_state -> 'hotels' -> p_hotel_idx;
    v_room := v_hotel -> 'rooms' -> p_room_idx;
    if v_hotel is null or v_room is null then
        raise no_data_found using message = 'Room not found.';
    end if;
    if v_room ->> 'status' <> 'ocupada' then
        raise check_violation using message = 'Room is not occupied.';
    end if;

    v_total := coalesce((v_room ->> 'rate')::numeric, 0)
        * coalesce((v_room ->> 'units')::numeric, 1);
    v_due := greatest(0, v_total - coalesce((v_room ->> 'paid')::numeric, 0));
    if v_due > 0 then
        v_movement := jsonb_build_object(
            'id', floor(extract(epoch from v_time) * 1000)::bigint,
            'time', to_char(timezone('America/Santo_Domingo', v_time), 'HH12:MI AM'),
            'user', coalesce(auth.jwt() ->> 'email', 'Usuario'),
            'area', v_hotel ->> 'name',
            'method', p_method,
            'amount', v_due,
            'desc', format('Salida Hab. %s (%s)', v_room ->> 'num', v_room ->> 'guest')
        );
        v_state := jsonb_set(
            v_state,
            '{movements}',
            jsonb_build_array(v_movement) || coalesce(v_state -> 'movements', '[]'::jsonb),
            true
        );
    end if;

    v_room := v_room || jsonb_build_object('status', 'limpieza', 'guest', '', 'paid', 0);
    v_path := array['hotels', p_hotel_idx::text, 'rooms', p_room_idx::text];
    v_state := jsonb_set(v_state, v_path, v_room, false);

    update public.business_state
    set data = jsonb_set(v_state, '{revision}', to_jsonb(revision + 1), true),
        revision = revision + 1,
        updated_at = now()
    where id = 1
    returning data into v_state;
    return public.app_client_state(v_state);
end;
$$;

create or replace function public.app_set_room_available(
    p_hotel_idx integer,
    p_room_idx integer
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_state jsonb;
    v_room jsonb;
    v_path text[];
begin
    if coalesce(public.app_current_role(), '') not in ('admin', 'empleado') then
        raise insufficient_privilege using message = 'Application account required.';
    end if;
    if p_hotel_idx is null or p_room_idx is null
        or p_hotel_idx < 0 or p_room_idx < 0 then
        raise invalid_parameter_value using message = 'Invalid room.';
    end if;

    select s.data into v_state
    from public.business_state as s
    where s.id = 1
    for update;
    if v_state is null then
        raise no_data_found using message = 'Business state has not been initialized.';
    end if;

    v_room := v_state -> 'hotels' -> p_hotel_idx -> 'rooms' -> p_room_idx;
    if v_room is null then
        raise no_data_found using message = 'Room not found.';
    end if;
    if v_room ->> 'status' <> 'limpieza' then
        raise check_violation using message = 'Room is not awaiting cleaning.';
    end if;

    v_room := v_room || jsonb_build_object('status', 'libre');
    v_path := array['hotels', p_hotel_idx::text, 'rooms', p_room_idx::text];
    v_state := jsonb_set(v_state, v_path, v_room, false);
    update public.business_state
    set data = jsonb_set(v_state, '{revision}', to_jsonb(revision + 1), true),
        revision = revision + 1,
        updated_at = now()
    where id = 1
    returning data into v_state;
    return public.app_client_state(v_state);
end;
$$;

create or replace function public.app_close_day(p_date_label text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_state jsonb;
    v_movements jsonb;
    v_summary jsonb;
    v_history_item jsonb;
    v_time timestamptz := clock_timestamp();
    v_total numeric;
    v_cash numeric;
    v_card numeric;
    v_colmado numeric;
    v_by_hotel jsonb;
begin
    if coalesce(public.app_current_role(), '') not in ('admin', 'empleado') then
        raise insufficient_privilege using message = 'Application account required.';
    end if;

    select s.data into v_state
    from public.business_state as s
    where s.id = 1
    for update;
    if v_state is null then
        raise no_data_found using message = 'Business state has not been initialized.';
    end if;

    v_movements := coalesce(v_state -> 'movements', '[]'::jsonb);
    if jsonb_array_length(v_movements) = 0 then
        return public.app_client_state(v_state);
    end if;
    if p_date_label is null or length(p_date_label) > 80 then
        raise invalid_parameter_value using message = 'Invalid close date.';
    end if;

    select
        coalesce(sum((m.value ->> 'amount')::numeric), 0),
        coalesce(sum((m.value ->> 'amount')::numeric) filter (where m.value ->> 'method' = 'Efectivo'), 0),
        coalesce(sum((m.value ->> 'amount')::numeric) filter (where m.value ->> 'method' <> 'Efectivo'), 0),
        coalesce(sum((m.value ->> 'amount')::numeric) filter (where m.value ->> 'area' = 'Colmado'), 0)
    into v_total, v_cash, v_card, v_colmado
    from jsonb_array_elements(v_movements) as m(value);

    select coalesce(jsonb_object_agg(h.value ->> 'name', h.total), '{}'::jsonb)
    into v_by_hotel
    from (
        select
            hotel.value,
            coalesce((
                select sum((m.value ->> 'amount')::numeric)
                from jsonb_array_elements(v_movements) as m(value)
                where m.value ->> 'area' = hotel.value ->> 'name'
            ), 0) as total
        from jsonb_array_elements(v_state -> 'hotels') as hotel(value)
    ) as h;

    v_summary := jsonb_build_object(
        'total', v_total,
        'efectivo', v_cash,
        'tarjeta', v_card,
        'colmado', v_colmado,
        'byHotel', v_by_hotel
    );
    v_history_item := jsonb_build_object(
        'id', floor(extract(epoch from v_time) * 1000)::bigint,
        'date', p_date_label,
        'closedAt', to_char(timezone('America/Santo_Domingo', v_time), 'HH12:MI AM'),
        'closedBy', coalesce(auth.jwt() ->> 'email', 'Usuario'),
        'summary', v_summary,
        'movements', v_movements
    );
    v_state := jsonb_set(
        v_state,
        '{history}',
        jsonb_build_array(v_history_item) || coalesce(v_state -> 'history', '[]'::jsonb),
        true
    );
    v_state := jsonb_set(v_state, '{movements}', '[]'::jsonb, true);

    update public.business_state
    set data = jsonb_set(v_state, '{revision}', to_jsonb(revision + 1), true),
        revision = revision + 1,
        updated_at = now()
    where id = 1
    returning data into v_state;
    return public.app_client_state(v_state);
end;
$$;

revoke all on function public.app_current_role() from public, anon;
revoke all on function public.app_client_state(jsonb) from public, anon;
revoke all on function public.app_load_state() from public, anon;
revoke all on function public.app_initialize_state(jsonb) from public, anon;
revoke all on function public.app_save_admin_state(jsonb) from public, anon;
revoke all on function public.app_record_sale(jsonb, text) from public, anon;
revoke all on function public.app_check_in(integer, integer, text, text, integer, numeric, numeric, text) from public, anon;
revoke all on function public.app_check_out(integer, integer, text) from public, anon;
revoke all on function public.app_set_room_available(integer, integer) from public, anon;
revoke all on function public.app_close_day(text) from public, anon;

grant execute on function public.app_current_role() to authenticated;
grant execute on function public.app_client_state(jsonb) to authenticated;
grant execute on function public.app_load_state() to authenticated;
grant execute on function public.app_initialize_state(jsonb) to authenticated;
grant execute on function public.app_save_admin_state(jsonb) to authenticated;
grant execute on function public.app_record_sale(jsonb, text) to authenticated;
grant execute on function public.app_check_in(integer, integer, text, text, integer, numeric, numeric, text) to authenticated;
grant execute on function public.app_check_out(integer, integer, text) to authenticated;
grant execute on function public.app_set_room_available(integer, integer) to authenticated;
grant execute on function public.app_close_day(text) to authenticated;
