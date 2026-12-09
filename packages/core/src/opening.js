// Opening data from Excel (9 Dec 2026): the shop's real starting point — grades and rates, customers with their old
// balances, suppliers with what we owe, steel in the godown, and cash / bank balances — read from one Excel file,
// checked row by row, shown in full before anything is saved, saved all together, and undone all together.
//
// Everything here is plain maths on rows (no Excel, no database): readOpeningBook turns the sheets' rows into typed
// rows, openingPlan compares them with what is already in the app and says what each row will do (or why it can't),
// openingPayload turns a clean plan into what the server saves. The phone shows the plan; the server works the same
// plan out again from fresh data before saving, so what was shown is what is saved.
import { r2 } from './round.js';
import { checkGstin } from './gstin.js';
import { SHAPE_IDS } from './shapes.js';
import { phone10, normName, editDistance } from './customerMatch.js';
import { cleanHsn } from './stock.js';

export const OPENING_SECTIONS = Object.freeze(['rates', 'customers', 'suppliers', 'stock', 'money']);
export const OPENING_MAX_ROWS = 5000;          // per sheet (a big Tally debtors list is ~2,000)
export const OPENING_MAX_AMOUNT = 1e9;         // ₹100 crore: anything above is a typing mistake
export const OPENING_DAYS_BACK = 92;           // the "as on" date can be up to 3 months back

// ---------- the template's columns (head = [English, Hindi]); alias = words a header may contain ----------
const C = (key, head, alias, req = false) => ({ key, head, alias, req });
export const OPENING_SPEC = Object.freeze({
  rates: {
    sheet: ['grades', 'grade', 'rates', 'rate list', 'ग्रेड', 'रेट'],
    cols: [
      C('grade', ['Grade', 'ग्रेड'], ['grade', 'ग्रेड', 'material', 'maal', 'item'], true),
      C('type', ['Type (Carbon / Alloy / Stainless / Tool)', 'प्रकार'], ['type', 'family', 'प्रकार', 'kism', 'category']),
      C('rate', ['Rate ₹ per kg', 'रेट ₹ प्रति किलो'], ['rate', 'रेट', 'bhav', 'भाव', 'price', 'sell'], true),
      C('cut', ['Cutting ₹ per sq inch', 'कटिंग ₹ प्रति वर्ग इंच'], ['cutting', 'cut', 'कटिंग']),
      C('hsn', ['HSN code', 'HSN कोड'], ['hsn']),
      C('density', ['Density kg/m³ (blank = normal)', 'घनत्व (खाली = सामान्य)'], ['density', 'घनत्व']),
    ],
  },
  customers: {
    sheet: ['customers', 'customer', 'debtors', 'sundry debtors', 'khata', 'ग्राहक', 'खाता', 'party'],
    cols: [
      C('name', ['Customer name', 'ग्राहक का नाम'], ['customer name', 'name', 'नाम', 'party', 'ledger', 'particulars', 'customer'], true),
      C('phone', ['Phone', 'फ़ोन'], ['phone', 'mobile', 'फ़ोन', 'फोन', 'मोबाइल', 'contact', 'whatsapp']),
      C('gstin', ['GST no.', 'जीएसटी नंबर'], ['gst no', 'gstin', 'gst number', 'gst num', 'जीएसटी नंबर', 'gstn']),
      C('address', ['Address', 'पता'], ['address', 'पता', 'addr']),
      C('notes', ['City / notes', 'शहर / नोट'], ['city', 'notes', 'note', 'शहर', 'नोट', 'remark']),
      C('pakka', ['Old balance – GST bill ₹', 'पिछला बाकी – जीएसटी बिल ₹'], ['gst bill', 'pakka', 'पक्का', 'जीएसटी बिल', 'with bill', 'billed']),
      C('kacha', ['Old balance – No bill ₹', 'पिछला बाकी – बिना बिल ₹'], ['no bill', 'kacha', 'kachha', 'कच्चा', 'बिना बिल', 'without bill', 'nobill']),
      C('since', ['Due since (date)', 'कब से बाकी (तारीख)'], ['since', 'due date', 'date', 'तारीख', 'कब से']),
      C('ref', ['Old slip no.', 'पुरानी पर्ची नंबर'], ['slip no', 'old slip', 'bill no', 'पर्ची', 'ref']),
    ],
  },
  suppliers: {
    sheet: ['suppliers', 'supplier', 'creditors', 'sundry creditors', 'सप्लायर', 'mill'],
    cols: [
      C('name', ['Supplier name', 'सप्लायर का नाम'], ['supplier name', 'name', 'नाम', 'party', 'ledger', 'particulars', 'supplier', 'mill'], true),
      C('gstin', ['GST no.', 'जीएसटी नंबर'], ['gst no', 'gstin', 'gst number', 'gst num', 'जीएसटी नंबर', 'gstn']),
      C('phone', ['Phone', 'फ़ोन'], ['phone', 'mobile', 'फ़ोन', 'फोन', 'मोबाइल', 'contact']),
      C('city', ['City', 'शहर'], ['city', 'शहर', 'place']),
      C('pakka', ['We owe – GST bill ₹', 'हमें देना – जीएसटी बिल ₹'], ['gst bill', 'pakka', 'पक्का', 'जीएसटी बिल', 'with bill', 'billed']),
      C('kacha', ['We owe – No bill ₹', 'हमें देना – बिना बिल ₹'], ['no bill', 'kacha', 'kachha', 'कच्चा', 'बिना बिल', 'without bill', 'nobill']),
      C('days', ['Credit days', 'उधार के दिन'], ['credit days', 'days', 'दिन', 'udhaar']),
    ],
  },
  stock: {
    sheet: ['stock', 'godown', 'स्टॉक', 'गोदाम', 'inventory'],
    cols: [
      C('grade', ['Grade', 'ग्रेड'], ['grade', 'ग्रेड', 'material', 'maal', 'item'], true),
      C('shape', ['Shape (Round / Square / Flat / Block / Hex / Plate)', 'आकार'], ['shape', 'आकार', 'type', 'section']),
      C('kg', ['Weight kg', 'वज़न किलो'], ['weight', 'kg', 'qty', 'quantity', 'वज़न', 'वजन', 'किलो'], true),
      C('rate', ['Rate paid ₹ per kg', 'ख़रीद रेट ₹ प्रति किलो'], ['rate paid', 'purchase rate', 'cost', 'rate', 'ख़रीद', 'खरीद', 'रेट'], true),
      C('hsn', ['HSN code', 'HSN कोड'], ['hsn']),
      C('label', ['Your name for it', 'आपका नाम इसके लिए'], ['your name', 'label', 'name', 'description', 'नाम']),
    ],
  },
  money: {
    sheet: ['money', 'cash', 'bank', 'accounts', 'पैसा', 'कैश', 'बैंक'],
    cols: [
      C('name', ['Account name', 'खाते का नाम'], ['account name', 'account', 'name', 'खाता', 'नाम'], true),
      C('kind', ['Kind (Cash / Bank / UPI / OD / CC / Safe / Other)', 'किस तरह का'], ['kind', 'type', 'प्रकार', 'किस तरह']),
      C('balance', ['Balance today ₹ (minus if OD/CC is used)', 'आज का बैलेंस ₹'], ['balance', 'बैलेंस', 'amount', 'राशि', 'closing']),
      C('number', ['Account no. (last 4 digits are enough)', 'खाता नंबर'], ['account no', 'number', 'a/c no', 'नंबर']),
      C('limit', ['OD / CC limit ₹', 'OD / CC लिमिट ₹'], ['limit', 'लिमिट', 'sanction']),
      C('owner', ['Firm or personal', 'फ़र्म या अपना'], ['owner', 'firm', 'personal', 'फ़र्म']),
    ],
  },
});

