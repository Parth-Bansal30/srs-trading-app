// Fixes from the owner walkthrough (9 Dec 2026, claude/owner-walkthrough-dec-2026.md, section A).
import test from 'node:test';
import assert from 'node:assert/strict';
import * as c from '../src/index.js';

const order = (id, slipNo, total, extra = {}) => ({ id, slipNo, cust: 'c1', status: 'done', inKhata: true, bill: 'pakka', billTotal: total, doneAt: '2026-10-20T08:00:00Z', ...extra });
const pay = (id, amt, kind, extra = {}) => ({ id, cust: 'c1', at: '2026-10-25T10:00:00Z', amt, mode: 'Cash', side: 'pakka', oid: null, kind, ...extra });
const ledger = (orders, payments) => c.customerLedger({ custId: 'c1', orders, payments, sides: ['pakka', 'kacha'] });

test('A1: the slip shows what the khata has set against it (Sharma: ₹1,000 paid into the khata)', () => {
  // slip #3: 2,218.59, ₹1,000 paid at pickup, then a ₹1,000 cheque into the khata
  const orders = [order('o3', '3', 2218.59)];
  const payments = [pay('p1', 1000, 'pickup', { oid: 'o3', side: null }), pay('p2', 1000, 'khata', { mode: 'Cheque' })];
  const l = ledger(orders, payments);
  assert.equal(l.due, 218.59);
  const s = c.slipKhataShare(l.bills, 'o3', 1000);
  assert.deepEqual(s, { due: 218.59, paid: 2000, fromKhata: 1000 });
  // the ledger's entries work the same as its bills
  assert.deepEqual(c.slipKhataShare(l.entries, 'o3', 1000), s);
});

test('A1: khata money clears the OLDEST slip first — a newer slip keeps its own balance', () => {
  const orders = [order('o1', '1', 3000, { doneAt: '2026-10-01T08:00:00Z' }), order('o2', '2', 5000, { doneAt: '2026-10-10T08:00:00Z' })];
  const payments = [pay('p1', 4000, 'khata')];
  const l = ledger(orders, payments);
  assert.deepEqual(c.slipKhataShare(l.bills, 'o1', 0), { due: 0, paid: 3000, fromKhata: 3000 });
  assert.deepEqual(c.slipKhataShare(l.bills, 'o2', 0), { due: 4000, paid: 1000, fromKhata: 1000 });
});

test('A1: a slip paid exactly at pickup is not in the khata; an overpaid slip takes nothing from it', () => {
  const l = ledger([order('o1', '1', 1000, { inKhata: false }), order('o2', '2', 500)], [pay('p1', 1000, 'pickup', { oid: 'o1' }), pay('p2', 700, 'pickup', { oid: 'o2' })]);
  assert.equal(c.slipKhataShare(l.bills, 'o1', 1000), null);
  assert.deepEqual(c.slipKhataShare(l.bills, 'o2', 700), { due: 0, paid: 500, fromKhata: 0 });
  assert.equal(c.slipKhataShare(l.bills, 'nope', 0), null);
});

// A2 / A4: transport & loading charges and the rupee round-off (owner OK 9 Dec 2026, docs/KNOWN-ISSUES.md #6)
const steel = { byWeight: true, aw: 100, rate: 25.33 };   // ₹2,533.00 of steel
const charges = [{ kind: 'transport', amount: 300 }, { kind: 'loading', amount: 50.5 }];

test('A4: charges carry GST on a GST bill, and no no-bill % on a no-bill slip', () => {
  const g = c.orderTotals({ items: [steel], charges }, 'final', { bill: 'pakka', gstPct: 18 });
  assert.deepEqual([g.base, g.chg, g.gst, g.total, g.roff], [2533, 350.5, 519.03, 3402.53, 0]);   // GST on 2,883.50
  const k = c.orderTotals({ items: [steel], charges }, 'final', { bill: 'kacha', kachaPct: 10 });
  assert.deepEqual([k.matK, k.chg, k.gst, k.total], [2786.3, 350.5, 0, 3136.8]);
  const none = c.orderTotals({ items: [steel] }, 'final', { bill: 'pakka', gstPct: 18 });
  assert.deepEqual([none.chg, none.gst, none.total], [0, 455.94, 2988.94]);
});

