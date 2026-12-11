-- @fixtures fixtures business
-- 9 Dec 2026 (owner walkthrough A3): steel brought back after a slip is finished. Credit in the khata at the slip's own
-- rate (GST on a GST bill, no-bill % on a no-bill slip, less what the shop keeps back, rounded), the kg back in the stock
-- it came from, a To check card (GST: the CA's credit note; or made by someone who is not an owner), the credit note no.,
-- and an owner cancelling a wrong return. Every number is checked again in the database; the credit is never money in.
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
-- one EN8 round item at p_rate from stock p_stock, accepted and weighed at p_kg (by the owner)
create function pg_temp.weighed(p_cust uuid, p_rate numeric, p_kg numeric, p_stock uuid) returns uuid language plpgsql as $$
declare o uuid; it uuid;
begin
  o := (public.api_create_order('aaaaaaa1-0000-0000-0000-000000000000', gen_random_uuid(), 'h', p_cust, '{"min_inch":1}', jsonb_build_array(jsonb_build_object(
        'material_id', 'a1000000-0000-0000-0000-000000000001', 'grade_code', 'EN8', 'shape', 'round', 'unit', 'mm', 'dims', jsonb_build_array('32'),
        'sell_rate', p_rate, 'cut_rate', 0, 'density', 7850, 'stock_item_id', p_stock,
        'lengths', jsonb_build_array(jsonb_build_object('len', '1000', 'pcs', 1)))), true) ->> 'order_id')::uuid;
  select id into it from public.order_items where order_id = o;
  perform public.api_record_weights('aaaaaaa1-0000-0000-0000-000000000000', gen_random_uuid(), 'h', o,
    jsonb_build_array(jsonb_build_object('item_id', it, 'weight', p_kg)), '[]', true);
  return o;
end $$;
-- what the api sends for a return (from @srs/core returnCalc)
create function pg_temp.ret(p_item uuid, p_kg numeric, p_value numeric, p_mat numeric, p_less numeric, p_gst numeric, p_roff numeric, p_credit numeric,
                            p_back numeric, p_reason text default 'Wrong size') returns jsonb language sql as $$
  select jsonb_build_object('lines', jsonb_build_array(jsonb_build_object('item_id', p_item, 'kg', p_kg, 'value', p_value)), 'kg', p_kg,
    'material', p_mat, 'less', p_less, 'gst', p_gst, 'round_off', p_roff, 'credit', p_credit, 'reason', p_reason, 'round_total', true,
    'basis', jsonb_build_object('returned', jsonb_build_object(p_item, p_back)))
$$;

do $$
declare
  co uuid := '11111111-1111-1111-1111-111111111111';
  owner uuid := 'aaaaaaa1-0000-0000-0000-000000000000';
  sales uuid := 'aaaaaaa3-0000-0000-0000-000000000000';
  acct uuid := 'aaaaaaa4-0000-0000-0000-000000000000';
  sharma uuid := 'a2000000-0000-0000-0000-000000000001';
  rana uuid := 'a2000000-0000-0000-0000-000000000002';
  en8 uuid := 'a1000000-0000-0000-0000-000000000001';
  si uuid; o uuid; o2 uuid; it uuid; it2 uuid; r jsonb; rid uuid; rid2 uuid; pid uuid; d jsonb; n numeric;
begin
  update public.people set perms = perms || '{"delete":true,"stock":true,"settings":true}'::jsonb where id = owner;
  insert into public.stock_items (company_id, material_id, shape, rate, cost) values (co, en8, 'round', 60, 61) returning id into si;
  insert into public.stock_moves (company_id, stock_item_id, kind, qty_kg, created_by) values (co, si, 'adjust', 500, owner);

  -- a GST slip: 100 kg × ₹75 = 7,500 + GST 1,350 = 8,850, paid in full at pickup (not in the khata)
  o := pg_temp.weighed(sharma, 75, 100, si);
  select id into it from public.order_items where order_id = o;
  perform pg_temp.check(app.stock_on_hand(si) = 400, 'weighing took 100 kg from stock');
  perform public.api_finalize_order(owner, gen_random_uuid(), 'h', o, jsonb_build_object('bill', 'pakka', 'gst_pct', 18, 'kacha_pct', 10, 'round_total', true,
    'pay_mode', 'now', 'paid_now', 8850, 'pay_method', 'Cash', 'in_khata', false, 'charges', '[]'::jsonb,
    'basis', jsonb_build_object('advance', 0, 'weights', jsonb_build_object(it, 100)),
    'totals', '{"weight":100,"base":7500,"material":7500,"cutting":0,"charges":0,"gst":1350,"round_off":0,"total":8850}'::jsonb));
  r := public.api_return_context(acct, o);
  perform pg_temp.check((r -> 'items' -> 0 ->> 'returned')::numeric = 0 and (r -> 'items' -> 0 ->> 'kg')::numeric = 100
    and (r ->> 'round_total')::boolean and r -> 'order' ->> 'bill' = 'pakka', 'return context: ' || r::text);
  perform pg_temp.expect(format($q$select public.api_return_context(%L, %L)$q$, sales, o), '42501', 'sales has no khata');

  -- what doesn't add up is refused
  perform pg_temp.expect(format($q$select public.api_return_sale(%L, gen_random_uuid(), 'h', %L, %L)$q$, sales, o, pg_temp.ret(it, 20, 1500, 1500, 0, 270, 0, 1770, 0)),
    '42501', 'sales returning steel');
  perform pg_temp.expect(format($q$select public.api_return_sale(%L, gen_random_uuid(), 'h', %L, %L)$q$, acct, o, pg_temp.ret(it, 101, 7575, 7575, 0, 1363.5, 0, 8938.5, 0)),
    '22023', 'more than was sold');
  perform pg_temp.expect(format($q$select public.api_return_sale(%L, gen_random_uuid(), 'h', %L, %L)$q$, acct, o, pg_temp.ret(it, 20, 1400, 1400, 0, 252, 0, 1652, 0)),
    '22023', 'not at the slip''s rate');
  perform pg_temp.expect(format($q$select public.api_return_sale(%L, gen_random_uuid(), 'h', %L, %L)$q$, acct, o, pg_temp.ret(it, 20, 1500, 1500, 0, 0, 0, 1500, 0)),
    '22023', 'GST left off a GST slip');
  perform pg_temp.expect(format($q$select public.api_return_sale(%L, gen_random_uuid(), 'h', %L, %L)$q$, acct, o, pg_temp.ret(it, 20, 1500, 1500, 0, 270, 0, 1771, 0)),
    '23514', 'the credit must add up');
  perform pg_temp.expect(format($q$select public.api_return_sale(%L, gen_random_uuid(), 'h', %L, %L)$q$, acct, o, pg_temp.ret(it, 20, 1500, 1500, 0, 270, 0, 1770, 0, ' ')),
    '22023', 'a reason is needed');
  perform pg_temp.expect(format($q$select public.api_return_sale(%L, gen_random_uuid(), 'h', %L, %L)$q$, acct, 'a3000000-0000-0000-0000-000000000004',
    pg_temp.ret(it, 1, 75, 75, 0, 13.5, 0, 88.5, 0)), '23001', 'an open slip has nothing to return');

  -- ---------- 20 kg back, by Accounts (not an owner) ----------
  r := public.api_return_sale(acct, gen_random_uuid(), 'h', o, pg_temp.ret(it, 20, 1500, 1500, 0, 270, 0, 1770, 0));
  rid := (r ->> 'return_id')::uuid;
  perform pg_temp.check((r ->> 'needs_cn')::boolean and (r ->> 'credit')::numeric = 1770, 'saved: ' || r::text);
  perform pg_temp.check((select kind = 'return' and mode = 'Adjust' and amount = 1770 and order_id = o and side is null and return_id = rid
                         from public.payments where id = (select payment_id from public.order_returns where id = rid)), 'a khata credit on the slip');
  perform pg_temp.check(not exists (select 1 from public.payment_parts pp join public.payments p on p.id = pp.payment_id where p.return_id = rid), 'no money moved');
  perform pg_temp.check((select in_khata from public.orders where id = o), 'the slip goes into the khata (its credit counts there)');
  perform pg_temp.check(app.stock_on_hand(si) = 420, 'the 20 kg are back in stock');
  perform pg_temp.check((select level = 'important' and side = 'pakka' and (data ->> 'needs_cn')::boolean and data ->> 'by' = 'Accounts A'
                         from public.review_items where kind = 'sale_return' and ref_id = rid), 'a card for the credit note');
  -- the same again with the old basis: something changed meanwhile
  perform pg_temp.expect(format($q$select public.api_return_sale(%L, gen_random_uuid(), 'h', %L, %L)$q$, acct, o, pg_temp.ret(it, 10, 750, 750, 0, 135, 0, 885, 0)),
    '40001', 'returned meanwhile');
  perform pg_temp.expect(format($q$select public.api_return_sale(%L, gen_random_uuid(), 'h', %L, %L)$q$, acct, o, pg_temp.ret(it, 80.001, 6000.08, 6000.08, 0, 1080.01, 0, 7080.09, 20)),
    '22023', 'never more than what is left (80 kg)');
  r := public.api_return_context(owner, o);
  perform pg_temp.check((r -> 'items' -> 0 ->> 'returned')::numeric = 20, 'context knows what came back');
  -- the CA's month: a credit note to make
  d := public.api_gst_month(owner, current_date - 1, current_date + 1);
  perform pg_temp.check(jsonb_array_length(d -> 'returns') = 1 and (d -> 'returns' -> 0 ->> 'taxable')::numeric = 1500
                        and (d -> 'returns' -> 0 ->> 'credit')::numeric = 1770 and d -> 'returns' -> 0 ->> 'cn_no' is null, 'GST month: ' || (d -> 'returns')::text);
  -- the credit belongs to the return: not cancelled as a payment, not written by hand
  select payment_id into pid from public.order_returns where id = rid;
  perform pg_temp.expect(format($q$select public.api_reverse_payment(%L, gen_random_uuid(), 'h', %L, 'x')$q$, owner, pid), '23514', 'cancelling the credit as a payment');
  perform pg_temp.expect(format($q$insert into public.payments (company_id, customer_id, order_id, amount, mode, kind, return_id, created_by)
    values (%L, %L, %L, 5, 'Adjust', 'return', %L, %L)$q$, co, sharma, o, rid, owner), '23514', 'a return credit written by hand');
  perform pg_temp.expect(format($q$update public.orders set status = 'deleted', deleted_at = now(), deleted_by = %L, delete_reason = 'x', deleted_from = 'done'
    where id = %L$q$, owner, o), '23514', 'a slip with a return can''t be deleted');
  perform pg_temp.expect(format($q$delete from public.order_returns where id = %L$q$, rid), '23001', 'returns are never deleted');

  -- ---------- the credit note no. ----------
  perform public.api_return_cn(acct, gen_random_uuid(), 'h', rid, 'CN/26-27/007', current_date);
  perform pg_temp.check((select cn_no = 'CN/26-27/007' and cn_by = acct from public.order_returns where id = rid), 'credit note kept');
  perform pg_temp.check((select status = 'done' and answer like 'Credit note CN/26-27/007%' from public.review_items where kind = 'sale_return' and ref_id = rid), 'card closed by the no.');
  perform pg_temp.expect(format($q$select public.api_return_cn(%L, gen_random_uuid(), 'h', %L, 'CN-8', null)$q$, acct, rid), '42501', 'changing it is the owner''s');
  perform pg_temp.expect(format($q$select public.api_return_cancel(%L, gen_random_uuid(), 'h', %L, 'typed wrong')$q$, owner, rid), '23001', 'a credit note was made: it stays');
  perform public.api_return_cn(owner, gen_random_uuid(), 'h', rid, null, null);
  perform pg_temp.check((select status = 'open' from public.review_items where kind = 'sale_return' and ref_id = rid), 'taken off → card open again');

  -- ---------- an owner cancels the wrong return ----------
  perform pg_temp.expect(format($q$select public.api_return_cancel(%L, gen_random_uuid(), 'h', %L, 'x')$q$, acct, rid), '42501', 'only an owner cancels');
  perform pg_temp.expect(format($q$select public.api_return_cancel(%L, gen_random_uuid(), 'h', %L, ' ')$q$, owner, rid), '22023', 'a reason is needed');
  perform public.api_return_cancel(owner, gen_random_uuid(), 'h', rid, 'Typed on the wrong slip');
  perform pg_temp.check((select status = 'cancelled' and cancel_reason = 'Typed on the wrong slip' from public.order_returns where id = rid), 'cancelled');
  perform pg_temp.check((select coalesce(sum(amount), 0) from public.payments where return_id = rid) = 0, 'credit and its cancel add up to nothing');
  perform pg_temp.check((select mode from public.payments where return_id = rid and kind = 'reversal') = 'Adjust', 'the cancel is no money either');
  perform pg_temp.check(app.stock_on_hand(si) = 400, 'the 20 kg went out of stock again');
  perform pg_temp.check((select status = 'done' from public.review_items where kind = 'sale_return' and ref_id = rid), 'card closed');
  perform pg_temp.expect(format($q$select public.api_return_cancel(%L, gen_random_uuid(), 'h', %L, 'again')$q$, owner, rid), '23001', 'cancelled twice');
  perform pg_temp.expect(format($q$select public.api_return_cn(%L, gen_random_uuid(), 'h', %L, 'CN-9', null)$q$, owner, rid), '23001', 'no credit note on a cancelled return');
  r := public.api_return_context(owner, o);
  perform pg_temp.check((r -> 'items' -> 0 ->> 'returned')::numeric = 0, 'a cancelled return doesn''t count');

  -- ---------- a no-bill slip, returned by the owner: the 10% in, ₹10 kept back, rounded; the finished stock item opens again ----------
  o2 := pg_temp.weighed(rana, 75, 10, si);
  select id into it2 from public.order_items where order_id = o2;
  perform public.api_finalize_order(owner, gen_random_uuid(), 'h', o2, jsonb_build_object('bill', 'kacha', 'gst_pct', 18, 'kacha_pct', 10, 'round_total', true,
    'pay_mode', 'later', 'paid_now', 0, 'in_khata', true, 'charges', '[]'::jsonb,
    'basis', jsonb_build_object('advance', 0, 'weights', jsonb_build_object(it2, 10)),
    'totals', '{"weight":10,"base":750,"material":825,"cutting":0,"charges":0,"gst":0,"round_off":0,"total":825}'::jsonb));
  update public.stock_items set closed = true where id = si;
  -- 5 kg × 75 = 375 → +10% = 412.50, less 10 = 402.50 → 403 (+0.50)
  perform pg_temp.expect(format($q$select public.api_return_sale(%L, gen_random_uuid(), 'h', %L, %L)$q$, owner, o2, pg_temp.ret(it2, 5, 375, 375, 10, 0, 0.5, 365.5, 0)),
    '22023', 'the no-bill % left off');
  r := public.api_return_sale(owner, gen_random_uuid(), 'h', o2, pg_temp.ret(it2, 5, 375, 412.5, 10, 0, 0.5, 403, 0, 'Extra pieces'));
  rid2 := (r ->> 'return_id')::uuid;
  perform pg_temp.check((select credit = 403 and less = 10 and gst = 0 and round_off = 0.5 and side = 'kacha' from public.order_returns where id = rid2), 'no-bill return');
  perform pg_temp.check(not (select closed from public.stock_items where id = si), 'the stock item opened again');
  perform pg_temp.check(not exists (select 1 from public.review_items where kind = 'sale_return' and ref_id = rid2), 'an owner''s no-bill return needs no card');
  perform pg_temp.expect(format($q$select public.api_return_cn(%L, gen_random_uuid(), 'h', %L, 'CN-1', null)$q$, owner, rid2), '22023', 'no credit note on a no-bill slip');
  perform pg_temp.check(not exists (select 1 from public.review_items where kind = 'twin_payment' and ref_id = (select payment_id from public.order_returns where id = rid2)),
    'a return credit is never "paid twice?"');
  -- the Day book: the no-bill return (the cancelled one is gone), with its cost (back to a stock item costing ₹61/kg)
  d := public.api_day_book(owner, current_date - 1, current_date + 1, current_date - 3, current_date - 2);
  perform pg_temp.check(jsonb_array_length(d -> 'returns') = 1 and (d -> 'returns' -> 0 ->> 'credit')::numeric = 403
                        and (d -> 'returns' -> 0 ->> 'cost')::numeric = 305, 'Day book returns: ' || (d -> 'returns')::text);
  perform pg_temp.check(not exists (select 1 from jsonb_array_elements(d -> 'money_in') m where m ->> 'kind' = 'return'), 'a return is never money in');
  update public.people set perms = perms || '{"kacha":true}'::jsonb where id = acct;
  d := public.api_day_book(acct, current_date - 1, current_date + 1, current_date - 3, current_date - 2);
  perform pg_temp.check(jsonb_array_length(d -> 'returns') = 1 and (d -> 'returns' -> 0 -> 'cost') = 'null'::jsonb, 'no costs without the stock permission');
  update public.people set perms = perms - 'kacha' where id = acct;
  d := public.api_day_book(acct, current_date - 1, current_date + 1, current_date - 3, current_date - 2);
  perform pg_temp.check(jsonb_array_length(d -> 'returns') = 0, 'no-bill returns hidden without kacha');
end $$;
