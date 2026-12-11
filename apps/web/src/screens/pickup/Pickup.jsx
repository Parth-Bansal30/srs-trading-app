// Pickup: GST bill or No bill (both amounts shown), advance taken off, how it's paid → finish → send slip.
import { useEffect, useMemo, useState } from 'preact/hooks';
import { finishCalc, finishProblem, calcItem, weightCheck, checkCharges, CHARGE_KINDS } from '@srs/core';
import { t } from '../../lib/i18n.js';
import { can, company } from '../../lib/session.js';
import { loadOrderAny, dimText, shapeName, chargeName, roundText } from '../../lib/orders.js';
import { usesOf, payPatch } from '../../lib/offline/local.js';
import { loadCatalog } from '../../lib/catalog.js';
import { useAction } from '../../lib/action.js';
import { money, kg, shortDate } from '../../lib/format.js';
import { go } from '../../lib/router.js';
import { toast } from '../../ui/toast.js';
import { useCashRule } from '../../ui/money/CashRule.jsx';
import { GstWhere, useGstContext } from '../../ui/gst/GstWhere.jsx';
import { MoneyTo, useWhere } from '../../ui/money/MoneyTo.jsx';
import { whereArgs, whereProblem, whereLabel } from '../../lib/accounts.js';
import { moneySaved } from '../../lib/easy.js';
import { Icon, TopBar, Skeleton } from '../../ui/kit.jsx';
import { WeighAgainSheet } from '../weigh/Weigh.jsx';
import { online } from '../../lib/net.js';
import './pickup.css';

const coreItem = (i) => ({ shape: i.shape, unit: i.unit, d: i.dims, rows: i.order_item_lengths.map((l) => ({ len: l.len ?? '', pcs: l.pcs, cuts: l.cuts ?? '' })),
  rate: Number(i.sell_rate), cutRate: Number(i.cut_rate), density: Number(i.density), aw: i.actual_weight == null ? null : Number(i.actual_weight),
  ...(i.by_weight ? { byWeight: true } : {}) });

