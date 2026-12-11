-- =====================================================================================
-- Steel returned after a slip is finished (9 Dec 2026, owner walkthrough A3). Before this the only way was to delete the
-- whole slip. A return:
--  * gives the customer credit in the khata — a payment of kind "return" on the slip (no money: mode Adjust), at the slip's
--    own rate (no-bill % on a no-bill slip, GST on a GST bill), less anything the shop keeps back, rounded like the slip.
--    Worked out by @srs/core returnCalc in the api; every number is checked again here.
--  * puts the kg back into the stock each item came from (stock move "sale_return"), reopening a finished stock item;
--  * on a GST slip needs a credit note in Tally: a To check card until the CA's credit note no. is typed;
--  * made by someone who is not an owner raises a card for the owner too.
-- A wrong return is cancelled by an owner (opposite entries; stock out again) unless its credit note is already made.
-- A slip with a return can't be deleted (cancel the return first).
-- =====================================================================================

-- ---------- a) the returns ----------
create table public.order_returns (
  id            uuid primary key default gen_random_uuid(),
  company_id    uuid not null references public.companies(id) on delete restrict,
  order_id      uuid not null,
  customer_id   uuid not null,
  side          text not null check (side in ('pakka','kacha')),   -- the slip's bill
  items         jsonb not null check (jsonb_typeof(items) = 'array' and jsonb_array_length(items) between 1 and 200),
                -- [{ item_id, grade, shape, unit, dims, kg, rate, value, stock_item_id }]
  kg            numeric(14,3) not null check (kg > 0),
  material      numeric(12,2) not null check (material >= 0),   -- the steel's value (no-bill % in on a no-bill slip)
  less          numeric(12,2) not null default 0 check (less >= 0 and less <= material),   -- kept back by the shop
  gst           numeric(12,2) not null default 0 check (gst >= 0),
  round_off     numeric(4,2) not null default 0 check (round_off between -0.5 and 0.5),
  credit        numeric(12,2) not null check (credit >= 0),
  reason        text not null check (length(btrim(reason)) between 1 and 300),
  payment_id    uuid,
  status        text not null default 'ok' check (status in ('ok','cancelled')),
  cn_no         text check (cn_no is null or length(btrim(cn_no)) between 1 and 40),   -- the CA's credit note in Tally
  cn_date       date,
  cn_by         uuid,
  cn_at         timestamptz,
  created_by    uuid,
  created_at    timestamptz not null default now(),
  cancelled_by  uuid,
  cancelled_at  timestamptz,
  cancel_reason text check (cancel_reason is null or length(btrim(cancel_reason)) between 1 and 300),
  unique (company_id, id),
  foreign key (company_id, order_id) references public.orders(company_id, id),
  foreign key (company_id, customer_id) references public.customers(company_id, id),
  foreign key (company_id, created_by) references public.people(company_id, id),
  foreign key (company_id, cancelled_by) references public.people(company_id, id),
  foreign key (company_id, cn_by) references public.people(company_id, id),
  constraint returns_adds_up check (credit = material - less + gst + round_off),
  constraint returns_kacha_no_gst check (side = 'pakka' or gst = 0),
  constraint returns_cn_gst_only check (cn_no is null or side = 'pakka'),
  constraint returns_cancelled check ((status = 'cancelled') = (cancelled_at is not null and cancel_reason is not null))
);
create index order_returns_order_idx on public.order_returns (company_id, order_id);
create index order_returns_day_idx on public.order_returns (company_id, created_at);
create trigger order_returns_no_delete before delete on public.order_returns for each row execute function app.forbid_change();
create trigger audit after insert or update or delete on public.order_returns for each row execute function app.audit_row();
alter table public.order_returns enable row level security;
create policy order_returns_read on public.order_returns for select to authenticated
  using (company_id = (select app.current_company_id()) and (select app.has_perm('money'))
         and (side <> 'kacha' or (select app.has_perm('kacha'))));
revoke all on public.order_returns from anon;
revoke insert, update, delete, truncate, references, trigger on public.order_returns from authenticated;

-- ---------- b) the khata credit: a payment of kind "return" (no money), written and cancelled only by the return ----------
alter table public.payments add column return_id uuid,
  add constraint payments_return_fk foreign key (company_id, return_id) references public.order_returns(company_id, id),
  drop constraint payments_kind_check,
  add constraint payments_kind_check check (kind in ('advance','pickup','khata','reversal','refund','transfer','join','opening','discount','return')),
  drop constraint payments_adjust_rule,
  add constraint payments_adjust_rule check (kind = 'reversal'
    or (mode = 'Adjust') = (kind in ('transfer','join','opening','discount','return') or from_payment_id is not null)),
  add constraint payments_return_rule check ((kind = 'return') <= (return_id is not null and order_id is not null));
create index payments_return_idx on public.payments (company_id, return_id) where return_id is not null;
alter table public.order_returns add constraint order_returns_payment_fk foreign key (company_id, payment_id) references public.payments(company_id, id);

-- ---------- c) stock back in: moves "sale_return" (+) and "sale_return_undo" (−) ----------
-- (return_out / return_undo are goods sent back to a supplier, 5 Nov 2026 — kept as they are)
alter table public.stock_moves add column return_id uuid,
  add constraint stock_moves_sale_return_fk foreign key (company_id, return_id) references public.order_returns(company_id, id),
  drop constraint stock_moves_kind_check,
  add constraint stock_moves_kind_check check (kind in ('purchase','purchase_undo','sale','sale_undo','adjust','scrap','return_out','return_undo',
                                                        'sale_return','sale_return_undo')),
  drop constraint stock_moves_sign,
  add constraint stock_moves_sign check (kind = 'adjust' or (kind in ('purchase','sale_undo','return_undo','sale_return')) = (qty_kg > 0)),
  drop constraint stock_moves_sale_link,
  add constraint stock_moves_sale_link check ((kind in ('sale','sale_undo','sale_return','sale_return_undo')) = (order_item_id is not null and order_id is not null)),
  add constraint stock_moves_sale_return_link check ((kind in ('sale_return','sale_return_undo')) = (return_id is not null));

