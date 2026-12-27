"""Run production selection code: scan/highlight supplementary kanji in UTF-16 DOM ranges."""
import json
from pathlib import Path
import shutil
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]

@unittest.skipUnless(shutil.which('node'), 'node required')
class SelectionUnicodeTests(unittest.TestCase):
    def test_scan_limits_are_codepoints_and_dom_ranges_remain_utf16(self):
        source = ROOT / 'Features/Reader/ReaderWebView/selection.js'
        script = r'''
const assert = require('assert');
global.Node = { TEXT_NODE: 3 };
global.NodeFilter = { SHOW_TEXT:4, SHOW_ELEMENT:1, FILTER_ACCEPT:1, FILTER_REJECT:2, FILTER_SKIP:3 };
global.window = { getSelection: () => null, scanNonJapaneseText: false };
global.document = { addEventListener() {}, elementFromPoint: () => null, body: {} };
global.CSS = { highlights: new Map() };
let message;
global.webkit = { messageHandlers: { textSelected: { postMessage: m => message = m } } };
eval(require('fs').readFileSync(SOURCE, 'utf8'));
const select = window.hoshiSelection;
assert(select.isJapaneseChar('𠮷'));
assert(!select.isScanBoundary('・'));
for (const delimiter of '。！？!?、，,「」『』…（）()【】．.：:；;“”〝〟〈〉《》　') {
    assert(select.isScanBoundary(delimiter), delimiter);
}
const first = { nodeType: 3, textContent: '𠮷野' }, second = { nodeType: 3, textContent: '家です。' };
select.getCharacterAtPoint = () => ({ node: first, offset: 0 });
const realParagraph = select.findParagraph;
const realWalker = select.createWalker;
select.findParagraph = () => document.body;
select.createWalker = () => ({
  currentNode: first,
  nextNode() { if (this.currentNode === first) return this.currentNode = second; return null; },
  previousNode() { if (this.currentNode === second) return this.currentNode = first; return null; }
});
assert.equal(select.precedingText(select.createWalker(), {node:second,offset:0}, false), '𠮷野');
assert.equal(select.precedingText(select.createWalker(), {node:second,offset:1}, false), '野家');
assert.equal(select.precedingText(select.createWalker(), {node:first,offset:0}, false), '');
const realSentence = select.getSentence;
select.getSentence = () => '𠮷野家です。';
select.getSelectionRect = () => ({x:0,y:0,width:10,height:10});
for (const [limit, expected] of [[1, '𠮷'], [2,'𠮷野'], [3,'𠮷野家'], [20,'𠮷野家です']]) {
  select.clearSelection();
  assert.equal(select.selectText(0, 0, limit), expected);
  assert.equal(message.text, expected);
  const rebuilt = select.selection.ranges.map(r => r.node.textContent.slice(r.start,r.end)).join('');
  assert.equal(rebuilt, expected);
}
select.clearSelection(); select.selectText(0,0,3);
const ranges=[];
document.createRange = () => { const r={setStart(node,offset){this.start=offset;},setEnd(node,offset){this.end=offset;}}; ranges.push(r); return r; };
global.Highlight = class { constructor(...r) { this.ranges=r; } clear() { this.ranges=[]; } };
select.highlightSelection(1);
assert.equal(ranges[0].end,2);

// A physical OCR line break can occur inside a conjugation. Keep it out of
// the logical match and the selected glyphs while reporting the source offset.
select.getSentence = realSentence;
const base = {nodeType:3, textContent: '𠮷は'}, wrapped = {nodeType:3, textContent: '食べ\nなくちゃ。'};
select.getCharacterAtPoint = () => ({node: wrapped, offset: 0});
select.createWalker = () => ({
  nextNode() { return null; },
  previousNode() { return this.currentNode === wrapped ? this.currentNode = base : null; }
});
select.clearSelection();
assert.equal(select.selectText(0, 0, 16), '食べ'); // Ordinary prose still stops.
select.clearSelection();
window.hoshiManga = {paintWordHighlight: () => true, clearWordHighlight() {}};
document.body.closest = () => ({dataset:{hoshiBlock:'p1b2', ocrText:base.textContent + wrapped.textContent}});
assert.equal(select.selectText(0, 0, 16), '食べなくちゃ');
assert.equal(message.precedingText, '𠮷は');
assert.equal(select.precedingText(select.createWalker(), {node:wrapped,offset:3}, {...message.mangaContext, offset:6}), 'は食べ');
assert.deepStrictEqual(message.mangaContext, {id:'p1b2', text:'𠮷は食べ\nなくちゃ。', offset:3});
ranges.length = 0;
assert(select.highlightSelection(6));
assert.deepStrictEqual(ranges.map(r=>[r.start,r.end]), [[0,2], [3,7]]);
assert.equal(message.sentence, '𠮷は食べなくちゃ。');

// With no lesson or ruby, lookup, context and Anki must use the same whole
// word. An empty OCR line separates passages, even across base text nodes.
function tap(parts, index, offset, canonical = parts.join('')) {
  const nodes = parts.map(textContent => ({nodeType:3, textContent}));
  document.body.closest = () => ({dataset:{hoshiBlock:'p1b3', ocrText:canonical}});
  select.createWalker = () => ({
    nextNode() { return this.currentNode = nodes[nodes.indexOf(this.currentNode) + 1]; },
    previousNode() { return this.currentNode = nodes[nodes.indexOf(this.currentNode) - 1]; }
  });
  select.clearSelection();
  return select.selectText(0, 0, 16, {node:nodes[index], offset});
}
const lines = ['終。読', 'ん\n', 'だこと', '\n', '\n次だ。'];
assert.equal(tap(lines, 0, 2), '読んだこと');
assert.equal(message.sentence, '読んだこと');
assert.equal(message.mangaContext.offset, 2);
assert.equal(tap(lines, 2, 0), 'だこと');
assert.equal(message.sentence, '読んだこと');
assert.equal(message.precedingText, '。読ん');
assert.equal(tap(lines, 4, 1), '次だ');
assert.equal(message.sentence, '次だ。');
assert.equal(message.precedingText, '');
assert.equal(tap(['書か\r', '\nないで。'], 0, 0), '書かないで');
assert.equal(message.sentence, '書かないで。');
assert.equal(tap(['読ん\nだこと'], 0, 0, '読ん\nでない'), '読ん');
assert.equal(message.mangaContext, null);
assert.equal(message.sentence, '読ん');
assert.equal(tap(['高さ3.', '5m\nです。'], 0, 0), '高さ3.5mです');
assert.equal(message.sentence, '高さ3.5mです。');
assert.equal(tap(['高さ3.', '5m\nです。'], 1, 0), '5mです');
assert.equal(message.sentence, '高さ3.5mです。');

// Tapping the last glyph in a word can require highlighting earlier base
// glyphs in a separate ruby span. Never paint a stale or mismatched prefix.
assert.equal(tap(['し', 'おりをありがとう。'], 1, 1), 'りをありがとう');
ranges.length = 0;
assert(!select.highlightSelection(3, message.selectionId, 'そお'));
assert(select.highlightSelection(3, message.selectionId, 'しお'));
assert.deepStrictEqual(ranges.map(r=>[r.start,r.end]), [[0,1], [0,1], [1,2]]);
assert.equal(tap(['𠮷野家'], 0, 2), '野家');
ranges.length = 0;
assert(select.highlightSelection(2, message.selectionId, '𠮷'));
assert.deepStrictEqual(ranges.map(r=>[r.start,r.end]), [[0,2], [2,3]]);

// Exercise the production TreeWalker filter and paragraph selection too.
window.hoshiManga = null;
window.scanNonJapaneseText = true;
select.findParagraph = realParagraph;
select.createWalker = realWalker;
const element = tag => ({
    nodeType: 1, matches: selector => selector.split(', ').includes(tag),
    closest(selector) { return this.matches(selector) ? this : null; }
});
function scan(parts, index, offset = 0, limit = 16) {
  const p = element('p');
  const nodes = parts.map(part => typeof part === 'string'
    ? {nodeType:3, textContent:part, parentElement:p} : part);
  document.createTreeWalker = (root, mask, filter) => {
    const accepted = nodes.filter(n => (mask & (1 << (n.nodeType - 1))) &&
        filter.acceptNode(n) === NodeFilter.FILTER_ACCEPT);
    return {
        nextNode() { return this.currentNode = accepted[accepted.indexOf(this.currentNode) + 1]; },
        previousNode() { return this.currentNode = accepted[accepted.indexOf(this.currentNode) - 1]; }
    };
  };
  select.clearSelection();
  const text = select.selectText(0, 0, limit, {node:nodes[index], offset});
  assert.equal(select.selection.ranges.map(r=>r.node.textContent.slice(r.start,r.end)).join(''), text);
  return text;
}
for (const word of ['1,000円', '2.5次元', '３．５', '３，０００円', '𝟙.𝟚次元']) {
  assert.equal(scan([word + '。'], 0), word);
  assert.equal(message.sentence, word + '。');
}
for (const ch of ['\u001C', '\u001F', '\u0085', '\u2028']) assert.equal(scan(['猫' + ch + '犬'], 0), '猫');
assert.equal(scan(['第2.', '', '5話。'], 0), '第2.5話');
assert.equal(message.sentence, '第2.5話。');
assert.equal(scan(['第2', '', '.', '', '5話。'], 4), '5話');
assert.equal(message.sentence, '第2.5話。');
assert.equal(scan(['第2.', '', '5話。'], 0, 0, 3), '第2');
assert.equal(scan(['第2.', element('br'), '5話。'], 0), '第2');
for (const tag of ['br','li','hr','h2','tr','pre','caption','summary']) {
  const parts = ['太郎',element(tag),'にわ'];
  assert.equal(scan(parts,0),'太郎');
  assert.equal(message.sentence,'太郎');
  assert.equal(scan(parts,2),'にわ');
  assert.equal(message.precedingText,'');
  assert.equal(message.sentence,'にわ');
}
assert.equal(scan(['猫ﾀｲﾌ', 'ﾟ', '次元'], 2), '次元');
assert.equal(message.precedingText,'ﾀｲﾌﾟ');
const other = {nodeType:3, parentElement:element('li'), textContent:'太郎'};
assert.equal(scan([other, 'はなし'], 1), 'はなし');
assert.equal(message.precedingText,'');
for (const previous of ['太郎\n', '太郎\u0085', '—', '- ', '－']) {
  assert.equal(scan([previous, 'なのか'], 1), 'なのか');
  assert.equal(message.precedingText,'');
}

'''.replace('SOURCE', json.dumps(str(source)))
        subprocess.run(['node', '-e', script], check=True, timeout=10)

if __name__ == '__main__':
    unittest.main()
