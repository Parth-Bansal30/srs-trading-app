// Steel brought back after a slip is finished (9 Dec 2026, owner walkthrough A3). Before this the only way was to delete
// the whole slip. A return gives the customer credit in the khata at the slip's own rate (with the no-bill % on a
// no-bill slip, GST on a GST bill), puts the kg back in the stock it came from, and — on a GST bill — needs a credit
// note in Tally (the CA makes it; the app reminds). Cutting and transport were done, so they stay; anything else the shop
// keeps back (handling, a damaged piece) is typed as "kept back" and comes off before GST.
import { r2 } from './round.js';

const r3 = (x) => Math.round((Number(x) || 0) * 1000) / 1000;

/** Quick reasons on the return sheet (the person can type their own). */
export const RETURN_REASONS = Object.freeze(['ret_r_size', 'ret_r_extra', 'ret_r_quality', 'ret_r_not_needed']);

/**
 * What a return gives back.
 *   slip:  { bill: 'pakka' | 'kacha', gstPct, kachaPct, items: [{ id, rate, kg (weighed), returned (kg already back) }] }
 *   lines: [{ item_id, kg }] — kg coming back now (empty lines are dropped)
 *   less:  kept back by the shop, before GST
 *   roundTotal: the shop's "round to the rupee" setting (a Tally credit note is rounded like a bill)
 * → { ok, problem, lines: [{ item_id, kg, value }], kg, material, less, taxable, gst, raw, roff, credit }
 * problem: 'ret_none' (nothing typed) | 'ret_item' (not on this slip, or twice) | 'ret_kg' (more than is left of that
 * item: .item_id, .left) | 'ret_less' (more kept back than the steel is worth)
 */
export function returnCalc({ slip, lines, less = 0, roundTotal = false }) {
  const items = new Map((slip?.items || []).map((i) => [i.id, i]));
  const out = [];
  for (const l of Array.isArray(lines) ? lines : []) {
    if (!l || l.kg == null || l.kg === '' || Number(l.kg) === 0) continue;
    const it = items.get(l.item_id);
    if (!it || out.some((x) => x.item_id === l.item_id)) return { ok: false, problem: 'ret_item' };
    const kg = r3(l.kg);
    const left = r3(Number(it.kg) - Number(it.returned || 0));
    if (!(kg > 0) || kg > left) return { ok: false, problem: 'ret_kg', item_id: l.item_id, left };
    out.push({ item_id: l.item_id, kg, value: r2(kg * Number(it.rate)) });
  }
  if (!out.length) return { ok: false, problem: 'ret_none' };
  const steel = r2(out.reduce((t, x) => t + x.value, 0));
  const material = slip.bill === 'kacha' ? r2(steel * (1 + (Number(slip.kachaPct) || 0) / 100)) : steel;
  const lessV = r2(Number(less) || 0);
  if (!(lessV >= 0) || lessV > material) return { ok: false, problem: 'ret_less' };
  const taxable = r2(material - lessV);
  const gst = slip.bill === 'pakka' ? r2((taxable * (Number(slip.gstPct) || 0)) / 100) : 0;
  const raw = r2(taxable + gst);
  const credit = roundTotal ? Math.round(raw) : raw;
  return { ok: true, problem: null, lines: out, kg: r3(out.reduce((t, x) => t + x.kg, 0)), material, less: lessV, taxable, gst, raw,
    roff: r2(credit - raw), credit };
}

/** kg already back per item of a slip, from its returns (cancelled ones don't count). */
export function returnedKg(returns) {
  const m = new Map();
  for (const r of returns || []) {
    if (r.status === 'cancelled') continue;
    for (const x of r.items || []) m.set(x.item_id, r3((m.get(x.item_id) || 0) + Number(x.kg)));
  }
  return m;
}
