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
const first = { textContent: '𠮷野' }, second = { textContent: '家です。' };
select.getCharacterAtPoint = () => ({ node: first, offset: 0 });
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
const base = {textContent: '𠮷は'}, wrapped = {textContent: '食べ\nなくちゃ。'};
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
  const nodes = parts.map(textContent => ({textContent}));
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

'''.replace('SOURCE', json.dumps(str(source)))
        subprocess.run(['node', '-e', script], check=True, timeout=10)

if __name__ == '__main__':
    unittest.main()
