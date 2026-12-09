-- 9 Dec 2026: opening data from Excel — the shop's starting point (grades and rates, customers with old balances,
-- suppliers with what we owe, steel in the godown, cash and bank balances) brought in all together, and undone all
-- together while nothing has been built on top of it.
--
-- The phone reads the file and shows every row (@srs/core opening.js). The api works the same plan out again from fresh
-- data and sends only the rows that do something; api_opening_import saves them in one go (all or nothing) and
-- remembers every record it made in opening_imports.items. Nothing is ever deleted: an undo adds the exact opposite
-- entries (old balances, money with us), cancels the opening stock bills and supplier openings, hides what it made
-- (customers, suppliers, grades, accounts) and puts rates and balances back.
-- Money a customer had with the shop at the start (an advance) is a new payment kind 'opening': no money moves (mode
-- Adjust, never in a cash / bank / day total), it only sits in the khata like any loose payment.

-- ---------- a) the record of each import ----------
create table public.opening_imports (
  id          uuid primary key default gen_random_uuid(),
  company_id  uuid not null references public.companies(id) on delete restrict,
  as_on       date not null,
  file_name   text check (file_name is null or length(file_name) <= 200),
  file_hash   text check (file_hash is null or file_hash ~ '^[0-9a-f]{64}$'),
  summary     jsonb not null default '{}'::jsonb check (jsonb_typeof(summary) = 'object'),
  items       jsonb not null default '{}'::jsonb check (jsonb_typeof(items) = 'object'),
  status      text not null default 'ok' check (status in ('ok','undone')),
  created_by  uuid,
  created_at  timestamptz not null default clock_timestamp(),
  undone_by   uuid,
  undone_at   timestamptz,
  undo_reason text check (undo_reason is null or length(btrim(undo_reason)) between 1 and 300),
  undo_kept   jsonb,
  unique (company_id, id),
  foreign key (company_id, created_by) references public.people(company_id, id),
  foreign key (company_id, undone_by) references public.people(company_id, id),
  constraint opening_imports_undone check ((status = 'undone') = (undone_at is not null and undone_by is not null))
);
comment on table public.opening_imports is 'Opening data brought in from Excel: what was made (items), so it can be undone together. Never deleted.';
create index opening_imports_company on public.opening_imports (company_id, created_at desc);
alter table public.opening_imports enable row level security;
revoke all on public.opening_imports from anon, authenticated;
create trigger audit after insert or update on public.opening_imports for each row execute function app.audit_row();
create trigger opening_imports_no_delete before delete on public.opening_imports for each row execute function app.forbid_change();

-- ---------- b) money with us at the start, and old balances, belong to their import ----------
alter table public.payments add column import_id uuid,
  add constraint payments_import_fk foreign key (company_id, import_id) references public.opening_imports(company_id, id),
  drop constraint payments_kind_check,
  add constraint payments_kind_check check (kind in ('advance','pickup','khata','reversal','refund','transfer','join','opening')),
  drop constraint payments_adjust_rule,
  add constraint payments_adjust_rule check ((mode = 'Adjust') = (kind in ('transfer','join','opening') or from_payment_id is not null
                                                                   or (kind = 'reversal' and (join_id is not null or import_id is not null)))),
  add constraint payments_opening_rule check ((kind = 'opening') <= (import_id is not null and order_id is null and side is not null));
create index payments_import_idx on public.payments (company_id, import_id) where import_id is not null;
alter table public.old_dues add column import_id uuid,
  add constraint old_dues_import_fk foreign key (company_id, import_id) references public.opening_imports(company_id, id);
create index old_dues_import_idx on public.old_dues (company_id, import_id) where import_id is not null;

-- only the import writes (and only its undo reverses) its money-with-us entries; its old balances can be corrected
-- one by one like any old balance (an exact opposite entry), and the undo then leaves those alone
create or replace function app.guard_payment() returns trigger
language plpgsql set search_path = '' as $$
declare st text; orig public.payments; deleting boolean := false;
begin
  if new.order_id is not null then
    select o.status into st from public.orders o where o.id = new.order_id and o.company_id = new.company_id;
    deleting := coalesce(current_setting('app.deleting_order', true), '') = new.order_id::text;
  end if;
  if st = 'deleted' then
    raise exception 'This slip is deleted.' using errcode = 'check_violation';
  end if;
  if new.kind = 'advance' and st not in ('accepted','weighed') then
    raise exception 'An advance can only be taken on an accepted order that is not finished yet.' using errcode = 'check_violation';
  end if;
  if new.kind = 'pickup' and st not in ('weighed','done') then
    raise exception 'A pickup payment needs a weighed order.' using errcode = 'check_violation';
  end if;
  if new.kind = 'transfer' and st not in ('accepted','weighed') and not deleting then
    raise exception 'An advance can only be moved from an order that is not finished yet.' using errcode = 'check_violation';
  end if;
  if new.kind = 'refund' and new.order_id is not null and st not in ('accepted','weighed','done') and not deleting then
    raise exception 'Money can only be returned on an open or finished order.' using errcode = 'check_violation';
  end if;
  if (new.kind = 'join' or new.join_id is not null) and coalesce(current_setting('app.joining', true), '') <> 'on' then
    raise exception 'This entry belongs to joining two customers.' using errcode = 'check_violation';
  end if;
  if (new.kind = 'opening' or new.import_id is not null) and coalesce(current_setting('app.importing', true), '') is distinct from new.import_id::text then
    raise exception 'This entry belongs to the opening data brought in from Excel.' using errcode = 'check_violation';
  end if;
  if new.from_payment_id is not null then
    select * into orig from public.payments p where p.id = new.from_payment_id and p.company_id = new.company_id;
    if orig.kind is distinct from 'transfer' or new.amount <> -orig.amount or new.customer_id <> orig.customer_id
       or new.order_id is not distinct from orig.order_id then
      raise exception 'A moved advance must match what was taken off the other order.' using errcode = 'check_violation';
    end if;
  end if;
  if new.kind = 'reversal' then
    select * into orig from public.payments p where p.id = new.reverses_payment_id and p.company_id = new.company_id;
    if orig.kind in ('reversal','refund','transfer') or orig.from_payment_id is not null then
      raise exception 'This entry cannot be reversed. Record a new entry instead.' using errcode = 'check_violation';
    end if;
    if orig.kind = 'join' and new.join_id is distinct from orig.join_id then
      raise exception 'This entry came from joining two customers — undo the join instead.' using errcode = 'check_violation';
    end if;
    if orig.kind = 'opening' and new.import_id is distinct from orig.import_id then
      raise exception 'This came from the opening data — give the money back, or undo the opening data.' using errcode = 'check_violation';
    end if;
    if new.amount <> -orig.amount or new.customer_id <> orig.customer_id
       or new.order_id is distinct from orig.order_id or new.side is distinct from orig.side then
      raise exception 'A reversal must be the exact opposite of the original payment.' using errcode = 'check_violation';
    end if;
  end if;
  return new;
