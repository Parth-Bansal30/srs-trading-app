// Opening data from Excel (9 Dec 2026): reading messy cells, finding the sheets, and the plan shown before saving.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  readMoney, readKg, readDate, readPhone, readShape, readFamily, guessFamily, readAccountKind,
  readOpeningBook, openingPlan, openingPayload, openingTemplate, OPENING_SHEET_NAMES,
} from '../src/index.js';

const OWNER = { settings: 1, rates: 1, new: 1, money: 1, khata: 1, kacha: 1, stock: 1 };
const codes = (row) => row.problems.map((p) => p.code);

test('money as people and Tally write it', () => {
  assert.deepEqual(readMoney('₹ 1,23,456.50'), { value: 123456.5, dc: null });
  assert.deepEqual(readMoney('12,000 Dr'), { value: 12000, dc: 'dr' });
  assert.deepEqual(readMoney('5000 Cr.'), { value: 5000, dc: 'cr' });
  assert.deepEqual(readMoney('(5,000)'), { value: -5000, dc: null });
  assert.deepEqual(readMoney('-2500'), { value: -2500, dc: null });
  assert.deepEqual(readMoney('8000/-'), { value: 8000, dc: null });
  assert.deepEqual(readMoney('Rs. 450'), { value: 450, dc: null });
  assert.deepEqual(readMoney(1500.255), { value: 1500.26, dc: null });
  assert.ok(readMoney('').empty && readMoney('-').empty && readMoney('nil').empty && readMoney(null).empty);
  assert.ok(readMoney('twelve hundred').bad && readMoney('12,000 + 500').bad);
});

test('weights, dates, phones, shapes, types', () => {
  assert.equal(readKg('1,250.5 kg').value, 1250.5);
  assert.deepEqual(readKg('5 ton'), { value: 5000, unit: 'ton' });
  assert.equal(readKg('2.5 t').value, 2500);
  assert.equal(readKg('12 quintal').value, 1200);
  assert.ok(readKg('about 5').bad);
  assert.equal(readDate('15/11/2026').value, '2026-11-15');
  assert.equal(readDate('5-1-26').value, '2026-01-05');
  assert.equal(readDate('15.11.2026').value, '2026-11-15');
  assert.equal(readDate('2026-11-15').value, '2026-11-15');
  assert.equal(readDate('1 Dec 2026').value, '2026-12-01');
  assert.equal(readDate('01-Sept-26').value, '2026-09-01');
  assert.equal(readDate('3rd November 2026').value, '2026-11-03');
  assert.equal(readDate(46346).value, '2026-11-20');           // Excel's day number
  assert.ok(readDate('31/02/2026').bad && readDate('soon').bad);
  assert.deepEqual(readPhone('+91 98100 12345'), { value: '9810012345', ok: true, many: false });
  assert.equal(readPhone(9810012345).value, '9810012345');
  assert.equal(readPhone('09810012345').value, '9810012345');
  assert.deepEqual(readPhone('98100 12345 / 97111 22222'), { value: '9810012345', ok: true, many: true });
  assert.equal(readPhone('011-2345678').ok, false);
  assert.equal(readShape('Gol').value, 'round');
  assert.equal(readShape('पट्टी').value, 'flat');
  assert.equal(readShape('mixed').value, null);
  assert.ok(readShape('triangle').bad);
  assert.equal(readFamily('SS').value, 'stainless');
  assert.equal(readFamily('mild steel').value, 'carbon');
  assert.equal(guessFamily('EN8'), 'carbon');
  assert.equal(guessFamily('EN24'), 'alloy');
  assert.equal(guessFamily('SS304'), 'stainless');
  assert.equal(guessFamily('D2'), 'tool');
  assert.deepEqual(readAccountKind('', 'SBI current'), { value: 'bank', guessed: true });
  assert.deepEqual(readAccountKind('', 'Galla'), { value: 'cash', guessed: true });
  assert.equal(readAccountKind('Overdraft', 'PNB').value, 'od');
  assert.ok(readAccountKind('', 'Ramesh').empty);
});