test('A2: round to the rupee — the way Tally rounds; never more than 50 paise either way', () => {
  const g = c.orderTotals({ items: [steel], charges }, 'final', { bill: 'pakka', gstPct: 18, roundTotal: true });
  assert.deepEqual([g.raw, g.total, g.roff], [3402.53, 3403, 0.47]);
  const k = c.orderTotals({ items: [steel], charges }, 'final', { bill: 'kacha', kachaPct: 10, roundTotal: true });
  assert.deepEqual([k.raw, k.total, k.roff], [3136.8, 3137, 0.2]);
  const down = c.orderTotals({ items: [{ byWeight: true, aw: 10, rate: 10.04 }] }, 'final', { bill: null, roundTotal: true });
  assert.deepEqual([down.total, down.roff], [100, -0.4]);
  const half = c.orderTotals({ items: [{ byWeight: true, aw: 10, rate: 10.05 }] }, 'final', { bill: null, roundTotal: true });
  assert.deepEqual([half.total, half.roff], [101, 0.5]);
  // random slips: the round-off is always within 50 paise and the parts add up to the total
  for (let i = 0; i < 2000; i++) {
    const it = { byWeight: true, aw: 1 + ((i * 37) % 997) / 7, rate: 40 + ((i * 13) % 61) / 3 };
    const ch = i % 3 ? [{ kind: 'transport', amount: (i % 500) + 0.35 }] : [];
    for (const bill of ['pakka', 'kacha', null]) {
      const T = c.orderTotals({ items: [it], charges: ch }, 'final', { bill, roundTotal: true });
      assert.ok(Math.abs(T.roff) <= 0.5 && Number.isInteger(T.total), JSON.stringify(T));
      assert.equal(c.r2(T.matK + T.cutK + T.chg + T.gst + T.roff), T.total);
    }
  }
});

test('A2: finishing with charges + round-off — paid in full means the rounded total; the slip keeps every part', () => {
  const f = c.finishCalc({ order: { items: [steel], charges }, advance: 1000, bill: 'pakka', payMode: 'now', roundTotal: true });
  assert.deepEqual([f.T.total, f.B, f.paidNow, f.due], [3403, 2403, 2403, 0]);
  assert.equal(c.staysInKhata(1000 + 2403, f.T.total), false);
  const p = c.finishCalc({ order: { items: [steel], charges }, advance: 0, bill: 'pakka', payMode: 'part', paid: 3400, roundTotal: true });
  assert.equal(p.due, 3);
});

test('A4: checking charges — empty lines dropped, an "other" charge needs its name, amounts must be real', () => {
  assert.deepEqual(c.checkCharges([{ kind: 'transport', amount: '300' }, { kind: 'loading', amount: '' }, null]),
    { ok: true, list: [{ kind: 'transport', amount: 300 }], total: 300, problem: null });
  assert.deepEqual(c.checkCharges([{ kind: 'other', amount: 40, note: ' Crane ' }]).list, [{ kind: 'other', amount: 40, note: 'Crane' }]);
  assert.equal(c.checkCharges([{ kind: 'other', amount: 40 }]).problem, 'charge_name');
  assert.equal(c.checkCharges([{ kind: 'transport', amount: -5 }]).problem, 'charge_amount');
  assert.equal(c.checkCharges([{ kind: 'tip', amount: 5 }]).problem, 'charge_kind');
  assert.equal(c.checkCharges(Array.from({ length: 11 }, () => ({ kind: 'transport', amount: 1 }))).problem, 'charge_many');
  assert.deepEqual(c.checkCharges(undefined), { ok: true, list: [], total: 0, problem: null });
});

// A3: steel returned after the slip was finished
const slipG = { bill: 'pakka', gstPct: 18, kachaPct: 10, items: [{ id: 'i1', rate: 76, kg: 100 }, { id: 'i2', rate: 95, kg: 20.5 }] };

test('A3: a return gives credit at the slip\'s own rate, GST on a GST bill, no-bill % on a no-bill slip; cutting stays', () => {
  const r = c.returnCalc({ slip: slipG, lines: [{ item_id: 'i1', kg: 20 }, { item_id: 'i2', kg: '' }] });
  assert.deepEqual([r.ok, r.kg, r.material, r.taxable, r.gst, r.credit, r.roff], [true, 20, 1520, 1520, 273.6, 1793.6, 0]);
  const k = c.returnCalc({ slip: { ...slipG, bill: 'kacha' }, lines: [{ item_id: 'i1', kg: 20 }] });
  assert.deepEqual([k.material, k.gst, k.credit], [1672, 0, 1672], '₹1,520 + 10%');
  // something kept back comes off before GST; rounded like a Tally credit note when the shop rounds
  const l = c.returnCalc({ slip: slipG, lines: [{ item_id: 'i1', kg: 20 }, { item_id: 'i2', kg: 1.25 }], less: 100, roundTotal: true });
  assert.deepEqual([l.material, l.taxable, l.gst, l.raw, l.credit, l.roff], [1638.75, 1538.75, 276.98, 1815.73, 1816, 0.27]);
});