-- (payments as before, plus: return entries belong to their return)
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
  if (new.kind = 'return' or new.return_id is not null) and coalesce(current_setting('app.returning', true), '') is distinct from new.return_id::text then
    raise exception 'This entry belongs to a return of steel — record or cancel the return instead.' using errcode = 'check_violation';
  end if;
  if new.kind = 'discount' and new.order_id is not null and st is distinct from 'done' then
    raise exception 'A discount goes on a finished slip or on the khata.' using errcode = 'check_violation';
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
    if orig.kind = 'return' and new.return_id is distinct from orig.return_id then
      raise exception 'This credit came from a return of steel — cancel the return on the slip instead.' using errcode = 'check_violation';
    end if;
    if orig.kind = 'opening' and new.import_id is distinct from orig.import_id then
      raise exception 'This came from the opening data — give the money back, or undo the opening data.' using errcode = 'check_violation';
    end if;
    if new.amount <> -orig.amount or new.customer_id <> orig.customer_id or new.mode <> orig.mode
       or new.order_id is distinct from orig.order_id or new.side is distinct from orig.side then
      raise exception 'A reversal must be the exact opposite of the original payment.' using errcode = 'check_violation';
    end if;
  end if;
  return new;
end $$;


create or replace function app.payment_twin_check() returns trigger
language plpgsql security definer set search_path = '' as $$
declare t record; tz text; fact jsonb;
begin
  if current_setting('app.no_twin', true) = 'on' or new.kind in ('join', 'opening', 'discount', 'return') then return null; end if;
  select timezone into tz from public.companies where id = new.company_id;
  for t in select p.*, pe.display_name as by_name from public.payments p left join public.people pe on pe.company_id = p.company_id and pe.id = p.created_by
            where p.company_id = new.company_id and p.customer_id = new.customer_id and p.id <> new.id and p.kind not in ('reversal', 'join', 'opening', 'discount', 'return')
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


-- (unchanged but for returns) a slip with a return can't be deleted
create or replace function app.guard_order() returns trigger
language plpgsql set search_path = '' as $$
declare del_cols text[] := array['status','deleted_at','deleted_by','delete_reason','deleted_from'];
begin
  if tg_op = 'INSERT' then
    if new.status <> 'estimate' then
      raise exception 'New orders start as an estimate.' using errcode = 'check_violation';
    end if;
    return new;
  end if;
  if tg_op = 'DELETE' then
    if old.status <> 'estimate' then
      raise exception 'Only an estimate can be deleted.' using errcode = 'restrict_violation';
    end if;
    return old;
  end if;
  if old.status = 'deleted' then
    raise exception 'A deleted slip cannot be changed.' using errcode = 'restrict_violation';
  end if;
  if new.status = 'deleted' then
    if (to_jsonb(new) - del_cols) <> (to_jsonb(old) - del_cols) or new.deleted_from is distinct from old.status then
      raise exception 'Deleting a slip changes nothing else on it.' using errcode = 'restrict_violation';
    end if;
    if exists (select 1 from public.order_returns r where r.company_id = new.company_id and r.order_id = new.id and r.status = 'ok') then
      raise exception 'Steel was returned on this slip — cancel the return first.' using errcode = 'check_violation';
    end if;
    if (select coalesce(sum(p.amount), 0) from public.payments p where p.order_id = new.id) <> 0 then
      raise exception 'Settle the money taken on this slip before deleting it.' using errcode = 'check_violation';
    end if;
    return new;
  end if;
  if old.status = 'done' then
    -- the only change ever allowed on a finished order: it goes into the khata because a payment was reversed
    if (to_jsonb(new) - 'in_khata') = (to_jsonb(old) - 'in_khata') and not old.in_khata and new.in_khata then
      return new;
    end if;
    raise exception 'A finished order cannot be changed. Record a correction instead.' using errcode = 'restrict_violation';
  end if;
  if old.status = 'cancelled' then
    raise exception 'A cancelled order cannot be changed.' using errcode = 'restrict_violation';
  end if;
  if new.id <> old.id or new.company_id <> old.company_id or new.internal_no <> old.internal_no
     or new.slip_no <> old.slip_no or new.slip_scheme <> old.slip_scheme or new.slip_period <> old.slip_period
     or new.created_at <> old.created_at then
    raise exception 'An order''s number and date cannot be changed.' using errcode = 'restrict_violation';
  end if;
  if new.customer_id <> old.customer_id and old.status <> 'estimate' then
    raise exception 'The customer can only be changed while it is an estimate.' using errcode = 'restrict_violation';
  end if;
  if new.status <> old.status and (old.status, new.status) not in
     (('estimate','accepted'), ('accepted','weighed'), ('weighed','accepted'), ('weighed','done'), ('accepted','cancelled'), ('weighed','cancelled')) then
    raise exception 'An order cannot go from % to %.', old.status, new.status using errcode = 'check_violation';
  end if;
  if new.status = 'weighed' and old.status = 'accepted' then
    if not exists (select 1 from public.order_items i where i.order_id = new.id) then
      raise exception 'An order needs at least one item before it can be weighed.' using errcode = 'check_violation';
    end if;
    if exists (select 1 from public.order_items i where i.order_id = new.id and i.actual_weight is null) then
      raise exception 'Every item needs its weight before the order is marked weighed.' using errcode = 'check_violation';
    end if;
  end if;
  if new.status = 'cancelled' and (select coalesce(sum(p.amount), 0) from public.payments p where p.order_id = new.id) <> 0 then
    raise exception 'Return, move or keep the advance as credit before cancelling.' using errcode = 'check_violation';
  end if;
  return new;