// a column only for one balance, with no side: refused (never guessed — a no-bill balance must never land on GST bills)
const PLAIN_BALANCE = ['balance', 'closing balance', 'closing', 'baaki', 'बाकी', 'due', 'outstanding', 'amount'];

// ---------- reading cells ----------
const clean = (s) => String(s ?? '').replace(/ /g, ' ').replace(/\s+/g, ' ').trim();
const headNorm = (s) => clean(s).toLowerCase().replace(/[₹().,:/–—_-]+/g, ' ').replace(/\s+/g, ' ').trim();
const hasWord = (text, word) => {
  const t = ` ${text} `; const w = headNorm(word);
  return w && t.includes(` ${w} `);
};
const blank = (v) => v == null || clean(v) === '' || /^[-–—]+$/.test(clean(v)) || /^(nil|na|n\/a|none)$/i.test(clean(v));

/**
 * Money as written in a sheet or by Tally: 12000 · ₹ 1,23,456.50 · 12,000 Dr · 5000 Cr · (5,000) · -5000 · 12000/-.
 * → { empty } | { value, dc: 'dr' | 'cr' | null } | { bad }  (value is never negative here unless the cell says so)
 */
export function readMoney(v) {
  if (typeof v === 'number') return Number.isFinite(v) ? { value: r2(v), dc: null } : { bad: true };
  if (blank(v)) return { empty: true };
  let s = clean(v).toLowerCase();
  let dc = null;
  const m = s.match(/\b(dr|cr)\.?$/) || s.match(/^(dr|cr)\.?\b/);
  if (m) { dc = m[1]; s = s.replace(m[0], ''); }
  s = s.replace(/₹|\brs\.?|\binr\b|\/-|\s/g, '').replace(/,/g, '');
  let neg = false;
  if (/^\(.*\)$/.test(s)) { neg = true; s = s.slice(1, -1); }
  if (s.startsWith('-')) { neg = !neg; s = s.slice(1); }
  if (!/^\d+(\.\d+)?$/.test(s)) return { bad: true };
  const n = r2(Number(s));
  return { value: neg ? -n : n, dc };
}

/** Weight: 1250 · 1,250.5 kg · 5 ton · 2.5 t · 12 quintal → kg (or { bad } / { empty }) */
export function readKg(v) {
  if (typeof v === 'number') return Number.isFinite(v) ? { value: Math.round(v * 1000) / 1000 } : { bad: true };
  if (blank(v)) return { empty: true };
  const s = clean(v).toLowerCase().replace(/,/g, '');
  const m = s.match(/^(-?\d+(?:\.\d+)?)\s*(kg|kgs|किलो|t|ton|tons|tonne|tonnes|mt|टन|q|qtl|quintal|क्विंटल)?$/);
  if (!m) return { bad: true };
  const unit = m[2] || 'kg';
  const k = /^(t|ton|tons|tonne|tonnes|mt|टन)$/.test(unit) ? 1000 : /^(q|qtl|quintal|क्विंटल)$/.test(unit) ? 100 : 1;
  return { value: Math.round(Number(m[1]) * k * 1000) / 1000, unit: k === 1 ? null : unit };
}

/** A rate per kg: 95 · ₹95/kg · 95.50 → number */
export function readRate(v) {
  if (typeof v === 'string') v = v.replace(/\/\s*(kg|किलो|sq ?in(ch)?|inch)\b\.?/i, '');
  const r = readMoney(v);
  return r.empty || r.bad ? r : { value: r.value };
}

const MONTHS = { jan: 1, feb: 2, mar: 3, apr: 4, may: 5, jun: 6, jul: 7, aug: 8, sep: 9, sept: 9, oct: 10, nov: 11, dec: 12 };
const iso = (y, m, d) => {
  if (y < 100) y += 2000;
  const t = Date.UTC(y, m - 1, d);
  const dt = new Date(t);
  if (dt.getUTCFullYear() !== y || dt.getUTCMonth() !== m - 1 || dt.getUTCDate() !== d) return null;
  return dt.toISOString().slice(0, 10);
};
/** A date as Indians write it (day first): 15/11/2026 · 15-11-26 · 15.11.2026 · 2026-11-15 · 15 Nov 2026 · Excel's day number. */
export function readDate(v) {
  if (v instanceof Date && !Number.isNaN(v.getTime())) return { value: v.toISOString().slice(0, 10) };
  if (typeof v === 'number') {
    if (v < 20000 || v > 80000) return { bad: true };
    return { value: new Date(Date.UTC(1899, 11, 30) + Math.round(v) * 86400000).toISOString().slice(0, 10) };
  }
  if (blank(v)) return { empty: true };
  const s = clean(v).toLowerCase();
  let m = s.match(/^(\d{4})-(\d{1,2})-(\d{1,2})$/);
  let d = m ? iso(+m[1], +m[2], +m[3]) : null;
  if (!d && (m = s.match(/^(\d{1,2})[/.-](\d{1,2})[/.-](\d{2}|\d{4})$/))) d = iso(+m[3], +m[2], +m[1]);
  if (!d && (m = s.match(/^(\d{1,2})(?:st|nd|rd|th)?[\s-]+([a-z]{3,9})\.?[\s,-]+(\d{2}|\d{4})$/))) {
    const mon = MONTHS[m[2]] ?? MONTHS[m[2].slice(0, 4)] ?? MONTHS[m[2].slice(0, 3)];
    if (mon) d = iso(+m[3], mon, +m[1]);
  }
  if (!d && /^\d+(\.0+)?$/.test(s)) return readDate(Number(s));
  return d ? { value: d } : { bad: true };
}

/** The last 10 digits of a mobile, or what is wrong with it. "+91 98100 12345" → 9810012345; two numbers → the first. */
export function readPhone(v) {
  if (blank(v)) return { empty: true };
  const raw = typeof v === 'number' ? String(Math.round(v)) : clean(v);
  const parts = raw.split(/[,/;|]| or |\s{2,}/i).map((x) => x.trim()).filter(Boolean);
  const first = parts[0] || raw;
  let digits = first.replace(/\D/g, '');
  if (digits.length === 12 && digits.startsWith('91')) digits = digits.slice(2);
  if (digits.length === 11 && digits.startsWith('0')) digits = digits.slice(1);
  const ok = /^[6-9]\d{9}$/.test(digits);
  return { value: ok ? digits : first.slice(0, 30), ok, many: parts.length > 1 };
}