end $$;

create or replace function app.guard_old_due() returns trigger
language plpgsql set search_path = '' as $$
declare orig public.old_dues;
begin
  if new.due_date > (now() at time zone (select timezone from public.companies where id = new.company_id))::date then
    raise exception 'An old balance cannot be dated in the future.' using errcode = 'check_violation';
  end if;
  if new.join_id is not null and coalesce(current_setting('app.joining', true), '') <> 'on' then
    raise exception 'This entry belongs to joining two customers.' using errcode = 'check_violation';
  end if;
  if new.import_id is not null and coalesce(current_setting('app.importing', true), '') is distinct from new.import_id::text then
    raise exception 'This entry belongs to the opening data brought in from Excel.' using errcode = 'check_violation';
  end if;
  if new.reverses_id is not null then
    select * into orig from public.old_dues d where d.id = new.reverses_id and d.company_id = new.company_id;
    if orig.reverses_id is not null or new.amount <> -orig.amount or new.customer_id <> orig.customer_id
       or new.side <> orig.side or new.ref is distinct from orig.ref or new.due_date <> orig.due_date then
      raise exception 'A correction must be the exact opposite of the original entry.' using errcode = 'check_violation';
    end if;
    if orig.join_id is not null and new.join_id is distinct from orig.join_id then
      raise exception 'This entry came from joining two customers — undo the join instead.' using errcode = 'check_violation';
    end if;
  end if;
  return new;
end $$;

-- money with us at the start is never "the same payment twice?" (the rest of the check is unchanged)
create or replace function app.payment_twin_check() returns trigger
language plpgsql security definer set search_path = '' as $$
declare t record; tz text; fact jsonb;
begin
  if current_setting('app.no_twin', true) = 'on' or new.kind in ('join', 'opening') then return null; end if;
  select timezone into tz from public.companies where id = new.company_id;
  for t in select p.*, pe.display_name as by_name from public.payments p left join public.people pe on pe.company_id = p.company_id and pe.id = p.created_by
            where p.company_id = new.company_id and p.customer_id = new.customer_id and p.id <> new.id and p.kind not in ('reversal', 'join', 'opening')
              and abs(p.amount - new.amount) < 0.005 and abs(extract(epoch from (p.received_at - new.received_at))) <= 3 * 86400
              and not exists (select 1 from public.payments r where r.company_id = p.company_id and r.reverses_payment_id = p.id)
            order by abs(extract(epoch from (p.received_at - new.received_at))) limit 3 loop
    fact := jsonb_build_object('amount', new.amount,
      'new', jsonb_build_object('id', new.id, 'at', new.received_at, 'kind', new.kind, 'mode', new.mode, 'note', new.note, 'offline', new.entered_offline,
              'by', (select display_name from public.people where company_id = new.company_id and id = new.created_by),
              'bank', exists (select 1 from public.bank_lines b where b.company_id = new.company_id and b.payment_id = new.id)),
      'twin', jsonb_build_object('id', t.id, 'at', t.received_at, 'kind', t.kind, 'mode', t.mode, 'note', t.note, 'offline', t.entered_offline, 'by', t.by_name,
              'bank', exists (select 1 from public.bank_lines b where b.company_id = new.company_id and b.payment_id = t.id)));
    perform app.review_add(new.company_id, 'twin_payment', new.id, t.id, fact, new.customer_id, null,
      coalesce(new.side, (select o.bill_type from public.orders o where o.company_id = new.company_id and o.id = new.order_id)),
      case when new.entered_offline or t.entered_offline then 'important' else 'check' end, new.created_by);
  end loop;
  return null;
end $$;

