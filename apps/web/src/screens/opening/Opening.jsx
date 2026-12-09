// #/opening — Bring in opening data (9 Dec 2026): the shop's real starting point from one Excel file.
// 1) Download the Excel to fill (your grades and accounts already in it). 2) Choose the filled file: every sheet is read
// on the phone and every row checked (@srs/core openingPlan) — what will be new, added to, left out, and what must be
// fixed first. Nothing is saved until "Save all of it"; the server checks the same plan again and saves everything at
// once. Each import is listed below with "Undo all of it" while nothing has been built on top of it.
import { useEffect, useRef, useState } from 'preact/hooks';
import { readOpeningBook, openingPlan, openingTemplate, OPENING_SECTIONS, OPENING_DAYS_BACK } from '@srs/core';
import { t } from '../../lib/i18n.js';
import { can, me, company } from '../../lib/session.js';
import { call } from '../../lib/api.js';
import { useAction } from '../../lib/action.js';
import { money, kg as kgText, shortDate, time } from '../../lib/format.js';
import { fmtDay } from '../../lib/docs.js';
import { go } from '../../lib/router.js';
import { forgetCatalog } from '../../lib/catalog.js';
import { makeXlsx, saveFile } from '../../lib/xlsx.js';
import { readWorkbook } from '../../lib/workbook.js';
import { toast } from '../../ui/toast.js';
import { Sheet } from '../../ui/Sheet.jsx';
import { Icon, TopBar, Skeleton } from '../../ui/kit.jsx';
import './opening.css';

const SEC_ICON = { rates: 'Tag', customers: 'Users', suppliers: 'Truck', stock: 'Boxes', money: 'Wallet' };
const FAM = { carbon: 'Carbon', alloy: 'Alloy', stainless: 'Stainless', tool: 'Tool' };
const KIND = { cash: 'Cash', bank: 'Bank', upi: 'UPI', paytm: 'Paytm', wallet: 'Wallet', safe: 'Safe', other: 'Other', od: 'OD', cc: 'CC' };
const SHAPE = { round: 'Round', square: 'Square', flat: 'Flat', block: 'Block', hex: 'Hex', plate: 'Plate' };
const side = (s) => t(s === 'pakka' ? 'bill_gst_short' : 'bill_none_short');
const amt = (col, v) => (col === 'kg' ? kgText(v) : money(v));
const addDays = (day, n) => new Date(Date.parse(`${day}T00:00:00Z`) + n * 86400000).toISOString().slice(0, 10);

// a problem's words: op_p_<code> with its values in order
const ARGS = {
  as_on_old: (p) => [p.days], unknown_sheet: (p) => [p.sheet], two_sheets: (p) => [t(`op_sec_${p.section}`), p.sheet, p.used],
  too_many_rows: (p) => [t(`op_sec_${p.section}`), p.max], cols_missing: (p) => [p.cols.join(', ')], bal_side_unclear: (p) => [p.col],
  stock_twice: (p) => [shortDate(p.at, company.value?.timezone)], total_differs: (p) => [p.row, amt(p.col, p.given), amt(p.col, p.sum)],
  total_ok: (p) => [amt(p.col, p.sum)], grade_bad: (p) => [p.grade], grade_unknown: (p) => [p.grade],
  dup_row: (p) => [p.row], dup_name: (p) => [p.row], phone_shared: (p) => [p.row], dup_gstin: (p) => [p.row], two_cash: (p) => [p.first],
  type_differs: (p) => [FAM[p.was], FAM[p.now]], type_guessed: (p) => [FAM[p.family]], rate_change: (p) => [money(p.was), money(p.now)],
  hsn_change: (p) => [p.was || '—', p.now], date_after: (p) => [fmtDay(p.date)], kg_unit: (p) => [p.text, p.kg], stock_has: (p) => [p.kg],
  phone_in_app: (p) => [p.name], exists: (p) => [p.name], exists_used: (p) => [p.name], exists_add: (p) => [p.name], similar: (p) => [p.name], is_drawer: (p) => [p.name],
  exists_opening: (p) => [p.name, (p.sides || []).map(side).join(', ')], kind_guessed: (p) => [KIND[p.kind]],
  kind_differs: (p) => [KIND[p.was] || p.was, KIND[p.now] || p.now], balance_change: (p) => [money(p.was), money(p.now)],
};
const say = (pr) => t(`op_p_${pr.code}`, ...(ARGS[pr.code] ? ARGS[pr.code](pr.p || {}) : [pr.p?.text ?? '']));
const TONE = { error: 'bad', warn: 'warn', info: 'neutral' };

