import { r2 } from './round.js';
import { SHAPES } from './shapes.js';
import { unitOf, toMm, inchOf } from './units.js';

/**
 * Price one order item.
 * item: { shape, unit, d:[sizes], rows:[{len,pcs,cuts}], rate, cutRate, density, aw }
 * mode: 'est' uses weight from size; 'final' uses the actual weighed weight (aw) when present.
 * Returns null when the item is incomplete.
 */
export function calcItem(item, mode, { minInch = 0 } = {}) {
  // sold by the weight on the supplier's bill (a delivery straight to a customer, 5 Nov 2026): weight × rate, no cutting
  if (item.byWeight) {
    const w = Number(item.aw);
    if (!(w > 0)) return null;
    const rate = Number(item.rate) || 0;
    const mat = r2(w * rate);
    return { rows: [], est: w, weight: w, useAct: true, mat, cut: 0, total: mat, sides: [], area: 0, cuts: 0, pcs: 0, rate, cr: 0, L: 0, byWeight: true };
  }
  const sh = SHAPES[item.shape];
  if (!sh) return null;
  const u = unitOf(item);
  const d = (item.d || []).map((v) => toMm(v, u));
  if (d.length < sh.dims.length || d.slice(0, sh.dims.length).some((v) => !(v > 0))) return null;
  const den = Number(item.density);
  if (!(den > 0)) return null;
  const rowsIn = item.rows && item.rows.length ? item.rows : [{ len: item.len, pcs: item.pcs, cuts: item.cuts }];
  const rows = [];
  for (const r of rowsIn) {
    const L = sh.len ? toMm(r.len, u) : 0;
    if (sh.len && !(L > 0)) return null;
    const pcs = Math.floor(Number(r.pcs));
    if (!(pcs > 0)) return null;
    const perPc = (sh.vol(d, L) * den) / 1e9;
    const auto = !(r.cuts != null && r.cuts !== '');
    const cuts = auto ? pcs : Math.max(0, Math.floor(Number(r.cuts)));
    rows.push({ len: r.len, L, pcs, perPc, est: perPc * pcs, cuts, auto });
  }
  const est = rows.reduce((a, r) => a + r.est, 0);
  const pcs = rows.reduce((a, r) => a + r.pcs, 0);
  const totalCuts = rows.reduce((a, r) => a + r.cuts, 0);
  const useAct = mode === 'final' && Number(item.aw) > 0;
  const weight = useAct ? Number(item.aw) : est;
  const rate = Number(item.rate) || 0;
  const cr = Number(item.cutRate) || 0;
  const mat = r2(weight * rate);
  const sides = sh.sides(d).map((mm) => ({ mm, raw: mm / 25.4, inch: inchOf(mm, minInch) }));
  const area = sh.face(sides.map((s) => s.inch));
  const cut = r2(area * cr * totalCuts);
  return { rows, est, weight, useAct, mat, cut, total: r2(mat + cut), sides, area, cuts: totalCuts, pcs, rate, cr, L: rows[0] ? rows[0].L : 0 };
}

/** Extra charges on a slip (9 Dec 2026): transport (bhada), loading / unloading (hamali), or another one with its name. */
export const CHARGE_KINDS = Object.freeze(['transport', 'loading', 'other']);
export const MAX_CHARGES = 10;
export const MAX_CHARGE = 1000000;

/**
 * Check a slip's extra charges → { ok, list: [{ kind, amount, note }], total, problem }. Empty lines (no amount, no name)
 * are dropped. problem: 'charge_kind' | 'charge_amount' | 'charge_name' (an "other" charge needs its name) | 'charge_many'.
 */
export function checkCharges(list) {
  const out = [];
  for (const c of Array.isArray(list) ? list : []) {
    if (!c || ((c.amount == null || c.amount === '') && !String(c.note || '').trim())) continue;
    const amount = r2(Number(c.amount));
    const note = String(c.note || '').trim().slice(0, 60);
    if (!CHARGE_KINDS.includes(c.kind)) return { ok: false, problem: 'charge_kind' };
    if (!(amount > 0) || amount > MAX_CHARGE) return { ok: false, problem: 'charge_amount' };
    if (c.kind === 'other' && !note) return { ok: false, problem: 'charge_name' };
    out.push({ kind: c.kind, amount, ...(note ? { note } : {}) });
  }
  if (out.length > MAX_CHARGES) return { ok: false, problem: 'charge_many' };
  return { ok: true, list: out, total: r2(out.reduce((t, c) => t + c.amount, 0)), problem: null };
}