const SHAPE_WORDS = [
  ['round', /^(round|rounds|rd|gol|गोल|rod|round bar|गोल सरिया)$/],
  ['square', /^(square|sq|squares|chokor|चौकोर|square bar)$/],
  ['flat', /^(flat|flats|patti|पट्टी|strip|flat bar)$/],
  ['block', /^(block|blocks|ब्लॉक)$/],
  ['hex', /^(hex|hexagon|hexagonal|6 kona|छह कोना)$/],
  ['plate', /^(plate|plates|sheet|प्लेट|चादर)$/],
];
/** Round / gol / गोल → 'round'; blank, "mixed", "any" → null (stock of any shape). */
export function readShape(v) {
  if (blank(v)) return { value: null };
  const s = clean(v).toLowerCase();
  if (/^(any|mixed|all|mix|सब|मिला जुला)$/.test(s)) return { value: null };
  if (SHAPE_IDS.includes(s)) return { value: s };
  const hit = SHAPE_WORDS.find(([, re]) => re.test(s));
  return hit ? { value: hit[0] } : { bad: true };
}

const FAMILY_WORDS = [
  ['carbon', /^(carbon|carbon steel|ms|mild steel|mild|कार्बन)$/],
  ['alloy', /^(alloy|alloy steel|एलॉय|अलॉय)$/],
  ['stainless', /^(stainless|ss|stainless steel|स्टेनलेस)$/],
  ['tool', /^(tool|tool steel|die|die steel|टूल)$/],
];
export function readFamily(v) {
  if (blank(v)) return { empty: true };
  const s = clean(v).toLowerCase();
  const hit = FAMILY_WORDS.find(([, re]) => re.test(s));
  return hit ? { value: hit[0] } : { bad: true };
}
/** A grade's family from its name, when the sheet leaves it blank (always shown to the person as a guess). */
export function guessFamily(code) {
  const c = String(code || '').toUpperCase().replace(/\s+/g, '');
  if (/^(SS|AISI)?(201|202|301|304|309|310|316|321|347|410|420|430|440|17-?4)/.test(c) || /^SS/.test(c)) return 'stainless';
  if (/^(D2|D3|D6|H11|H13|H21|O1|OHNS|HCHCR|M2|M35|M42|P20|S1|S7|A2|T1|HSS|DB6|1\.2379|1\.2344|1\.2510)/.test(c)) return 'tool';
  if (/^(EN(1[89]|2[0-9]|3[0-9]|4[0-9]|5[0-9])|41[34]0|43[34]0|42CRMO|SCM|SAE41|SAE43|SAE86|8620|5120|20MNCR|16MNCR|CR-?MO|NI-?CR)/.test(c)) return 'alloy';
  return 'carbon';
}

const KIND_WORDS = [
  ['cash', /^(cash|cash drawer|drawer|galla|gallah|गल्ला|नकद|कैश|cash in hand)$/],
  ['od', /^(od|overdraft|o\/d|ओडी)$/],
  ['cc', /^(cc|cash credit|c\/c|सीसी)$/],
  ['bank', /^(bank|current|savings|current account|savings account|ca|sb|बैंक)$/],
  ['upi', /^(upi|gpay|google pay|phonepe|phone pe|bhim)$/],
  ['paytm', /^(paytm)$/],
  ['wallet', /^(wallet)$/],
  ['safe', /^(safe|tijori|तिजोरी|locker)$/],
  ['other', /^(other|others|अन्य)$/],
];
const BANK_NAMES = /\b(bank|sbi|hdfc|icici|axis|pnb|bob|baroda|kotak|canara|union|idbi|yes|indusind|federal|rbl|idfc|uco|boi|central|indian|punjab|syndicate|allahabad|bandhan|au)\b/i;
/** Kind of money account from the sheet ('cash' | 'bank' | 'upi' | 'paytm' | 'wallet' | 'safe' | 'other' | 'od' | 'cc'). */
export function readAccountKind(v, name) {
  if (!blank(v)) {
    const s = clean(v).toLowerCase();
    const hit = KIND_WORDS.find(([, re]) => re.test(s));
    return hit ? { value: hit[0] } : { bad: true };
  }
  const n = clean(name).toLowerCase();
  if (/\b(od|overdraft)\b/.test(n)) return { value: 'od', guessed: true };
  if (/\b(cc|cash credit)\b/.test(n)) return { value: 'cc', guessed: true };
  if (/\b(cash|galla|drawer)\b|गल्ला|नकद|कैश/.test(n)) return { value: 'cash', guessed: true };
  if (/\b(paytm)\b/.test(n)) return { value: 'paytm', guessed: true };
  if (/\b(upi|gpay|phonepe|bhim)\b/.test(n)) return { value: 'upi', guessed: true };
  if (/\b(safe|tijori|locker)\b|तिजोरी/.test(n)) return { value: 'safe', guessed: true };
  if (BANK_NAMES.test(n)) return { value: 'bank', guessed: true };
  return { empty: true };
}

const GRADE_OK = /^[A-Z0-9][A-Z0-9 ._/-]{0,39}$/;
export const gradeCode = (v) => clean(typeof v === 'number' ? String(v) : v).toUpperCase().replace(/\s+/g, ' ');
/** "EN 24", "en-24" and "EN24" are one grade (matching only; a new grade keeps what was typed). */
export const gradeKey = (v) => gradeCode(v).replace(/[\s._/-]+/g, '');
const TOTAL_ROW = /^(total|grand total|totals|sub total|subtotal|कुल|कुल योग|योग|jod|kul)$/i;

// ---------- finding the sheets and their header rows ----------
function headerMatch(row, spec) {
  // each cell → the column whose longest alias it contains (longer = surer: "gst bill" beats "gst")
  const used = new Map();
  const plain = [];
  (row || []).forEach((cell, i) => {
    const h = headNorm(cell);
    if (!h) return;
    let best = null; let bestLen = 0;
    for (const col of spec.cols) {
      for (const a of col.alias) {
        if (hasWord(h, a) && headNorm(a).length > bestLen) { best = col; bestLen = headNorm(a).length; }
      }
    }
    if (best && (!used.has(best.key) || used.get(best.key).len < bestLen)) used.set(best.key, { i, len: bestLen });
    else if (!best && PLAIN_BALANCE.some((a) => h === headNorm(a) || hasWord(h, a))) plain.push({ i, text: clean(cell) });
  });
  const cols = Object.fromEntries([...used].map(([k, x]) => [k, x.i]));
  const req = spec.cols.filter((c) => c.req).every((c) => c.key in cols);
  return { cols, n: used.size, req, plain };
}

function findHeader(rows, spec) {
  let best = null;
  for (let r = 0; r < Math.min(rows.length, 15); r++) {
    const m = headerMatch(rows[r], spec);
    const n = m.n + m.plain.length;   // a plain "Balance" column still marks the header row (and is then refused)
    if (n >= 2 && (!best || m.req > best.req || (m.req === best.req && n > best.n + best.plain.length))) best = { ...m, row: r };
  }
  return best;
}

/**
 * The sheets of a workbook ([{ name, rows }]) → which sheet holds which section, and each section's rows as typed values.
 * → { sections: { rates: { sheet, header, rows: [{ n, cells }], total, plain }, … }, unknown: [sheet names], problems: [] }
 *   n = the row number in Excel (1-based) so the person can find it; cells = { key: raw value }.
 */