// a file the way a shop really fills it: a title above the headers, blank rows, a total row, Hindi words, Dr / Cr
const messy = () => [
  { name: 'Sheet1', rows: [
    ['SRS khata — 30 Nov'],
    [],
    ['Sr', 'Party name', 'Mobile', 'GST no', 'GST bill', 'No bill', 'Since'],
    [1, 'Sharma Engg. Works', '98100 12345', '', '25,000 Dr', '8000', '15/10/2026'],
    [2, 'Gupta Traders', 9711122222, '', '', '5,000 Cr', ''],
    ['', '', '', '', '', '', ''],
    [3, 'Bansal Tools', '+91 99990 11111', '07AAACE1234F1Z8', '12000', '', '01-11-2026'],
    ['', 'Total', '', '', '37,000', '3,000', ''],
  ] },
  { name: 'Godown', rows: [
    ['Grade', 'Shape', 'Weight', 'Rate paid'],
    ['en8', 'gol', '1,250 kg', '₹68/kg'],
    ['EN24', 'Round', '2 ton', 92],
  ] },
];

test('finds the sheets by their headers, skips the title, blank and total rows', () => {
  const b = readOpeningBook(messy());
  assert.equal(b.sections.customers.sheet, 'Sheet1');
  assert.equal(b.sections.customers.header, 3);
  assert.deepEqual(b.sections.customers.rows.map((r) => r.n), [4, 5, 7]);
  assert.equal(b.sections.customers.total.n, 8);
  assert.equal(b.sections.stock.sheet, 'Godown');
  assert.equal(b.sections.stock.rows.length, 2);
});

const existing = () => ({
  today: '2026-12-01',
  materials: [
    { id: 'm-en8', code: 'EN8', family: 'carbon', active: true, hsn: '7214', sell_rate: 92, cut_rate: 0.4 },
    { id: 'm-old', code: 'C45', family: 'carbon', active: false, hsn: null, sell_rate: 80, cut_rate: 0.3 },
  ],
  customers: [
    { id: 'c-gupta', name: 'Gupta Traders', phone: '9711122222', active: true, entries: 0 },
    { id: 'c-used', name: 'Verma Steel', phone: '9000000001', active: true, entries: 3 },
    { id: 'c-joined', name: 'Bansal Tools', phone: null, active: true, joined: true, entries: 1 },
  ],
  suppliers: [{ id: 's-1', name: 'Ludhiana Rolling Mills', gstin: null, active: true, openings: ['pakka'] }],
  accounts: [{ id: 'a-cash', name: 'Cash', kind: 'cash', is_drawer: true, hidden: false, known: false, balance: 0 }],
  stock: [],
  stock_imported: null,
});

test('the plan: new, added to, left out; totals checked; advance with us', () => {
  const plan = openingPlan({ book: readOpeningBook(messy()), existing: existing(), asOf: '2026-12-01', perms: OWNER });
  const cu = plan.sections.customers;
  const [sharma, gupta, bansal] = cu.rows;
  assert.equal(sharma.action, 'new');
  assert.deepEqual([sharma.v.pakka, sharma.v.kacha, sharma.v.since, sharma.v.phone], [25000, 8000, '2026-10-15', '9810012345']);
  assert.equal(gupta.action, 'add');                 // in the app with no entries: the balance is added to it
  assert.equal(gupta.v.kacha, -5000);                // 5,000 Cr = money with us
  assert.ok(codes(gupta).includes('exists_add'));
  assert.equal(bansal.action, 'new');                // the joined copy in the app does not count
  assert.equal(bansal.v.gstin, '07AAACE1234F1Z8');
  assert.ok(cu.problems.some((p) => p.code === 'total_ok' && p.p.col === 'pakka'));
  assert.ok(cu.problems.some((p) => p.code === 'total_ok' && p.p.col === 'kacha'));   // 8,000 − 5,000
  assert.deepEqual([cu.sums.new, cu.sums.add, cu.sums.pakka, cu.sums.kacha, cu.sums.kacha_minus], [2, 1, 37000, 8000, 5000]);
  const st = plan.sections.stock.rows;
  assert.equal(st[0].v.material_id, 'm-en8');
  assert.equal(st[0].v.hsn, '7214');                 // from the grade
  assert.ok(codes(st[1]).includes('grade_unknown')); // EN24 is not in the app or the sheet
  assert.equal(st[1].v.kg, 2000);
  assert.equal(plan.ok, false);
  assert.equal(plan.errors, 1);
});

