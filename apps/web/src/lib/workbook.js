// Reading a whole Excel / CSV file on the phone (9 Dec 2026, opening data): every sheet with its name and its rows,
// each row at its real row number (so "row 12" on the screen is row 12 in Excel). Nothing leaves the phone.
//   .xlsx (Excel 2007+, also what Google Sheets / LibreOffice save) · .xls (Excel 97–2003, via xls.js) ·
//   a web page saved as ".xls" (some software does that) · .csv / text.
// The .xlsx reader is plain text work (no DOM), so the tests run it in Node too.
import { csvRows } from '../../../../packages/core/src/bankStatement.js';   // (relative: the web tests run it in plain Node)
import { xlsSheets } from './xls.js';

export class BookError extends Error {
  constructor(code) { super(code); this.code = code; }
}

const ENT = { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'" };
const unxml = (s) => String(s).replace(/&(#x[0-9a-f]+|#\d+|[a-z]+);/gi, (m, e) => {
  if (e[0] === '#') return String.fromCodePoint(e[1] === 'x' || e[1] === 'X' ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10));
  return ENT[e] ?? m;
});
const attr = (tag, name) => { const m = tag.match(new RegExp(`\\s${name}="([^"]*)"`)); return m ? unxml(m[1]) : null; };
const texts = (xml) => [...String(xml).replace(/<rPh\b[\s\S]*?<\/rPh>/g, '').matchAll(/<t\b[^>]*>([\s\S]*?)<\/t>|<t\b[^>]*\/>/g)].map((m) => unxml(m[1] || '')).join('');
const colNo = (ref) => { const m = String(ref || '').match(/^([A-Z]+)/); return m ? [...m[1]].reduce((n, ch) => n * 26 + ch.charCodeAt(0) - 64, 0) - 1 : -1; };

/** The bytes of an .xlsx file → [{ name, rows }] in the workbook's order. */
export async function xlsxSheets(u8) {
  const { unzipSync, strFromU8 } = await import('fflate');
  let files;
  try {
    files = unzipSync(u8, { filter: (f) => /^xl\/(sharedStrings|workbook)\.xml$|^xl\/worksheets\/[^/]+\.xml$|^xl\/_rels\/workbook\.xml\.rels$/.test(f.name) });
  } catch { throw new BookError('book_bad'); }
  const read = (name) => (files[name] ? strFromU8(files[name]) : null);
  const shared = [];
  const ss = read('xl/sharedStrings.xml');
  if (ss) for (const m of ss.matchAll(/<si\b[^>]*>([\s\S]*?)<\/si>|<si\b[^>]*\/>/g)) shared.push(texts(m[1] || ''));
  const rels = {};
  for (const m of (read('xl/_rels/workbook.xml.rels') || '').matchAll(/<Relationship\b[^>]*>/g)) {
    const id = attr(m[0], 'Id'); const target = attr(m[0], 'Target');
    if (id && target) rels[id] = target.startsWith('/') ? target.slice(1) : `xl/${target.replace(/^\.\//, '')}`;
  }
  const list = [...(read('xl/workbook.xml') || '').matchAll(/<sheet\b[^>]*>/g)].map((m) => ({ name: attr(m[0], 'name') || 'Sheet', path: rels[attr(m[0], 'r:id')] }));
  if (!list.length) Object.keys(files).filter((f) => f.startsWith('xl/worksheets/')).sort().forEach((f, i) => list.push({ name: `Sheet${i + 1}`, path: f }));
  const out = [];
  for (const sh of list) {
    const xml = sh.path && read(sh.path);
    if (xml == null) continue;
    const rows = [];
    let next = 0;
    for (const rm of xml.matchAll(/<row\b([^>]*?)(?:\/>|>([\s\S]*?)<\/row>)/g)) {
      const r = attr(`<row ${rm[1]}>`, 'r');
      const at = r ? Number(r) - 1 : next;
      next = at + 1;
      const cells = [];
      let k = 0;
      for (const cm of (rm[2] || '').matchAll(/<c\b([^>]*?)(?:\/>|>([\s\S]*?)<\/c>)/g)) {
        const tag = `<c ${cm[1]}>`;
        const ref = attr(tag, 'r');
        const i = ref ? colNo(ref) : k;
        const type = attr(tag, 't');
        const body = cm[2] || '';
        const v = (body.match(/<v\b[^>]*>([\s\S]*?)<\/v>/) || [])[1];
        let val = '';
        if (type === 's') val = shared[Number(v)] ?? '';
        else if (type === 'inlineStr') val = texts(body);
        else if (type === 'str' || type === 'e') val = v != null ? unxml(v) : '';
        else if (type === 'b') val = v === '1' ? 'TRUE' : 'FALSE';
        else if (v != null && v !== '' && !Number.isNaN(Number(v))) val = Number(v);
        else if (v != null) val = unxml(v);
        cells[i] = val; k = i + 1;
      }
      rows[at] = Array.from(cells, (x) => (x == null ? '' : x));
    }
    out.push({ name: sh.name, rows: Array.from(rows, (x) => x || []) });
  }
  if (!out.length) throw new BookError('book_bad');
  return out;
}

// a web page saved as ".xls": each table row (browser only — it needs the DOM)
function htmlSheets(text, name) {
  const doc = new DOMParser().parseFromString(text, 'text/html');
  const tables = [...doc.querySelectorAll('table')];
  return (tables.length ? tables : [doc]).map((tb, i) => ({
    name: tables.length > 1 ? `${name} ${i + 1}` : name,
    rows: [...tb.querySelectorAll('tr')].map((tr) => [...tr.querySelectorAll('th,td')].map((td) => td.textContent.replace(/\s+/g, ' ').trim())),
  }));
}

/** A file the person chose → { kind: 'xlsx' | 'xls' | 'html' | 'csv', sheets: [{ name, rows }] }. */
export async function readWorkbook(file) {
  const u8 = new Uint8Array(await file.arrayBuffer());
  if (!u8.length) throw new BookError('book_empty');
  const base = String(file.name || 'Sheet').replace(/\.[^.]+$/, '') || 'Sheet';
  if (u8[0] === 0x50 && u8[1] === 0x4b) return { kind: 'xlsx', sheets: await xlsxSheets(u8) };
  if (u8[0] === 0xd0 && u8[1] === 0xcf && u8[2] === 0x11 && u8[3] === 0xe0) {
    try { return { kind: 'xls', sheets: xlsSheets(u8) }; } catch { throw new BookError('book_bad'); }
  }
  if (u8[0] === 0x25 && u8[1] === 0x50 && u8[2] === 0x44 && u8[3] === 0x46) throw new BookError('book_pdf');
  const text = new TextDecoder('utf-8').decode(u8).replace(/^﻿/, '');
  if (/^\s*</.test(text) && typeof DOMParser !== 'undefined') return { kind: 'html', sheets: htmlSheets(text, base) };
  if (/[\u0000-\u0008]/.test(text.slice(0, 2000))) throw new BookError('book_bad');
  return { kind: 'csv', sheets: [{ name: base, rows: csvRows(text) }] };
}
