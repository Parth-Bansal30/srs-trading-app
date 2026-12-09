-- Undo 20261209090000_opening_import: no opening data from Excel; payments, old balances and their guards as they were
-- (6 Nov 2026). Refused once opening data has been brought in on this database (its entries are permanent records).
do $$
begin
  if exists (select 1 from public.opening_imports) then
    raise exception 'Opening data has been brought in on this database — this undo would lose it.';
  end if;
end $$;

drop function if exists public.api_opening_undo(uuid, uuid, text, uuid, text);
drop function if exists public.api_opening_imports(uuid);
drop function if exists app.opening_blockers(uuid, uuid);
drop function if exists public.api_opening_import(uuid, uuid, text, jsonb);
drop function if exists public.api_opening_context(uuid);

alter table public.payments drop constraint if exists payments_opening_rule, drop constraint if exists payments_import_fk,
  drop constraint payments_adjust_rule,
  add constraint payments_adjust_rule check ((mode = 'Adjust') = (kind in ('transfer','join') or from_payment_id is not null or (kind = 'reversal' and join_id is not null))),
  drop constraint payments_kind_check,
  add constraint payments_kind_check check (kind in ('advance','pickup','khata','reversal','refund','transfer','join'));
drop index if exists public.payments_import_idx;
alter table public.payments drop column if exists import_id;
drop index if exists public.old_dues_import_idx;
alter table public.old_dues drop constraint if exists old_dues_import_fk, drop column if exists import_id;
drop table if exists public.opening_imports;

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

create or replace function app.payment_twin_check() returns trigger
language plpgsql security definer set search_path = '' as $$
declare t record; tz text; fact jsonb;
begin
  if current_setting('app.no_twin', true) = 'on' or new.kind = 'join' then return null; end if;
  select timezone into tz from public.companies where id = new.company_id;
  for t in select p.*, pe.display_name as by_name from public.payments p left join public.people pe on pe.company_id = p.company_id and pe.id = p.created_by
            where p.company_id = new.company_id and p.customer_id = new.customer_id and p.id <> new.id and p.kind not in ('reversal', 'join')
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