test('what stops a save, row by row', () => {
  const book = readOpeningBook([
    { name: 'Customers', rows: [
      ['Customer name', 'Phone', 'GST no.', 'Old balance – GST bill ₹', 'Old balance – No bill ₹', 'Due since (date)'],
      ['Verma Steel', '', '', '4000', '', ''],                    // in the app with slips → not added
      ['Sharma Engineering', '', '07AAACE1234F1Z9', '100', '', ''], // GST no. typing mistake
      ['Sharma Engg.', '', '', '100', '', ''],                      // the same name twice
      ['Kapoor', '9810012345', '', 'lots', '', ''],                 // unreadable amount
      ['Malik', '', '', '200', '', '05/12/2026'],                   // after the "as on" day
      ['', '', '', '300', '', ''],                                  // no name
      ['Verma Steels Pvt Ltd', '', '', '', '700', ''],              // the same as row 2 once cleaned
      ['Vermaa Steel Co', '', '', '', '700', ''],                   // looks like Verma Steel in the app
    ] },
  ]);
  const plan = openingPlan({ book, existing: existing(), asOf: '2026-12-01', perms: OWNER });
  const rows = plan.sections.customers.rows;
  assert.equal(rows[0].action, 'skip'); assert.ok(codes(rows[0]).includes('exists_used'));
  assert.ok(codes(rows[1]).includes('gstin_bad'));
  assert.ok(codes(rows[2]).includes('dup_name'));
  assert.ok(codes(rows[3]).includes('amount_bad'));
  assert.ok(codes(rows[4]).includes('date_after'));
  assert.ok(codes(rows[5]).includes('name_missing'));
  assert.ok(codes(rows[6]).includes('dup_name'));
  assert.equal(rows[7].action, 'new'); assert.ok(codes(rows[7]).includes('similar'));
  // the same phone: the same customer only when the name is nearly the same too
  const ph = openingPlan({ book: readOpeningBook([{ name: 'Customers', rows: [['Customer name', 'Phone', 'Old balance – GST bill ₹'],
    ['Gupta Trading Co', '97111 22222', '500'], ['Ramesh Bhatia', '9000000001', '700']] }]), existing: existing(), asOf: '2026-12-01', perms: OWNER });
  assert.deepEqual(ph.sections.customers.rows.map((r) => [r.action, r.v.customer_id || null, codes(r).includes('phone_in_app')]),
    [['add', 'c-gupta', false], ['new', null, true]]);
  assert.equal(plan.ok, false);
  // no-bill balances need the no-bill permission
  const staff = openingPlan({ book: readOpeningBook(messy()), existing: existing(), asOf: '2026-12-01', perms: { ...OWNER, kacha: 0 } });
  assert.ok(codes(staff.sections.customers.rows[0]).includes('no_kacha_perm'));
  assert.ok(staff.sections.stock.problems.some((p) => p.code === 'no_perm' && p.p.perm === 'kacha'));   // opening stock is a no-bill entry
  const notOwner = openingPlan({ book: readOpeningBook(messy()), existing: existing(), asOf: '2026-12-01', perms: { ...OWNER, settings: 0 } });
  assert.ok(notOwner.problems.some((p) => p.code === 'no_perm' && p.p.perm === 'settings'));
});

test('one balance column without its side is refused, never guessed', () => {
  const book = readOpeningBook([{ name: 'Sundry Debtors', rows: [['Particulars', 'Closing Balance'], ['Sharma Engg', '25,000 Dr']] }]);
  const plan = openingPlan({ book, existing: existing(), asOf: '2026-12-01', perms: OWNER });
  assert.ok(plan.sections.customers.problems.some((p) => p.code === 'bal_side_unclear' && p.p.col === 'Closing Balance'));
  assert.equal(plan.ok, false);
});