-- ---------- c) what the app already has (for the plan on the phone and in the api) ----------
create function public.api_opening_context(p_caller uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare c public.people := app.caller(p_caller); tz text; k boolean;
begin
  perform app.require(c, 'settings');
  k := app.has(c, 'kacha');
  select timezone into tz from public.companies where id = c.company_id;
  return jsonb_build_object(
    'today', (now() at time zone tz)::date,
    'start_date', (select (co.created_at at time zone co.timezone)::date from public.companies co where co.id = c.company_id),
    'shop', (select coalesce(nullif(s.slip_header ->> 'name', ''), co.name) from public.companies co
               join public.company_settings s on s.company_id = co.id where co.id = c.company_id),
    'materials', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'code', m.code, 'family', m.family, 'active', m.active, 'hsn', m.hsn,
        'density_override', m.density_override, 'sell_rate', r.sell_rate, 'cut_rate', r.cut_rate) order by m.code)
      from public.materials m left join public.current_material_rates r on r.material_id = m.id
      where m.company_id = c.company_id), '[]'::jsonb),
    'customers', coalesce((select jsonb_agg(jsonb_build_object('id', cu.id, 'name', cu.name, 'phone', cu.phone, 'active', cu.active,
        'joined', cu.joined_into is not null,
        'entries', (select count(*) from public.orders o where o.company_id = cu.company_id and o.customer_id = cu.id)
                 + (select count(*) from public.payments p where p.company_id = cu.company_id and p.customer_id = cu.id)
                 + (select count(*) from public.old_dues d where d.company_id = cu.company_id and d.customer_id = cu.id)))
      from public.customers cu where cu.company_id = c.company_id), '[]'::jsonb),
    'suppliers', coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'name', s.name, 'gstin', s.gstin, 'active', s.active,
        'openings', coalesce((select jsonb_agg(n.side) from public.supplier_notes n
                              where n.company_id = s.company_id and n.supplier_id = s.id and n.kind = 'opening' and n.status = 'ok'
                                and (k or n.side = 'pakka')), '[]'::jsonb)))
      from public.suppliers s where s.company_id = c.company_id), '[]'::jsonb),
    'accounts', coalesce((select jsonb_agg(jsonb_build_object('id', a.id, 'name', a.name, 'kind', a.kind, 'owner', a.owner, 'is_drawer', a.is_drawer,
        'hidden', a.hidden, 'credit_kind', a.credit_kind, 'credit_limit', a.credit_limit,
        'known', (app.account_balance(a.company_id, a.id, now()) ->> 'known')::boolean,
        'balance', (app.account_balance(a.company_id, a.id, now()) ->> 'balance')::numeric) order by a.is_drawer desc, a.position, a.created_at)
      from public.money_accounts a where a.company_id = c.company_id), '[]'::jsonb),
    'stock', coalesce((select jsonb_agg(jsonb_build_object('material_id', s.material_id, 'shape', s.shape, 'on_hand', app.stock_on_hand(s.id)))
      from public.stock_items s where s.company_id = c.company_id and not s.closed), '[]'::jsonb),
    'stock_imported', (select jsonb_build_object('at', i.created_at, 'id', i.id) from public.opening_imports i
      where i.company_id = c.company_id and i.status = 'ok' and jsonb_array_length(coalesce(i.items -> 'purchases', '[]'::jsonb)) > 0
      order by i.created_at desc limit 1)
  );
end $$;

-- ---------- d) save it all ----------
/**
 * p = @srs/core openingPayload + summary: { as_on, file_name, file_hash, summary, rates: [...], customers: [...],
 * suppliers: [...], stock: [...], money: [...] } (each row already checked by the api). All or nothing.
 */
