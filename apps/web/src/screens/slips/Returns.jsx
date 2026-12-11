// Steel brought back after a slip is finished (9 Dec 2026, owner walkthrough A3): record a return (kg per item, what the
// shop keeps back, why), see the slip's returns, type the CA's Tally credit note no. (GST slips), and — owners — cancel a
// wrong one. The credit goes into the khata (no money moves); the kg go back into stock. Worked out by @srs/core
// returnCalc here for the preview and again on the server.
import { useEffect, useState } from 'preact/hooks';
import { returnCalc, RETURN_REASONS, sizeText } from '@srs/core';
import { t } from '../../lib/i18n.js';
import { can, company } from '../../lib/session.js';
import { call } from '../../lib/api.js';
import { db } from '../../lib/backend.js';
import { useAction } from '../../lib/action.js';
import { money, kg, shortDate } from '../../lib/format.js';
import { shapeName } from '../../lib/orders.js';
import { Icon } from '../../ui/kit.jsx';
import { Sheet } from '../../ui/Sheet.jsx';

const PROBLEM_WORD = { ret_none: 'ret_none', ret_kg: 'ret_kg', ret_less: 'ret_less_bad', ret_item: 'ret_item' };
const steel = (x) => `${x.grade} · ${shapeName(x.shape)} ${sizeText(x.dims || [], x.unit)}`;
const today = () => new Date(Date.now() + 5.5 * 3600e3).toISOString().slice(0, 10);

/** The slip's returns, newest last (cancelled ones too, crossed out). */
export const loadReturns = (orderId) => db.from('order_returns')
  .select('id,side,items,kg,material,less,gst,round_off,credit,reason,status,cn_no,cn_date,created_at,cancel_reason,cancelled_at')
  .eq('order_id', orderId).order('created_at').then(({ data, error }) => { if (error) throw error; return data || []; });