test('grades, suppliers, stock and money', () => {
  const book = readOpeningBook([
    { name: 'Grades & rates', rows: [
      ['Grade', 'Type', 'Rate ₹ per kg', 'Cutting ₹ per sq inch', 'HSN code'],
      ['EN8', '', '95', '0.40', ''], ['en 24', '', '120', '0.5', '7228'], ['C45', 'Carbon', '82', '', ''], ['EN8', '', '96', '', ''],
      ['D2', 'die', '0', '', ''],
    ] },
    { name: 'Suppliers', rows: [
      ['Supplier name', 'GST no.', 'We owe – GST bill ₹', 'We owe – No bill ₹', 'Credit days'],
      ['Ludhiana Rolling Mills', '', '1,50,000', '20000', '30'],
      ['Jindal Steel', '', '', '-15000', '45'],
    ] },
    { name: 'Stock', rows: [['Grade', 'Shape', 'Weight kg', 'Rate paid ₹ per kg'], ['EN24', 'Round', '800', '96'], ['c-45', 'square', '300', '70']] },
    { name: 'Money', rows: [
      ['Account name', 'Kind', 'Balance today ₹', 'Account no.', 'OD / CC limit ₹'],
      ['Galla', '', '42,500', '', ''], ['SBI current', 'Bank', '1,85,400 Cr', '4417', ''], ['PNB OD', 'OD', '3,20,000 Dr', '', '5,00,000'],
      ['HDFC CC', 'CC', '-1,00,000', '', ''], ['Cash 2', 'Cash', '100', '', ''],
    ] },
  ]);
  const plan = openingPlan({ book, existing: existing(), asOf: '2026-12-01', perms: OWNER });
  const g = plan.sections.rates.rows;
  assert.equal(g[0].action, 'rate'); assert.ok(codes(g[0]).includes('rate_change'));
  assert.equal(g[1].action, 'new'); assert.equal(g[1].v.code, 'EN 24'); assert.equal(g[1].v.family, 'alloy'); assert.ok(codes(g[1]).includes('type_guessed'));
  assert.equal(plan.sections.stock.rows[0].v.code, 'EN 24');                            // "EN 24" in the stock sheet = the new grade
  assert.equal(g[2].action, 'back');
  assert.ok(codes(g[3]).includes('dup_row'));
  assert.ok(codes(g[4]).includes('rate_zero'));
  const s = plan.sections.suppliers.rows;
  assert.equal(s[0].action, 'add'); assert.ok(codes(s[0]).includes('exists_opening'));    // the GST-bill opening is already in the app
  assert.deepEqual([s[1].action, s[1].v.kacha, s[1].v.days], ['new', -15000, 45]);
  const st = plan.sections.stock.rows;
  assert.equal(st[0].v.material_id, null); assert.deepEqual(codes(st[0]), []);           // EN 24 comes from the grades sheet
  assert.deepEqual([st[1].v.material_id, st[1].v.code], ['m-old', 'C45']);
  const m = plan.sections.money.rows;
  assert.deepEqual([m[0].action, m[0].v.account_id, m[0].v.balance], ['set', 'a-cash', 42500]);
  assert.ok(codes(m[0]).includes('kind_guessed') && codes(m[0]).includes('is_drawer'));
  assert.deepEqual([m[1].action, m[1].v.balance, m[1].v.number], ['new', 185400, '4417']);
  assert.deepEqual([m[2].v.kind, m[2].v.credit_kind, m[2].v.balance, m[2].v.credit_limit], ['bank', 'od', -320000, 500000]);
  assert.ok(codes(m[3]).includes('limit_missing'));                                     // a new CC account needs its limit
  assert.ok(codes(m[4]).includes('two_cash'));
  // a CC account already in the app, left as it was in the template (no balance, no limit): nothing to fix
  const again = openingPlan({ book: readOpeningBook([{ name: 'Money', rows: [['Account name', 'Kind', 'Balance today ₹', 'Account no.', 'OD / CC limit ₹'], ['HDFC CC', 'CC', '', '', ''], ['HDFC CC2', 'CC', '-5000', '', '']] }]),
    existing: { ...existing(), accounts: [...existing().accounts, { id: 'a-cc', name: 'HDFC CC', kind: 'bank', credit_kind: 'cc', credit_limit: 200000, known: true, balance: -1000 },
      { id: 'a-cc2', name: 'HDFC CC2', kind: 'bank', credit_kind: 'cc', credit_limit: 300000, known: true, balance: -1000 }] }, asOf: '2026-12-01', perms: OWNER });
  assert.deepEqual(again.sections.money.rows.map((r) => [r.action, r.v.credit_limit, codes(r).includes('limit_missing')]), [['skip', 200000, false], ['set', 300000, false]]);
  const pay = openingPayload({ ...plan, sections: { ...plan.sections, money: { rows: m.slice(0, 3) } } });
  assert.deepEqual(pay.money.map((x) => x.action), ['set', 'new', 'new']);
  assert.deepEqual(pay.suppliers.map((x) => [x.action, x.openings]), [['add', [{ side: 'kacha', direction: 'owe', amount: 20000 }]], ['new', [{ side: 'kacha', direction: 'credit', amount: 15000 }]]]);
  assert.deepEqual(pay.rates.map((x) => x.code), ['EN8', 'EN 24', 'C45']);
});

