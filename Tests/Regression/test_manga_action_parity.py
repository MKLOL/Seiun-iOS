"""Run the two readers' placement functions against identical measured CSS boxes."""
import os
import shutil
import subprocess
import unittest
from pathlib import Path


class MangaActionParityTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which("node"), "node is required for the two readers' JavaScript")
    def test_revealed_toolbar_matches_android(self):
        root = Path(__file__).resolve().parents[2]
        android = Path(os.environ.get("SEIUN_ANDROID_ROOT", root.parent / "seiun-android"))
        if not android.exists() and "SEIUN_ANDROID_ROOT" not in os.environ:
            self.skipTest("Set SEIUN_ANDROID_ROOT or check out seiun-android beside the iOS repo")
        kotlin = (android / "app/src/main/java/moe/antimony/hoshi/features/mangareader/MangaPageHtml.kt").read_text()
        swift = (root / "Features/MangaReader/MangaPageHtml.swift").read_text()

        def methods(source, first, following):
            start = source.index(first + ": function(")
            return source[start:source.index(following + ": function(", start)]

        script = (
            "const ios = {\n"
            + methods(swift, "hostScale", "imageCropFromHostRect")
            + methods(swift, "renderedBoxRect", "actionLayoutProbe")
            + "\n};\nconst android = {\n"
            + methods(kotlin, "dictionaryOnLeft", "tryWrapFallback")
            + "\n};\n"
        )
        subprocess.run(["node", "-"], input=script + FIXTURE, text=True, check=True, timeout=10)


FIXTURE = r"""
const assert = require('node:assert/strict');

function check(scale, side, height, paired, spill, position) {
  // Compare equal measured rows and equal usable bounds. Android receives insets in
  // screen pixels. The frame on iOS already reserves four CSS pixels at each edge.
  const [width, rowHeight] = paired ? [55, 26] : [30, 30];
  const viewport = {width: 768 / scale, height: 1024 / scale, offsetLeft: 0, offsetTop: 0};
  const inset = 4, margin = 3;
  const clearance = position === 'side' ? 80 : position === 'close' ? 49 : 8;
  const x = side === 'left' ? clearance : viewport.width - clearance - 44;
  const y = position === 'below' ? 12 : 64;
  const rendered = {x, y, left: x, top: y, right: x + 44, bottom: y + height, width: 44, height};
  const initial = {left: rendered.right - width, top: y - rowHeight - 3, width, height: rowHeight};
  const icon = {offsetWidth: paired ? 26 : width, setAttribute() {}};
  const actions = {
    offsetWidth: width, offsetHeight: rowHeight, dataset: {}, style: {setProperty() {}},
    classList: {add() {}}, setAttribute() {}, toggleAttribute() {},
    getBoundingClientRect: () => initial,
    querySelector: selector => selector.includes('.ocr-ai-btn') || (paired && selector === '.ocr-copy-btn') ? icon : null
  };
  const frame = {clientWidth: 768, clientHeight: 1024, offsetTop: 0,
    getBoundingClientRect: () => ({left: 0, top: 0}), querySelector: () => actions};
  const text = {getBoundingClientRect: () => rendered};
  const box = {
    offsetLeft: x + spill, offsetTop: y + spill, clientWidth: 44 - 2 * spill, clientHeight: height - spill,
    classList: {contains: name => name === 'revealed'}, dataset: {}, hasAttribute: () => false,
    getBoundingClientRect: () => ({left: x + spill, top: y + spill, right: x + 44 - spill, bottom: y + height}),
    querySelector: selector => selector === 'p' ? text : actions, closest: () => frame
  };
  global.document = {querySelector: () => frame};
  global.window = {visualViewport: viewport, hoshiOcrBoxExtent: () => rendered, hoshiManga: ios};
  Object.assign(android, {hostScale: () => scale, actionInsets: Array(4).fill(inset * scale)});
  Object.assign(ios, {hostScaleValue: scale, bubbleText: () => '本', renderedTextRects: () => [rendered]});

  android.updateActionPlacement(box);
  const delta = actions.style.transform.match(/translate\(([-.\d]+)px,\s*([-.\d]+)px\)/);
  const reference = [initial.left + Number(delta[1]), initial.top + Number(delta[2])];
  const label = JSON.stringify({scale, side, height, paired, spill, position});
  const onSide = position === 'side' || position === 'close';
  const expectedX = onSide
    ? (side === 'left' ? x - margin - width : rendered.right + margin)
    : (side === 'left' ? inset : viewport.width - width - inset);
  const expectedY = onSide ? y : position === 'above' ? y - rowHeight - margin : rendered.bottom + margin;
  assert.deepEqual(reference, [expectedX, expectedY], label);
  ios.placeActions(box);
  assert.equal(actions.dataset.placement, onSide ? side : position, label);
  assert.deepEqual([parseFloat(actions.style.left), parseFloat(actions.style.top)], reference, label);
}

for (const scale of [1, 1.5, 2, 3])
  for (const side of ['left', 'right'])
    for (const height of [26, 80, 200, 260])
      for (const paired of [false, true])
        for (const spill of [0, 6])
          for (const position of paired ? ['side', 'above', 'below'] : ['side', 'above', 'below', 'close'])
            check(scale, side, height, paired, spill, position);
"""


if __name__ == "__main__":
    unittest.main()