/**
 * Order totals. bill: 'pakka' adds GST on the whole amount; 'kacha' adds the local %
 * spread into material and cutting; null = plain amount (bill not chosen yet).
 * Pass opts.bill to override the order's own bill type (for "what if" quotes).
 * The order's own gstPct/kachaPct (snapshotted at finish) win over the defaults.
 *
 * 9 Dec 2026 (owner walkthrough, approved by the owner): order.charges — transport / loading — are added as they are
 * (the no-bill % is not added on them); on a GST bill they carry GST like the steel (part of the same sale).
 * roundTotal: the total goes to the nearest rupee, the way Tally rounds a bill; the difference is `roff` (−0.50 … +0.50).
 * With no charges and roundTotal off, every number is exactly the prototype's.
 */
export function orderTotals(order, mode, { bill, gstPct = 18, kachaPct = 10, minInch = 0, roundTotal = false } = {}) {
  let mat = 0, cut = 0, wt = 0, ok = false;
  (order.items || []).forEach((it) => {
    const c = calcItem(it, mode, { minInch });
    if (c) { mat += c.mat; cut += c.cut; wt += c.weight; ok = true; }
  });
  mat = r2(mat); cut = r2(cut);
  const base = r2(mat + cut);
  const chg = r2((order.charges || []).reduce((t, c) => t + (Number(c.amount) || 0), 0));
  const b = bill !== undefined ? bill : order.bill;
  let matK = mat, cutK = cut, gst = 0, pct = 0;
  if (b === 'kacha') {
    pct = order.kachaPct ?? kachaPct;
    const f = 1 + pct / 100;
    matK = r2(mat * f); cutK = r2(cut * f);
  } else if (b === 'pakka') {
    pct = order.gstPct ?? gstPct;
    gst = r2(((base + chg) * pct) / 100);
  }
  const raw = r2(matK + cutK + chg + gst);
  const total = roundTotal ? Math.round(raw) : raw;
  const roff = r2(total - raw);
  return { mat, cut, base, matK, cutK, chg, gst, raw, roff, total, adj: r2(total - base - chg), pct, wt, ok, bill: b };
}

/** Estimated sizes until weighed; actual weights from 'weighed' onwards. */
export const pricingModeFor = (status) => (status === 'estimate' || status === 'accepted' ? 'est' : 'final');

export const finalTotal = (order, opts) => orderTotals(order, pricingModeFor(order.status), opts);

/**
 * Each line's share of a finished slip (13 Nov 2026, Parth: the customer's slip shows each line's amount — steel by
 * weight + cutting — never the rates). items: the core items with their final weights; material / cutting: the slip's
 * saved amounts. Each line is worked out with the usual formula, then the lines are made to add up exactly to the
 * saved amounts (the last line takes the paisa left over). → [{ material, cutting, amount }] in the items' order.
 */
export function lineShares(items, { material, cutting, minInch = 0 }) {
  const calc = (items || []).map((it) => calcItem(it, 'final', { minInch }) || calcItem(it, 'est', { minInch }) || { mat: 0, cut: 0 });
  const spread = (key, target) => {
    const raw = calc.map((c) => Number(c[key]) || 0);
    const sum = raw.reduce((a, x) => a + x, 0);
    const f = sum > 0 ? Number(target) / sum : 0;
    const out = raw.map((x) => r2(x * f));
    if (out.length) out[out.length - 1] = r2(out[out.length - 1] + Number(target) - out.reduce((a, x) => a + x, 0));
    return out;
  };
  const mat = spread('mat', material); const cut = spread('cut', cutting);
  return calc.map((_, k) => ({ material: mat[k], cutting: cut[k], amount: r2(mat[k] + cut[k]) }));
}