/** Record a return on a finished slip. */
export function ReturnSheet({ open, o, onClose, onDone }) {
  const [ctx, setCtx] = useState(null);
  const [err, setErr] = useState(null);
  const [kgs, setKgs] = useState({});
  const [less, setLess] = useState('');
  const [showLess, setShowLess] = useState(false);
  const [reason, setReason] = useState('');
  const a = useAction('returnSale');
  useEffect(() => {
    if (!open) return;
    setCtx(null); setErr(null); setKgs({}); setLess(''); setShowLess(false); setReason(''); a.setError(null);
    call('returnContext', { order_id: o.id }).then(setCtx).catch((e) => setErr(e.message || t('err_generic')));
  }, [open]);
  const slip = ctx && { bill: ctx.order.bill, gstPct: Number(ctx.order.gst_pct), kachaPct: Number(ctx.order.kacha_pct),
    items: ctx.items.map((i) => ({ id: i.id, rate: i.rate, kg: i.kg, returned: i.returned })) };
  const lines = Object.entries(kgs).filter(([, v]) => v !== '' && Number(v) !== 0).map(([item_id, v]) => ({ item_id, kg: Number(v) }));
  const r = slip ? returnCalc({ slip, lines, less: less === '' ? 0 : Number(less), roundTotal: ctx.round_total === true }) : null;
  const ok = r?.ok && reason.trim();
  const save = () => a.run({ order_id: o.id, lines, less: less === '' ? 0 : Number(less), reason: reason.trim() })
    .then((x) => onDone(x?.credit ?? r.credit)).catch(() => {});
  const gst = ctx?.order.bill === 'pakka';
  return (
    <Sheet open={open} onClose={onClose} title={t('ret_title', o.slip_no)}
      footer={<button class="btn btn-brand btn-block" disabled={a.busy || !ok} onClick={save}>
        <Icon name="PackageOpen" size={18} />{r && !r.ok && lines.length ? t(PROBLEM_WORD[r.problem] || 'ret_none') : r?.ok ? t('ret_save', money(r.credit, true)) : t('ret_none')}</button>}>
      {err && <div class="error">{err}</div>}
      {!ctx && !err && <div class="pp-preview" style="height:160px" />}
      {ctx && <>
        <div class="card">
          {ctx.items.map((i) => (
            <div class="li" style="flex-wrap:wrap;gap:8px">
              <div class="grow" style="min-width:150px"><div class="t">{steel(i)}</div>
                <div class="s num">{t('ret_sold', kg(i.kg))}{i.returned > 0 ? ` · ${t('ret_back_already', kg(i.returned))}` : ''}</div></div>
              {i.left > 0 ? <div class="row" style="gap:6px;align-items:center">
                <div class="field num" style="width:118px"><input inputmode="decimal" value={kgs[i.id] ?? ''} placeholder={t('ret_kg_ph')}
                  onInput={(e) => setKgs({ ...kgs, [i.id]: e.currentTarget.value.replace(/[^\d.]/g, '') })} /><span class="faint">kg</span></div>
                <button class="chip" onClick={() => setKgs({ ...kgs, [i.id]: String(i.left) })}>{t('ret_all', kg(i.left))}</button></div>
                : <span class="faint" style="font-size:13px">{t('ret_none_left')}</span>}
            </div>))}
        </div>
        {!showLess ? <button class="link" style="margin-top:8px" onClick={() => setShowLess(true)}><Icon name="Minus" size={14} />{t('ret_less')}</button> : <>
          <div class="lbl" style="margin-top:12px">{t('ret_less')}</div>
          <div class="field"><span class="faint">₹</span><input inputmode="decimal" value={less} placeholder="0" onInput={(e) => setLess(e.currentTarget.value.replace(/[^\d.]/g, ''))} /></div>
          <div class="faint" style="font-size:12.5px;margin-top:4px">{t('ret_less_s')}</div></>}
        <div class="lbl" style="margin-top:14px">{t('reason')}</div>
        <div class="row" style="gap:8px;flex-wrap:wrap;margin-bottom:8px">{RETURN_REASONS.map((w) => <button class={`chip ${reason === t(w) ? 'tone-accent' : ''}`} onClick={() => setReason(t(w))}>{t(w)}</button>)}</div>
        <input class="textarea" value={reason} maxLength={300} onInput={(e) => setReason(e.currentTarget.value)} placeholder={t('ret_reason_ph')} />
        {r?.ok && (
          <div class="card" style="margin-top:12px;padding:6px 16px">
            <Row a={`${t('ret_steel')} · ${kg(r.kg)}${ctx.order.bill === 'kacha' ? ` · ${t('ret_kacha_pct', Number(ctx.order.kacha_pct))}` : ''}`} b={money(r.material, true)} />
            {r.less > 0 && <Row a={t('ret_kept')} b={`− ${money(r.less, true)}`} />}
            {gst && <Row a={t('gst_line', Number(ctx.order.gst_pct))} b={money(r.gst, true)} />}
            {r.roff !== 0 && <Row a={t('round_off')} b={`${r.roff > 0 ? '+' : '−'} ${money(Math.abs(r.roff), true)}`} />}
            <Row a={<b>{t('ret_credit')}</b>} b={<b>{money(r.credit, true)}</b>} top />
          </div>)}
        <div class="notice tone-accent" style="margin-top:12px;font-size:13px">{t('ret_note', o.customers?.name || '')}</div>
        {gst && <div class="notice tone-warn" style="margin-top:8px;font-size:13px">{t('ret_note_gst')}</div>}
      </>}
      {a.error && <div class="error">{a.error.message}</div>}
    </Sheet>
  );
}

const Row = ({ a, b, top }) => <div class="row" style={`justify-content:space-between;padding:8px 0;gap:10px;${top ? 'border-top:1px solid var(--line)' : ''}`}><span class="muted">{a}</span><span class="num">{b}</span></div>;