export function Pickup({ id }) {
  const [o, setO] = useState(undefined);
  const [cat, setCat] = useState(null);
  const [bill, setBill] = useState(null);
  const [where2, setWhere2] = useState({ delivery: 'pickup', dest: undefined });   // a GST slip: where the steel goes (F10)
  const [mode, setMode] = useState('now');
  const [paid, setPaid] = useState('');
  const [where, setWhere, accs] = useWhere(true);
  const [note, setNote] = useState('');
  const [again, setAgain] = useState(false);
  const [charges, setCharges] = useState([]);   // transport / loading typed at pickup (9 Dec 2026)
  const fin = useAction('finalizeOrder');
  const gstCtx = useGstContext(o?.customer_id, bill === 'pakka' && can('money'));
  useEffect(() => { if (gstCtx?.customer?.dest_state && where2.dest === undefined) setWhere2((w) => ({ ...w, dest: gstCtx.customer.dest_state })); }, [gstCtx]);
  const [payAmt, setPayAmt] = useState(0);
  const rule = useCashRule({ open: !!o, customerId: o?.customer_id, orderId: o?.id, amount: payAmt, where, setWhere, accounts: accs });
  const tz = company.value?.timezone;
  const load = () => Promise.all([loadOrderAny(id), loadCatalog(true)]).then(([x, c]) => { setO(x); setCat(c); }).catch(() => setO(null));
  useEffect(() => { load(); }, [id]);

  const ch = checkCharges(charges);
  const calc = useMemo(() => {
    if (!o || !cat) return null;
    const base = { order: { items: o.order_items.map(coreItem), charges: ch.ok ? ch.list : [] }, advance: o.advance, payMode: mode, paid,
      gstPct: Number(cat.settings.gst_pct), kachaPct: Number(cat.settings.kacha_pct), minInch: o.pricing_rules?.min_inch ?? cat.settings.min_inch,
      roundTotal: cat.settings.round_total === true };
    return { pakka: finishCalc({ ...base, bill: 'pakka' }), kacha: finishCalc({ ...base, bill: 'kacha' }), chosen: bill ? finishCalc({ ...base, bill }) : null };
  }, [o, cat, bill, mode, paid, JSON.stringify(ch)]);

  const nowPaid = calc?.chosen?.paidNow || 0;
  useEffect(() => { if (nowPaid !== payAmt) setPayAmt(nowPaid); }, [nowPaid]);
  if (o === undefined || !calc) return <><TopBar title={t('pickup_title')} /><div class="page"><Skeleton h={120} /><Skeleton h={220} style="margin-top:12px" /></div></>;
  if (!o || o.status !== 'weighed') { go(o ? `/slip/${o.id}` : '/slips'); return null; }

  const f = calc.chosen;
  const problem = !ch.ok ? ch.problem : f ? finishProblem(f) : 'choose_bill';
  const placeBad = !problem && f.paidNow > 0 ? whereProblem(where, f.paidNow, accs) : null;
  const cashBad = !problem && !placeBad && f.paidNow > 0 && rule.blocked ? 'cash_t' : null;   // the ₹2 lakh rule (F8)
  const submit = async (share) => {
    try {
      const r = await fin.run({ order_id: o.id, bill, pay_mode: f.mode, paid: f.mode === 'part' ? Number(paid) : undefined, note, charges: ch.list, ...(f.paidNow > 0 ? { ...pickupPay(whereArgs(where, f.paidNow)), ...rule.args } : {}),
        ...(bill === 'pakka' ? { gst_delivery: o.direct_purchase_id ? 'direct' : where2.delivery, ...(where2.dest ? { gst_dest: where2.dest } : {}) } : {}) }, {
        // without internet: kept on this phone; the slip shows as finished (the server works the bill out again when it arrives)
        local: { meta: { uses: usesOf(o.id), slipNo: o.slip_no, customer: o.customers?.name, patch: {
          bill_type: bill, in_khata: f.due > 0, payment: payPatch(f.paidNow, whereArgs(where, f.paidNow), accs),
          totals: { total_amount: f.T.total, material_amount: f.T.matK, cutting_amount: f.T.cutK, gst_amount: f.T.gst, gst_pct: f.T.pct, total_weight: f.T.wt,
            charges: ch.list, charges_amount: f.T.chg, round_off: f.T.roff },
        } } },
      });
      if (f.paidNow > 0) moneySaved({ amount: f.paidNow, customer: o.customers?.name, slipNo: o.slip_no, account: whereLabel(where, accs), balance: f.due > 0 ? f.due : 0 });
      toast(r?.pending ? t('off_saved_phone') : t('completed_msg', o.slip_no));
      if (r?.pending) share = false;   // the slip link needs the internet
      // the slip page shows "Pickup done" and the WhatsApp / Print / PDF buttons (share → the send sheet opens)
      go(`/slip/${o.id}?done=1${share ? '&send=1' : ''}`);
    } catch (e) { if (e.code === 'changed') { toast(t('changed_retry')); load(); } }
  };

  const Opt = ({ id, label, sub, c }) => (
    <button class={`billopt ${bill === id ? 'on' : ''} b-${id}`} onClick={() => setBill(id)}>
      <div class="row" style="justify-content:space-between"><span class="bl">{label}</span><span class={`radio ${bill === id ? 'on' : ''}`}>{bill === id && <Icon name="Check" size={14} stroke={3} />}</span></div>
      <div class="num ba">{money(c.T.total, true)}</div><div class="faint bs">{sub}</div>
    </button>
  );

  return (
    <div>
      <TopBar title={t('pickup_title')} sub={`#${o.slip_no} · ${o.customers?.name} · ${kg(o.order_items.reduce((a, i) => a + Number(i.actual_weight || 0), 0))}`} />
      <div class="page" style="padding-bottom:130px">
        <Weighed o={o} onAgain={() => setAgain(true)} />
        <Charges list={charges} onChange={setCharges} />
        <div class="q">{t('bill_q')}</div>
        <div class="row" style="gap:10px;align-items:stretch">
          <Opt id="pakka" label={t('bill_gst_short')} sub={t('incl_gst', Number(cat.settings.gst_pct))} c={calc.pakka} />
          {can('kacha') && <Opt id="kacha" label={t('bill_none_short')} sub={t('incl_local')} c={calc.kacha} />}
        </div>

        {f && (
          <div class="card" style="margin-top:14px;padding:6px 16px">
            <L a={t('material')} b={money(f.T.matK, true)} />
            <L a={t('cutting')} b={money(f.T.cutK, true)} />
            {ch.list.map((c) => <L a={chargeName(c)} b={money(c.amount, true)} />)}
            {bill === 'pakka' && <L a={t('gst_line', f.T.pct)} b={money(f.T.gst, true)} />}
            {f.T.roff !== 0 && <L a={t('round_off')} b={roundText(f.T.roff)} />}
            <L a={<b>{t('total')}</b>} b={<b>{money(f.T.total, true)}</b>} top />
            {f.A > 0 && <L a={t('adv_less')} b={<span style="color:var(--ok)">− {money(f.A, true)}</span>} />}
            <div class="row collect"><span>{t('to_collect')}</span><span class="num">{money(f.B, true)}</span></div>
            {f.extra > 0 && <div class="notice tone-ok" style="margin-bottom:10px">{t('adv_excess', money(f.extra, true))}</div>}
          </div>
        )}
        {f && bill === 'pakka' && can('money') && gstCtx && (
          <div class="card pad" style="margin-top:14px">
            <GstWhere ctx={gstCtx} value={where2} onChange={setWhere2} direct={!!o.direct_purchase_id} gst={f.T.gst} pct={f.T.pct} />
          </div>
        )}

        {f && f.B > 0 && (
          <>
            <div class="lbl" style="margin-top:16px">{t('how_paying')}</div>
            <div class="seg">{[['now', 'pay_full_now'], ['part', 'pay_part_short'], ['later', 'pay_later_short']].map(([m, w]) => <button class={mode === m ? 'on' : ''} onClick={() => setMode(m)}>{t(w)}</button>)}</div>
            {mode === 'part' && <div class="field" style="margin-top:10px"><span class="faint">₹</span><input inputmode="decimal" value={paid} onInput={(e) => setPaid(e.currentTarget.value.replace(/[^\d.]/g, ''))} placeholder={t('amount_paid_now')} /></div>}
            {mode !== 'later' && (
              <>
                <div class="lbl" style="margin-top:14px">{t('acc_where')}</div>
                <MoneyTo amount={f.paidNow} value={where} onChange={setWhere} accounts={accs} />
                {rule.box}
                <input class="textarea" style="margin-top:10px" value={note} onInput={(e) => setNote(e.currentTarget.value)} placeholder={t('pay_note')} />
              </>
            )}
            {f.due > 0 && <div class="notice tone-warn" style="margin-top:10px">{t('fin_khata_note', money(f.due, true), o.customers?.name, t(bill === 'pakka' ? 'bill_gst_short' : 'bill_none_short'), o.slip_no)}</div>}
          </>
        )}
        {fin.error && fin.error.code !== 'changed' && <div class="error">{fin.error.message}</div>}
      </div>
      <WeighAgainSheet o={again ? o : null} onClose={() => setAgain(false)} onDone={() => { setAgain(false); go(`/slip/${o.id}`); }} />
      <div class="dock">
        {problem || placeBad || cashBad ? <button class="btn btn-block btn-ghost" disabled>{t(placeBad || cashBad || (['need_part', 'charge_name', 'charge_amount', 'charge_many'].includes(problem) ? problem : 'choose_bill'))}</button> : (
          <div class="row">
            <button class="btn btn-ghost" disabled={fin.busy} onClick={() => submit(false)}>{t('finish_only')}</button>
            <button class="btn btn-accent grow" disabled={fin.busy} onClick={() => submit(true)}><Icon name="MessageCircle" size={20} stroke={2.4} />{t('finish_share')}</button>
          </div>
        )}
      </div>
    </div>
  );
}