export function readOpeningBook(sheets) {
  const out = { sections: {}, unknown: [], problems: [] };
  const list = (sheets || []).filter((s) => s && Array.isArray(s.rows));
  const taken = new Set();
  const place = (sec, sh, hdr) => {
    if (out.sections[sec]) { out.problems.push({ code: 'two_sheets', level: 'warn', p: { section: sec, sheet: sh.name, used: out.sections[sec].sheet } }); return; }
    taken.add(sh); out.sections[sec] = { sheet: sh.name, hdr };
  };
  // 1) by the sheet's name, 2) by what its header row says
  for (const sh of list) {
    const nm = headNorm(sh.name);
    if (/^(read me|readme|पढ़ें|how to|help)/.test(nm)) { taken.add(sh); continue; }
    const sec = OPENING_SECTIONS.find((s) => OPENING_SPEC[s].sheet.some((a) => hasWord(nm, a) || nm === headNorm(a)));
    if (sec) { const hdr = findHeader(sh.rows, OPENING_SPEC[sec]); if (hdr) place(sec, sh, hdr); }
  }
  for (const sh of list) {
    if (taken.has(sh)) continue;
    const tries = OPENING_SECTIONS.filter((s) => !out.sections[s]).map((s) => ({ s, h: findHeader(sh.rows, OPENING_SPEC[s]) }))
      .filter((x) => x.h && x.h.req).sort((a, b) => b.h.n - a.h.n);
    if (tries[0]) place(tries[0].s, sh, tries[0].h);
    else if (sh.rows.some((r) => (r || []).some((c) => !blank(c)))) out.unknown.push(sh.name);
  }
  for (const sec of OPENING_SECTIONS) {
    const got = out.sections[sec];
    if (!got) continue;
    const sh = list.find((s) => s.name === got.sheet);
    const spec = OPENING_SPEC[sec];
    const { cols, row: hr, plain, req } = got.hdr;
    const rows = []; let total = null;
    const first = spec.cols.find((c) => c.req).key;
    for (let r = hr + 1; r < sh.rows.length && rows.length < OPENING_MAX_ROWS + 1; r++) {
      const raw = sh.rows[r] || [];
      const cells = Object.fromEntries(Object.entries(cols).map(([k, i]) => [k, raw[i] ?? '']));
      if (Object.values(cells).every(blank)) continue;
      if (TOTAL_ROW.test(clean(cells[first])) || (blank(cells[first]) && TOTAL_ROW.test(clean(raw.find((c) => !blank(c)))))) { total = { n: r + 1, cells }; continue; }
      rows.push({ n: r + 1, cells });
    }
    out.sections[sec] = { sheet: got.sheet, header: hr + 1, cols: Object.keys(cols), rows: rows.slice(0, OPENING_MAX_ROWS), total, plain, missing: req ? [] : spec.cols.filter((c) => c.req && !(c.key in cols)).map((c) => c.key) };
    if (rows.length > OPENING_MAX_ROWS) out.problems.push({ code: 'too_many_rows', level: 'error', p: { section: sec, max: OPENING_MAX_ROWS } });
  }
  return out;
}

// ---------- the plan ----------
const P = (code, level, p = {}) => ({ code, level, p });
const sideOk = (perms, side) => side !== 'kacha' || !!perms?.kacha;
// who may bring in each part (the database checks the same); opening stock is a no-bill entry, as when typed by hand
const SECTION_PERMS = { rates: ['rates'], customers: ['new', 'money', 'khata'], suppliers: ['stock'], stock: ['stock', 'kacha'], money: ['money'] };
const addDays = (isoDay, n) => new Date(Date.parse(`${isoDay}T00:00:00Z`) + n * 86400000).toISOString().slice(0, 10);

/**
 * What each row will do. existing = what the app already has (from the server):
 *   { today, materials: [{ id, code, family, active, hsn, density_override, sell_rate, cut_rate }],
 *     customers: [{ id, name, phone, active, joined, entries }], suppliers: [{ id, name, gstin, active, openings: ['pakka'|'kacha'] }],
 *     accounts: [{ id, name, kind, is_drawer, hidden, credit_kind, known, balance }], stock: [{ material_id, shape, on_hand }],
 *     stock_imported: null | { at } }
 * asOf: the day the balances are true for (the morning the shop starts on the app). perms: the person's permissions.
 * → { asOf, sections: { rates: { rows: [{ n, v, action, problems }], problems, sums }, … }, errors, warnings, todo, ok, problems }
 */
export function openingPlan({ book, existing = {}, asOf, perms = {} }) {
  const today = existing.today || new Date().toISOString().slice(0, 10);
  const plan = { asOf, sections: {}, errors: 0, warnings: 0, todo: 0, problems: [...(book?.problems || [])] };
  if (!perms?.settings) plan.problems.push(P('no_perm', 'error', { perm: 'settings' }));
  if (!/^\d{4}-\d{2}-\d{2}$/.test(String(asOf || '')) || asOf > today) plan.problems.push(P('as_on_bad', 'error'));
  else if (asOf < addDays(today, -OPENING_DAYS_BACK)) plan.problems.push(P('as_on_old', 'error', { days: OPENING_DAYS_BACK }));
  for (const u of book?.unknown || []) plan.problems.push(P('unknown_sheet', 'info', { sheet: u }));

  const mats = (existing.materials || []);
  const index = (list, key) => {
    const live = (list || []).filter((x) => x.active !== false && !x.joined);
    const byName = new Map(); const byKey = new Map(); const norm = [];
    for (const x of live) {
      const n = normName(x.name) || String(x.name || '').toLowerCase();
      if (!byName.has(n)) byName.set(n, x);
      const k = key(x); if (k && !byKey.has(k)) byKey.set(k, x);
      norm.push({ x, n, w: n.split(' ') });
    }
    return { byName, byKey, norm };
  };
  const custIx = index(existing.customers, (x) => phone10(x.phone));
  const supIx = index(existing.suppliers, (x) => String(x.gstin || '').toUpperCase());
  const matByCode = new Map();
  for (const m of mats) { const k = gradeKey(m.code); if (!matByCode.has(k) || (m.active !== false && matByCode.get(k).active === false)) matByCode.set(k, m); }
  const sheetGrades = new Map();   // grades from the rates sheet (for stock rows)

  for (const sec of OPENING_SECTIONS) {
    const s = book?.sections?.[sec];
    if (!s) continue;
    const out = { sheet: s.sheet, rows: [], problems: [], sums: {} };
    if (s.missing?.length) out.problems.push(P('cols_missing', 'error', { cols: s.missing }));
    if (s.plain?.length && (sec === 'customers' || sec === 'suppliers')) out.problems.push(P('bal_side_unclear', 'error', { col: s.plain[0].text }));
    if (sec === 'stock' && existing.stock_imported && s.rows.length) out.problems.push(P('stock_twice', 'error', { at: existing.stock_imported.at }));
    const lack = (SECTION_PERMS[sec] || []).filter((x) => !perms?.[x]);
    if (lack.length && s.rows.length) out.problems.push(P('no_perm', 'error', { perm: lack[0] }));
    plan.sections[sec] = out;
    const ROW = { rates: rateRow, customers: customerRow, suppliers: supplierRow, stock: stockRow, money: moneyRow }[sec];
    const seen = new Map();
    for (const r of s.rows) out.rows.push(ROW(r, { existing, matByCode, sheetGrades, seen, asOf, perms, today, custIx, supIx }));
    // a total row in the sheet must match the rows (a quick check that nothing was missed)
    if (s.total) {
      const keys = { customers: ['pakka', 'kacha'], suppliers: ['pakka', 'kacha'], stock: ['kg'], money: ['balance'] }[sec] || [];
      for (const k of keys) {
        const given = k === 'kg' ? readKg(s.total.cells[k]) : readMoney(s.total.cells[k]);
        if (given.empty || given.bad) continue;
        const sum = r2(out.rows.reduce((a, x) => a + (Number(x.v?.[`${k}_raw`] ?? x.v?.[k]) || 0), 0));
        if (Math.abs(sum - Math.abs(given.value)) > 1 && Math.abs(sum - given.value) > 1) out.problems.push(P('total_differs', 'warn', { row: s.total.n, col: k, given: given.value, sum }));
        else out.problems.push(P('total_ok', 'info', { row: s.total.n, col: k, sum }));
      }
    }
    out.sums = sums(sec, out.rows);
  }
  if (!Object.keys(plan.sections).length) plan.problems.push(P('nothing_found', 'error'));
  // money accounts: one cash drawer only
  const cashRows = (plan.sections.money?.rows || []).filter((r) => r.v?.kind === 'cash');
  if (cashRows.length > 1) cashRows.slice(1).forEach((r) => r.problems.push(P('two_cash', 'error', { first: cashRows[0].n })));

  for (const [sec, s] of Object.entries(plan.sections)) {
    for (const r of s.rows) {
      if (r.problems.some((p) => p.level === 'error')) r.action = 'error';
      plan.errors += r.problems.filter((p) => p.level === 'error').length;
      plan.warnings += r.problems.filter((p) => p.level === 'warn').length;
      if (!['skip', 'same', 'error'].includes(r.action)) plan.todo += 1;
    }
    plan.errors += s.problems.filter((p) => p.level === 'error').length;
    plan.warnings += s.problems.filter((p) => p.level === 'warn').length;
    s.sums = sums(sec, s.rows);
    void sec;
  }
  plan.errors += plan.problems.filter((p) => p.level === 'error').length;
  plan.warnings += plan.problems.filter((p) => p.level === 'warn').length;
  plan.ok = plan.errors === 0 && plan.todo > 0;
  return plan;
}

