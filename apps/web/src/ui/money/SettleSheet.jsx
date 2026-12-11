// Settle a balance (9 Dec 2026, owner walkthrough): an owner lets go of what is left — the paise a customer didn't pay, or
// a discount given — on one slip (orderId) or on a khata side. No money comes in; the khata shows it as a discount with the
// owner's name and reason, and it can be cancelled like any payment.
import { useEffect, useState } from 'preact/hooks';
import { t } from '../../lib/i18n.js';
import { useAction } from '../../lib/action.js';
import { money } from '../../lib/format.js';
import { Icon } from '../kit.jsx';
import { Sheet } from '../Sheet.jsx';

const REASONS = ['st_r_small', 'st_r_discount', 'st_r_rate'];

/**
 * orderId + slipDue: one slip. Otherwise sides + dues (the khata's by_side) — the side with something due is picked first.
 * Small balances (₹100 or less) are filled in; a bigger amount is typed, so a big due is never let go by one tap.
 */
export function SettleSheet({ open, customerId, orderId = null, slipDue = 0, sides = [], dues = {}, onClose, onDone }) {
  const first = () => sides.find((s) => dues?.[s]?.due > 0) || sides[0] || 'pakka';
  const [side, setSide] = useState(first);
  const [amt, setAmt] = useState('');
  const [note, setNote] = useState('');
  const a = useAction('settleBalance');
  const max = orderId ? Number(slipDue) || 0 : Number(dues?.[side]?.due) || 0;
  useEffect(() => { if (open) { setSide(first()); setNote(''); a.setError(null); } }, [open]);
  useEffect(() => { if (open) setAmt(max > 0 && max <= 100 ? String(max) : ''); }, [open, side, max]);
  const v = Math.round(Number(amt) * 100) / 100;
  const over = v > max + 0.001;
  const ok = v > 0 && !over && note.trim();
  const save = () => a.run({ customer_id: customerId, ...(orderId ? { order_id: orderId } : { side }), amount: v, note: note.trim() })
    .then(() => onDone(v)).catch(() => {});
  return (
    <Sheet open={open} onClose={onClose} title={t('st_title')}
      footer={<button class="btn btn-brand btn-block" disabled={a.busy || !ok} onClick={save}>
        <Icon name="BadgePercent" size={18} />{over ? t('st_too_much') : v > 0 ? t('st_go', money(v, true)) : t('st_title')}</button>}>
      {!orderId && sides.length > 1 && <div class="seg" style="margin-bottom:12px">{sides.map((s) => (
        <button class={side === s ? 'on' : ''} onClick={() => setSide(s)}>{t(s === 'pakka' ? 'bill_gst_short' : 'bill_none_short')}{dues?.[s]?.due > 0 ? ` · ${money(dues[s].due)}` : ''}</button>))}</div>}
      <div class="muted" style="font-size:14px">{t('st_left', money(max, true))}</div>
      <div class="lbl" style="margin-top:12px">{t('st_amount')}</div>
      <div class="field"><span class="faint">₹</span><input inputmode="decimal" value={amt} placeholder="0" onInput={(e) => setAmt(e.currentTarget.value.replace(/[^\d.]/g, ''))} /></div>
      {max > 0 && String(max) !== amt && <button class="chip" style="margin-top:8px" onClick={() => setAmt(String(max))}><Icon name="Equal" size={13} />{t('st_all', money(max, true))}</button>}
      <div class="lbl" style="margin-top:14px">{t('reason')}</div>
      <div class="row" style="gap:8px;flex-wrap:wrap;margin-bottom:8px">{REASONS.map((w) => <button class={`chip ${note === t(w) ? 'tone-accent' : ''}`} onClick={() => setNote(t(w))}>{t(w)}</button>)}</div>
      <input class="textarea" value={note} maxLength={300} onInput={(e) => setNote(e.currentTarget.value)} placeholder={t('st_reason_ph')} />
      <div class="notice tone-accent" style="margin-top:12px;font-size:13px">{t('st_note')}</div>
      {a.error && <div class="error">{a.error.message}</div>}
    </Sheet>
  );
}