/**
 * Transport / loading (hamali) / another charge on this slip (9 Dec 2026) — optional, added with one tap. On a GST bill they
 * carry GST like the steel; the no-bill % is never added on them.
 */
function Charges({ list, onChange }) {
  const set = (k, patch) => onChange(list.map((c, i) => (i === k ? { ...c, ...patch } : c)));
  return (
    <div class="pu-charges">
      {list.length > 0 && <div class="lbl" style="margin:0 0 6px">{t('chg_title')}</div>}
      {list.map((c, k) => (
        <div class="row pu-chg">
          {c.kind === 'other'
            ? <input class="textarea pu-chg-name" value={c.note} maxLength={60} placeholder={t('chg_other_ph')} onInput={(e) => set(k, { note: e.currentTarget.value })} />
            : <span class="pu-chg-kind grow">{chargeName(c)}</span>}
          <div class="field pu-chg-amt"><span class="faint">₹</span><input inputmode="decimal" value={c.amount} placeholder="0"
            onInput={(e) => set(k, { amount: e.currentTarget.value.replace(/[^\d.]/g, '') })} /></div>
          <button class="round" aria-label={t('remove')} onClick={() => onChange(list.filter((_, i) => i !== k))}><Icon name="X" size={16} /></button>
        </div>
      ))}
      {list.length < 10 && <div class="row pu-chg-add">
        {CHARGE_KINDS.filter((kind) => kind === 'other' || !list.some((c) => c.kind === kind)).map((kind) => <button class="chip" onClick={() => onChange([...list, { kind, amount: '', note: '' }])}><Icon name="Plus" size={14} stroke={2.6} />{t(`chg_${kind}`)}</button>)}
      </div>}
    </div>
  );
}

