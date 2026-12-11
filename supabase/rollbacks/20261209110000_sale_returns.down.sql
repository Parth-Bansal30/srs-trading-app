-- Undo 20261209110000_sale_returns: no returns of steel — every function as it was after 20261209100000. Refused once a return
-- has been recorded on this database (returns are permanent records).
do $$
begin
  if exists (select 1 from public.order_returns) then
    raise exception 'Returns of steel exist on this database — this undo would lose them.';
  end if;
end $$;

drop function if exists public.api_return_cancel(uuid, uuid, text, uuid, text);
drop function if exists public.api_return_cn(uuid, uuid, text, uuid, text, date);
drop function if exists public.api_return_sale(uuid, uuid, text, uuid, jsonb);
drop function if exists public.api_return_context(uuid, uuid);
delete from public.review_items where kind = 'sale_return';

alter table public.stock_moves drop constraint stock_moves_sale_return_link, drop constraint stock_moves_sale_return_fk,
  drop constraint stock_moves_sale_link,
  add constraint stock_moves_sale_link check ((kind in ('sale','sale_undo')) = (order_item_id is not null and order_id is not null)),
  drop constraint stock_moves_sign,
  add constraint stock_moves_sign check (kind = 'adjust' or (kind in ('purchase','sale_undo','return_undo')) = (qty_kg > 0)),
  drop constraint stock_moves_kind_check,
  add constraint stock_moves_kind_check check (kind in ('purchase','purchase_undo','sale','sale_undo','adjust','scrap','return_out','return_undo'));
alter table public.stock_moves drop column return_id;
alter table public.order_returns drop constraint order_returns_payment_fk;
drop index if exists public.payments_return_idx;
alter table public.payments drop constraint payments_return_rule, drop constraint payments_return_fk,
  drop constraint payments_adjust_rule,
  add constraint payments_adjust_rule check (kind = 'reversal'
    or (mode = 'Adjust') = (kind in ('transfer','join','opening','discount') or from_payment_id is not null)),
  drop constraint payments_kind_check,
  add constraint payments_kind_check check (kind in ('advance','pickup','khata','reversal','refund','transfer','join','opening','discount'));
alter table public.payments drop column return_id;
drop table public.order_returns;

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
  if current_setting('app.no_twin', true) = 'on' or new.kind in ('join', 'opening', 'discount') then return null; end if;
  select timezone into tz from public.companies where id = new.company_id;
  for t in select p.*, pe.display_name as by_name from public.payments p left join public.people pe on pe.company_id = p.company_id and pe.id = p.created_by
            where p.company_id = new.company_id and p.customer_id = new.customer_id and p.id <> new.id and p.kind not in ('reversal', 'join', 'opening', 'discount')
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
  if r.kind in ('cash_exception', 'cash_limit', 'maybe_same_customer', 'paid_twice', 'rate_below_list') then perform app.require(c, 'settings'); end if;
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

