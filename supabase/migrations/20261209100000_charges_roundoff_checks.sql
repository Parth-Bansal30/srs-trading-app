-- =====================================================================================
-- Owner walkthrough fixes (9 Dec 2026, claude/owner-walkthrough-dec-2026.md, section A):
--  a) Slip totals rounded to the rupee, like a Tally bill (setting "round_total", on by default). Approved by the owner
--     (docs/KNOWN-ISSUES.md #6). The round-off is kept on the slip (−0.50 … +0.50); old slips are not touched.
--  b) Transport / loading (hamali) / other charges on a slip, added at pickup: no no-bill % on them; on a GST bill they
--     carry GST like the steel. Worked out by @srs/core (orderTotals / checkCharges), checked here.
--  c) Settle a balance (discount): an owner writes off what is left — on one slip or on a khata side. No money moves
--     (mode Adjust, never money in); it is a permanent entry with the reason, cancelled like any payment.
--  d) Owner checks when a slip is finished (To check cards): a rate typed more than ₹1/kg below the list (or the
--     customer's own rate) by someone who is not an owner; steel sold that was never put into stock.
-- =====================================================================================

-- ---------- a) round slip totals ----------
alter table public.company_settings add column round_total boolean not null default true;

-- ---------- a + b) the slip keeps its charges and its round-off ----------
alter table public.orders
  add column charges jsonb not null default '[]'::jsonb
    check (jsonb_typeof(charges) = 'array' and jsonb_array_length(charges) <= 10),
  add column charges_amount numeric(12,2) not null default 0 check (charges_amount >= 0),
  add column round_off numeric(4,2) not null default 0 check (round_off between -0.5 and 0.5),
  drop constraint orders_total_adds_up,
  add constraint orders_total_adds_up
    check (total_amount is null or total_amount = material_amount + cutting_amount + charges_amount + gst_amount + round_off);

-- ---------- c) a discount is a payment kind with no money (mode Adjust) ----------
-- A reversal copies the mode of what it cancels (checked in guard_payment), so the Adjust rule now skips reversals.
alter table public.payments
  drop constraint payments_kind_check,
  add constraint payments_kind_check check (kind in ('advance','pickup','khata','reversal','refund','transfer','join','opening','discount')),
  drop constraint payments_adjust_rule,
  add constraint payments_adjust_rule check (kind = 'reversal'
    or (mode = 'Adjust') = (kind in ('transfer','join','opening','discount') or from_payment_id is not null));

-- ---------- c) payments: discounts; a reversal keeps the mode of what it cancels ----------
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