test('A3: never more than what is left of an item; something must come back; kept back can\'t pass the steel', () => {
  const done = { ...slipG, items: [{ id: 'i1', rate: 76, kg: 100, returned: 90 }] };
  assert.deepEqual(c.returnCalc({ slip: done, lines: [{ item_id: 'i1', kg: 10.001 }] }), { ok: false, problem: 'ret_kg', item_id: 'i1', left: 10 });
  assert.equal(c.returnCalc({ slip: done, lines: [{ item_id: 'i1', kg: 10 }] }).ok, true);
  assert.equal(c.returnCalc({ slip: done, lines: [] }).problem, 'ret_none');
  assert.equal(c.returnCalc({ slip: done, lines: [{ item_id: 'x', kg: 1 }] }).problem, 'ret_item');
  assert.equal(c.returnCalc({ slip: done, lines: [{ item_id: 'i1', kg: 1 }, { item_id: 'i1', kg: 1 }] }).problem, 'ret_item');
  assert.equal(c.returnCalc({ slip: done, lines: [{ item_id: 'i1', kg: -2 }] }).problem, 'ret_kg');
  assert.equal(c.returnCalc({ slip: done, lines: [{ item_id: 'i1', kg: 1 }], less: 77 }).problem, 'ret_less');
  const back = c.returnedKg([{ status: 'ok', items: [{ item_id: 'i1', kg: 5 }] }, { status: 'cancelled', items: [{ item_id: 'i1', kg: 50 }] },
    { status: 'ok', items: [{ item_id: 'i1', kg: 2.5 }, { item_id: 'i2', kg: 1 }] }]);
  assert.deepEqual([back.get('i1'), back.get('i2')], [7.5, 1]);
});

test('A3: the CA\'s month — a GST return is a credit note: off the GST on sales, and a check until its number is typed', () => {
  const r = c.returnRow({ slip_no: 12, customer: 'Laxmi', gstin: '07AABCS1429B1ZW', date: '2026-12-09', taxable: 1520, gst: 273.6, credit: 1794, round_off: 0.4,
    pos_kind: 'local', cn_no: null });
  assert.deepEqual([r.cgst, r.sgst, r.igst, r.total, r.done, r.table], [136.8, 136.8, 0, 1794, false, 'b2b']);
  const g = c.gst3b({ sales: [{ taxable: 10000, gst: 1800, cgst: 900, sgst: 900, igst: 0 }], returns: [r] });
  assert.deepEqual([g.out_net.taxable, g.out_net.tax], [8480, 1526.4]);
  const ck = c.caChecks({ returns: [r], matchesDayBook: true });
  assert.deepEqual([ck[0].id, ck[0].tone, ck[0].n, ck[0].amount], ['return_cn', 'bad', 1, 1794]);
  assert.ok(!c.caChecks({ returns: [{ ...r, done: true }], matchesDayBook: true }).some((x) => x.id === 'return_cn'));
});

test('A3: the Day book — returns come off sales, GST and (when the cost is known) the rough profit', () => {
  const d = c.dayBookSummary({ slips: [{ id: 's1', total: 11800, gst: 1800, bill: 'pakka', cost: 8000, paid: 0, day: '2026-12-09', items: [] }],
    returns: [{ credit: 1180, gst: 180, kg: 10, cost: 800, day: '2026-12-09' }, { credit: 500, gst: 0, kg: 5, cost: null, day: '2026-12-09' }] });
  assert.deepEqual([d.sales.total, d.sales.returns, d.sales.net, d.sales.gst], [11800, 1680, 10120, 1620]);
  assert.deepEqual([d.returns.n, d.returns.kg], [2, 15]);
  assert.equal(d.profit.amount, 2000 - (1000 - 800), 'profit 2,000 less the returned steel\'s margin 200');
});