create function public.api_opening_import(p_caller uuid, p_key uuid, p_hash text, p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  c public.people := app.caller(p_caller); prev jsonb; v_id uuid := gen_random_uuid(); tz text; v_today date; v_on date;
  x jsonb; y jsonb; v_mid uuid; v_rid uuid; m public.materials; v_cid uuid; v_sid uuid; v_aid uuid; a public.money_accounts;
  v_res jsonb; v_lines jsonb; v_chunk jsonb; v_total numeric; i int; n int; v_before jsonb; v_bal uuid;
  it_mat_new jsonb := '[]'; it_mat_back jsonb := '[]'; it_rates jsonb := '[]'; it_hsn jsonb := '[]'; it_cust jsonb := '[]';
  it_dues jsonb := '[]'; it_credits jsonb := '[]'; it_sup jsonb := '[]'; it_sup_open jsonb := '[]'; it_purch jsonb := '[]';
  it_acc_new jsonb := '[]'; it_acc_bal jsonb := '[]'; it_acc_shown jsonb := '[]';
  k_rate int := 0; k_cust int := 0; k_sup int := 0; k_acc int := 0;
begin
  perform app.require(c, 'settings');
  prev := app.idem_start(c.company_id, p_key, 'openingImport', p_hash);
  if prev is not null then return prev; end if;
  perform set_config('app.person_id', c.id::text, true);
  select timezone into tz from public.companies where id = c.company_id;
  v_today := (now() at time zone tz)::date;
  v_on := (p ->> 'as_on')::date;
  if v_on is null or v_on > v_today or v_on < v_today - 92 then raise exception 'Choose the day these balances are for (today or up to 3 months back).' using errcode = '22023'; end if;
  if jsonb_array_length(coalesce(p -> 'rates', '[]')) + jsonb_array_length(coalesce(p -> 'customers', '[]')) + jsonb_array_length(coalesce(p -> 'suppliers', '[]'))
     + jsonb_array_length(coalesce(p -> 'stock', '[]')) + jsonb_array_length(coalesce(p -> 'money', '[]')) = 0 then
    raise exception 'Nothing to bring in.' using errcode = '22023';
  end if;
  if jsonb_array_length(coalesce(p -> 'rates', '[]')) > 0 then perform app.require(c, 'rates'); end if;
  if jsonb_array_length(coalesce(p -> 'customers', '[]')) > 0 then perform app.require(c, 'new', 'money', 'khata'); end if;
  if jsonb_array_length(coalesce(p -> 'suppliers', '[]')) + jsonb_array_length(coalesce(p -> 'stock', '[]')) > 0 then perform app.require(c, 'stock'); end if;
  if jsonb_array_length(coalesce(p -> 'money', '[]')) > 0 then perform app.require(c, 'money'); end if;
  if jsonb_array_length(coalesce(p -> 'stock', '[]')) > 0 and exists (select 1 from public.opening_imports oi where oi.company_id = c.company_id and oi.status = 'ok'
       and jsonb_array_length(coalesce(oi.items -> 'purchases', '[]'::jsonb)) > 0) then
    raise exception 'Stock was already brought in from Excel. Undo that first, or correct the stock count.' using errcode = '23505';
  end if;

  insert into public.opening_imports (id, company_id, as_on, file_name, file_hash, summary, created_by)
    values (v_id, c.company_id, v_on, left(nullif(btrim(p ->> 'file_name'), ''), 200), nullif(p ->> 'file_hash', ''),
            coalesce(p -> 'summary', '{}'::jsonb), c.id);
  perform set_config('app.importing', v_id::text, true);
  perform set_config('app.no_twin', 'on', true);

  -- grades and rates (first: stock rows can use a grade made here)
  for x in select * from jsonb_array_elements(coalesce(p -> 'rates', '[]')) loop
    v_mid := nullif(x ->> 'material_id', '')::uuid;
    if x ->> 'action' = 'new' then
      if exists (select 1 from public.materials where company_id = c.company_id and upper(regexp_replace(code, '[\s._/-]+', '', 'g')) = upper(regexp_replace(x ->> 'code', '[\s._/-]+', '', 'g'))) then
        raise exception 'Grade % is already in your list.', x ->> 'code' using errcode = '23505';
      end if;
      insert into public.materials (company_id, code, family, density_override, hsn)
        values (c.company_id, upper(btrim(x ->> 'code')), x ->> 'family', nullif(x ->> 'density', '')::numeric, nullif(x ->> 'hsn', ''))
        returning id into v_mid;
      insert into public.material_rates (company_id, material_id, sell_rate, cut_rate, note, created_by)
        values (c.company_id, v_mid, (x ->> 'sell')::numeric, coalesce((x ->> 'cut')::numeric, 0), 'Opening data from Excel', c.id) returning id into v_rid;
      it_mat_new := it_mat_new || jsonb_build_object('id', v_mid, 'code', upper(btrim(x ->> 'code')));
    else
      select * into m from public.materials where company_id = c.company_id and id = v_mid for update;
      if m.id is null then raise exception 'Grade % not found.', x ->> 'code' using errcode = '22023'; end if;
      if x ->> 'action' = 'back' and not m.active then
        update public.materials set active = true where id = m.id;
        it_mat_back := it_mat_back || jsonb_build_object('id', m.id, 'code', m.code);
      end if;
      if exists (select 1 from public.current_material_rates r where r.material_id = m.id
                  and (r.sell_rate is distinct from (x ->> 'sell')::numeric or r.cut_rate is distinct from coalesce((x ->> 'cut')::numeric, r.cut_rate))) then
        y := (select jsonb_build_object('sell', r.sell_rate, 'cut', r.cut_rate) from public.current_material_rates r where r.material_id = m.id);
        insert into public.material_rates (company_id, material_id, sell_rate, cut_rate, note, created_by)
          values (c.company_id, m.id, (x ->> 'sell')::numeric, coalesce((x ->> 'cut')::numeric, (y ->> 'cut')::numeric, 0), 'Opening data from Excel', c.id) returning id into v_rid;
        it_rates := it_rates || jsonb_build_object('material_id', m.id, 'code', m.code, 'rate_id', v_rid, 'before', y);
      end if;
      if (x ->> 'hsn_change')::boolean and nullif(x ->> 'hsn', '') is not null and m.hsn is distinct from x ->> 'hsn' then
        it_hsn := it_hsn || jsonb_build_object('material_id', m.id, 'before', m.hsn, 'checked_by', m.hsn_checked_by, 'checked_at', m.hsn_checked_at);
        update public.materials set hsn = x ->> 'hsn', hsn_checked_by = null, hsn_checked_at = null where id = m.id;
      end if;
    end if;
    k_rate := k_rate + 1;
  end loop;

  -- customers: new ones made, balances added (old balances = bills from the paper khata; money with us = 'opening')
  for x in select * from jsonb_array_elements(coalesce(p -> 'customers', '[]')) loop
    if x ->> 'action' = 'new' then
      insert into public.customers (company_id, name, phone, gstin, address, notes)
        values (c.company_id, btrim(x ->> 'name'), nullif(btrim(x ->> 'phone'), ''), nullif(x ->> 'gstin', ''), nullif(btrim(x ->> 'address'), ''), nullif(btrim(x ->> 'notes'), ''))
        returning id into v_cid;
      it_cust := it_cust || jsonb_build_object('id', v_cid, 'name', btrim(x ->> 'name'));
    else
      select id into v_cid from public.customers where company_id = c.company_id and id = (x ->> 'customer_id')::uuid and active and joined_into is null;
      if v_cid is null then raise exception 'Customer % is no longer in the app — check the file again.', x ->> 'name' using errcode = '23001'; end if;
      if exists (select 1 from public.orders where company_id = c.company_id and customer_id = v_cid)
         or exists (select 1 from public.payments where company_id = c.company_id and customer_id = v_cid)
         or exists (select 1 from public.old_dues where company_id = c.company_id and customer_id = v_cid) then
        raise exception '% already has entries in the app — add the old balance on the customer''s page.', x ->> 'name' using errcode = '23001';
      end if;
    end if;
    for y in select * from jsonb_array_elements(coalesce(x -> 'dues', '[]')) loop
      if y ->> 'side' = 'kacha' then perform app.require(c, 'kacha'); end if;
      insert into public.old_dues (company_id, customer_id, side, ref, due_date, amount, note, created_by, import_id)
        values (c.company_id, v_cid, y ->> 'side', nullif(btrim(y ->> 'ref'), ''), coalesce(nullif(y ->> 'date', '')::date, v_on),
                round((y ->> 'amount')::numeric, 2), 'Opening data from Excel', c.id, v_id) returning id into v_rid;
      it_dues := it_dues || jsonb_build_object('id', v_rid, 'customer_id', v_cid);
    end loop;
    for y in select * from jsonb_array_elements(coalesce(x -> 'credits', '[]')) loop
      if y ->> 'side' = 'kacha' then perform app.require(c, 'kacha'); end if;
      insert into public.payments (company_id, customer_id, amount, mode, kind, side, note, received_at, created_by, import_id)
        values (c.company_id, v_cid, round((y ->> 'amount')::numeric, 2), 'Adjust', 'opening', y ->> 'side', 'Money with us at the start (opening data)',
                (v_on::timestamp at time zone tz), c.id, v_id) returning id into v_rid;
      it_credits := it_credits || jsonb_build_object('id', v_rid, 'customer_id', v_cid);
    end loop;
    k_cust := k_cust + 1;
  end loop;

  -- suppliers: new ones made, opening balances (we owe / they owe us) per side
  for x in select * from jsonb_array_elements(coalesce(p -> 'suppliers', '[]')) loop
    if x ->> 'action' = 'new' then
      insert into public.suppliers (company_id, name, gstin, phone, city, credit_days)
        values (c.company_id, btrim(x ->> 'name'), nullif(x ->> 'gstin', ''), nullif(btrim(x ->> 'phone'), ''), nullif(btrim(x ->> 'city'), ''),
                nullif(x ->> 'credit_days', '')::smallint)
        returning id into v_sid;
      it_sup := it_sup || jsonb_build_object('id', v_sid, 'name', btrim(x ->> 'name'));
    else
      select id into v_sid from public.suppliers where company_id = c.company_id and id = (x ->> 'supplier_id')::uuid and active;
      if v_sid is null then raise exception 'Supplier % is no longer in the app — check the file again.', x ->> 'name' using errcode = '23001'; end if;
    end if;
    for y in select * from jsonb_array_elements(coalesce(x -> 'openings', '[]')) loop
      if y ->> 'side' = 'kacha' then perform app.require(c, 'kacha'); end if;
      if exists (select 1 from public.supplier_notes where company_id = c.company_id and supplier_id = v_sid and side = y ->> 'side' and kind = 'opening' and status = 'ok') then
        raise exception '% already has an opening balance — change it on the supplier''s page.', x ->> 'name' using errcode = '23001';
      end if;
      insert into public.supplier_notes (company_id, supplier_id, kind, side, direction, amount, note_date, note, created_by)
        values (c.company_id, v_sid, 'opening', y ->> 'side', y ->> 'direction', round((y ->> 'amount')::numeric, 2), v_on, 'Opening data from Excel', c.id)
        returning id into v_rid;
      it_sup_open := it_sup_open || jsonb_build_object('id', v_rid, 'supplier_id', v_sid);
    end loop;
    k_sup := k_sup + 1;
  end loop;

  -- steel in the godown: opening-stock bills (no supplier, nothing owed), 100 lines a bill, the same way as by hand
  if jsonb_array_length(coalesce(p -> 'stock', '[]')) > 0 then
    v_lines := '[]';
    for x in select * from jsonb_array_elements(p -> 'stock') loop
      v_mid := nullif(x ->> 'material_id', '')::uuid;
      if v_mid is null then
        select id into v_mid from public.materials where company_id = c.company_id
          and upper(regexp_replace(code, '[\s._/-]+', '', 'g')) = upper(regexp_replace(x ->> 'code', '[\s._/-]+', '', 'g')) order by active desc limit 1;
      end if;
      if v_mid is null then raise exception 'Grade % is not in your list.', x ->> 'code' using errcode = '22023'; end if;
      v_lines := v_lines || jsonb_build_object('material_id', v_mid, 'shape', x -> 'shape', 'hsn', coalesce(x ->> 'hsn', ''), 'label', x -> 'label',
        'rate', round((x ->> 'rate')::numeric, 3), 'qty_kg', round((x ->> 'kg')::numeric, 3), 'amount', round((x ->> 'kg')::numeric * (x ->> 'rate')::numeric, 2),
        'freight_share', 0, 'description', coalesce(nullif(btrim(x ->> 'description'), ''), x ->> 'code'), 'desc_key', null);
    end loop;
    n := jsonb_array_length(v_lines); i := 0;
    while i < n loop
      select jsonb_agg(e order by o), round(sum((e ->> 'amount')::numeric), 2) into v_chunk, v_total
        from jsonb_array_elements(v_lines) with ordinality t(e, o) where o > i and o <= i + 100;
      v_res := public.api_save_purchase(p_caller, md5(p_key::text || ':stock:' || i)::uuid, p_hash, jsonb_build_object(
        'kind', 'opening', 'bill_type', 'kacha', 'bill_no', null, 'bill_date', v_on, 'supplier', null, 'freight', 0, 'other', 0, 'gst', 0,
        'round_off', 0, 'total', v_total, 'pay_status', 'to_pay', 'file_key', null, 'read_by_ai', false,
        'note', 'Opening data from Excel', 'stock_effect', 'stock', 'lines', v_chunk));
      it_purch := it_purch || jsonb_build_object('id', v_res ->> 'purchase_id');
      i := i + 100;
    end loop;
  end if;

  -- money accounts: made if new (OD / CC with its limit), balance set to what is really there now
  for x in select * from jsonb_array_elements(coalesce(p -> 'money', '[]')) loop
    v_aid := nullif(x ->> 'account_id', '')::uuid;
    if v_aid is null then
      v_res := public.api_save_account(p_caller, md5(p_key::text || ':acc:' || (x ->> 'name'))::uuid, p_hash,
        jsonb_build_object('name', x ->> 'name', 'kind', x ->> 'kind', 'owner', coalesce(x ->> 'owner', 'firm'), 'number', x ->> 'number'));
      v_aid := (v_res ->> 'id')::uuid;
      it_acc_new := it_acc_new || jsonb_build_object('id', v_aid, 'name', x ->> 'name');
    else
      select * into a from public.money_accounts where company_id = c.company_id and id = v_aid for update;
      if a.id is null then raise exception 'Account % not found.', x ->> 'name' using errcode = '22023'; end if;
      if a.hidden and (x ->> 'unhide')::boolean then
        update public.money_accounts set hidden = false where id = a.id;
        it_acc_shown := it_acc_shown || jsonb_build_object('id', a.id, 'name', a.name);
      end if;
    end if;
    if nullif(x ->> 'credit_kind', '') is not null then
      perform public.api_account_credit(p_caller, md5(p_key::text || ':credit:' || v_aid)::uuid, p_hash, v_aid, x ->> 'credit_kind', (x ->> 'credit_limit')::numeric);
    end if;
    if nullif(x ->> 'balance', '') is not null then
      v_before := app.account_balance(c.company_id, v_aid, now());
      perform public.api_set_balance(p_caller, md5(p_key::text || ':bal:' || v_aid)::uuid, p_hash, v_aid, (x ->> 'balance')::numeric, 'Opening data from Excel');
      select id into v_bal from public.account_balances where company_id = c.company_id and account_id = v_aid order by created_at desc limit 1;
      it_acc_bal := it_acc_bal || jsonb_build_object('account_id', v_aid, 'balance_id', v_bal, 'name', x ->> 'name',
        'before', case when (v_before ->> 'known')::boolean then (v_before ->> 'balance')::numeric end);
    end if;
    k_acc := k_acc + 1;
  end loop;

  perform set_config('app.importing', '', true);
  perform set_config('app.no_twin', '', true);
  update public.opening_imports set items = jsonb_build_object(
      'materials_new', it_mat_new, 'materials_back', it_mat_back, 'rates', it_rates, 'hsn', it_hsn, 'customers', it_cust, 'old_dues', it_dues,
      'credits', it_credits, 'suppliers', it_sup, 'supplier_openings', it_sup_open, 'purchases', it_purch, 'accounts_new', it_acc_new,
      'accounts_shown', it_acc_shown, 'balances', it_acc_bal)
    where id = v_id;
  return app.idem_done(c.company_id, p_key, jsonb_build_object('import_id', v_id, 'as_on', v_on,
    'counts', jsonb_build_object('rates', k_rate, 'customers', k_cust, 'customers_new', jsonb_array_length(it_cust), 'old_dues', jsonb_array_length(it_dues),
      'credits', jsonb_array_length(it_credits), 'suppliers', k_sup, 'suppliers_new', jsonb_array_length(it_sup), 'stock_bills', jsonb_array_length(it_purch),
      'accounts', k_acc)));
end $$;

-- ---------- e) can it still be undone? (what has been built on top, in words) ----------
create function app.opening_blockers(p_company uuid, p_import uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare im public.opening_imports; out jsonb := '[]'; x jsonb; nm text;
begin
  select * into im from public.opening_imports where company_id = p_company and id = p_import;
  if im.id is null or im.status <> 'ok' then return '[]'::jsonb; end if;
  -- customers made by the import: no slips, no payments and no old balances of their own since
  for x in select * from jsonb_array_elements(im.items -> 'customers') loop
    if exists (select 1 from public.orders o where o.company_id = p_company and o.customer_id = (x ->> 'id')::uuid)
       or exists (select 1 from public.payments p where p.company_id = p_company and p.customer_id = (x ->> 'id')::uuid and p.import_id is distinct from im.id)
       or exists (select 1 from public.old_dues d where d.company_id = p_company and d.customer_id = (x ->> 'id')::uuid and d.import_id is distinct from im.id
                    and not (d.reverses_id is not null and exists (select 1 from public.old_dues o2 where o2.id = d.reverses_id and o2.import_id = im.id)))
       or exists (select 1 from public.customers cu where cu.company_id = p_company and (cu.id = (x ->> 'id')::uuid and cu.joined_into is not null or cu.joined_into = (x ->> 'id')::uuid)) then
      out := out || jsonb_build_object('kind', 'customer', 'name', x ->> 'name');
    end if;
  end loop;
  -- customers' money with us: not given back or used since (a refund is a payment of its own)
  -- suppliers made by the import: no bills, payments or notes since; openings not paid against
  for x in select * from jsonb_array_elements(im.items -> 'suppliers') loop
    if exists (select 1 from public.purchases pu where pu.company_id = p_company and pu.supplier_id = (x ->> 'id')::uuid)
       or exists (select 1 from public.expenses e where e.company_id = p_company and e.supplier_id = (x ->> 'id')::uuid)
       or exists (select 1 from public.supplier_notes n where n.company_id = p_company and n.supplier_id = (x ->> 'id')::uuid and n.kind <> 'opening') then
      out := out || jsonb_build_object('kind', 'supplier', 'name', x ->> 'name');
    end if;
  end loop;
  for x in select * from jsonb_array_elements(im.items -> 'supplier_openings') loop
    if exists (select 1 from public.supplier_allocations al where al.company_id = p_company and al.opening_id = (x ->> 'id')::uuid and al.status = 'ok') then
      select s.name into nm from public.suppliers s where s.id = (x ->> 'supplier_id')::uuid;
      out := out || jsonb_build_object('kind', 'supplier_paid', 'name', nm);
    end if;
  end loop;
  -- opening stock: nothing sold, counted or corrected on those stock items since
  if exists (select 1 from public.stock_moves sm where sm.company_id = p_company and sm.created_at > im.created_at
               and sm.stock_item_id in (select pl.stock_item_id from public.purchase_lines pl
                                          where pl.company_id = p_company and pl.purchase_id in (select (e ->> 'id')::uuid from jsonb_array_elements(im.items -> 'purchases') e))
               and not (sm.kind = 'purchase' and sm.purchase_line_id in (select pl.id from public.purchase_lines pl
                                          where pl.company_id = p_company and pl.purchase_id in (select (e ->> 'id')::uuid from jsonb_array_elements(im.items -> 'purchases') e)))
               and not (sm.kind = 'purchase_undo' and sm.purchase_line_id in (select pl.id from public.purchase_lines pl
                                          where pl.company_id = p_company and pl.purchase_id in (select (e ->> 'id')::uuid from jsonb_array_elements(im.items -> 'purchases') e)))) then
    out := out || jsonb_build_object('kind', 'stock', 'name', null);
  end if;
  -- grades made by the import: not used on a slip, in stock (other than the import's) or in a special rate
  for x in select * from jsonb_array_elements(im.items -> 'materials_new') loop
    if exists (select 1 from public.order_items oi where oi.company_id = p_company and oi.material_id = (x ->> 'id')::uuid)
       or exists (select 1 from public.customer_rates cr where cr.company_id = p_company and cr.material_id = (x ->> 'id')::uuid)
       or exists (select 1 from public.purchase_lines pl where pl.company_id = p_company and pl.material_id = (x ->> 'id')::uuid
                    and pl.purchase_id not in (select (e ->> 'id')::uuid from jsonb_array_elements(im.items -> 'purchases') e)) then
      out := out || jsonb_build_object('kind', 'grade', 'name', x ->> 'code');
    end if;
  end loop;
  -- rates set by the import: not changed again since
  for x in select * from jsonb_array_elements(im.items -> 'rates') loop
    if exists (select 1 from public.material_rates r where r.company_id = p_company and r.material_id = (x ->> 'material_id')::uuid
                 and r.created_at > (select r2.created_at from public.material_rates r2 where r2.id = (x ->> 'rate_id')::uuid)) then
      out := out || jsonb_build_object('kind', 'rate', 'name', x ->> 'code');
    end if;
  end loop;
  -- money accounts: no entries and no newer balance since
  for x in select * from jsonb_array_elements(im.items -> 'balances') loop
    if exists (select 1 from public.account_balances b where b.company_id = p_company and b.account_id = (x ->> 'account_id')::uuid
                 and b.created_at > (select b2.created_at from public.account_balances b2 where b2.id = (x ->> 'balance_id')::uuid))
       or exists (select 1 from app.account_moves(p_company, (x ->> 'account_id')::uuid, im.created_at, now())) then
      out := out || jsonb_build_object('kind', 'account', 'name', x ->> 'name');
    end if;
  end loop;
  for x in select * from jsonb_array_elements(im.items -> 'accounts_new') loop
    if exists (select 1 from public.payment_parts pp where pp.company_id = p_company and pp.account_id = (x ->> 'id')::uuid)
       and not exists (select 1 from jsonb_array_elements(out) o where o ->> 'kind' = 'account' and o ->> 'name' = x ->> 'name') then
      out := out || jsonb_build_object('kind', 'account', 'name', x ->> 'name');
    end if;
  end loop;
  return out;
end $$;

-- ---------- f) the list, and the undo ----------
create function public.api_opening_imports(p_caller uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare c public.people := app.caller(p_caller);
begin
  perform app.require(c, 'settings');
  return coalesce((select jsonb_agg(jsonb_build_object('id', i.id, 'as_on', i.as_on, 'file_name', i.file_name, 'summary', i.summary,
      'status', i.status, 'at', i.created_at, 'by', pe.display_name, 'undone_at', i.undone_at, 'undone_by', pu.display_name,
      'undo_reason', i.undo_reason, 'undo_kept', i.undo_kept,
      'blockers', case when i.status = 'ok' then app.opening_blockers(c.company_id, i.id) else '[]'::jsonb end) order by i.created_at desc)
    from public.opening_imports i left join public.people pe on pe.company_id = i.company_id and pe.id = i.created_by
      left join public.people pu on pu.company_id = i.company_id and pu.id = i.undone_by
    where i.company_id = c.company_id), '[]'::jsonb);
end $$;

create function public.api_opening_undo(p_caller uuid, p_key uuid, p_hash text, p_import uuid, p_reason text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c public.people := app.caller(p_caller); prev jsonb; im public.opening_imports; why text := btrim(coalesce(p_reason, ''));
  b jsonb; x jsonb; d public.old_dues; py public.payments; kept jsonb := '[]'; nm text; v_now jsonb;
begin
  perform app.require(c, 'settings');
  if why = '' then raise exception 'Write why it is being undone.' using errcode = '22023'; end if;
  prev := app.idem_start(c.company_id, p_key, 'openingUndo', p_hash);
  if prev is not null then return prev; end if;
  perform set_config('app.person_id', c.id::text, true);
  select * into im from public.opening_imports where company_id = c.company_id and id = p_import for update;
  if im.id is null then raise exception 'Not found.' using errcode = '22023'; end if;
  if im.status <> 'ok' then raise exception 'It is already undone.' using errcode = '23001'; end if;
  b := app.opening_blockers(c.company_id, im.id);
  if jsonb_array_length(b) > 0 then
    raise exception 'Can''t undo: % (and % more) already used since. Correct single entries instead.',
      coalesce(b -> 0 ->> 'name', b -> 0 ->> 'kind'), jsonb_array_length(b) - 1 using errcode = '23001';
  end if;
  perform set_config('app.importing', im.id::text, true);
  perform set_config('app.no_twin', 'on', true);
  -- old balances: the exact opposite entry (unless already corrected one by one)
  for x in select * from jsonb_array_elements(im.items -> 'old_dues') loop
    select * into d from public.old_dues where company_id = c.company_id and id = (x ->> 'id')::uuid;
    if d.id is not null and not exists (select 1 from public.old_dues r where r.company_id = c.company_id and r.reverses_id = d.id) then
      if d.side = 'kacha' then perform app.require(c, 'kacha'); end if;
      insert into public.old_dues (company_id, customer_id, side, ref, due_date, amount, note, reverses_id, created_by, import_id)
        values (c.company_id, d.customer_id, d.side, d.ref, d.due_date, -d.amount, left('Opening data undone: ' || why, 500), d.id, c.id, im.id);
    end if;
  end loop;
  -- money with us at the start: reversed
  for x in select * from jsonb_array_elements(im.items -> 'credits') loop
    select * into py from public.payments where company_id = c.company_id and id = (x ->> 'id')::uuid;
    if py.id is not null and not exists (select 1 from public.payments r where r.company_id = c.company_id and r.reverses_payment_id = py.id) then
      insert into public.payments (company_id, customer_id, amount, mode, kind, side, note, reverses_payment_id, received_at, created_by, import_id)
        values (c.company_id, py.customer_id, -py.amount, 'Adjust', 'reversal', py.side, left('Opening data undone: ' || why, 500), py.id, py.received_at, c.id, im.id);
    end if;
  end loop;
  update public.customers set active = false
    where company_id = c.company_id and id in (select (e ->> 'id')::uuid from jsonb_array_elements(im.items -> 'customers') e);
  -- suppliers: openings cancelled, the ones made by the import hidden
  update public.supplier_notes set status = 'cancelled', cancelled_at = now(), cancelled_by = c.id, cancel_reason = left('Opening data undone: ' || why, 300)
    where company_id = c.company_id and status = 'ok' and id in (select (e ->> 'id')::uuid from jsonb_array_elements(im.items -> 'supplier_openings') e);
  update public.suppliers set active = false
    where company_id = c.company_id and id in (select (e ->> 'id')::uuid from jsonb_array_elements(im.items -> 'suppliers') e);
  -- opening stock bills cancelled (the stock goes back out)
  for x in select * from jsonb_array_elements(im.items -> 'purchases') loop
    if exists (select 1 from public.purchases where company_id = c.company_id and id = (x ->> 'id')::uuid and status = 'saved') then
      perform public.api_purchase_cancel(p_caller, md5(p_key::text || ':p:' || (x ->> 'id'))::uuid, p_hash, (x ->> 'id')::uuid, left('Opening data undone: ' || why, 200));
    end if;
  end loop;
  -- grades and rates put back
  for x in select * from jsonb_array_elements(im.items -> 'rates') loop
    if x -> 'before' is not null and x -> 'before' <> 'null'::jsonb then
      -- from now (never at the same moment as the import's rate, which the history does not allow)
      insert into public.material_rates (company_id, material_id, sell_rate, cut_rate, effective_from, note, created_by)
        values (c.company_id, (x ->> 'material_id')::uuid, (x #>> '{before,sell}')::numeric, (x #>> '{before,cut}')::numeric,
                greatest(now(), (select r.effective_from + interval '1 millisecond' from public.material_rates r where r.id = (x ->> 'rate_id')::uuid)),
                'Opening data undone', c.id);
    end if;
  end loop;
  for x in select * from jsonb_array_elements(im.items -> 'hsn') loop
    update public.materials set hsn = x ->> 'before', hsn_checked_by = nullif(x ->> 'checked_by', '')::uuid, hsn_checked_at = nullif(x ->> 'checked_at', '')::timestamptz
      where company_id = c.company_id and id = (x ->> 'material_id')::uuid;
  end loop;
  update public.materials set active = false
    where company_id = c.company_id and id in (select (e ->> 'id')::uuid from jsonb_array_elements(im.items -> 'materials_new') e
                                                 union all select (e ->> 'id')::uuid from jsonb_array_elements(im.items -> 'materials_back') e);
  -- money: a balance known before goes back to it; with none before, the brought-in balance stays (said in words)
  for x in select * from jsonb_array_elements(im.items -> 'balances') loop
    if x ->> 'before' is not null then
      v_now := app.account_balance(c.company_id, (x ->> 'account_id')::uuid, now());
      if (v_now ->> 'balance')::numeric is distinct from (x ->> 'before')::numeric then
        perform public.api_set_balance(p_caller, md5(p_key::text || ':bal:' || (x ->> 'account_id'))::uuid, p_hash, (x ->> 'account_id')::uuid,
                                       (x ->> 'before')::numeric, 'Opening data undone');
      end if;
    elsif not exists (select 1 from jsonb_array_elements(im.items -> 'accounts_new') e where e ->> 'id' = x ->> 'account_id') then
      kept := kept || jsonb_build_object('name', x ->> 'name');
    end if;
  end loop;
  update public.money_accounts set hidden = true, credit_kind = null, credit_limit = null
    where company_id = c.company_id and not is_drawer
      and id in (select (e ->> 'id')::uuid from jsonb_array_elements(im.items -> 'accounts_new') e
                 union all select (e ->> 'id')::uuid from jsonb_array_elements(im.items -> 'accounts_shown') e);
  perform set_config('app.importing', '', true);
  perform set_config('app.no_twin', '', true);
  update public.opening_imports set status = 'undone', undone_by = c.id, undone_at = now(), undo_reason = left(why, 300), undo_kept = kept where id = im.id;
  return app.idem_done(c.company_id, p_key, jsonb_build_object('import_id', im.id, 'status', 'undone', 'kept_balances', kept));
end $$;

revoke all on function public.api_opening_context(uuid), public.api_opening_import(uuid, uuid, text, jsonb), app.opening_blockers(uuid, uuid),
  public.api_opening_imports(uuid), public.api_opening_undo(uuid, uuid, text, uuid, text) from public, anon, authenticated;
grant execute on function public.api_opening_context(uuid), public.api_opening_import(uuid, uuid, text, jsonb),
  public.api_opening_imports(uuid), public.api_opening_undo(uuid, uuid, text, uuid, text) to service_role;