end $$;


-- ---------- d) what a return needs to know ----------
create function public.api_return_context(p_caller uuid, p_order uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare c public.people := app.caller(p_caller); o public.orders;
begin
  perform app.require(c, 'money', 'khata');
  select * into o from public.orders where id = p_order and company_id = c.company_id;
  if o.id is null then raise exception 'Slip not found.' using errcode = '22023'; end if;
  if o.bill_type = 'kacha' then perform app.require(c, 'kacha'); end if;
  return jsonb_build_object(
    'order', jsonb_build_object('id', o.id, 'slip_no', o.slip_no, 'status', o.status, 'bill', o.bill_type, 'customer_id', o.customer_id,
      'gst_pct', o.gst_pct, 'kacha_pct', o.kacha_pct, 'total', o.total_amount),
    'round_total', (select s.round_total from public.company_settings s where s.company_id = c.company_id),
    'items', coalesce((select jsonb_agg(jsonb_build_object('id', i.id, 'grade', i.grade_code, 'shape', i.shape, 'unit', i.unit, 'dims', to_jsonb(i.dims),
        'rate', i.sell_rate, 'kg', i.actual_weight, 'stock_item_id', i.stock_item_id, 'by_weight', i.by_weight,
        'returned', coalesce((select sum((x ->> 'kg')::numeric) from public.order_returns r, jsonb_array_elements(r.items) x
                              where r.company_id = o.company_id and r.order_id = o.id and r.status = 'ok' and (x ->> 'item_id')::uuid = i.id), 0))
        order by i.position) from public.order_items i where i.company_id = o.company_id and i.order_id = o.id), '[]'::jsonb));
end $$;

-- ---------- e) record a return ----------
/**
 * p = { lines: [{ item_id, kg, value }], kg, material, less, gst, round_off, credit, reason, round_total, basis: { returned: { item_id: kg } } }
 * (from @srs/core returnCalc). Checked again: each line at the slip's rate and within what is left of its item, the no-bill
 * % / GST, the round-off, and that nothing was returned on the slip meanwhile.
 */