-- ---------- a) the setting ----------
create or replace function public.api_change_settings(p_caller uuid, p_key uuid, p_hash text, p_changes jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c public.people := app.caller(p_caller); prev jsonb; s public.company_settings; bad text; co jsonb := p_changes -> 'company';
begin
  perform app.require(c, 'settings');
  prev := app.idem_start(c.company_id, p_key, 'changeSettings', p_hash);
  if prev is not null then return prev; end if;
  perform set_config('app.person_id', c.id::text, true);
  select string_agg(k, ', ') into bad from jsonb_object_keys(p_changes) k
    where k not in ('gst_pct','kacha_pct','min_inch','default_unit','show_weight_on_slip','weight_warn_pct','slip_numbering',
                    'family_density','slip_header','unlock_hours','first_slip_no','ai_daily_limit','company',
                    'reminder_after_days','reminder_repeat_days','upi_id','round_total');
  if bad is not null then raise exception 'Unknown setting: %', bad using errcode = '22023'; end if;
  if p_changes ? 'first_slip_no' and exists (select 1 from public.orders where company_id = c.company_id) then
    raise exception 'The first slip number can only be set before the first order.' using errcode = '23514';
  end if;
  update public.company_settings set
      gst_pct = coalesce((p_changes ->> 'gst_pct')::numeric, gst_pct),
      kacha_pct = coalesce((p_changes ->> 'kacha_pct')::numeric, kacha_pct),
      min_inch = coalesce((p_changes ->> 'min_inch')::int, min_inch),
      default_unit = coalesce(p_changes ->> 'default_unit', default_unit),
      show_weight_on_slip = coalesce((p_changes ->> 'show_weight_on_slip')::boolean, show_weight_on_slip),
      weight_warn_pct = coalesce((p_changes ->> 'weight_warn_pct')::numeric, weight_warn_pct),
      slip_numbering = coalesce(p_changes ->> 'slip_numbering', slip_numbering),
      family_density = coalesce(p_changes -> 'family_density', family_density),
      slip_header = coalesce(p_changes -> 'slip_header', slip_header),
      unlock_hours = coalesce((p_changes ->> 'unlock_hours')::int, unlock_hours),
      first_slip_no = coalesce((p_changes ->> 'first_slip_no')::bigint, first_slip_no),
      ai_daily_limit = coalesce((p_changes ->> 'ai_daily_limit')::int, ai_daily_limit),
      round_total = coalesce((p_changes ->> 'round_total')::boolean, round_total),
      reminder_after_days = coalesce((p_changes ->> 'reminder_after_days')::int, reminder_after_days),
      reminder_repeat_days = coalesce((p_changes ->> 'reminder_repeat_days')::int, reminder_repeat_days),
      upi_id = case when p_changes ? 'upi_id' then nullif(btrim(p_changes ->> 'upi_id'), '') else upi_id end,
      updated_at = now(), updated_by = c.id
    where company_id = c.company_id returning * into s;
  if co is not null then
    update public.companies set
        name = coalesce(nullif(btrim(co ->> 'name'), ''), name),
        legal_name = case when co ? 'legal_name' then nullif(btrim(co ->> 'legal_name'), '') else legal_name end,
        gstin = case when co ? 'gstin' then nullif(upper(btrim(co ->> 'gstin')), '') else gstin end,
        phone = case when co ? 'phone' then nullif(btrim(co ->> 'phone'), '') else phone end,
        address = case when co ? 'address' then nullif(btrim(co ->> 'address'), '') else address end,
        city = case when co ? 'city' then nullif(btrim(co ->> 'city'), '') else city end
      where id = c.company_id;
  end if;
  return app.idem_done(c.company_id, p_key, to_jsonb(s));
end $$;


-- ---------- d) owner checks when a slip is finished ----------
/**
 * Two To check cards, raised once per slip:
 *  rate_below_list — an item sold more than ₹1/kg below the list rate (the customer's own rate when there is one) that
 *    was in force when the item was typed, by someone who is not an owner ("delete" permission). Who typed it comes from
 *    the audit log (the item's insert). Direct deliveries are left out (the owner sets their rate).
 *  sold_no_stock — items that came from no stock (nothing was taken off the stock), once the shop keeps stock at all.
 */
