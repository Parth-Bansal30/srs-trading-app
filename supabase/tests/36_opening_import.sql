-- @fixtures fixtures business
-- 9 Dec 2026: opening data from Excel (made-up data). Everything is saved together: a new grade and a changed rate,
-- new customers with old balances on both sides and money with us, suppliers with what we owe / what they owe us,
-- opening stock, the cash drawer and a new OD account. Money with us is never money in (day book, cash). Its entries
-- belong to the import (no one else can write or reverse them). Stock comes in once. The undo puts everything back with
-- opposite entries — and is refused once something was built on top, naming what.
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

do $$
declare
  co uuid := '11111111-1111-1111-1111-111111111111';
  owner uuid := 'aaaaaaa1-0000-0000-0000-000000000000';
  acct uuid := 'aaaaaaa4-0000-0000-0000-000000000000';
  en8 uuid := 'a1000000-0000-0000-0000-000000000001';
  en24 uuid := 'a1000000-0000-0000-0000-000000000002';
  rana uuid := 'a2000000-0000-0000-0000-000000000002';
  drawer uuid; today date; r jsonb; ctx jsonb; imp uuid; imp2 uuid; im public.opening_imports; en31 uuid; kapoor uuid; malik uuid; jindal uuid;
  od uuid; credit uuid; due uuid; k jsonb; n int; v numeric; bl jsonb;
