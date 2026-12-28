// SPDX-License-Identifier: GPL-3.0-or-later

/// WebKit returns separate rectangles for a ruby base, the kana after it, and
/// ranges on either side of a tap. A word gets one background per visual line.
/// Callers supply just the selected base characters, never the readings.
nonisolated let wordHighlightScript = """
function paintWordRuns(layer, container, fragments, vertical) {
    const runs = [];
    for (const fragment of fragments) {
        for (const r of fragment.getClientRects()) {
            if (r.width <= 0 || r.height <= 0) continue;
            const last = runs.at(-1);
            // Adjacent columns can overlap slightly. The centre of the new
            // fragment must still be inside the same line to join the run.
            const centre = vertical ? r.left + r.width / 2 : r.top + r.height / 2;
            if (last && (vertical ? centre > last.left && centre < last.right
                                  : centre > last.top && centre < last.bottom)) {
                last.left = Math.min(last.left, r.left);
                last.top = Math.min(last.top, r.top);
                last.right = Math.max(last.right, r.right);
                last.bottom = Math.max(last.bottom, r.bottom);
            } else {
                runs.push({left:r.left, top:r.top, right:r.right, bottom:r.bottom});
            }
        }
    }
    if (!runs.length) { layer.replaceChildren(); return; }
    const origin = container.getBoundingClientRect();
    const x = container.scrollLeft - origin.left, y = container.scrollTop - origin.top;
    layer.replaceChildren(...runs.map(r => {
        const mark = document.createElement('span');
        mark.style.left = (r.left + x) + 'px';
        mark.style.top = (r.top + y) + 'px';
        mark.style.width = (r.right - r.left) + 'px';
        mark.style.height = (r.bottom - r.top) + 'px';
        return mark;
    }));
}
"""