create function public.api_return_sale(p_caller uuid, p_key uuid, p_hash text, p_order uuid, p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c public.people := app.caller(p_caller); prev jsonb; o public.orders; s public.company_settings; x jsonb; it public.order_items;
  v_back numeric; v_kg numeric := 0; v_steel numeric := 0; v_mat numeric; v_less numeric := coalesce((p ->> 'less')::numeric, 0);
  v_gst numeric; v_roff numeric := coalesce((p ->> 'round_off')::numeric, 0); v_items jsonb := '[]'; v_id uuid := gen_random_uuid(); v_pay uuid;
  v_owner boolean;
begin
  perform app.require(c, 'money', 'khata');
  if nullif(btrim(p ->> 'reason'), '') is null then raise exception 'Write why the steel came back.' using errcode = '22023'; end if;
  prev := app.idem_start(c.company_id, p_key, 'returnSale', p_hash);
  if prev is not null then return prev; end if;
  perform set_config('app.person_id', c.id::text, true);
  select * into o from public.orders where id = p_order and company_id = c.company_id for update;
  if o.id is null then raise exception 'Slip not found.' using errcode = '22023'; end if;
  if o.bill_type = 'kacha' then perform app.require(c, 'kacha'); end if;
  if o.status <> 'done' then raise exception 'Steel can only come back on a finished slip.' using errcode = '23001'; end if;
  select * into s from public.company_settings where company_id = c.company_id;
  if p ? 'round_total' and s.round_total is distinct from (p ->> 'round_total')::boolean then
    raise exception 'Something changed while saving. Please check and try again.' using errcode = '40001';
  end if;
  if jsonb_typeof(p -> 'lines') <> 'array' or jsonb_array_length(p -> 'lines') = 0 then
    raise exception 'Type how many kg came back.' using errcode = '22023';
  end if;
  for x in select * from jsonb_array_elements(p -> 'lines') loop
    select * into it from public.order_items where company_id = c.company_id and order_id = o.id and id = (x ->> 'item_id')::uuid;
    if it.id is null then raise exception 'That item is not on this slip.' using errcode = '22023'; end if;
    select coalesce(sum((y ->> 'kg')::numeric), 0) into v_back from public.order_returns r, jsonb_array_elements(r.items) y
      where r.company_id = c.company_id and r.order_id = o.id and r.status = 'ok' and (y ->> 'item_id')::uuid = it.id;
    if v_back <> coalesce((p -> 'basis' -> 'returned' ->> it.id::text)::numeric, 0) then
      raise exception 'Something changed while saving. Please check and try again.' using errcode = '40001';
    end if;
    if (x ->> 'kg')::numeric is null or (x ->> 'kg')::numeric <= 0 or (x ->> 'kg')::numeric + v_back > it.actual_weight then
      raise exception 'More kg than are left of % on this slip.', it.grade_code using errcode = '22023';
    end if;
    if exists (select 1 from jsonb_array_elements(v_items) z where (z ->> 'item_id')::uuid = it.id) then
      raise exception 'An item is twice in this return.' using errcode = '22023';
    end if;
    if (x ->> 'value')::numeric <> round((x ->> 'kg')::numeric * it.sell_rate, 2) then
      raise exception 'The steel''s value does not match the slip''s rate.' using errcode = '22023';
    end if;
    v_kg := v_kg + (x ->> 'kg')::numeric; v_steel := v_steel + (x ->> 'value')::numeric;
    v_items := v_items || jsonb_build_object('item_id', it.id, 'grade', it.grade_code, 'shape', it.shape, 'unit', it.unit, 'dims', to_jsonb(it.dims),
      'kg', (x ->> 'kg')::numeric, 'rate', it.sell_rate, 'value', (x ->> 'value')::numeric, 'stock_item_id', it.stock_item_id);
  end loop;
  v_mat := case when o.bill_type = 'kacha' then round(v_steel * (1 + o.kacha_pct / 100), 2) else round(v_steel, 2) end;
  v_gst := case when o.bill_type = 'pakka' then round((v_mat - v_less) * o.gst_pct / 100, 2) else 0 end;
  if v_mat <> (p ->> 'material')::numeric or v_gst <> coalesce((p ->> 'gst')::numeric, 0) or round(v_kg, 3) <> (p ->> 'kg')::numeric then
    raise exception 'The return does not add up. Please check and try again.' using errcode = '22023';
  end if;
  if not s.round_total and v_roff <> 0 then raise exception 'This shop does not round slip totals.' using errcode = '22023'; end if;
  insert into public.order_returns (id, company_id, order_id, customer_id, side, items, kg, material, less, gst, round_off, credit, reason, created_by)
    values (v_id, c.company_id, o.id, o.customer_id, o.bill_type, v_items, round(v_kg, 3), v_mat, v_less, v_gst, v_roff, (p ->> 'credit')::numeric,
            left(btrim(p ->> 'reason'), 300), c.id);
  perform set_config('app.returning', v_id::text, true);
  if (p ->> 'credit')::numeric > 0 then
    insert into public.payments (company_id, customer_id, order_id, amount, mode, kind, note, created_by, return_id)
      values (c.company_id, o.customer_id, o.id, (p ->> 'credit')::numeric, 'Adjust', 'return', left('Steel returned: ' || btrim(p ->> 'reason'), 500), c.id, v_id)
      returning id into v_pay;
    update public.order_returns set payment_id = v_pay where id = v_id;
    if not o.in_khata then update public.orders set in_khata = true where id = o.id; end if;
  end if;
  insert into public.stock_moves (company_id, stock_item_id, kind, qty_kg, order_id, order_item_id, return_id, note, created_by)
    select c.company_id, (y ->> 'stock_item_id')::uuid, 'sale_return', (y ->> 'kg')::numeric, o.id, (y ->> 'item_id')::uuid, v_id,
           left('Came back on slip ' || o.slip_no, 300), c.id
    from jsonb_array_elements(v_items) y where nullif(y ->> 'stock_item_id', '') is not null;
  update public.stock_items si set closed = false
    where si.company_id = c.company_id and si.closed
      and si.id in (select (y ->> 'stock_item_id')::uuid from jsonb_array_elements(v_items) y where nullif(y ->> 'stock_item_id', '') is not null);
  perform set_config('app.returning', '', true);
  v_owner := app.has(c, 'delete');
  if o.bill_type = 'pakka' or not v_owner then
    perform app.review_add(c.company_id, 'sale_return', v_id, null,
      jsonb_build_object('order_id', o.id, 'slip_no', o.slip_no, 'kg', round(v_kg, 3), 'credit', (p ->> 'credit')::numeric, 'gst', v_gst,
        'reason', btrim(p ->> 'reason'), 'by', c.display_name, 'needs_cn', o.bill_type = 'pakka', 'items', v_items),
      o.customer_id, null, o.bill_type, case when o.bill_type = 'pakka' then 'important' else 'check' end, c.id);
  end if;
  return app.idem_done(c.company_id, p_key, jsonb_build_object('return_id', v_id, 'order_id', o.id, 'slip_no', o.slip_no, 'kg', round(v_kg, 3),
    'credit', (p ->> 'credit')::numeric, 'needs_cn', o.bill_type = 'pakka'));
end $$;

-- ---------- f) the CA's credit note no. (GST slips) ----------
/** p_no null takes it off (owners). Once typed, only an owner changes it. Typing it closes the return's To check card. */
create function public.api_return_cn(p_caller uuid, p_key uuid, p_hash text, p_return uuid, p_no text, p_date date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c public.people := app.caller(p_caller); prev jsonb; r public.order_returns; v_no text := nullif(btrim(p_no), '');
begin
  perform app.require(c, 'money', 'khata');
  prev := app.idem_start(c.company_id, p_key, 'returnCn', p_hash);
  if prev is not null then return prev; end if;
  perform set_config('app.person_id', c.id::text, true);
  select * into r from public.order_returns where company_id = c.company_id and id = p_return for update;
  if r.id is null then raise exception 'Return not found.' using errcode = '22023'; end if;
  if r.side <> 'pakka' then raise exception 'Only a GST slip needs a credit note.' using errcode = '22023'; end if;
  if r.status <> 'ok' then raise exception 'This return was cancelled.' using errcode = '23001'; end if;
  if r.cn_no is not null then perform app.require(c, 'delete'); end if;
  if p_date is not null and p_date < (r.created_at at time zone (select timezone from public.companies where id = c.company_id))::date - 31 then
    raise exception 'Check the credit note date.' using errcode = '22023';
  end if;
  update public.order_returns set cn_no = v_no, cn_date = case when v_no is null then null else coalesce(p_date, cn_date) end,
      cn_by = case when v_no is null then null else c.id end, cn_at = case when v_no is null then null else now() end
    where id = r.id;
  update public.review_items set status = case when v_no is null then 'open' else 'done' end,
      answer = case when v_no is null then null else left('Credit note ' || v_no || ' made in Tally', 300) end,
      answered_by = case when v_no is null then null else c.id end, answered_at = case when v_no is null then null else now() end
    where company_id = c.company_id and kind = 'sale_return' and ref_id = r.id;
  return app.idem_done(c.company_id, p_key, jsonb_build_object('return_id', r.id, 'cn_no', v_no));
end $$;

-- ---------- g) cancel a wrong return (owners): opposite entries, stock out again ----------
create function public.api_return_cancel(p_caller uuid, p_key uuid, p_hash text, p_return uuid, p_reason text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c public.people := app.caller(p_caller); prev jsonb; r public.order_returns; py public.payments;
begin
  perform app.require(c, 'money', 'khata', 'delete');
  if nullif(btrim(p_reason), '') is null then raise exception 'Write why the return is cancelled.' using errcode = '22023'; end if;
  prev := app.idem_start(c.company_id, p_key, 'returnCancel', p_hash);
  if prev is not null then return prev; end if;
  perform set_config('app.person_id', c.id::text, true);
  select * into r from public.order_returns where company_id = c.company_id and id = p_return for update;
  if r.id is null then raise exception 'Return not found.' using errcode = '22023'; end if;
  if r.side = 'kacha' then perform app.require(c, 'kacha'); end if;
  if r.status <> 'ok' then raise exception 'This return is already cancelled.' using errcode = '23001'; end if;
  if r.cn_no is not null then
    raise exception 'A credit note (%) was made in Tally for this return — it stays. Ask the CA first.', r.cn_no using errcode = '23001';
  end if;
  perform 1 from public.orders where company_id = c.company_id and id = r.order_id for update;
  perform set_config('app.returning', r.id::text, true);
  if r.payment_id is not null then
    select * into py from public.payments where company_id = c.company_id and id = r.payment_id;
    insert into public.payments (company_id, customer_id, order_id, amount, mode, kind, note, reverses_payment_id, created_by, return_id)
      values (c.company_id, py.customer_id, py.order_id, -py.amount, py.mode, 'reversal', left('Return cancelled: ' || btrim(p_reason), 500), py.id, c.id, r.id);
  end if;
  insert into public.stock_moves (company_id, stock_item_id, kind, qty_kg, order_id, order_item_id, return_id, note, created_by)
    select c.company_id, m.stock_item_id, 'sale_return_undo', -m.qty_kg, m.order_id, m.order_item_id, r.id, left('Return cancelled', 300), c.id
    from public.stock_moves m where m.company_id = c.company_id and m.return_id = r.id and m.kind = 'sale_return';
  perform set_config('app.returning', '', true);
  update public.order_returns set status = 'cancelled', cancelled_by = c.id, cancelled_at = now(), cancel_reason = left(btrim(p_reason), 300)
    where id = r.id;
  update public.review_items set status = 'done', answer = left('Return cancelled: ' || btrim(p_reason), 300), answered_by = c.id, answered_at = now()
    where company_id = c.company_id and kind = 'sale_return' and ref_id = r.id and status = 'open';
  return app.idem_done(c.company_id, p_key, jsonb_build_object('return_id', r.id, 'status', 'cancelled'));
end $$;

-- ---------- h) the owner closes a return card; the Day book and the CA's month know returns ----------
create or replace function public.api_review_answer(p_caller uuid, p_key uuid, p_hash text, p_id uuid, p_status text, p_answer text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c public.people := app.caller(p_caller); prev jsonb; r public.review_items;
begin
  perform app.require(c, 'money');
  prev := app.idem_start(c.company_id, p_key, 'reviewAnswer', p_hash);
  if prev is not null then return prev; end if;
  perform set_config('app.person_id', c.id::text, true);
  select * into r from public.review_items where company_id = c.company_id and id = p_id for update;
  if r.id is null then raise exception 'Review card not found.' using errcode = '22023'; end if;
  if r.side = 'kacha' then perform app.require(c, 'kacha'); end if;
  if r.kind in ('cash_exception', 'cash_limit', 'maybe_same_customer', 'paid_twice', 'rate_below_list', 'sale_return') then perform app.require(c, 'settings'); end if;
  if p_status not in ('open', 'done') then raise exception 'Unknown answer.' using errcode = '22023'; end if;
  update public.review_items set status = p_status, answer = left(nullif(btrim(p_answer), ''), 300),
      answered_by = case when p_status = 'done' then c.id end, answered_at = case when p_status = 'done' then now() end
    where id = r.id;
  return app.idem_done(c.company_id, p_key, jsonb_build_object('id', r.id, 'status', p_status));
end $$;


create or replace function public.api_day_book(p_caller uuid, p_from date, p_to date, p_prev_from date, p_prev_to date) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare c public.people := app.caller(p_caller); tz text; t0 timestamptz; t1 timestamptz; k boolean; v_stock boolean; v_exp boolean;
begin
  perform app.require(c, 'money');
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 400 then raise exception 'Choose the days.' using errcode = '22023'; end if;
  select timezone into tz from public.companies where id = c.company_id;
  t0 := app.day_start(c.company_id, p_from); t1 := app.day_start(c.company_id, p_to + 1);
  k := app.has(c, 'kacha'); v_stock := app.has(c, 'stock'); v_exp := app.has(c, 'expenses');
  return jsonb_build_object(
    'kacha', k,
    -- finished slips (deleted ones are not sales)
    'slips', coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'slip_no', o.slip_no, 'customer', cu.name, 'customer_id', o.customer_id,
        'bill', o.bill_type, 'total', o.total_amount, 'base', o.base_amount, 'gst', o.gst_amount, 'kg', o.total_weight,
        'at', o.done_at, 'day', (o.done_at at time zone tz)::date, 'direct', o.direct_purchase_id is not null,
        'paid', coalesce((select sum(p.amount) from public.payments p where p.company_id = o.company_id and p.order_id = o.id), 0),
        'items', (select coalesce(jsonb_agg(jsonb_build_object('g', i.grade_code, 'sh', i.shape, 'd', i.dims, 'u', i.unit, 'kg', i.actual_weight) order by i.position), '[]'::jsonb)
                  from public.order_items i where i.company_id = o.company_id and i.order_id = o.id),
        -- what the steel cost (only for people who may see costs, as on the stock screen): from the stock it came out of
        -- (its real cost per kg), or a direct delivery's bill
        'cost', case when not v_stock then null when o.direct_purchase_id is not null then
                  (select pu.total_amount - pu.gst_amount from public.purchases pu where pu.company_id = o.company_id and pu.id = o.direct_purchase_id and pu.status = 'saved')
                else (select case when count(*) > 0 then sum(-m.qty_kg * coalesce(nullif(si.cost, 0), si.rate)) end
                      from public.stock_moves m join public.stock_items si on si.company_id = m.company_id and si.id = m.stock_item_id
                      where m.company_id = o.company_id and m.order_id = o.id and m.kind in ('sale', 'sale_undo')) end)
      order by o.done_at desc)
      from public.orders o join public.customers cu on cu.company_id = o.company_id and cu.id = o.customer_id
      where o.company_id = c.company_id and o.status = 'done' and o.done_at >= t0 and o.done_at < t1 and (k or o.bill_type = 'pakka')), '[]'::jsonb),
    'prev', case when p_prev_from is not null and p_prev_to is not null then (
      select jsonb_build_object('total', coalesce(sum(o.total_amount), 0), 'slips', count(*)) from public.orders o
      where o.company_id = c.company_id and o.status = 'done' and (k or o.bill_type = 'pakka')
        and o.done_at >= app.day_start(c.company_id, p_prev_from) and o.done_at < app.day_start(c.company_id, p_prev_to + 1)) end,
    -- steel returned in these days (9 Dec 2026): the credit given, its GST, and what the steel cost where it went back to stock
    'returns', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'slip_no', o.slip_no, 'bill', r.side, 'credit', r.credit, 'gst', r.gst, 'kg', r.kg,
        'day', (r.created_at at time zone tz)::date,
        'cost', case when not v_stock then null else
                  (select case when count(*) = jsonb_array_length(r.items) then sum((y ->> 'kg')::numeric * coalesce(nullif(si.cost, 0), si.rate)) end
                   from jsonb_array_elements(r.items) y join public.stock_items si on si.company_id = r.company_id and si.id = (y ->> 'stock_item_id')::uuid) end)
        order by r.created_at)
      from public.order_returns r join public.orders o on o.company_id = r.company_id and o.id = r.order_id
      where r.company_id = c.company_id and r.status = 'ok' and r.created_at >= t0 and r.created_at < t1 and (k or r.side = 'pakka')), '[]'::jsonb),
    -- money that really came in (no moves inside the khata, nothing cancelled), cash vs bank / UPI
    'money_in', coalesce((select jsonb_agg(jsonb_build_object('mode', pp.mode, 'amount', pp.amount, 'kind', p.kind, 'day', (p.received_at at time zone tz)::date))
      from public.payments p join public.payment_parts pp on pp.company_id = p.company_id and pp.payment_id = p.id
      where p.company_id = c.company_id and p.received_at >= t0 and p.received_at < t1 and p.amount > 0
        and p.kind not in ('reversal', 'transfer', 'join') and p.from_payment_id is null
        and not exists (select 1 from public.payments r where r.company_id = p.company_id and r.reverses_payment_id = p.id)
        and (k or (coalesce(p.side, (select o.bill_type from public.orders o where o.company_id = p.company_id and o.id = p.order_id)) is distinct from 'kacha'))), '[]'::jsonb),
    'money_out', case when v_exp then coalesce((select jsonb_agg(jsonb_build_object('kind', e.kind, 'category', e.category, 'amount', e.amount,
        'cash', a.kind in ('cash', 'safe'), 'gst', case when e.gst_bill then coalesce(e.gst_amount, 0) else 0 end, 'day', e.business_date))
      from public.expenses e join public.money_accounts a on a.company_id = e.company_id and a.id = e.account_id
      where e.company_id = c.company_id and e.status = 'ok' and e.business_date between p_from and p_to), '[]'::jsonb) end,
    'bought', case when v_stock then coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'supplier', s.name, 'supplier_id', p.supplier_id, 'bill_no', p.bill_no,
        'date', p.bill_date, 'bill', p.bill_type, 'total', p.total_amount, 'gst', p.gst_amount, 'kg', p.total_kg, 'effect', p.stock_effect,
        'first', (select l.description from public.purchase_lines l where l.company_id = p.company_id and l.purchase_id = p.id order by l.position limit 1),
        'paid', p.pay_status = 'paid', 'left', app.purchase_left(p.id),
        'due', case when s.credit_days is not null then p.bill_date + s.credit_days end) order by p.bill_date desc, p.created_at desc)
      from public.purchases p left join public.suppliers s on s.company_id = p.company_id and s.id = p.supplier_id
      where p.company_id = c.company_id and p.kind = 'bill' and p.status = 'saved' and p.bill_date between p_from and p_to
        and (k or p.bill_type = 'pakka')), '[]'::jsonb) end,
    -- every supplier bill still to pay today (not only this period)
    'to_pay', case when v_stock then (select jsonb_build_object('amount', coalesce(sum(x.left), 0), 'bills', count(*), 'oldest', min(x.bill_date))
      from (select p.bill_date, app.purchase_left(p.id) as left from public.purchases p
            where p.company_id = c.company_id and p.kind = 'bill' and p.status = 'saved' and p.pay_status <> 'paid'
              and p.stock_effect in ('stock', 'direct') and (k or p.bill_type = 'pakka')) x where x.left > 0) end);
