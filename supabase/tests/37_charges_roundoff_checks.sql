-- @fixtures fixtures business
-- 9 Dec 2026 (owner walkthrough, section A): transport / loading charges and the rupee round-off on a finished slip,
-- settling a balance (discount, owners only, never money in), and the owner checks raised when a slip is finished — a
-- rate more than ₹1/kg below the list (or the customer's own rate) by someone who is not an owner, steel sold without stock.
create function pg_temp.err(q text) returns text language plpgsql as $$
declare st text;
begin
  execute q;
  return 'ok';
exception when others then
  get stacked diagnostics st = returned_sqlstate;
  return st;
end $$;
create function pg_temp.expect(q text, want text, why text) returns void language plpgsql as $$
declare got text := pg_temp.err(q);
begin
  if got <> want then raise exception 'TEST FAILED (%): expected %, got %', why, want, got; end if;
end $$;
create function pg_temp.check(ok boolean, why text) returns void language plpgsql as $$
begin
  if ok is not true then raise exception 'TEST FAILED: %', why; end if;
end $$;

-- one EN8 round item at p_rate, typed by p_by (optionally from a stock item), accepted and weighed at p_kg
create function pg_temp.weighed(p_by uuid, p_cust uuid, p_rate numeric, p_kg numeric, p_stock uuid default null) returns uuid language plpgsql as $$
declare o uuid; it uuid;
begin
  o := (public.api_create_order(p_by, gen_random_uuid(), 'h', p_cust, '{"min_inch":1}', jsonb_build_array(jsonb_build_object(
        'material_id', 'a1000000-0000-0000-0000-000000000001', 'grade_code', 'EN8', 'shape', 'round', 'unit', 'mm', 'dims', jsonb_build_array('32'),
        'sell_rate', p_rate, 'cut_rate', 0, 'density', 7850, 'stock_item_id', p_stock,
        'lengths', jsonb_build_array(jsonb_build_object('len', '1000', 'pcs', 1)))), true) ->> 'order_id')::uuid;
  select id into it from public.order_items where order_id = o;
  perform public.api_record_weights('aaaaaaa1-0000-0000-0000-000000000000', gen_random_uuid(), 'h', o,
    jsonb_build_array(jsonb_build_object('item_id', it, 'weight', p_kg)), '[]', true);
  return o;
end $$;

-- what the api sends when finishing (totals from @srs/core); p_extra overrides any key
create function pg_temp.fin(o uuid, p_bill text, t jsonb, p_extra jsonb default '{}') returns jsonb language plpgsql as $$
begin
  return jsonb_build_object('bill', p_bill, 'gst_pct', 18, 'kacha_pct', 10, 'round_total', true, 'pay_mode', 'later', 'paid_now', 0,
    'in_khata', true, 'charges', '[]'::jsonb,
    'basis', jsonb_build_object('advance', 0, 'weights', (select jsonb_object_agg(i.id, i.actual_weight) from public.order_items i where i.order_id = o)),
    'totals', t) || p_extra;
end $$;

do $$
declare
  co uuid := '11111111-1111-1111-1111-111111111111';
  owner uuid := 'aaaaaaa1-0000-0000-0000-000000000000';
  sales uuid := 'aaaaaaa3-0000-0000-0000-000000000000';
  acct uuid := 'aaaaaaa4-0000-0000-0000-000000000000';
  sharma uuid := 'a2000000-0000-0000-0000-000000000001';
  rana uuid := 'a2000000-0000-0000-0000-000000000002';
  en8 uuid := 'a1000000-0000-0000-0000-000000000001';
  o uuid; o2 uuid; o3 uuid; r jsonb; d jsonb; pid uuid; si uuid; n int;
  chg jsonb := '[{"kind":"transport","amount":300},{"kind":"loading","amount":50.5}]';
  -- 100 kg × ₹70 = 7,000 · charges 350.50 · GST 18% on 7,350.50 = 1,323.09 · 8,673.59 → 8,674 (round-off +0.41)
  tot jsonb := '{"weight":100,"base":7000,"material":7000,"cutting":0,"charges":350.5,"gst":1323.09,"round_off":0.41,"total":8674}';
begin
  update public.people set perms = perms || '{"delete":true,"settings":true}'::jsonb where id = owner;

  -- ---------- a) the setting: rounding is on unless the owner turns it off ----------
  perform pg_temp.check((select round_total from public.company_settings where company_id = co), 'rounding is on by default');
  r := public.api_change_settings(owner, gen_random_uuid(), 'h', '{"round_total": false}');
  perform pg_temp.check(not (r ->> 'round_total')::boolean, 'turned off');
  r := public.api_change_settings(owner, gen_random_uuid(), 'h', '{"round_total": true}');
  perform pg_temp.check((r ->> 'round_total')::boolean, 'turned on again');

  -- ---------- b) a GST slip with transport + loading, rounded ----------
  o := pg_temp.weighed(sales, sharma, 70, 100);
  r := public.api_finalize_order(sales, gen_random_uuid(), 'h', o, pg_temp.fin(o, 'pakka', tot, jsonb_build_object('charges', chg)));
  perform pg_temp.check((select charges_amount = 350.5 and round_off = 0.41 and total_amount = 8674 and jsonb_array_length(charges) = 2
                           and charges -> 1 ->> 'kind' = 'loading' from public.orders where id = o), 'charges and round-off kept on the slip');
  d := public.api_slip_data(owner, o);
  perform pg_temp.check((d -> 'order' ->> 'charges_amount')::numeric = 350.5 and (d -> 'order' ->> 'round_off')::numeric = 0.41
                         and jsonb_array_length(d -> 'order' -> 'charges') = 2, 'the customer''s slip gets the charges: ' || (d -> 'order')::text);

  -- what does not add up is refused (each try on a fresh weighed slip, nothing saved)
  o2 := pg_temp.weighed(owner, sharma, 75, 100);
  perform pg_temp.expect(format($q$select public.api_finalize_order(%L, gen_random_uuid(), 'h', %L, %L)$q$, owner, o2,
    pg_temp.fin(o2, 'pakka', tot, '{"round_total": false}')), '40001', 'the rounding setting changed while finishing');
  perform pg_temp.expect(format($q$select public.api_finalize_order(%L, gen_random_uuid(), 'h', %L, %L)$q$, owner, o2,
    pg_temp.fin(o2, 'pakka', tot, '{"charges": [{"kind":"transport","amount":300}]}')), '22023', 'charges that do not add up');
  perform pg_temp.expect(format($q$select public.api_finalize_order(%L, gen_random_uuid(), 'h', %L, %L)$q$, owner, o2,
    pg_temp.fin(o2, 'pakka', tot, '{"charges": [{"kind":"other","amount":300},{"kind":"loading","amount":50.5}]}')), '22023', 'an "other" charge needs its name');
  perform pg_temp.expect(format($q$select public.api_finalize_order(%L, gen_random_uuid(), 'h', %L, %L)$q$, owner, o2,
    pg_temp.fin(o2, 'pakka', tot, '{"charges": [{"kind":"tip","amount":350.5}]}')), '22023', 'an unknown charge');
  perform pg_temp.expect(format($q$select public.api_finalize_order(%L, gen_random_uuid(), 'h', %L, %L)$q$, owner, o2,
    pg_temp.fin(o2, 'pakka', tot || '{"total": 8675}', jsonb_build_object('charges', chg))), '23514', 'the parts must add up to the total');
  perform pg_temp.expect(format($q$select public.api_finalize_order(%L, gen_random_uuid(), 'h', %L, %L)$q$, owner, o2,
    pg_temp.fin(o2, 'pakka', tot || '{"round_off": 0.6, "total": 8674.19}', jsonb_build_object('charges', chg))), '23514', 'never more than 50 paise');
  -- rounding off: no round-off allowed; the exact total is kept
  perform public.api_change_settings(owner, gen_random_uuid(), 'h', '{"round_total": false}');
  perform pg_temp.expect(format($q$select public.api_finalize_order(%L, gen_random_uuid(), 'h', %L, %L)$q$, owner, o2,
    pg_temp.fin(o2, 'pakka', tot, jsonb_build_object('charges', chg, 'round_total', false))), '22023', 'a round-off when the shop does not round');
  r := public.api_finalize_order(owner, gen_random_uuid(), 'h', o2, pg_temp.fin(o2, 'pakka',
    '{"weight":100,"base":7500,"material":7500,"cutting":0,"charges":0,"gst":1350,"round_off":0,"total":8850}', '{"round_total": false}'));
  perform pg_temp.check((select round_off = 0 and charges_amount = 0 and total_amount = 8850 from public.orders where id = o2), 'no rounding, no charges');
  perform public.api_change_settings(owner, gen_random_uuid(), 'h', '{"round_total": true}');
  -- old slips are untouched and still add up
  perform pg_temp.check((select count(*) from public.orders where company_id = co and status = 'done' and charges_amount = 0 and round_off = 0) >= 2, 'old slips as they were');

  -- ---------- d) owner checks: Sales typed ₹70 for EN8 (list ₹75) → a card, ₹500 less on 100 kg ----------
  select data into d from public.review_items where company_id = co and kind = 'rate_below_list' and ref_id = o;
  perform pg_temp.check(d is not null and (d ->> 'less')::numeric = 500 and d ->> 'by' = 'Sales A (no kacha)'
                        and (d -> 'items' -> 0 ->> 'list')::numeric = 75 and (d -> 'items' -> 0 ->> 'rate')::numeric = 70, 'rate card: ' || coalesce(d::text, 'none'));
  perform pg_temp.check((select side = 'pakka' and customer_id = sharma from public.review_items where kind = 'rate_below_list' and ref_id = o), 'card on the slip''s side');
  perform pg_temp.check(not exists (select 1 from public.review_items where kind = 'rate_below_list' and ref_id = o2), 'the owner''s own rate is not a card');
  perform pg_temp.check(not exists (select 1 from public.review_items where company_id = co and kind = 'sold_no_stock'), 'a shop with no stock at all gets no stock cards');
  -- only ₹0.50 below: no card; Rana's own rate is ₹72 → ₹71 is fine, ₹70.50 is a card against ₹72
  o3 := pg_temp.weighed(sales, sharma, 74.5, 10);
  perform public.api_finalize_order(sales, gen_random_uuid(), 'h', o3, pg_temp.fin(o3, 'pakka',
    '{"weight":10,"base":745,"material":745,"cutting":0,"charges":0,"gst":134.1,"round_off":-0.1,"total":879}'));
  perform pg_temp.check(not exists (select 1 from public.review_items where kind = 'rate_below_list' and ref_id = o3), '50 paise below is not a card');
  o3 := pg_temp.weighed(sales, rana, 71, 10);
  perform public.api_finalize_order(sales, gen_random_uuid(), 'h', o3, pg_temp.fin(o3, 'pakka',
    '{"weight":10,"base":710,"material":710,"cutting":0,"charges":0,"gst":127.8,"round_off":0.2,"total":838}'));
  perform pg_temp.check(not exists (select 1 from public.review_items where kind = 'rate_below_list' and ref_id = o3), '₹1 below the customer''s own rate is not a card');
  o3 := pg_temp.weighed(sales, rana, 70.5, 10);
  perform public.api_finalize_order(sales, gen_random_uuid(), 'h', o3, pg_temp.fin(o3, 'pakka',
    '{"weight":10,"base":705,"material":705,"cutting":0,"charges":0,"gst":126.9,"round_off":0.1,"total":832}'));
  select data into d from public.review_items where kind = 'rate_below_list' and ref_id = o3;
  perform pg_temp.check((d -> 'items' -> 0 ->> 'list')::numeric = 72 and (d ->> 'less')::numeric = 15, 'measured against the customer''s own rate: ' || coalesce(d::text, 'none'));
  -- the salesperson can't close his own rate card; the owner can
  select id into pid from public.review_items where kind = 'rate_below_list' and ref_id = o;
  perform pg_temp.expect(format($q$select public.api_review_answer(%L, gen_random_uuid(), 'h', %L, 'done', 'ok')$q$, sales, pid), '42501', 'sales closing a rate card');
  perform public.api_review_answer(owner, gen_random_uuid(), 'h', pid, 'done', 'Old customer, allowed');

  -- once the shop keeps stock: steel sold that came from no stock is a card; steel from stock is not
  insert into public.stock_items (company_id, material_id, shape, rate, cost) values (co, en8, 'round', 60, 61) returning id into si;
  o3 := pg_temp.weighed(owner, sharma, 75, 10);
  perform public.api_finalize_order(owner, gen_random_uuid(), 'h', o3, pg_temp.fin(o3, 'kacha',
    '{"weight":10,"base":750,"material":825,"cutting":0,"charges":0,"gst":0,"round_off":0,"total":825}'));
  select data into d from public.review_items where kind = 'sold_no_stock' and ref_id = o3;
  perform pg_temp.check(d -> 'items' -> 0 ->> 'grade' = 'EN8' and (d -> 'items' -> 0 ->> 'kg')::numeric = 10, 'sold without stock: ' || coalesce(d::text, 'none'));
  perform pg_temp.check((select side from public.review_items where kind = 'sold_no_stock' and ref_id = o3) = 'kacha', 'a no-bill card is a no-bill card');
  o3 := pg_temp.weighed(owner, sharma, 75, 10, si);
  perform public.api_finalize_order(owner, gen_random_uuid(), 'h', o3, pg_temp.fin(o3, 'pakka',
    '{"weight":10,"base":750,"material":750,"cutting":0,"charges":0,"gst":135,"round_off":0,"total":885}'));
  perform pg_temp.check(not exists (select 1 from public.review_items where kind = 'sold_no_stock' and ref_id = o3), 'from stock: no card');

  -- ---------- c) settle a balance (discount): owners only, never more than what is left, never money in ----------
  perform pg_temp.expect(format($q$select public.api_settle_balance(%L, gen_random_uuid(), 'h', %L, %L, null, 74, 'small balance')$q$, sales, sharma, o),
    '42501', 'sales giving a discount');
  perform pg_temp.expect(format($q$select public.api_settle_balance(%L, gen_random_uuid(), 'h', %L, %L, null, 74, 'x')$q$, acct, sharma, o),
    '42501', 'accounts giving a discount');
  perform pg_temp.expect(format($q$select public.api_settle_balance(%L, gen_random_uuid(), 'h', %L, %L, null, 74, ' ')$q$, owner, sharma, o),
    '22023', 'a discount needs its reason');
  perform pg_temp.expect(format($q$select public.api_settle_balance(%L, gen_random_uuid(), 'h', %L, %L, null, 8674.01, 'x')$q$, owner, sharma, o),
    '22023', 'more than what is left on the slip');
  perform pg_temp.expect(format($q$select public.api_settle_balance(%L, gen_random_uuid(), 'h', %L, %L, null, 10, 'x')$q$, owner, rana, o),
    '22023', 'a slip of another customer');
  perform pg_temp.expect(format($q$select public.api_settle_balance(%L, gen_random_uuid(), 'h', %L, %L, null, 10, 'x')$q$, owner, sharma,
    'a3000000-0000-0000-0000-000000000003'), '23001', 'an estimate cannot be settled');
  perform pg_temp.expect(format($q$select public.api_settle_balance(%L, gen_random_uuid(), 'h', %L, null, 'both', 10, 'x')$q$, owner, sharma), '22023', 'which account');
  r := public.api_settle_balance(owner, gen_random_uuid(), 'h', sharma, o, null, 74, 'Small balance left, settled');
  pid := (r ->> 'payment_id')::uuid;
  perform pg_temp.check((select kind = 'discount' and mode = 'Adjust' and order_id = o and side is null and amount = 74 from public.payments where id = pid),
    'a discount on the slip');
  perform pg_temp.check(not exists (select 1 from public.payment_parts where payment_id = pid), 'no money moved');
  perform pg_temp.check((r ->> 'side') = 'pakka', 'on the slip''s side');
  r := public.api_settle_balance(owner, gen_random_uuid(), 'h', sharma, o, null, 74, 'Another small one');
  perform pg_temp.check(not exists (select 1 from public.review_items where kind = 'twin_payment' and ref_id = (r ->> 'payment_id')::uuid),
    'two equal discounts are not "paid twice?"');
  r := public.api_settle_balance(owner, gen_random_uuid(), 'h', rana, null, 'kacha', 20, 'Old small balance');
  perform pg_temp.check((select kind = 'discount' and order_id is null and side = 'kacha' from public.payments where id = (r ->> 'payment_id')::uuid), 'on a khata side');
  -- never in money in / the cash count
  perform pg_temp.check(not exists (select 1 from jsonb_array_elements(public.api_day_book(owner, current_date - 1, current_date + 1, current_date - 3, current_date - 2) -> 'money_in') m
                                     where m ->> 'kind' = 'discount'), 'a discount is never money in');
  -- a wrong discount is cancelled like any payment; the cancel keeps its mode (Adjust)
  r := public.api_reverse_payment(owner, gen_random_uuid(), 'h', pid, 'Wrong slip');
  perform pg_temp.check((select mode = 'Adjust' and amount = -74 from public.payments where id = (r ->> 'reversal_id')::uuid), 'cancelled, no money');
  perform pg_temp.expect(format($q$insert into public.payments (company_id, customer_id, order_id, amount, mode, kind, reverses_payment_id, created_by)
    select company_id, customer_id, order_id, -amount, 'Cash', 'reversal', id, created_by from public.payments where order_id = %L and kind = 'discount'
      and not exists (select 1 from public.payments x where x.reverses_payment_id = payments.id) limit 1$q$, o), '23514', 'a cancel must keep the mode');
  perform pg_temp.expect(format($q$insert into public.payments (company_id, customer_id, order_id, amount, mode, kind, created_by)
    values (%L, %L, 'a3000000-0000-0000-0000-000000000004', 5, 'Adjust', 'discount', %L)$q$, co, rana, owner), '23514', 'no discount on an open slip');
  perform pg_temp.expect(format($q$insert into public.payments (company_id, customer_id, amount, mode, kind, side, created_by)
    values (%L, %L, 5, 'Cash', 'discount', 'pakka', %L)$q$, co, rana, owner), '23514', 'a discount is never cash');
end $$;