function sums(sec, rows) {
  const live = rows.filter((r) => !['error', 'skip', 'same'].includes(r.action));
  const add = (f) => r2(live.reduce((a, r) => a + (Number(f(r)) || 0), 0));
  const count = (a) => rows.filter((r) => r.action === a).length;
  if (sec === 'rates') return { new: count('new'), rate: count('rate'), back: count('back'), same: count('same'), errors: count('error') };
  if (sec === 'customers' || sec === 'suppliers') {
    return { new: count('new'), add: count('add'), skip: count('skip'), errors: count('error'),
      pakka: add((r) => (r.v.pakka > 0 ? r.v.pakka : 0)), kacha: add((r) => (r.v.kacha > 0 ? r.v.kacha : 0)),
      pakka_minus: add((r) => (r.v.pakka < 0 ? -r.v.pakka : 0)), kacha_minus: add((r) => (r.v.kacha < 0 ? -r.v.kacha : 0)) };
  }
  if (sec === 'stock') return { lines: live.length, kg: Math.round(live.reduce((a, r) => a + r.v.kg, 0) * 1000) / 1000, value: add((r) => r.v.kg * r.v.rate), errors: count('error') };
  if (sec === 'money') return { new: count('new'), set: count('set'), skip: count('skip'), errors: count('error'), total: add((r) => (r.v.balance ?? 0)) };
  return {};
}

function rateRow(r, ctx) {
  const c = r.cells; const problems = []; const v = {};
  v.code = gradeCode(c.grade);
  if (!v.code) problems.push(P('grade_missing', 'error'));
  else if (!GRADE_OK.test(v.code)) problems.push(P('grade_bad', 'error', { grade: v.code }));
  const gk = gradeKey(v.code);
  if (gk && ctx.seen.has(gk)) problems.push(P('dup_row', 'error', { row: ctx.seen.get(gk) }));
  else if (gk) ctx.seen.set(gk, r.n);
  const rate = readRate(c.rate);
  if (rate.empty) problems.push(P('rate_missing', 'error'));
  else if (rate.bad || rate.value < 0 || rate.value > 1e6) problems.push(P('rate_bad', 'error', { text: clean(c.rate) }));
  else if (rate.value === 0) problems.push(P('rate_zero', 'error'));
  else v.sell = rate.value;
  const cut = readRate(c.cut);
  if (cut.bad || (!cut.empty && (cut.value < 0 || cut.value > 1e5))) problems.push(P('cut_bad', 'error', { text: clean(c.cut) }));
  v.cut = cut.empty || cut.bad ? null : cut.value;
  const hsn = blank(c.hsn) ? '' : cleanHsn(c.hsn);
  if (!blank(c.hsn) && !/^\d{4}(\d{2})?(\d{2})?$/.test(hsn)) problems.push(P('hsn_bad', 'error', { text: clean(c.hsn) }));
  v.hsn = hsn || null;
  const den = readMoney(c.density);
  if (den.bad || (!den.empty && (den.value < 1000 || den.value > 25000))) problems.push(P('density_bad', 'error', { text: clean(c.density) }));
  v.density = den.empty || den.bad ? null : den.value;
  const fam = readFamily(c.type);
  if (fam.bad) problems.push(P('type_bad', 'error', { text: clean(c.type) }));
  const old = gk ? ctx.matByCode.get(gk) : null;
  let action = 'new';
  if (old) {
    v.material_id = old.id; v.app_code = old.code;
    v.family = fam.value || old.family;
    if (fam.value && fam.value !== old.family) problems.push(P('type_differs', 'warn', { was: old.family, now: fam.value }));
    const rateChanged = v.sell != null && (Number(old.sell_rate) !== v.sell || (v.cut != null && Number(old.cut_rate) !== v.cut));
    const hsnChanged = v.hsn && v.hsn !== (old.hsn || null);
    v.cut = v.cut ?? (old.cut_rate != null ? Number(old.cut_rate) : 0);
    if (old.active === false) { action = 'back'; problems.push(P('grade_back', 'info')); }
    else if (rateChanged || hsnChanged) action = 'rate';
    else action = 'same';
    if (rateChanged) problems.push(P('rate_change', 'info', { was: Number(old.sell_rate), now: v.sell, cut_was: Number(old.cut_rate), cut_now: v.cut }));
    if (hsnChanged) { v.hsn_change = true; problems.push(P('hsn_change', 'info', { was: old.hsn || '', now: v.hsn })); }
  } else {
    v.family = fam.value || guessFamily(v.code);
    v.cut = v.cut ?? 0;
    if (!fam.value && v.code) problems.push(P('type_guessed', 'warn', { family: v.family }));
  }
  if (gk && !problems.some((p) => p.level === 'error')) ctx.sheetGrades.set(gk, v);
  return { n: r.n, v, action, problems };
}