end $$;


create or replace function public.api_gst_month(p_caller uuid, p_from date, p_to date) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare c public.people := app.caller(p_caller); tz text; v_exp boolean; v_stock boolean; today date;
begin
  perform app.require(c, 'money', 'khata');
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 92 then raise exception 'Choose the month.' using errcode = '22023'; end if;
  select timezone into tz from public.companies where id = c.company_id;
  v_exp := app.has(c, 'expenses'); v_stock := app.has(c, 'stock');
  today := (now() at time zone tz)::date;
  return jsonb_build_object(
    'shop', (select jsonb_build_object('name', name, 'gstin', gstin, 'state', app.shop_state(id)) from public.companies where id = c.company_id),
    'settings', (select jsonb_build_object('gst_pct', gst_pct, 'min_inch', min_inch) from public.company_settings where company_id = c.company_id),
    'slips', coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'slip_no', o.slip_no, 'date', (o.done_at at time zone tz)::date,
        'customer', cu.name, 'gstin', cu.gstin, 'has_address', cu.address is not null, 'gst_pct', o.gst_pct, 'base', o.base_amount, 'gst', o.gst_amount, 'total', o.total_amount,
        'charges', o.charges_amount, 'round_off', o.round_off,
        'material', o.material_amount, 'cutting', o.cutting_amount, 'min_inch', o.pricing_rules -> 'min_inch',
        'direct', o.direct_purchase_id is not null, 'status', o.status,
        'deleted_on', case when o.status = 'deleted' then (o.deleted_at at time zone tz)::date end,
        'gst_details', case when g.order_id is not null then jsonb_build_object('delivery', g.delivery, 'dest_state', g.dest_state, 'pos', g.pos,
            'items', g.items, 'tally_no', g.tally_no, 'tally_date', g.tally_date, 'tally_total', g.tally_total, 'cancel_how', g.cancel_how) end,
        'items', (select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'material_id', i.material_id, 'grade_code', i.grade_code, 'shape', i.shape,
            'unit', i.unit, 'dims', i.dims, 'sell_rate', i.sell_rate, 'cut_rate', i.cut_rate, 'density', i.density, 'actual_weight', i.actual_weight,
            'by_weight', i.by_weight, 'hsn_now', m.hsn, 'gst_rate_now', m.gst_rate, 'hsn_checked_now', m.hsn_checked_at is not null,
            'lengths', (select coalesce(jsonb_agg(jsonb_build_object('len', l.len, 'pcs', l.pcs, 'cuts', l.cuts) order by l.position), '[]'::jsonb)
                        from public.order_item_lengths l where l.company_id = i.company_id and l.order_item_id = i.id)) order by i.position), '[]'::jsonb)
          from public.order_items i join public.materials m on m.company_id = i.company_id and m.id = i.material_id
          where i.company_id = o.company_id and i.order_id = o.id)) order by o.done_at)
      from public.orders o join public.customers cu on cu.company_id = o.company_id and cu.id = o.customer_id
      left join public.slip_gst g on g.company_id = o.company_id and g.order_id = o.id
      where o.company_id = c.company_id and o.bill_type = 'pakka'
        and (o.status = 'done' or (o.status = 'deleted' and o.deleted_from = 'done' and g.tally_no is not null))
        and (o.done_at at time zone tz)::date between p_from and p_to), '[]'::jsonb),
    -- steel returned in these days on GST slips: credit notes for the CA (9 Dec 2026)
    'returns', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'slip_no', o.slip_no, 'customer', cu.name, 'gstin', cu.gstin,
        'date', (r.created_at at time zone tz)::date, 'slip_date', (o.done_at at time zone tz)::date, 'tally_no', g.tally_no,
        'kg', r.kg, 'taxable', r.material - r.less, 'gst', r.gst, 'round_off', r.round_off, 'credit', r.credit, 'pos', g.pos,
        'cn_no', r.cn_no, 'cn_date', r.cn_date, 'reason', r.reason) order by r.created_at)
      from public.order_returns r join public.orders o on o.company_id = r.company_id and o.id = r.order_id
      join public.customers cu on cu.company_id = o.company_id and cu.id = o.customer_id
      left join public.slip_gst g on g.company_id = o.company_id and g.order_id = o.id
      where r.company_id = c.company_id and r.side = 'pakka' and r.status = 'ok'
        and (r.created_at at time zone tz)::date between p_from and p_to), '[]'::jsonb),
    -- GST slips deleted in these days after a Tally bill (finished this month or earlier)
    'cancelled', coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'slip_no', o.slip_no, 'customer', cu.name, 'gstin', cu.gstin,
        'date', (o.done_at at time zone tz)::date, 'deleted_on', (o.deleted_at at time zone tz)::date, 'reason', o.delete_reason,
        'tally_no', g.tally_no, 'tally_date', g.tally_date, 'total', o.total_amount, 'gst', o.gst_amount, 'taxable', o.base_amount + o.charges_amount, 'pos', g.pos,
        'how', g.cancel_how, 'cn_no', g.cn_no, 'cn_date', g.cn_date) order by o.deleted_at)
      from public.orders o join public.customers cu on cu.company_id = o.company_id and cu.id = o.customer_id
      join public.slip_gst g on g.company_id = o.company_id and g.order_id = o.id
      where o.company_id = c.company_id and o.bill_type = 'pakka' and o.status = 'deleted' and o.deleted_from = 'done' and g.tally_no is not null
        and (o.deleted_at at time zone tz)::date between p_from and p_to), '[]'::jsonb),
    'purchases', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'bill_no', p.bill_no, 'date', p.bill_date, 'supplier', s.name, 'gstin', s.gstin,
        'gst_status', s.gst_status, 'gst', p.gst_amount, 'freight', p.freight, 'other', p.other_charges, 'round_off', p.round_off, 'total', p.total_amount,
        'stock_effect', p.stock_effect,
        'lines', (select coalesce(jsonb_agg(jsonb_build_object('hsn', l.hsn, 'description', l.description, 'kg', l.qty_kg, 'amount', l.amount) order by l.position), '[]'::jsonb)
                  from public.purchase_lines l where l.company_id = p.company_id and l.purchase_id = p.id)) order by p.bill_date, p.created_at)
      from public.purchases p left join public.suppliers s on s.company_id = p.company_id and s.id = p.supplier_id
      where p.company_id = c.company_id and p.kind = 'bill' and p.bill_type = 'pakka' and p.status = 'saved' and p.bill_date between p_from and p_to), '[]'::jsonb),
    -- shop expenses with a GST bill (not supplier payments, not money taken home)
    'expenses', case when v_exp then coalesce((select jsonb_agg(jsonb_build_object('id', e.id, 'date', e.business_date, 'bill_no', e.bill_no, 'paid_to', e.paid_to,
        'seller_gstin', e.seller_gstin, 'category', e.category, 'amount', e.amount, 'gst_amount', e.gst_amount) order by e.business_date, e.paid_at)
      from public.expenses e where e.company_id = c.company_id and e.kind = 'expense' and e.gst_bill and e.status = 'ok'
        and e.business_date between p_from and p_to), '[]'::jsonb) end,
    -- supplier credit notes on GST bills (returns, rate differences, discounts)
    'supplier_notes', coalesce((select jsonb_agg(jsonb_build_object('id', n.id, 'date', n.note_date, 'note_no', n.note_no, 'kind', n.kind, 'amount', n.amount,
        'supplier', s.name, 'gstin', s.gstin,
        'bill', case when p.id is not null then jsonb_build_object('bill_no', p.bill_no, 'gst', p.gst_amount, 'total', p.total_amount) end) order by n.note_date, n.created_at)
      from public.supplier_notes n join public.suppliers s on s.company_id = n.company_id and s.id = n.supplier_id
      left join public.purchases p on p.company_id = n.company_id and p.id = n.purchase_id
      where n.company_id = c.company_id and n.side = 'pakka' and n.kind <> 'opening' and n.status = 'ok' and n.note_date between p_from and p_to), '[]'::jsonb),
    -- GST bills not fully paid 180 days after the bill (any month): their GST credit has to be paid back
    'unpaid180', case when v_stock then coalesce((select jsonb_agg(x order by x ->> 'date') from (
        select jsonb_build_object('id', p.id, 'bill_no', p.bill_no, 'date', p.bill_date, 'supplier', s.name, 'gst', p.gst_amount, 'total', p.total_amount,
          'left', app.purchase_left(p.id), 'days', today - p.bill_date) as x
        from public.purchases p left join public.suppliers s on s.company_id = p.company_id and s.id = p.supplier_id
        where p.company_id = c.company_id and p.kind = 'bill' and p.bill_type = 'pakka' and p.status = 'saved' and p.settled is null
          and p.stock_effect in ('stock','direct') and p.gst_amount > 0 and p.bill_date <= today - 180 and app.purchase_left(p.id) > 0
        order by p.bill_date limit 200) q), '[]'::jsonb) end,
    -- GST slips of earlier months still without a Tally bill
    'pending_before', coalesce((select jsonb_agg(x) from (
        select jsonb_build_object('id', o.id, 'slip_no', o.slip_no, 'date', (o.done_at at time zone tz)::date, 'customer', cu.name, 'total', o.total_amount) as x
        from public.orders o join public.customers cu on cu.company_id = o.company_id and cu.id = o.customer_id
        left join public.slip_gst g on g.company_id = o.company_id and g.order_id = o.id
        where o.company_id = c.company_id and o.status = 'done' and o.bill_type = 'pakka' and g.tally_no is null and (o.done_at at time zone tz)::date < p_from
        order by o.done_at limit 50) q), '[]'::jsonb),
    'sent', coalesce((select jsonb_agg(x) from (
        select jsonb_build_object('at', s.sent_at, 'how', s.how, 'by', pe.display_name, 'slips', s.slips, 'total', s.total) as x
        from public.ca_sends s left join public.people pe on pe.company_id = s.company_id and pe.id = s.sent_by
        where s.company_id = c.company_id and s.month = to_char(p_from, 'YYYY-MM') order by s.sent_at desc limit 5) q), '[]'::jsonb));
end $$;


revoke all on function public.api_return_context(uuid, uuid), public.api_return_sale(uuid, uuid, text, uuid, jsonb),
  public.api_return_cn(uuid, uuid, text, uuid, text, date), public.api_return_cancel(uuid, uuid, text, uuid, text) from public, anon, authenticated;
grant execute on function public.api_return_context(uuid, uuid), public.api_return_sale(uuid, uuid, text, uuid, jsonb),
  public.api_return_cn(uuid, uuid, text, uuid, text, date), public.api_return_cancel(uuid, uuid, text, uuid, text) to service_role;