create function app.owner_checks(p_order uuid, p_by uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare o public.orders; v_items jsonb; v_less numeric; v_who uuid;
begin
  select * into o from public.orders where id = p_order;
  if o.id is null or o.status <> 'done' or o.direct_purchase_id is not null then return; end if;
  with it as (
    select i.*, a.person_id as typed_by, coalesce(a.at, o.created_at) as typed_at
    from public.order_items i
    left join lateral (select l.person_id, l.at from public.audit_log l
                       where l.company_id = i.company_id and l.entity_type = 'order_items' and l.entity_id = i.id::text and l.action = 'insert'
                       order by l.at limit 1) a on true
    where i.company_id = o.company_id and i.order_id = o.id and not i.by_weight
  ), listed as (
    select it.*, coalesce(
      (select cr.rate from public.customer_rates cr where cr.company_id = o.company_id and cr.customer_id = o.customer_id
         and cr.material_id = it.material_id and cr.effective_from <= it.typed_at order by cr.effective_from desc limit 1),
      (select r.sell_rate from public.material_rates r where r.company_id = o.company_id and r.material_id = it.material_id
         and r.effective_from <= it.typed_at order by r.effective_from desc limit 1)) as list
    from it
  )
  select jsonb_agg(jsonb_build_object('grade', l.grade_code, 'shape', l.shape, 'unit', l.unit, 'dims', to_jsonb(l.dims), 'rate', l.sell_rate,
           'list', l.list, 'kg', l.actual_weight, 'less', round((l.list - l.sell_rate) * coalesce(l.actual_weight, 0), 2)) order by l.position),
         round(sum((l.list - l.sell_rate) * coalesce(l.actual_weight, 0)), 2), (array_agg(l.typed_by order by l.position))[1]
    into v_items, v_less, v_who
    from listed l
    where l.list - l.sell_rate > 1
      and not exists (select 1 from public.people pe where pe.company_id = o.company_id and pe.id = l.typed_by
                        and coalesce((pe.perms ->> 'delete')::boolean, false));
  if v_items is not null then
    perform app.review_add(o.company_id, 'rate_below_list', o.id, null,
      jsonb_build_object('order_id', o.id, 'slip_no', o.slip_no, 'items', v_items, 'less', v_less,
        'by', (select display_name from public.people where company_id = o.company_id and id = v_who)),
      o.customer_id, null, o.bill_type, 'check', p_by);
  end if;
  if exists (select 1 from public.stock_items s where s.company_id = o.company_id) then
    select jsonb_agg(jsonb_build_object('grade', i.grade_code, 'shape', i.shape, 'unit', i.unit, 'dims', to_jsonb(i.dims), 'kg', i.actual_weight)
             order by i.position)
      into v_items
      from public.order_items i where i.company_id = o.company_id and i.order_id = o.id and i.stock_item_id is null and not i.by_weight;
    if v_items is not null then
      perform app.review_add(o.company_id, 'sold_no_stock', o.id, null, jsonb_build_object('order_id', o.id, 'slip_no', o.slip_no, 'items', v_items),
        o.customer_id, null, o.bill_type, 'check', p_by);
    end if;
  end if;
end $$;

-- ---------- a + b + d) finishing a slip ----------
-- Totals still come from @srs/core in the api (charges, GST on them, the round-off); here they are checked to add up and
-- to follow the shop's setting (the api always says whether it rounded; a caller that doesn't say is taken as not rounded,
-- so its round-off must be 0). Then the owner checks run.
create or replace function public.api_finalize_order(p_caller uuid, p_key uuid, p_hash text, p_order uuid, p_final jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c public.people := app.caller(p_caller); prev jsonb; o public.orders; s public.company_settings; paid jsonb; t jsonb := p_final -> 'totals';
  bill text := p_final ->> 'bill'; now_amt numeric := coalesce(nullif(p_final ->> 'paid_now', '')::numeric, 0);
  chg jsonb := coalesce(p_final -> 'charges', '[]'::jsonb); x jsonb; chg_sum numeric := 0;
  v_chg numeric := coalesce(nullif(t ->> 'charges', '')::numeric, 0); v_roff numeric := coalesce(nullif(t ->> 'round_off', '')::numeric, 0);
begin
  perform app.require(c, 'money');
  if bill = 'kacha' then perform app.require(c, 'kacha'); end if;
  prev := app.idem_start(c.company_id, p_key, 'finalizeOrder', p_hash);
  if prev is not null then return prev; end if;
  perform set_config('app.person_id', c.id::text, true);
  select * into o from public.orders where id = p_order and company_id = c.company_id for update;
  if o.id is null then raise exception 'Order not found.' using errcode = '22023'; end if;
  if o.status <> 'weighed' then raise exception 'Only a weighed order can be finished.' using errcode = '23001'; end if;
  select * into s from public.company_settings where company_id = c.company_id;
  paid := app.order_paid(o.id);
  if (paid ->> 'advance')::numeric <> (p_final #>> '{basis,advance}')::numeric
     or s.gst_pct <> (p_final ->> 'gst_pct')::numeric or s.kacha_pct <> (p_final ->> 'kacha_pct')::numeric
     or (p_final ? 'round_total' and s.round_total is distinct from (p_final ->> 'round_total')::boolean)
     or exists (select 1 from public.order_items i where i.order_id = o.id
                and i.actual_weight is distinct from (p_final -> 'basis' -> 'weights' ->> i.id::text)::numeric) then
    raise exception 'Something on this slip changed while finishing. Please check and try again.' using errcode = '40001';
  end if;
  -- extra charges (checked by @srs/core checkCharges in the api): a kind, an amount, a name for "other"
  if jsonb_typeof(chg) <> 'array' or jsonb_array_length(chg) > 10 then raise exception 'Check the extra charges.' using errcode = '22023'; end if;
  for x in select * from jsonb_array_elements(chg) loop
    if coalesce(x ->> 'kind', '') not in ('transport', 'loading', 'other') or coalesce((x ->> 'amount')::numeric, 0) <= 0
       or (x ->> 'kind' = 'other' and nullif(btrim(x ->> 'note'), '') is null) then
      raise exception 'Check the extra charges.' using errcode = '22023';
    end if;
    chg_sum := chg_sum + (x ->> 'amount')::numeric;
  end loop;
  if round(chg_sum, 2) <> v_chg then raise exception 'The extra charges do not add up.' using errcode = '22023'; end if;
  if not s.round_total and v_roff <> 0 then raise exception 'This shop does not round slip totals.' using errcode = '22023'; end if;
  -- same rule as @srs/core staysInKhata: in the khata unless paid exactly the bill total
  if (p_final ->> 'in_khata')::boolean is distinct from (round((paid ->> 'total')::numeric + now_amt, 2) <> (t ->> 'total')::numeric) then
    raise exception 'Khata status does not match the payment.' using errcode = '22023';
  end if;
  update public.orders set status = 'done', done_at = now(), bill_type = bill,
      gst_pct = s.gst_pct, kacha_pct = s.kacha_pct, pay_mode = p_final ->> 'pay_mode',
      in_khata = (p_final ->> 'in_khata')::boolean,
      total_weight = (t ->> 'weight')::numeric, base_amount = (t ->> 'base')::numeric,
      material_amount = (t ->> 'material')::numeric, cutting_amount = (t ->> 'cutting')::numeric,
      charges = chg, charges_amount = v_chg, round_off = v_roff,
      gst_amount = (t ->> 'gst')::numeric, total_amount = (t ->> 'total')::numeric
    where id = o.id;
  if now_amt > 0 then
    insert into public.payments (company_id, customer_id, order_id, amount, mode, kind, note, created_by)
      values (c.company_id, o.customer_id, o.id, now_amt, p_final ->> 'pay_method', 'pickup', nullif(btrim(p_final ->> 'note'), ''), c.id);
  end if;
  perform app.owner_checks(o.id, c.id);
  return app.idem_done(c.company_id, p_key, jsonb_build_object('order_id', o.id, 'slip_no', o.slip_no, 'status', 'done',
    'bill', bill, 'total', (t ->> 'total')::numeric, 'in_khata', (p_final ->> 'in_khata')::boolean, 'paid', app.order_paid(o.id)));
end $$;

-- ---------- c) settle a balance (discount), owners only ----------
/**
 * p_order: settle what is left on one finished slip (its side); else p_side: settle on the khata side (oldest slips first,
 * the usual khata rule). The api checks the amount against the khata (@srs/core); here it may never pass the slip's total.
 */
create function public.api_settle_balance(p_caller uuid, p_key uuid, p_hash text, p_customer uuid, p_order uuid, p_side text,
                                          p_amount numeric, p_note text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c public.people := app.caller(p_caller); prev jsonb; o public.orders; pid uuid; v_side text := p_side;
begin
  perform app.require(c, 'money', 'khata', 'delete');
  if nullif(btrim(p_note), '') is null then raise exception 'Write why (for example: small balance left, discount given).' using errcode = '22023'; end if;
  if p_amount is null or p_amount <= 0 or p_amount <> round(p_amount, 2) then raise exception 'Enter the amount.' using errcode = '22023'; end if;
  prev := app.idem_start(c.company_id, p_key, 'settleBalance', p_hash);
  if prev is not null then return prev; end if;
  perform set_config('app.person_id', c.id::text, true);
  if not exists (select 1 from public.customers where company_id = c.company_id and id = p_customer) then
    raise exception 'Customer not found.' using errcode = '22023';
  end if;
  if p_order is not null then
    select * into o from public.orders where company_id = c.company_id and id = p_order for update;
    if o.id is null or o.customer_id <> p_customer then raise exception 'Slip not found.' using errcode = '22023'; end if;
    if o.status <> 'done' then raise exception 'Only a finished slip can be settled.' using errcode = '23001'; end if;
    v_side := o.bill_type;
    if p_amount > o.total_amount - coalesce((select sum(p.amount) from public.payments p where p.company_id = c.company_id and p.order_id = o.id), 0) then
      raise exception 'That is more than what is left on this slip.' using errcode = '22023';
    end if;
  elsif v_side is null or v_side not in ('pakka', 'kacha') then
    raise exception 'Which account?' using errcode = '22023';
  end if;
  if v_side = 'kacha' then perform app.require(c, 'kacha'); end if;
  insert into public.payments (company_id, customer_id, order_id, amount, mode, kind, side, note, created_by, idempotency_key)
    values (c.company_id, p_customer, p_order, p_amount, 'Adjust', 'discount', case when p_order is null then v_side end,
            left(btrim(p_note), 500), c.id, p_key)
    returning id into pid;
  return app.idem_done(c.company_id, p_key, jsonb_build_object('payment_id', pid, 'amount', p_amount, 'side', v_side));
end $$;

-- ---------- d) the salesperson's own rate card is closed by an owner ----------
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


-- ---------- the customer's slip, the CA's month and the GST bills list: charges and round-off ----------
create or replace function public.api_slip_data(p_caller uuid, p_order uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare c public.people := app.caller(p_caller); o public.orders;
begin
  perform app.require(c, 'money');
  select * into o from public.orders where id = p_order and company_id = c.company_id;
  if o.id is null then raise exception 'Slip not found.' using errcode = '22023'; end if;
  if o.status <> 'done' then raise exception 'The slip is ready to send after pickup.' using errcode = '23514'; end if;
  if o.bill_type = 'kacha' then perform app.require(c, 'kacha'); end if;
  return public.api_doc_header(p_caller, o.customer_id) || jsonb_build_object(
    'order', jsonb_build_object('id', o.id, 'slip_no', o.slip_no, 'done_at', o.done_at, 'bill', o.bill_type, 'gst_pct', o.gst_pct,
      'total_weight', o.total_weight, 'material', o.material_amount, 'cutting', o.cutting_amount, 'gst', o.gst_amount, 'total', o.total_amount,
      'charges', o.charges, 'charges_amount', o.charges_amount, 'round_off', o.round_off,
      'min_inch', o.pricing_rules ->> 'min_inch'),
    -- a GST slip's place of supply and Tally bill no. (6 Nov 2026, F10)
    'gst_details', (select jsonb_build_object('pos', g.pos, 'delivery', g.delivery, 'tally_no', g.tally_no) from public.slip_gst g
                    where g.company_id = o.company_id and g.order_id = o.id and o.bill_type = 'pakka'),
    'items', coalesce((select jsonb_agg(jsonb_build_object('grade', i.grade_code, 'shape', i.shape, 'unit', i.unit, 'dims', i.dims,
        'weight', i.actual_weight, 'by_weight', i.by_weight,
        -- for each line's amount (13 Nov 2026): worked out on the server; the rates never go on the customer's slip
        'rate', i.sell_rate, 'cut_rate', i.cut_rate, 'density', i.density, 'batch', i.weigh_batch_id is not null,
        -- a direct delivery's item: the HSN of the supplier's bill line it came from (same order)
        -- the HSN saved with the slip (F10), else the stock's, the direct delivery's bill line, the grade's
        'hsn', coalesce((select nullif(x ->> 'hsn', '') from public.slip_gst g, jsonb_array_elements(g.items) x
                          where g.company_id = o.company_id and g.order_id = o.id and (x ->> 'item_id')::uuid = i.id),
                        nullif(s.hsn, ''), (select nullif(pl.hsn, '') from public.purchase_lines pl join public.orders o2 on o2.id = i.order_id
                                             where pl.purchase_id = o2.direct_purchase_id and pl.position = i.position),
                        (select m.hsn from public.materials m where m.company_id = o.company_id and m.id = i.material_id)),
        'lengths', (select coalesce(jsonb_agg(jsonb_build_object('len', l.len, 'pcs', l.pcs, 'cuts', l.cuts) order by l.position), '[]'::jsonb)
                    from public.order_item_lengths l where l.order_item_id = i.id))
        order by i.position)
      from public.order_items i left join public.stock_items s on s.id = i.stock_item_id and s.company_id = o.company_id
      where i.order_id = o.id), '[]'::jsonb),
    'payments', coalesce((select jsonb_agg(jsonb_build_object('at', p.received_at, 'amount', p.amount, 'mode', p.mode,
        'kind', coalesce(r.kind, p.kind)) order by p.received_at)
      from public.payments p left join public.payments r on r.id = p.reverses_payment_id
      where p.order_id = o.id), '[]'::jsonb));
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


create or replace function public.api_gst_bills(p_caller uuid, p_from date, p_to date) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare c public.people := app.caller(p_caller); tz text;
begin
  perform app.require(c, 'money', 'khata');
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 92 then raise exception 'Choose the month.' using errcode = '22023'; end if;
  select timezone into tz from public.companies where id = c.company_id;
  return jsonb_build_object(
    'last_tally', (select jsonb_build_object('no', g.tally_no, 'date', g.tally_date) from public.slip_gst g
                   where g.company_id = c.company_id and g.tally_no is not null order by g.tally_at desc nulls last, g.tally_no desc limit 1),
    'waiting_before', (select count(*) from public.orders o left join public.slip_gst g on g.company_id = o.company_id and g.order_id = o.id
                       where o.company_id = c.company_id and o.status = 'done' and o.bill_type = 'pakka' and g.tally_no is null
                         and (o.done_at at time zone tz)::date < p_from),
    'bills', coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'slip_no', o.slip_no, 'date', (o.done_at at time zone tz)::date, 'done_at', o.done_at,
        'customer', cu.name, 'customer_id', cu.id, 'gstin', cu.gstin, 'has_address', cu.address is not null,
        'base', o.base_amount + o.charges_amount, 'gst', o.gst_amount, 'total', o.total_amount, 'status', o.status,
        'deleted_on', case when o.status = 'deleted' then (o.deleted_at at time zone tz)::date end, 'delete_reason', o.delete_reason,
        'pos', g.pos, 'tally_no', g.tally_no, 'tally_date', g.tally_date, 'tally_total', g.tally_total, 'tally_by', pe.display_name,
        'cancel_how', g.cancel_how, 'cn_no', g.cn_no, 'cn_date', g.cn_date) order by o.done_at)
      from public.orders o join public.customers cu on cu.company_id = o.company_id and cu.id = o.customer_id
      left join public.slip_gst g on g.company_id = o.company_id and g.order_id = o.id
      left join public.people pe on pe.company_id = g.company_id and pe.id = g.tally_by
      where o.company_id = c.company_id and o.bill_type = 'pakka'
        and (o.status = 'done' or (o.status = 'deleted' and o.deleted_from = 'done' and g.tally_no is not null))
        and ((o.done_at at time zone tz)::date between p_from and p_to
             or (o.status = 'deleted' and (o.deleted_at at time zone tz)::date between p_from and p_to))), '[]'::jsonb));
end $$;


revoke all on function app.owner_checks(uuid, uuid), public.api_settle_balance(uuid, uuid, text, uuid, uuid, text, numeric, text)
  from public, anon, authenticated;
grant execute on function public.api_settle_balance(uuid, uuid, text, uuid, uuid, text, numeric, text) to service_role;