/** One row of a sheet: what it is, what will happen, and anything to fix or check. */
function rowView(sec, r) {
  const v = r.v || {};
  if (sec === 'rates') return { t: v.code || '—', s: [v.sell != null && `${money(v.sell)}/kg`, v.cut ? `✂ ${money(v.cut)}` : null, v.family && FAM[v.family]].filter(Boolean).join(' · ') };
  if (sec === 'customers' || sec === 'suppliers') {
    const parts = ['pakka', 'kacha'].filter((s0) => v[s0]).map((s0) => `${side(s0)} ${money(v[s0])}`);
    return { t: v.name || '—', s: [v.phone, v.gstin, ...parts].filter(Boolean).join(' · ') };
  }
  if (sec === 'stock') return { t: [v.code, v.shape ? SHAPE[v.shape] : null].filter(Boolean).join(' ') || '—', s: [v.kg && kgText(v.kg), v.rate && `${money(v.rate)}/kg`, v.label].filter(Boolean).join(' · ') };
  return { t: v.name || '—', s: [v.kind && (v.credit_kind ? KIND[v.credit_kind] : KIND[v.kind]), v.balance != null && money(v.balance), v.credit_limit && `limit ${money(v.credit_limit)}`].filter(Boolean).join(' · ') };
}

/** What a section adds up to (for the plan and for past imports). */
function sumLines(sec, s) {
  if (!s) return [];
  if (sec === 'rates') return [t('op_sum_rates', s.new + (s.back || 0), s.rate, s.same)];
  if (sec === 'customers') return [t('op_sum_people', s.new, s.add, s.skip), t('op_sum_due', money(s.pakka), money(s.kacha)),
    ...(s.pakka_minus + s.kacha_minus ? [t('op_sum_adv', money(s.pakka_minus + s.kacha_minus))] : [])];
  if (sec === 'suppliers') return [t('op_sum_people', s.new, s.add, s.skip), t('op_sum_owe', money(s.pakka), money(s.kacha)),
    ...(s.pakka_minus + s.kacha_minus ? [t('op_sum_ahead', money(s.pakka_minus + s.kacha_minus))] : [])];
  if (sec === 'stock') return [t('op_sum_stock', s.lines, kgText(s.kg), money(s.value))];
  if (sec === 'money') return [t('op_sum_money', s.new + s.set, money(s.total))];
  return [];
}

function Section({ sec, s }) {
  const [all, setAll] = useState(false);
  const rank = (r) => (r.action === 'error' ? 0 : r.problems.some((p) => p.level === 'warn') ? 1 : 2);
  const rows = [...s.rows].sort((a, b) => rank(a) - rank(b) || a.n - b.n);
  const shown = all ? rows : rows.slice(0, 30);
  return (
    <div class="card op-sec">
      <div class="op-sec-h">
        <div class="iconbox tone-brand-soft"><Icon name={SEC_ICON[sec]} size={17} /></div>
        <div class="grow"><div class="t">{t(`op_sec_${sec}`)}</div><div class="s">{t('op_sheet', s.sheet)}</div></div>
        {s.sums.errors > 0 && <span class="chip tone-bad">{s.sums.errors}</span>}
      </div>
      <div class="op-sums">{sumLines(sec, s.sums).map((x) => <div>{x}</div>)}</div>
      {s.problems.map((p) => <div class={`notice tone-${TONE[p.level]} op-note`}>{say(p)}</div>)}
      {shown.map((r) => {
        const v = rowView(sec, r);
        return (
          <div class={`op-row ${r.action === 'error' ? 'bad' : ''}`}>
            <div class="op-n">{r.n}</div>
            <div class="grow" style="min-width:0">
              <div class="t">{v.t}</div>
              {v.s && <div class="s">{v.s}</div>}
              {r.problems.filter((p) => p.level !== 'info' || ['rate_change', 'hsn_change', 'exists', 'exists_add', 'balance_change', 'kg_unit', 'is_drawer', 'grade_back', 'no_balance', 'phone_many'].includes(p.code))
                .map((p) => <div class={`op-p ${TONE[p.level]}`}>{say(p)}</div>)}
            </div>
            <span class={`op-tag ${r.action}`}>{t(`op_a_${r.action}`)}</span>
          </div>);
      })}
      {rows.length > 30 && <button class="link" style="margin:8px 4px 2px" onClick={() => setAll(!all)}>{all ? t('op_show_less') : t('op_show_all', rows.length)}</button>}
    </div>
  );
}