test('stock is brought in once; the as-on day must be real', () => {
  const book = readOpeningBook([{ name: 'Stock', rows: [['Grade', 'Weight kg', 'Rate paid'], ['EN8', '100', '60']] }]);
  const twice = openingPlan({ book, existing: { ...existing(), stock_imported: { at: '2026-12-01T03:00:00Z' } }, asOf: '2026-12-01', perms: OWNER });
  assert.ok(twice.sections.stock.problems.some((p) => p.code === 'stock_twice'));
  const future = openingPlan({ book, existing: existing(), asOf: '2026-12-02', perms: OWNER });
  assert.ok(future.problems.some((p) => p.code === 'as_on_bad'));
  const old = openingPlan({ book, existing: existing(), asOf: '2026-08-01', perms: OWNER });
  assert.ok(old.problems.some((p) => p.code === 'as_on_old'));
  const ok = openingPlan({ book, existing: existing(), asOf: '2026-12-01', perms: OWNER });
  assert.equal(ok.ok, true);
  assert.deepEqual(openingPayload(ok).stock, [{ code: 'EN8', material_id: 'm-en8', shape: null, kg: 100, rate: 60, hsn: '7214', label: null }]);
});

test('the template reads back as every section, with the grades and accounts filled in', () => {
  const t = openingTemplate({ materials: existing().materials, accounts: existing().accounts, shop: 'Test Steel' });
  assert.deepEqual(t.map((s) => s.name), ['Read me', ...Object.values(OPENING_SHEET_NAMES).filter((n) => n !== 'Money'), 'Money']);
  const book = readOpeningBook(t);
  assert.deepEqual(Object.keys(book.sections).sort(), ['customers', 'money', 'rates', 'stock', 'suppliers']);
  assert.deepEqual(book.sections.rates.rows.map((r) => r.cells.grade), ['EN8']);   // only active grades
  assert.equal(book.sections.money.rows[0].cells.name, 'Cash');
  const plan = openingPlan({ book, existing: existing(), asOf: '2026-12-01', perms: OWNER });
  assert.equal(plan.errors, 0);
  assert.equal(plan.todo, 0);                        // nothing changed yet: nothing to save
  assert.equal(plan.ok, false);
});

test('a big customer list is checked quickly', () => {
  const ex = existing();
  ex.customers = Array.from({ length: 3000 }, (_, i) => ({ id: `c${i}`, name: `Customer ${i} Steel Works`, phone: `9${String(i).padStart(9, '0')}`, active: true, entries: 1 }));
  const rows = [['Customer name', 'Phone', 'Old balance – GST bill ₹']];
  for (let i = 0; i < 2500; i++) rows.push([`New Party ${i} Engineering`, '', String(1000 + i)]);
  const t0 = Date.now();
  const plan = openingPlan({ book: readOpeningBook([{ name: 'Customers', rows }]), existing: ex, asOf: '2026-12-01', perms: OWNER });
  assert.equal(plan.sections.customers.sums.new, 2500);
  assert.ok(Date.now() - t0 < 4000, `took ${Date.now() - t0} ms`);
});