function balances(c, problems, ctx, sec) {
  // customers: + / Dr = the customer owes us; − / Cr = money with us (advance).
  // suppliers: + / Cr = we owe them; − / Dr = they owe us (we paid ahead).
  const v = {};
  for (const side of ['pakka', 'kacha']) {
    const m = readMoney(c[side]);
    if (m.empty) { v[side] = 0; continue; }
    if (m.bad) { problems.push(P('amount_bad', 'error', { side, text: clean(c[side]) })); v[side] = 0; continue; }
    let x = m.value;
    if (m.dc) x = Math.abs(x) * ((sec === 'customers') === (m.dc === 'dr') ? 1 : -1);
    if (Math.abs(x) > OPENING_MAX_AMOUNT) { problems.push(P('too_big', 'error', { side })); v[side] = 0; continue; }
    v[side] = r2(x);
    if (x !== 0 && !sideOk(ctx.perms, side)) problems.push(P('no_kacha_perm', 'error'));
  }
  return v;
}

function customerRow(r, ctx) {
  const c = r.cells; const problems = [];
  const v = { name: clean(c.name).slice(0, 200) };
  if (!v.name) problems.push(P('name_missing', 'error'));
  const key = normName(v.name) || v.name.toLowerCase();
  if (v.name && ctx.seen.has(`n:${key}`)) problems.push(P('dup_name', 'error', { row: ctx.seen.get(`n:${key}`) }));
  else if (v.name) ctx.seen.set(`n:${key}`, r.n);
  const ph = readPhone(c.phone);
  if (!ph.empty) {
    v.phone = ph.value;
    if (!ph.ok) problems.push(P('phone_bad', 'warn', { text: clean(c.phone) }));
    if (ph.many) problems.push(P('phone_many', 'info'));
    if (ph.ok && ctx.seen.has(`p:${ph.value}`)) problems.push(P('phone_shared', 'warn', { row: ctx.seen.get(`p:${ph.value}`) }));
    else if (ph.ok) ctx.seen.set(`p:${ph.value}`, r.n);
  }
  if (!blank(c.gstin)) {
    const g = checkGstin(c.gstin);
    if (!g.ok) problems.push(P('gstin_bad', 'error', { text: clean(c.gstin), why: g.reason }));
    else v.gstin = g.gstin;
  }
  if (!blank(c.address)) v.address = clean(c.address).slice(0, 300);
  if (!blank(c.notes)) v.notes = clean(c.notes).slice(0, 1000);
  Object.assign(v, balances(c, problems, ctx, 'customers'));
  const d = readDate(c.since);
  if (d.bad) problems.push(P('date_bad', 'error', { text: clean(c.since) }));
  else if (!d.empty && ctx.asOf && d.value > ctx.asOf) problems.push(P('date_after', 'error', { date: d.value }));
  else if (!d.empty && d.value < '2000-01-01') problems.push(P('date_bad', 'error', { text: clean(c.since) }));
  v.since = d.value || null;
  if (!blank(c.ref)) v.ref = clean(c.ref).slice(0, 40);
  // already in the app? the same name after cleaning, or the same phone with a name that is nearly the same — never a
  // second copy. The same phone with a clearly different name (one person, two firms) is a new customer, shown to check.
  const byPhone = v.phone && ph.ok ? ctx.custIx.byKey.get(v.phone) : null;
  let same = (key && ctx.custIx.byName.get(key)) || null;
  if (!same && byPhone) {
    if (similarNorm(normName(byPhone.name) || '', key)) same = byPhone;
    else problems.push(P('phone_in_app', 'warn', { name: byPhone.name }));
  }
  const hasMoney = v.pakka !== 0 || v.kacha !== 0;
  let action = 'new';
  if (same) {
    v.customer_id = same.id; v.app_name = same.name;
    if (!hasMoney) { action = 'skip'; problems.push(P('exists', 'info', { name: same.name })); }
    else if (same.entries > 0) { action = 'skip'; problems.push(P('exists_used', 'warn', { name: same.name })); }
    else { action = 'add'; problems.push(P('exists_add', 'info', { name: same.name })); }
  } else if (v.name) {
    const look = alike(ctx.custIx, key);
    if (look) problems.push(P('similar', 'warn', { name: look.name }));
  }
  return { n: r.n, v, action, problems };
}

function supplierRow(r, ctx) {
  const c = r.cells; const problems = [];
  const v = { name: clean(c.name).slice(0, 120) };
  if (!v.name) problems.push(P('name_missing', 'error'));
  const key = normName(v.name) || v.name.toLowerCase();
  if (v.name && ctx.seen.has(`n:${key}`)) problems.push(P('dup_name', 'error', { row: ctx.seen.get(`n:${key}`) }));
  else if (v.name) ctx.seen.set(`n:${key}`, r.n);
  if (!blank(c.gstin)) {
    const g = checkGstin(c.gstin);
    if (!g.ok) problems.push(P('gstin_bad', 'error', { text: clean(c.gstin), why: g.reason }));
    else {
      v.gstin = g.gstin;
      if (ctx.seen.has(`g:${g.gstin}`)) problems.push(P('dup_gstin', 'error', { row: ctx.seen.get(`g:${g.gstin}`) }));
      else ctx.seen.set(`g:${g.gstin}`, r.n);
    }
  }
  const ph = readPhone(c.phone);
  if (!ph.empty) { v.phone = ph.value; if (!ph.ok) problems.push(P('phone_bad', 'warn', { text: clean(c.phone) })); }
  if (!blank(c.city)) v.city = clean(c.city).slice(0, 80);
  if (!blank(c.days)) {
    const d = readMoney(c.days);
    if (d.bad || d.value < 0 || d.value > 365 || d.value !== Math.round(d.value)) problems.push(P('days_bad', 'error', { text: clean(c.days) }));
    else v.days = d.value;
  }
  Object.assign(v, balances(c, problems, ctx, 'suppliers'));
  const same = (v.gstin && ctx.supIx.byKey.get(v.gstin)) || (key && ctx.supIx.byName.get(key)) || null;
  let action = 'new';
  if (same) {
    v.supplier_id = same.id; v.app_name = same.name;
    const sides = ['pakka', 'kacha'].filter((sd) => v[sd] !== 0);
    const clash = sides.filter((sd) => (same.openings || []).includes(sd));
    // a side that already has its opening balance in the app is left alone (change it on the supplier's page)
    if (clash.length) { v.keep_sides = clash; problems.push(P('exists_opening', 'warn', { name: same.name, sides: clash })); }
    if (!sides.length) { action = 'skip'; problems.push(P('exists', 'info', { name: same.name })); }
    else if (clash.length === sides.length) action = 'skip';
    else { action = 'add'; problems.push(P('exists_add', 'info', { name: same.name })); }
  } else if (v.name) {
    const look = alike(ctx.supIx, key);
    if (look) problems.push(P('similar', 'warn', { name: look.name }));
  }
  return { n: r.n, v, action, problems };
}