const BLOCK = { customer: 'op_b_customer', supplier: 'op_b_supplier', supplier_paid: 'op_b_supplier_paid', stock: 'op_b_stock', grade: 'op_b_grade', rate: 'op_b_rate', account: 'op_b_account' };

export function Opening() {
  const [ctx, setCtx] = useState(null);
  const [hist, setHist] = useState(null);
  const [err, setErr] = useState(null);
  const [file, setFile] = useState(null);       // { name, hash, sheets: n, book }
  const [reading, setReading] = useState(false);
  const [asOf, setAsOf] = useState('');
  const [confirm, setConfirm] = useState(false);
  const [done, setDone] = useState(null);
  const [undo, setUndo] = useState(null);       // the import being undone
  const [why, setWhy] = useState('');
  const input = useRef(null);
  const save = useAction('openingImport');
  const undoA = useAction('openingUndo');
  const tz = company.value?.timezone;
  const load = () => Promise.all([call('openingContext').then((c) => { setCtx(c); setAsOf((d) => d || c.today); }), call('openingImports').then(setHist)])
    .catch((e) => setErr(e.message || t('err_generic')));
  useEffect(() => {
    if (!can('settings')) { go('/'); return undefined; }
    load();
    // back on this screen after using the app: whether an import can still be undone may have changed
    const again = () => { if (document.visibilityState === 'visible') call('openingImports').then(setHist).catch(() => {}); };
    addEventListener('focus', again); document.addEventListener('visibilitychange', again);
    return () => { removeEventListener('focus', again); document.removeEventListener('visibilitychange', again); };
  }, []);

  const perms = { ...(me.value?.perms || {}), kacha: can('kacha') };
  const plan = file && ctx ? openingPlan({ book: file.book, existing: ctx, asOf, perms }) : null;
  const sections = plan ? OPENING_SECTIONS.filter((s) => plan.sections[s]) : [];

  const template = () => {
    const name = `${(ctx?.shop || company.value?.name || 'shop').replace(/[^A-Za-z0-9]+/g, '-')}-opening-data.xlsx`;
    saveFile(makeXlsx(openingTemplate({ materials: ctx.materials, accounts: ctx.accounts, shop: ctx.shop })), name);
    toast(t('op_template_saved', name));
  };
  const choose = async (e) => {
    const f = e.currentTarget.files?.[0];
    e.currentTarget.value = '';
    if (!f) return;
    setReading(true); setErr(null); setDone(null); save.setError(null);
    try {
      const { sheets } = await readWorkbook(f);
      let hash = null;
      try { const d = await crypto.subtle.digest('SHA-256', await f.arrayBuffer()); hash = Array.from(new Uint8Array(d), (b) => b.toString(16).padStart(2, '0')).join(''); } catch { /* no hash: fine */ }
      setFile({ name: f.name, hash, sheets: sheets.length, book: readOpeningBook(sheets) });
      setTimeout(() => window.scrollTo({ top: 0 }), 0);
    } catch (x) {
      setFile(null);
      setErr(t(`op_err_${x.code || 'book_bad'}`) !== `op_err_${x.code || 'book_bad'}` ? t(`op_err_${x.code || 'book_bad'}`) : t('op_err_book_bad'));
    } finally { setReading(false); }
  };
  const run = () => save.run({ as_on: asOf, file_name: file.name, file_hash: file.hash, book: { sections: file.book.sections } })
    .then((r) => { setConfirm(false); setDone(r); setFile(null); forgetCatalog(); load(); window.scrollTo({ top: 0 }); })
    .catch(() => setConfirm(false));
  const runUndo = () => undoA.run({ import_id: undo.id, reason: why.trim() })
    .then((r) => {
      setUndo(null); setWhy(''); forgetCatalog(); load();
      toast(t('op_undo_done'));
      if (r?.kept_balances?.length) setErr(t('op_kept', r.kept_balances.map((x) => x.name).join(', ')));
    }).catch(() => {});

  const errN = plan ? plan.errors : 0;
  const allProblems = plan ? [...plan.problems] : [];
  if (!can('settings')) return null;
  return (
    <>
      <TopBar title={t('op_title')} sub={t('op_sub')} />
      <div class="page" style={`padding-bottom:${plan ? 160 : 40}px`}>
        {err && <div class="notice tone-warn" style="margin-bottom:12px">{err}</div>}
        {!ctx && !err && <Skeleton h={260} />}
        {done && (
          <div class="card op-done">
            <div class="iconbox tone-ok"><Icon name="CircleCheck" size={20} /></div>
            <div class="grow">
              <div class="t">{t('op_done')}</div>
              <div class="s">{[['customers', 'op_dn_customers'], ['suppliers', 'op_dn_suppliers'], ['rates', 'op_dn_grades'], ['stock_bills', 'op_dn_stock'], ['accounts', 'op_dn_accounts']]
                .filter(([k]) => done.counts?.[k] > 0).map(([k, w]) => t(w, done.counts[k])).join(' · ')}</div>
              <button class="link" style="margin-top:6px" onClick={() => go('/khata')}><Icon name="BookOpenText" size={15} />{t('op_done_next')}</button>
            </div>
          </div>)}

        {ctx && !plan && <>
          <div class="card op-step">
            <div class="iconbox tone-brand-soft"><Icon name="FileSpreadsheet" size={18} /></div>
            <div class="grow"><div class="t">{t('op_step1')}</div><div class="s">{t('op_step1_s')}</div>
              <button class="btn btn-ghost" style="margin-top:10px;min-height:44px" onClick={template}><Icon name="Download" size={17} />{t('op_template')}</button></div>
          </div>
          <div class="card op-step">
            <div class="iconbox tone-accent"><Icon name="Upload" size={18} /></div>
            <div class="grow"><div class="t">{t('op_step2')}</div><div class="s">{t('op_step2_s')}</div>
              <button class="btn btn-accent" style="margin-top:10px;min-height:46px" disabled={reading} onClick={() => input.current?.click()}>
                <Icon name="FolderOpen" size={18} />{reading ? t('op_reading') : t('op_choose')}</button></div>
          </div>
          <div class="faint op-tip">{t('op_tip')}</div>
        </>}
        <input ref={input} type="file" hidden accept=".xlsx,.xls,.csv,.txt,application/vnd.openxmlformats-officedocument.spreadsheetml.sheet,application/vnd.ms-excel,text/csv" onChange={choose} />

        {plan && <>
          <div class="card op-file">
            <Icon name="FileSpreadsheet" size={18} />
            <div class="grow" style="min-width:0"><div class="t">{file.name}</div><div class="s">{t('op_file', file.name.split('.').pop().toUpperCase(), sections.length)}</div></div>
            <button class="link" onClick={() => input.current?.click()} disabled={reading}>{t('op_choose_other')}</button>
          </div>
          <div class="lbl" style="margin-top:12px">{t('op_as_on')}</div>
          <div class="field"><input type="date" value={asOf} max={ctx.today} min={addDays(ctx.today, -OPENING_DAYS_BACK)} onInput={(e) => setAsOf(e.currentTarget.value)} /></div>
          <div class="faint" style="font-size:12.5px;font-weight:600;margin:4px 2px 0">{t('op_as_on_s')}</div>

          <div class={`card op-status tone-${errN ? 'bad' : plan.ok ? 'ok' : 'neutral'}`}>
            <Icon name={errN ? 'CircleAlert' : plan.ok ? 'CircleCheck' : 'Info'} size={20} />
            <div class="grow">
              <div class="t">{errN ? t(errN === 1 ? 'op_errors_1' : 'op_errors', errN) : plan.ok ? t('op_all_good') : t('op_nothing_new')}</div>
              {errN > 0 && <div class="s">{t('op_errors_s')}</div>}
              {!errN && plan.warnings > 0 && <div class="s">{t(plan.warnings === 1 ? 'op_warnings_1' : 'op_warnings', plan.warnings)}</div>}
            </div>
          </div>
          {allProblems.map((p) => <div class={`notice tone-${TONE[p.level]} op-note`}>{say(p)}</div>)}
          {sections.map((s) => <Section sec={s} s={plan.sections[s]} />)}
          {save.error && <div class="error" style="margin-top:12px">{save.error.message}</div>}
        </>}

        {hist && hist.length > 0 && !plan && <>
          <div class="sec"><h3>{t('op_history')}</h3></div>
          {hist.map((i) => (
            <div class="card op-hist">
              <div class="row" style="gap:10px;align-items:flex-start">
                <div class={`iconbox tone-${i.status === 'ok' ? 'ok' : 'neutral'}`}><Icon name={i.status === 'ok' ? 'FileCheck2' : 'Undo2'} size={17} /></div>
                <div class="grow" style="min-width:0">
                  <div class="t">{i.file_name || t('op_title')}</div>
                  <div class="s">{t('op_hist_line', `${shortDate(i.at, tz)} ${time(i.at, tz)}`, i.by || '—', fmtDay(i.as_on))}</div>
                  {OPENING_SECTIONS.filter((s) => i.summary?.[s]).flatMap((s) => sumLines(s, i.summary[s]).slice(0, 2).map((x) => <div class="op-hl"><Icon name={SEC_ICON[s]} size={13} />{x}</div>))}
                  {i.status === 'undone' && <div class="op-p neutral">{t('op_undone_line', shortDate(i.undone_at, tz), i.undone_by || '—', i.undo_reason || '')}</div>}
                  {i.status === 'ok' && i.blockers?.length > 0 && <div class="op-blocked">
                    <div class="op-p warn">{t('op_blocked')}</div>
                    {i.blockers.slice(0, 6).map((b) => <div class="op-p">• {t(BLOCK[b.kind] || 'op_b_account', b.name || '')}</div>)}
                    {i.blockers.length > 6 && <div class="op-p">• …</div>}
                    <div class="op-p neutral">{t('op_blocked_fix')}</div>
                  </div>}
                </div>
              </div>
              {i.status === 'ok' && !i.blockers?.length && <button class="btn btn-ghost btn-block" style="margin-top:10px;min-height:44px" onClick={() => { setUndo(i); setWhy(''); undoA.setError(null); }}>
                <Icon name="Undo2" size={17} />{t('op_undo')}</button>}
            </div>))}
        </>}
      </div>

      {plan && <div class="quotebar" style="display:grid;gap:6px">
        <button class="btn btn-accent btn-block" disabled={!plan.ok || save.busy} onClick={() => setConfirm(true)}><Icon name="Check" size={19} />{t('op_save')}</button>
        <div class="faint" style="font-size:12px;font-weight:600;text-align:center">{t('op_save_s')}</div>
      </div>}

      <Sheet open={confirm && plan} onClose={() => setConfirm(false)} title={t('op_confirm_t')}
        footer={<button class="btn btn-accent btn-block" disabled={save.busy || !plan?.ok} onClick={run}><Icon name="Check" size={19} />{save.busy ? t('op_saving') : t('op_save')}</button>}>
        <div class="s" style="font-weight:600;color:var(--ink-2)">{plan && t('op_confirm_s', fmtDay(asOf))}</div>
        {plan && sections.map((s) => (
          <div class="op-sum-line"><Icon name={SEC_ICON[s]} size={16} /><div class="grow"><b>{t(`op_sec_${s}`)}</b>{sumLines(s, plan.sections[s].sums).map((x) => <div class="s">{x}</div>)}</div></div>))}
        <div class="notice tone-neutral" style="margin-top:10px;font-size:13px">{t('op_confirm_undo')}</div>
        {save.error && <div class="error" style="margin-top:10px">{save.error.message}</div>}
      </Sheet>

      <Sheet open={!!undo} onClose={() => setUndo(null)} title={t('op_undo_t')}
        footer={<button class="btn btn-brand btn-block" disabled={!why.trim() || undoA.busy} onClick={runUndo}><Icon name="Undo2" size={18} />{t('op_undo')}</button>}>
        <div class="s" style="font-weight:600;color:var(--ink-2)">{t('op_undo_s')}</div>
        <div class="lbl" style="margin-top:12px">{t('op_undo_why')}</div>
        <div class="field"><input value={why} maxLength={300} onInput={(e) => setWhy(e.currentTarget.value)} /></div>
        {undoA.error && <div class="error" style="margin-top:10px">{undoA.error.message}</div>}
      </Sheet>
    </>
  );
}