begin
  update public.people set perms = perms || '{"stock":true,"expenses":true,"settings":true,"rates":true}'::jsonb where id = owner;
  update public.people set perms = perms || '{"money":true,"khata":true}'::jsonb where id = acct;
  today := (now() at time zone 'Asia/Kolkata')::date;
  select id into drawer from public.money_accounts where company_id = co and is_drawer;

  -- ---------- 1. what the app has (for the plan) ----------
  ctx := public.api_opening_context(owner);
  perform pg_temp.check(ctx ->> 'today' = today::text, 'today in the shop''s time');
  perform pg_temp.check(jsonb_array_length(ctx -> 'materials') >= 2 and (select (m ->> 'sell_rate')::numeric from jsonb_array_elements(ctx -> 'materials') m where m ->> 'code' = 'EN24') = 95, 'grades with today''s rate');
  perform pg_temp.check((select (cu ->> 'entries')::int from jsonb_array_elements(ctx -> 'customers') cu where cu ->> 'id' = rana::text) > 0, 'Rana has entries');
  perform pg_temp.check(ctx -> 'stock_imported' = 'null'::jsonb, 'no stock brought in yet');
  perform pg_temp.expect(format('select public.api_opening_context(%L)', acct), '42501', 'only the owner');

  -- ---------- 2. bring it all in ----------
  r := public.api_opening_import(owner, gen_random_uuid(), 'h', jsonb_build_object('as_on', today, 'file_name', 'opening.xlsx',
    'summary', jsonb_build_object('customers', 3),
    'rates', jsonb_build_array(
      jsonb_build_object('action', 'new', 'code', 'en31', 'family', 'alloy', 'sell', 140, 'cut', 0.6, 'hsn', '7228'),
      jsonb_build_object('action', 'rate', 'material_id', en24, 'code', 'EN24', 'family', 'alloy', 'sell', 100, 'cut', 4, 'hsn', '7228', 'hsn_change', true)),
    'customers', jsonb_build_array(
      jsonb_build_object('action', 'new', 'name', 'Kapoor Engineering', 'phone', '9810012345', 'gstin', '07AAACE1234F1Z8',
        'dues', jsonb_build_array(jsonb_build_object('side', 'pakka', 'amount', 25000, 'date', today - 40, 'ref', 'B-512'),
                                  jsonb_build_object('side', 'kacha', 'amount', 8000, 'date', today)),
        'credits', '[]'::jsonb),
      jsonb_build_object('action', 'new', 'name', 'Malik Tools', 'dues', '[]'::jsonb,
        'credits', jsonb_build_array(jsonb_build_object('side', 'kacha', 'amount', 5000)))),
    'suppliers', jsonb_build_array(
      jsonb_build_object('action', 'new', 'name', 'Jindal Rolling', 'gstin', null, 'city', 'Ludhiana', 'credit_days', 30,
        'openings', jsonb_build_array(jsonb_build_object('side', 'pakka', 'direction', 'owe', 'amount', 150000),
                                      jsonb_build_object('side', 'kacha', 'direction', 'credit', 'amount', 15000)))),
    'stock', jsonb_build_array(
      jsonb_build_object('code', 'EN8', 'material_id', en8, 'shape', 'round', 'kg', 1250, 'rate', 68, 'hsn', '7214', 'label', 'Godown A'),
      jsonb_build_object('code', 'EN 31', 'material_id', null, 'shape', null, 'kg', 400.5, 'rate', 120, 'hsn', '7228')),
    'money', jsonb_build_array(
      jsonb_build_object('action', 'set', 'account_id', drawer, 'name', 'Galla', 'kind', 'cash', 'balance', 42500),
      jsonb_build_object('action', 'new', 'name', 'PNB OD', 'kind', 'bank', 'owner', 'firm', 'number', '4417', 'credit_kind', 'od',
        'credit_limit', 500000, 'balance', -320000))));
  imp := (r ->> 'import_id')::uuid;
  perform pg_temp.check((r #>> '{counts,customers_new}')::int = 2 and (r #>> '{counts,stock_bills}')::int = 1, 'counts: ' || r::text);
  select * into im from public.opening_imports where id = imp;
  perform pg_temp.check(im.status = 'ok' and im.file_name = 'opening.xlsx' and im.created_by = owner, 'the import is remembered');

  -- grades and rates
  select id into en31 from public.materials where company_id = co and code = 'EN31';
  perform pg_temp.check(en31 is not null and (select sell_rate from public.current_material_rates where material_id = en31) = 140, 'new grade EN31 at ₹140');
  perform pg_temp.check((select sell_rate from public.current_material_rates where material_id = en24) = 100, 'EN24 rate now ₹100');
  perform pg_temp.check((select hsn from public.materials where id = en24) = '7228', 'EN24 HSN set');
  -- customers, old balances, money with us
  select id into kapoor from public.customers where company_id = co and name = 'Kapoor Engineering';
  select id into malik from public.customers where company_id = co and name = 'Malik Tools';
  perform pg_temp.check((select gstin from public.customers where id = kapoor) = '07AAACE1234F1Z8', 'GST no. kept');
  perform pg_temp.check((select sum(amount) from public.old_dues where customer_id = kapoor and import_id = imp) = 33000, 'Kapoor owes ₹33,000');
  perform pg_temp.check((select ref from public.old_dues where customer_id = kapoor and side = 'pakka') = 'B-512'
                        and (select due_date from public.old_dues where customer_id = kapoor and side = 'pakka') = today - 40, 'old slip no. and date kept');
  select id into credit from public.payments where customer_id = malik and kind = 'opening';
  perform pg_temp.check((select mode = 'Adjust' and side = 'kacha' and amount = 5000 and import_id = imp and order_id is null from public.payments where id = credit), 'Malik has ₹5,000 with us');
  k := public.api_khata_data(owner, malik);
  perform pg_temp.check(jsonb_array_length(k -> 'payments') = 1 and k #>> '{payments,0,kind}' = 'opening', 'the khata shows it');
  -- money with us is not money that came in
  perform pg_temp.check(not exists (select 1 from public.payment_parts where payment_id = credit), 'no money account touched');
  perform pg_temp.check(app.cash_in(co, malik, null, today - 1, today + 1) = 0, 'not cash in');
  perform pg_temp.check(not exists (select 1 from jsonb_array_elements(public.api_day_book(owner, today, today, today - 1, today - 1) -> 'money_in') x
                                    where (x ->> 'amount')::numeric = 5000), 'not in the day book''s money in');
  -- suppliers
  select id into jindal from public.suppliers where company_id = co and name = 'Jindal Rolling';
  perform pg_temp.check((select credit_days from public.suppliers where id = jindal) = 30, 'credit days kept');
  perform pg_temp.check((select count(*) from public.supplier_notes where supplier_id = jindal and kind = 'opening' and status = 'ok') = 2
                        and (select direction from public.supplier_notes where supplier_id = jindal and side = 'kacha') = 'credit', 'we owe ₹1.5 lakh; they owe us ₹15,000');
  -- stock
  perform pg_temp.check((select count(*) from public.purchases where company_id = co and kind = 'opening' and status = 'saved') = 1, 'one opening stock bill');
  perform pg_temp.check((select sum(app.stock_on_hand(s.id)) from public.stock_items s where s.material_id = en8 and s.shape = 'round' and s.rate = 68) = 1250, 'EN8 round 1,250 kg');
  perform pg_temp.check((select sum(app.stock_on_hand(s.id)) from public.stock_items s where s.material_id = en31) = 400.5, 'EN31 (written "EN 31") 400.5 kg');
  perform pg_temp.check((public.api_opening_context(owner) -> 'stock_imported') <> 'null'::jsonb, 'stock is marked as brought in');
  -- money
  perform pg_temp.check((app.account_balance(co, drawer, now()) ->> 'balance')::numeric = 42500, 'cash ₹42,500');
  select id into od from public.money_accounts where company_id = co and name = 'PNB OD';
  perform pg_temp.check((select credit_kind = 'od' and credit_limit = 500000 and number = '4417' from public.money_accounts where id = od), 'OD with its limit');
  perform pg_temp.check((app.account_balance(co, od, now()) ->> 'balance')::numeric = -320000, 'OD used ₹3.2 lakh');

  -- ---------- 3. nobody else writes or reverses the import's entries; stock comes in once ----------
  perform pg_temp.expect(format($q$insert into public.payments (company_id, customer_id, amount, mode, kind, side, import_id) values (%L, %L, 10, 'Adjust', 'opening', 'pakka', %L)$q$, co, kapoor, imp), '23514', 'only the import writes money with us');
  perform pg_temp.expect(format($q$insert into public.old_dues (company_id, customer_id, side, due_date, amount, import_id) values (%L, %L, 'pakka', %L, 10, %L)$q$, co, kapoor, today, imp), '23514', 'only the import writes its old balances');
  perform pg_temp.expect(format('select public.api_reverse_payment(%L, gen_random_uuid(), %L, %L, %L)', owner, 'h', credit, 'wrong'), '23514', 'money with us is not reversed by hand');
  perform pg_temp.expect(format($q$select public.api_opening_import(%L, gen_random_uuid(), 'h', %L)$q$, owner,
    jsonb_build_object('as_on', today, 'stock', jsonb_build_array(jsonb_build_object('code', 'EN8', 'material_id', en8, 'kg', 1, 'rate', 1)))), '23505', 'stock comes in once');
  perform pg_temp.expect(format($q$select public.api_opening_import(%L, gen_random_uuid(), 'h', %L)$q$, owner,
    jsonb_build_object('as_on', today, 'customers', jsonb_build_array(jsonb_build_object('action', 'add', 'customer_id', rana, 'name', 'Rana Tools',
      'dues', jsonb_build_array(jsonb_build_object('side', 'pakka', 'amount', 100)))))), '23001', 'a customer with entries gets no old balance from Excel');
  perform pg_temp.expect(format($q$select public.api_opening_import(%L, gen_random_uuid(), 'h', %L)$q$, owner, jsonb_build_object('as_on', today + 1, 'rates', '[]'::jsonb)), '22023', 'not a future day');
  perform pg_temp.expect(format($q$select public.api_opening_import(%L, gen_random_uuid(), 'h', %L)$q$, acct, jsonb_build_object('as_on', today)), '42501', 'staff can''t bring data in');
  -- a real payment of the same amount soon after is not "the same payment twice?"
  perform public.api_record_payment(owner, gen_random_uuid(), 'h', malik, 5000, 'Cash', 'kacha', null);
  perform pg_temp.check(not exists (select 1 from public.review_items where company_id = co and kind = 'twin_payment' and (ref_id = credit or ref2_id = credit)), 'no twin card');
  -- one old balance corrected by hand: allowed (an exact opposite entry), and the undo leaves it alone
  select id into due from public.old_dues where customer_id = kapoor and side = 'kacha' and import_id = imp;
  perform public.api_reverse_old_due(owner, gen_random_uuid(), 'h', due, 'Paid in November, missed');

  -- ---------- 4. undo: refused while something is built on top, naming it ----------
  bl := app.opening_blockers(co, imp);
  perform pg_temp.check(bl @> '[{"kind": "customer", "name": "Malik Tools"}]'::jsonb, 'Malik paid since: ' || bl::text);
  perform pg_temp.expect(format($q$select public.api_opening_undo(%L, gen_random_uuid(), 'h', %L, 'wrong file')$q$, owner, imp), '23001', 'undo refused');
  perform pg_temp.check((select jsonb_array_length(x -> 'blockers') from jsonb_array_elements(public.api_opening_imports(owner)) x where x ->> 'id' = imp::text) >= 1, 'the list says why');
  perform pg_temp.expect(format($q$select public.api_opening_undo(%L, gen_random_uuid(), 'h', %L, '')$q$, owner, imp), '22023', 'a reason is needed');
end $$;

-- the undo itself, on a fresh import with nothing built on top
do $$
declare
  co uuid := '11111111-1111-1111-1111-111111111111';
  owner uuid := 'aaaaaaa1-0000-0000-0000-000000000000';
  en8 uuid := 'a1000000-0000-0000-0000-000000000001';
  en24 uuid := 'a1000000-0000-0000-0000-000000000002';
  bank uuid; today date; r jsonb; imp uuid; im public.opening_imports; c1 uuid; c2 uuid; sup uuid; en31 uuid; nb uuid;
begin
  today := (now() at time zone 'Asia/Kolkata')::date;
  -- the earlier import (from the first block) is undone by hand first? No: it is blocked — this block uses its own data.
  -- a bank account the shop already had, with a known balance
  insert into public.money_accounts (company_id, name, kind, created_by) values (co, 'HDFC current', 'bank', owner) returning id into bank;
  perform public.api_set_balance(owner, gen_random_uuid(), 'h', bank, 50000, 'passbook');
  update public.opening_imports set status = 'undone', undone_at = now(), undone_by = owner, undo_reason = 'test: make room for stock'
    where company_id = co and status = 'ok';   -- (a test shortcut: lets this block bring stock in again)
  r := public.api_opening_import(owner, gen_random_uuid(), 'h', jsonb_build_object('as_on', today,
    'rates', jsonb_build_array(jsonb_build_object('action', 'new', 'code', 'D2', 'family', 'tool', 'sell', 300, 'cut', 1),
                               jsonb_build_object('action', 'rate', 'material_id', en8, 'code', 'EN8', 'family', 'carbon', 'sell', 81, 'cut', 3)),
    'customers', jsonb_build_array(
      jsonb_build_object('action', 'new', 'name', 'Arora Steel', 'dues', jsonb_build_array(jsonb_build_object('side', 'pakka', 'amount', 12000)), 'credits', '[]'::jsonb),
      jsonb_build_object('action', 'new', 'name', 'Sethi Works', 'dues', '[]'::jsonb, 'credits', jsonb_build_array(jsonb_build_object('side', 'pakka', 'amount', 3000)))),
    'suppliers', jsonb_build_array(jsonb_build_object('action', 'new', 'name', 'Bhushan Steel', 'openings', jsonb_build_array(jsonb_build_object('side', 'pakka', 'direction', 'owe', 'amount', 90000)))),
    'stock', jsonb_build_array(jsonb_build_object('code', 'D2', 'kg', 200, 'rate', 250)),
    'money', jsonb_build_array(jsonb_build_object('action', 'set', 'account_id', bank, 'name', 'HDFC current', 'kind', 'bank', 'balance', 61000),
                               jsonb_build_object('action', 'new', 'name', 'Kotak savings', 'kind', 'bank', 'balance', 7000))));
  imp := (r ->> 'import_id')::uuid;
  select id into c1 from public.customers where company_id = co and name = 'Arora Steel';
  select id into c2 from public.customers where company_id = co and name = 'Sethi Works';
  select id into sup from public.suppliers where company_id = co and name = 'Bhushan Steel';
  select id into en31 from public.materials where company_id = co and code = 'D2';
  select id into nb from public.money_accounts where company_id = co and name = 'Kotak savings';
  perform pg_temp.check(jsonb_array_length(app.opening_blockers(co, imp)) = 0, 'nothing built on top');
  r := public.api_opening_undo(owner, gen_random_uuid(), 'h', imp, 'Wrong file chosen');
  select * into im from public.opening_imports where id = imp;
  perform pg_temp.check(im.status = 'undone' and im.undone_by = owner and im.undo_reason = 'Wrong file chosen', 'marked undone');
  perform pg_temp.check((select sum(amount) from public.old_dues where customer_id = c1) = 0, 'Arora''s old balance reversed');
  perform pg_temp.check((select sum(amount) from public.payments where customer_id = c2) = 0, 'Sethi''s money with us reversed');
  perform pg_temp.check(not (select active from public.customers where id = c1) and not (select active from public.customers where id = c2), 'customers hidden');
  perform pg_temp.check((select status from public.supplier_notes where supplier_id = sup) = 'cancelled' and not (select active from public.suppliers where id = sup), 'supplier opening cancelled, supplier hidden');
  perform pg_temp.check((select coalesce(sum(app.stock_on_hand(s.id)), 0) from public.stock_items s where s.material_id = en31) = 0, 'stock back out');
  perform pg_temp.check(not (select active from public.materials where id = en31), 'D2 hidden');
  -- (the rate put back starts from the undo; in this one test transaction "now" has not moved on, so read the history)
  perform pg_temp.check((select sell_rate from public.material_rates where material_id = en8 and note = 'Opening data undone') = 75, 'EN8 back to ₹75');
  perform pg_temp.check((app.account_balance(co, bank, now()) ->> 'balance')::numeric = 50000, 'HDFC back to ₹50,000');
  perform pg_temp.check((select hidden from public.money_accounts where id = nb), 'Kotak (made by the import) hidden');
  perform pg_temp.check(jsonb_array_length(r -> 'kept_balances') = 0, 'nothing kept: every balance had a "before" or was new');
  perform pg_temp.expect(format($q$select public.api_opening_undo(%L, gen_random_uuid(), 'h', %L, 'again')$q$, owner, imp), '23001', 'undone once');
  perform pg_temp.expect(format('delete from public.opening_imports where id = %L', imp), '23001', 'never deleted');
end $$;
