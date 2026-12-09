// Reading a whole Excel file on the phone (9 Dec 2026): every sheet, real row numbers, shared strings, the template.
import test from 'node:test';
import assert from 'node:assert/strict';
import { zipSync, strToU8 } from 'fflate';
import * as core from '../../../packages/core/src/index.js';
import { xlsxSheets, readWorkbook } from '../src/lib/workbook.js';
import { makeXlsx } from '../src/lib/xlsx.js';

const fileOf = (bytes, name) => ({ name, arrayBuffer: async () => bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) });

test('the template written by the app reads back sheet by sheet', async () => {
  const sheets = core.openingTemplate({ materials: [{ id: 'm', code: 'EN8', family: 'carbon', active: true, sell_rate: 92, cut_rate: 0.4, hsn: '7214' }], accounts: [] });
  const back = await xlsxSheets(makeXlsx(sheets));
  assert.deepEqual(back.map((s) => s.name), sheets.map((s) => s.name));
  assert.deepEqual(back[1].rows[1], ['EN8', 'Carbon', 92, 0.4, '7214', '']);
  const book = core.readOpeningBook(back);
  assert.deepEqual(Object.keys(book.sections).sort(), ['customers', 'money', 'rates', 'stock', 'suppliers']);
  assert.equal(book.sections.money.rows[0].cells.name, 'Cash drawer');
});

test('an Excel file as Excel saves it: shared strings, rich text, gaps between rows, & signs, numbers', async () => {
  const xml = (s) => strToU8(`<?xml version="1.0" encoding="UTF-8" standalone="yes"?>${s}`);
  const files = {
    'xl/workbook.xml': xml('<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Notes" sheetId="1" r:id="rId2"/><sheet name="Party &amp; balance" sheetId="2" r:id="rId1"/></sheets></workbook>'),
    'xl/_rels/workbook.xml.rels': xml('<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="x" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="x" Target="/xl/worksheets/sheet2.xml"/></Relationships>'),
    'xl/sharedStrings.xml': xml('<sst><si><t>Party name</t></si><si><r><t>GST </t></r><r><rPr><b/></rPr><t>bill</t></r></si><si><t xml:space="preserve">Sharma &amp; Sons </t></si><si><t>शर्मा</t></si></sst>'),
    'xl/worksheets/sheet1.xml': xml('<worksheet><sheetData><row r="2"><c r="B2" t="s"><v>0</v></c><c r="C2" t="s"><v>1</v></c></row>'
      + '<row r="4"><c r="B4" t="s"><v>2</v></c><c r="C4"><v>25000.5</v></c><c r="D4" s="3"/></row><row r="5"><c r="B5" t="inlineStr"><is><t>Gupta</t></is></c><c r="C5" t="str"><v>1,200 Dr</v></c></row>'
      + '<row r="6"><c r="B6" t="s"><v>3</v></c><c r="C6" t="b"><v>1</v></c></row></sheetData></worksheet>'),
    'xl/worksheets/sheet2.xml': xml('<worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>hello</t></is></c></row></sheetData></worksheet>'),
  };
  const { kind, sheets } = await readWorkbook(fileOf(zipSync(files), 'dad.xlsx'));
  assert.equal(kind, 'xlsx');
  assert.deepEqual(sheets.map((s) => s.name), ['Notes', 'Party & balance']);
  const r = sheets[1].rows;
  assert.equal(r.length, 6);
  assert.deepEqual(r[0], []);
  assert.deepEqual(r[1], ['', 'Party name', 'GST bill']);
  assert.deepEqual(r[3], ['', 'Sharma & Sons ', 25000.5, '']);
  assert.deepEqual(r[4], ['', 'Gupta', '1,200 Dr']);
  assert.deepEqual(r[5], ['', 'शर्मा', 'TRUE']);
  // and the opening reader finds the header on row 2 and the people on rows 4 and 5 (Excel's own numbers)
  const book = core.readOpeningBook(sheets);
  assert.deepEqual(book.sections.customers.rows.map((x) => [x.n, x.cells.name, x.cells.pakka]), [[4, 'Sharma & Sons ', 25000.5], [5, 'Gupta', '1,200 Dr'], [6, 'शर्मा', 'TRUE']]);
});

test('CSV and broken files', async () => {
  const csv = strToU8('﻿Customer name,Phone,No bill\n"Malik, Tools",98100 12345,"5,000"\n');
  const { kind, sheets } = await readWorkbook(fileOf(csv, 'list.csv'));
  assert.equal(kind, 'csv');
  assert.deepEqual(sheets, [{ name: 'list', rows: [['Customer name', 'Phone', 'No bill'], ['Malik, Tools', '98100 12345', '5,000']] }]);
  await assert.rejects(readWorkbook(fileOf(strToU8('PK\u0003\u0004 not really a zip'), 'x.xlsx')), (e) => e.code === 'book_bad');
  await assert.rejects(readWorkbook(fileOf(strToU8('%PDF-1.7'), 'x.pdf')), (e) => e.code === 'book_pdf');
  await assert.rejects(readWorkbook(fileOf(new Uint8Array(0), 'x.xlsx')), (e) => e.code === 'book_empty');
});