// two names, already cleaned (normName): nearly the same? (the same test as similarNames)
function similarNorm(x, y) {
  if (!x || !y) return false;
  if (x === y) return true;
  const shorter = Math.min(x.length, y.length);
  if (shorter >= 6 && Math.abs(x.length - y.length) <= 2 && editDistance(x, y) <= (shorter >= 12 ? 2 : 1)) return true;
  const tx = x.split(' '); const ty = y.split(' ');
  if (tx.length === ty.length) return false;
  const [small, big] = tx.length < ty.length ? [tx, ty] : [ty, tx];
  return small.every((w) => big.includes(w)) && (small.length >= 2 || small[0].length >= 5);
}
// the first one in the app with a very similar name
function alike(ix, x) {
  if (!x) return null;
  for (const { x: item, n: y } of ix.norm) if (y && y !== x && similarNorm(x, y)) return item;
  return null;
}

function stockRow(r, ctx) {
  const c = r.cells; const problems = []; const v = {};
  v.code = gradeCode(c.grade);
  const fromSheet = ctx.sheetGrades.get(gradeKey(v.code));
  const inApp = ctx.matByCode.get(gradeKey(v.code));
  if (fromSheet) v.code = fromSheet.app_code || fromSheet.code;
  else if (inApp) v.code = inApp.code;
  if (!v.code) problems.push(P('grade_missing', 'error'));
  else if (!fromSheet && (!inApp || inApp.active === false)) problems.push(P('grade_unknown', 'error', { grade: v.code }));
  v.material_id = inApp?.id || null;
  const sh = readShape(c.shape);
  if (sh.bad) problems.push(P('shape_bad', 'error', { text: clean(c.shape) }));
  v.shape = sh.value ?? null;
  const kg = readKg(c.kg);
  if (kg.empty) problems.push(P('kg_missing', 'error'));
  else if (kg.bad || kg.value <= 0 || kg.value > 1e7) problems.push(P('kg_bad', 'error', { text: clean(c.kg) }));
  else { v.kg = kg.value; if (kg.unit) problems.push(P('kg_unit', 'info', { text: clean(c.kg), kg: kg.value })); }
  const rate = readRate(c.rate);
  if (rate.empty) problems.push(P('cost_missing', 'error'));
  else if (rate.bad || rate.value <= 0 || rate.value > 1e6) problems.push(P('cost_bad', 'error', { text: clean(c.rate) }));
  else v.rate = rate.value;
  const hsn = blank(c.hsn) ? '' : cleanHsn(c.hsn);
  if (!blank(c.hsn) && !/^\d{4}(\d{2})?(\d{2})?$/.test(hsn)) problems.push(P('hsn_bad', 'error', { text: clean(c.hsn) }));
  v.hsn = hsn || fromSheet?.hsn || inApp?.hsn || '';
  if (!blank(c.label)) v.label = clean(c.label).slice(0, 60);
  if (inApp && v.kg) {
    const on = (ctx.existing.stock || []).filter((x) => x.material_id === inApp.id && (x.shape || null) === v.shape).reduce((a, x) => a + Number(x.on_hand || 0), 0);
    if (on > 0.5) problems.push(P('stock_has', 'warn', { kg: Math.round(on * 1000) / 1000 }));
  }
  return { n: r.n, v, action: 'stock', problems };
}

function moneyRow(r, ctx) {
  const c = r.cells; const problems = [];
  const v = { name: clean(c.name).slice(0, 40) };
  if (!v.name) problems.push(P('name_missing', 'error'));
  const key = v.name.toLowerCase();
  if (v.name && ctx.seen.has(key)) problems.push(P('dup_name', 'error', { row: ctx.seen.get(key) }));
  else if (v.name) ctx.seen.set(key, r.n);
  const k = readAccountKind(c.kind, v.name);
  if (k.bad) problems.push(P('kind_bad', 'error', { text: clean(c.kind) }));
  else if (k.empty) problems.push(P('kind_missing', 'error'));
  else { v.kind = k.value; if (k.guessed) problems.push(P('kind_guessed', 'warn', { kind: k.value })); }
  if (v.kind === 'od' || v.kind === 'cc') { v.credit_kind = v.kind; v.kind = 'bank'; }
  const bal = readMoney(c.balance);
  if (bal.bad || (!bal.empty && Math.abs(bal.value) > 1e10)) problems.push(P('balance_bad', 'error', { text: clean(c.balance) }));
  else if (!bal.empty) v.balance = bal.dc ? (bal.dc === 'dr' ? -Math.abs(bal.value) : Math.abs(bal.value)) : bal.value;
  if (v.kind === 'cash' && v.balance < 0) problems.push(P('cash_minus', 'error'));
  else if (v.balance < 0 && v.kind && v.kind !== 'bank') problems.push(P('minus_not_bank', 'error'));
  if (!blank(c.number)) v.number = clean(c.number).slice(0, 60);
  const lim = readMoney(c.limit);
  if (v.credit_kind && !lim.empty) {
    if (lim.bad || lim.value <= 0) problems.push(P('limit_bad', 'error', { text: clean(c.limit) }));
    else v.credit_limit = lim.value;
  }
  v.owner = /personal|apna|ghar|अपना|घर|own/i.test(clean(c.owner)) ? 'personal' : 'firm';
  const accts = ctx.existing.accounts || [];
  const same = v.kind === 'cash' ? accts.find((a) => a.is_drawer) : accts.find((a) => a.name.trim().toLowerCase() === key && !a.is_drawer);
  // an OD / CC account needs its limit — unless the app already has it (a row left as it was in the template)
  if (v.credit_kind && lim.empty && same?.credit_kind === v.credit_kind && Number(same.credit_limit) > 0) v.credit_limit = Number(same.credit_limit);
  else if (v.credit_kind && lim.empty && !(same && v.balance == null)) problems.push(P('limit_missing', 'error'));
  if (same && same.kind !== (v.kind === 'cash' ? 'cash' : v.kind) && v.kind) problems.push(P('kind_differs', 'warn', { was: same.kind, now: v.kind }));
  let action = 'new';
  if (same) {
    v.account_id = same.id; v.app_name = same.name; v.unhide = !!same.hidden;
    if (v.balance == null) { action = 'skip'; problems.push(P('no_balance', 'info')); }
    else {
      action = 'set';
      if (same.known) problems.push(P('balance_change', 'info', { was: Number(same.balance), now: v.balance }));
      if (same.is_drawer && v.name.toLowerCase() !== same.name.toLowerCase()) problems.push(P('is_drawer', 'info', { name: same.name }));
    }
  } else if (v.kind === 'cash') {
    problems.push(P('no_drawer', 'error'));
  } else if (v.balance == null) problems.push(P('new_no_balance', 'warn'));
  return { n: r.n, v, action, problems };
}

/**
 * A clean plan → what the server saves (only rows that do something). The server checks it all again.
 */