/** The slip's returns: what came back, the credit, the Tally credit note (GST), and — owners — cancel a wrong one. */
export function ReturnsList({ list, onChanged }) {
  const [cn, setCn] = useState(null);       // the return whose credit note no. is being typed
  const [cancel, setCancel] = useState(null);
  const tz = company.value?.timezone;
  if (!list?.length) return null;
  return (
    <>
      <div class="sec"><h3>{t('ret_list')}</h3></div>
      <div class="card">
        {list.map((r) => {
          const off = r.status === 'cancelled';
          return (
            <div class="li" style={`flex-wrap:wrap;${off ? 'opacity:.6' : ''}`}>
              <div class={`iconbox tone-${off ? 'neutral' : 'ok'}`}><Icon name={off ? 'Ban' : 'PackageOpen'} size={18} /></div>
              <div class="grow" style="min-width:0">
                <div class="t num" style={off ? 'text-decoration:line-through' : ''}>{t('ret_line', kg(r.kg), money(r.credit, true))}</div>
                <div class="s">{shortDate(r.created_at, tz)} · {(r.items || []).map(steel).join(', ')} · {r.reason}</div>
                {off && <div class="s" style="color:var(--bad);font-weight:700">{t('ret_cancelled', r.cancel_reason)}</div>}
                {!off && r.side === 'pakka' && (r.cn_no
                  ? <button class="link" style="min-height:30px;font-size:13px" onClick={() => setCn(r)}><Icon name="FileCheck2" size={14} />{t('ret_cn', r.cn_no)}</button>
                  : <button class="link" style="min-height:30px;font-size:13px;color:var(--warn)" onClick={() => setCn(r)}><Icon name="TriangleAlert" size={14} />{t('ret_cn_need')} · {t('ret_cn_add')}</button>)}
                {!off && !r.cn_no && can('delete') && <button class="link" style="min-height:30px;font-size:13px;color:var(--bad)" onClick={() => setCancel(r)}>{t('ret_cancel')}</button>}
              </div>
            </div>);
        })}
      </div>
      <CnSheet r={cn} onClose={() => setCn(null)} onDone={() => { setCn(null); onChanged(); }} />
      <CancelReturnSheet r={cancel} onClose={() => setCancel(null)} onDone={() => { setCancel(null); onChanged(t('ret_cancel_done')); }} />
    </>
  );
}

function CnSheet({ r, onClose, onDone }) {
  const [no, setNo] = useState(''); const [day, setDay] = useState(today());
  const a = useAction('returnCn');
  useEffect(() => { if (r) { setNo(r.cn_no || ''); setDay(r.cn_date || today()); a.setError(null); } }, [r?.id]);
  if (!r) return null;
  const locked = !!r.cn_no && !can('delete');
  return (
    <Sheet open={!!r} onClose={onClose} title={t('ret_cn_title')}
      footer={<button class="btn btn-brand btn-block" disabled={a.busy || !no.trim() || locked || no.trim() === r.cn_no}
        onClick={() => a.run({ return_id: r.id, cn_no: no.trim(), cn_date: day }).then(onDone).catch(() => {})}><Icon name="Check" size={18} stroke={2.6} />{t('save')}</button>}>
      <div class="muted" style="font-size:14px">{t('ret_line', kg(r.kg), money(r.credit, true))}</div>
      <div class="lbl" style="margin-top:12px">{t('ret_cn_no')}</div>
      <input class="textarea" value={no} maxLength={40} disabled={locked} onInput={(e) => setNo(e.currentTarget.value)} placeholder="CN/26-27/001" />
      <div class="lbl" style="margin-top:12px">{t('ret_cn_date')}</div>
      <input class="textarea" type="date" value={day} disabled={locked} onInput={(e) => setDay(e.currentTarget.value)} />
      {locked && <div class="notice tone-warn" style="margin-top:10px;font-size:13px">{t('ts_owner')}</div>}
      {r.cn_no && can('delete') && <button class="link" style="margin-top:10px;color:var(--bad)" disabled={a.busy}
        onClick={() => a.run({ return_id: r.id, cn_no: '' }).then(onDone).catch(() => {})}>{t('ret_cn_remove')}</button>}
      {a.error && <div class="error">{a.error.message}</div>}
    </Sheet>
  );
}

function CancelReturnSheet({ r, onClose, onDone }) {
  const [why, setWhy] = useState('');
  const a = useAction('returnCancel');
  useEffect(() => { setWhy(''); a.setError(null); }, [r?.id]);
  if (!r) return null;
  return (
    <Sheet open={!!r} onClose={onClose} title={t('ret_cancel')}
      footer={<button class="btn btn-block" style="background:var(--bad);color:#fff" disabled={a.busy || !why.trim()}
        onClick={() => a.run({ return_id: r.id, reason: why.trim() }).then(onDone).catch(() => {})}><Icon name="Ban" size={18} />{t('ret_cancel')}</button>}>
      <div class="muted" style="font-size:14px">{t('ret_line', kg(r.kg), money(r.credit, true))}</div>
      <div class="notice tone-warn" style="margin-top:10px;font-size:13.5px">{t('ret_cancel_s')}</div>
      <div class="lbl" style="margin-top:12px">{t('reason')}</div>
      <input class="textarea" autofocus value={why} maxLength={300} onInput={(e) => setWhy(e.currentTarget.value)} placeholder={t('ret_cancel_ph')} />
      {a.error && <div class="error">{a.error.message}</div>}
    </Sheet>
  );
}