/** What was weighed, item by item — a weight far from its size is red, with "Weigh again" (26 Oct 2026). */
function Weighed({ o, onAgain }) {
  const rows = o.order_items.map((i) => {
    const est = calcItem({ ...coreItem(i), aw: null }, 'est', { minInch: o.pricing_rules?.min_inch ?? 1 })?.est;
    return { i, est, far: weightCheck(est, Number(i.actual_weight))?.level === 'far' };
  });
  const anyFar = rows.some((r) => r.far);
  return (
    <div class={`card pu-weighed ${anyFar ? 'far' : ''}`}>
      <div class="lbl" style="margin:0 0 4px">{t('pu_items_t')}</div>
      {rows.map(({ i, est, far }) => (
        <div class="pu-w-row">
          <span class="grow">{i.grade_code} · {shapeName(i.shape)} <span class="num">{dimText(i)}</span>
            {far && <span class="pu-w-far"><Icon name="TriangleAlert" size={14} stroke={2.4} /> {t('pu_far', kg(est, 1))}</span>}</span>
          <b class="num" style={far ? 'color:var(--bad)' : ''}>{kg(i.actual_weight)}</b>
        </div>
      ))}
      {online.value && !o.direct_purchase_id && <button class="link" style={`margin-top:4px;${anyFar ? 'color:var(--bad)' : ''}`} onClick={onAgain}>
        <Icon name="RotateCcw" size={15} />{t('weigh_again_q')} {t('weigh_again')}</button>}
    </div>
  );
}

// finishing at pickup names the old Cash / UPI / Bank / Cheque choice pay_method
const pickupPay = ({ mode, ...rest }) => ({ ...rest, ...(mode ? { pay_method: mode } : {}) });
const L = ({ a, b, top }) => <div class="row" style={`justify-content:space-between;padding:9px 0;${top ? 'border-top:1px solid var(--line)' : ''}`}><span class="muted">{a}</span><span class="num">{b}</span></div>;