export function openingPayload(plan, { fileName = null, fileHash = null } = {}) {
  const rows = (sec) => (plan.sections[sec]?.rows || []).filter((r) => !['error', 'skip', 'same'].includes(r.action));
  const day = plan.asOf;
  return {
    as_on: day, file_name: fileName ? String(fileName).slice(0, 200) : null, file_hash: fileHash || null,
    rates: rows('rates').map(({ v, action }) => ({ action, material_id: v.material_id || null, code: v.code, family: v.family, density: v.density,
      sell: v.sell, cut: v.cut, hsn: v.hsn || null, hsn_change: !!v.hsn_change })),
    customers: rows('customers').map(({ v, action }) => ({ action, customer_id: v.customer_id || null, name: v.name, phone: v.phone || null,
      gstin: v.gstin || null, address: v.address || null, notes: v.notes || null,
      dues: ['pakka', 'kacha'].filter((sd) => v[sd] > 0).map((sd) => ({ side: sd, amount: v[sd], date: v.since || day, ref: v.ref || null })),
      credits: ['pakka', 'kacha'].filter((sd) => v[sd] < 0).map((sd) => ({ side: sd, amount: -v[sd] })) })),
    suppliers: rows('suppliers').map(({ v, action }) => ({ action, supplier_id: v.supplier_id || null, name: v.name, gstin: v.gstin || null,
      phone: v.phone || null, city: v.city || null, credit_days: v.days ?? null,
      openings: ['pakka', 'kacha'].filter((sd) => v[sd] !== 0 && !(v.keep_sides || []).includes(sd))
        .map((sd) => ({ side: sd, direction: v[sd] > 0 ? 'owe' : 'credit', amount: Math.abs(v[sd]) })) })),
    stock: rows('stock').map(({ v }) => ({ code: v.code, material_id: v.material_id || null, shape: v.shape, kg: v.kg, rate: v.rate, hsn: v.hsn || '', label: v.label || null })),
    money: rows('money').map(({ v, action }) => ({ action, account_id: v.account_id || null, name: v.name, kind: v.kind, owner: v.owner,
      number: v.number || null, credit_kind: v.credit_kind || null, credit_limit: v.credit_limit ?? null, balance: v.balance ?? null, unhide: !!v.unhide })),
  };
}

// ---------- the Excel to fill ----------
const SHEET_NAMES = { rates: 'Grades & rates', customers: 'Customers', suppliers: 'Suppliers', stock: 'Stock', money: 'Money' };
export const OPENING_SHEET_NAMES = Object.freeze(SHEET_NAMES);
const FAM_NAME = { carbon: 'Carbon', alloy: 'Alloy', stainless: 'Stainless', tool: 'Tool' };
const KIND_NAME = { cash: 'Cash', bank: 'Bank', upi: 'UPI', paytm: 'Paytm', wallet: 'Wallet', safe: 'Safe', other: 'Other' };

/**
 * The template, filled with what the app already knows (grades with today's rates, the money accounts) so the person
 * only corrects and adds. → [{ name, rows, widths, head }] for the Excel writer (head = header rows, bold + frozen).
 */
export function openingTemplate({ materials = [], accounts = [], shop = '' } = {}) {
  const head = (sec) => OPENING_SPEC[sec].cols.map((c) => `${c.head[0]} / ${c.head[1]}`);
  const readMe = [
    [`${shop ? `${shop} — ` : ''}Opening data for the app / ऐप के लिए शुरुआती हिसाब`],
    [''],
    ['Fill each sheet as it is on the day you start the app. Leave a cell blank if you don\'t know it. / हर शीट उस दिन के हिसाब से भरें जिस दिन से ऐप शुरू करना है। जो पता न हो, खाली छोड़ दें।'],
    [''],
    ['Grades & rates — every grade you sell, with today\'s rate per kg and cutting rate. Grades already in the app are filled in: just correct the rates.'],
    ['   ग्रेड और रेट — जो ग्रेड बेचते हैं, आज का रेट प्रति किलो और कटिंग रेट। ऐप में जो ग्रेड हैं वो भरे हुए हैं — बस रेट ठीक करें।'],
    ['Customers — name, phone, and what each one owes: GST bill and No bill in separate columns. Money a customer has with you (advance): write it with a minus, e.g. -5000, or 5000 Cr.'],
    ['   ग्राहक — नाम, फ़ोन, और कितना बाकी है: जीएसटी बिल और बिना बिल अलग-अलग कॉलम में। ग्राहक का पैसा आपके पास (एडवांस) हो तो माइनस लिखें, जैसे -5000, या 5000 Cr।'],
    ['Suppliers — what you owe each supplier (GST bill / No bill). If the supplier owes you, write it with a minus.'],
    ['   सप्लायर — हर सप्लायर को कितना देना है (जीएसटी बिल / बिना बिल)। अगर सप्लायर को आपको देना है तो माइनस लिखें।'],
    ['Stock — steel in the godown: grade, shape, weight in kg (or "5 ton"), and roughly what you paid per kg.'],
    ['   स्टॉक — गोदाम का माल: ग्रेड, आकार, वज़न किलो में (या "5 ton"), और लगभग किस रेट पर ख़रीदा।'],
    ['Money — cash in the drawer and each bank account\'s balance today. An OD / CC account that is used: write the balance with a minus and the limit.'],
    ['   पैसा — गल्ले का कैश और हर बैंक खाते का आज का बैलेंस। OD / CC खाता इस्तेमाल हुआ हो तो बैलेंस माइनस में लिखें और लिमिट भी।'],
    [''],
    ['Examples / उदाहरण:'],
    ['   Customer: Sharma Engineering · 98100 12345 · GST bill 25,000 · No bill 8,000 · since 15/10/2026'],
    ['   Stock: EN8 · Round · 1,250 kg · 68 per kg'],
    ['   Money: SBI current · Bank · 1,85,400'],
    [''],
    ['Then: app → More → Bring in opening data → choose this file. You see every row before anything is saved, and you can undo it.'],
    ['फिर: ऐप → More → शुरुआती हिसाब लाएँ → यह फ़ाइल चुनें। सेव करने से पहले हर लाइन दिखेगी, और ग़लत हो तो वापस ले सकते हैं।'],
  ];
  const rateRows = materials.filter((m) => m.active !== false).sort((a, b) => String(a.code).localeCompare(String(b.code)))
    .map((m) => [m.code, FAM_NAME[m.family] || '', m.sell_rate ?? '', m.cut_rate ?? '', m.hsn || '', m.density_override ?? '']);
  const moneyRows = accounts.filter((a) => !a.hidden).map((a) => [a.name, a.is_drawer ? 'Cash' : (a.credit_kind ? a.credit_kind.toUpperCase() : KIND_NAME[a.kind] || 'Other'), '', '',
    a.credit_kind && a.credit_limit ? Number(a.credit_limit) : '', a.owner === 'personal' ? 'Personal' : 'Firm']);
  if (!accounts.some((a) => a.is_drawer)) moneyRows.unshift(['Cash drawer', 'Cash', '', '', '', 'Firm']);
  return [
    { name: 'Read me', rows: readMe, widths: [150] },
    { name: SHEET_NAMES.rates, rows: [head('rates'), ...rateRows], widths: [14, 22, 14, 16, 12, 18] },
    { name: SHEET_NAMES.customers, rows: [head('customers')], widths: [30, 16, 18, 30, 18, 18, 18, 16, 14] },
    { name: SHEET_NAMES.suppliers, rows: [head('suppliers')], widths: [30, 18, 16, 16, 18, 18, 12] },
    { name: SHEET_NAMES.stock, rows: [head('stock')], widths: [14, 22, 14, 16, 12, 24] },
    { name: SHEET_NAMES.money, rows: [head('money'), ...moneyRows], widths: [24, 22, 22, 22, 16, 14] },
  ];
}
