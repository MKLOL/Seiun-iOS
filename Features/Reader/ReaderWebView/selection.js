//
//  selection.js
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

window.hoshiSelection = {
    selection: null,
    nextSelectionId: 0,
    scanDelimiters: '。！？!?、，,「」『』…（）()【】．.：:；;“”〝〟〈〉《》',
    sentenceDelimiters: '。！？.!?\n\r\u0085\u2028\u2029',
    trailingSentenceChars: '。、！？…‥」』）)】〉》〕｝}］]',
    brackets: {'「':'」', '『': '』', '（':'）', '(':')', '【':'】', '〈':'〉', '《':'》', '〔':'〕', '｛':'｝', '{':'}', '［':'］', '[':']'},

    isVertical() {
        return window.getComputedStyle(document.body).writingMode === "vertical-rl";
    },

    isScanBoundary(char) {
        return /^[\p{White_Space}\u001C-\u001F]$/u.test(char) || this.scanDelimiters.includes(char);
    },

    isJapaneseChar(char) {
        return /[\p{Script=Han}\u3040-\u30ff\uff66-\uff9f]/u.test(char);
    },

    isJapaneseText(text) {
        for (const char of text) {
            if (this.isJapaneseChar(char)) {
                return true;
            }
        }
        return false;
    },

    allowsScanText(text) {
        return window.scanNonJapaneseText !== false || this.isJapaneseText(text);
    },
    
    isFurigana(node) {
        const el = node.nodeType === Node.TEXT_NODE ? node.parentElement : node;
        return !!el?.closest('rt, rp');
    },
    
    isTranslationButton(node) {
        const el = node.nodeType === Node.TEXT_NODE ? node.parentElement : node;
        return !!el?.closest('.hoshi-tl');
    },

    blockSelector: 'p, div, li, ul, ol, dt, dd, td, th, blockquote, h1, h2, h3, h4, h5, h6, hr, pre, tr, caption, summary, .glossary-content',

    findParagraph(node) {
        let el = node.nodeType === Node.TEXT_NODE ? node.parentElement : node;
        return el?.closest(this.blockSelector) || null;
    },

    createWalker(rootNode, includeBreaks = false) {
        const root = rootNode || document.body;
        const mask = NodeFilter.SHOW_TEXT | (includeBreaks ? NodeFilter.SHOW_ELEMENT : 0);
        return document.createTreeWalker(root, mask, {
            acceptNode: n => {
                if (this.isFurigana(n) || this.isTranslationButton(n)) return NodeFilter.FILTER_REJECT;
                if (n.nodeType === Node.TEXT_NODE)
                    return n.textContent ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_SKIP;
                if (n.matches('br, ' + this.blockSelector)) return NodeFilter.FILTER_ACCEPT;
                return NodeFilter.FILTER_SKIP;
            }
        });
    },

    // Include explicit breaks in the walk. On a backward step WebKit can
    // enter the last text node of another block before visiting its parent.
    lineWalker(container) {
        const walker = this.createWalker(container, true);
        const sameLine = node => node?.nodeType === Node.TEXT_NODE &&
            (this.findParagraph(node) || document.body) === container ? node : null;
        return {
            set currentNode(node) { walker.currentNode = node; },
            previousNode: () => sameLine(walker.previousNode()),
            nextNode: () => sameLine(walker.nextNode()),
            neighbor(direction) {
                const here = walker.currentNode;
                const text = this[direction]()?.textContent || '';
                walker.currentNode = here;
                return text;
            }
        };
    },

    inCharRange(charRange, x, y) {
        const rects = charRange.getClientRects();
        if (rects.length) {
            for (const rect of rects) {
                if (x >= rect.left && x <= rect.right && y >= rect.top && y <= rect.bottom) {
                    return true;
                }
            }
            return false;
        }
        const rect = charRange.getBoundingClientRect();
        return x >= rect.left && x <= rect.right && y >= rect.top && y <= rect.bottom;
    },

    rectDistance(rect, x, y) {
        const dx = x < rect.left ? rect.left - x : (x > rect.right ? x - rect.right : 0);
        const dy = y < rect.top ? rect.top - y : (y > rect.bottom ? y - rect.bottom : 0);
        return Math.hypot(dx, dy);
    },

    getMangaBoxAtPoint(x, y) {
        const el = document.elementFromPoint(x, y);
        const direct = el?.closest?.('.ocr-box.revealed');
        if (direct) {
            return direct;
        }
        return window.hoshiManga?.hitSlopBoxAt?.(x, y) || null;
    },

    getCharacterInContainerAtPoint(container, x, y) {
        if (!container) {
            return null;
        }

        const walker = this.createWalker(container);
        const range = document.createRange();
        const clip = container.querySelector('.furigana-scroll p')?.getBoundingClientRect();
        let node;
        let best = null;
        let bestDistance = Infinity;
        const tolerance = 10;

        while (node = walker.nextNode()) {
            const text = node.textContent || '';
            for (let offset = 0; offset < text.length;) {
                const char = String.fromCodePoint(text.codePointAt(offset));
                const end = offset + char.length;
                const start = offset;
                offset = end;
                if (this.isScanBoundary(char)) {
                    continue;
                }
                if (window.scanNonJapaneseText === false && !this.isJapaneseChar(char)) {
                    continue;
                }

                range.setStart(node, start);
                range.setEnd(node, end);
                const rects = range.getClientRects();
                for (const glyph of rects) {
                    const rect = clip ? {
                        left: Math.max(glyph.left, clip.left),
                        right: Math.min(glyph.right, clip.right),
                        top: Math.max(glyph.top, clip.top),
                        bottom: Math.min(glyph.bottom, clip.bottom)
                    } : glyph;
                    if (rect.right <= rect.left || rect.bottom <= rect.top) {
                        continue;
                    }
                    if (x >= rect.left && x <= rect.right && y >= rect.top && y <= rect.bottom) {
                        return { node, offset: start };
                    }
                    const distance = this.rectDistance(rect, x, y);
                    if (distance < bestDistance && distance <= tolerance) {
                        bestDistance = distance;
                        best = { node, offset: start };
                    }
                }
            }
        }

        return best;
    },
    
    getCaretRange(x, y) {
        if (document.caretPositionFromPoint) {
            const pos = document.caretPositionFromPoint(x, y);
            if (!pos) {
                return null;
            }
            
            const range = document.createRange();
            range.setStart(pos.offsetNode, pos.offset);
            range.collapse(true);
            return range;
        } else {
            const element = document.elementFromPoint(x, y);
            if (!element) {
                return null;
            }
            
            const container = element.closest('p, div, span, ruby, a') || document.body;
            const walker = this.createWalker(container);
            
            const range = document.createRange();
            let node;
            while (node = walker.nextNode()) {
                for (let i = 0; i < node.textContent.length;) {
                    const end = i + String.fromCodePoint(node.textContent.codePointAt(i)).length;
                    range.setStart(node, i);
                    range.setEnd(node, end);
                    i = end;
                    if (this.inCharRange(range, x, y)) {
                        range.collapse(true);
                        return range;
                    }
                }
            }
            return document.caretRangeFromPoint(x, y);
        }
    },
    
    getCharacterAtPoint(x, y) {
        const mangaBox = this.getMangaBoxAtPoint(x, y);
        const mangaHit = this.getCharacterInContainerAtPoint(mangaBox, x, y);
        if (mangaHit) {
            return mangaHit;
        }

        const range = this.getCaretRange(x, y);
        if (!range) {
            return null;
        }
        
        const node = range.startContainer;
        if (node.nodeType !== Node.TEXT_NODE) {
            return null;
        }
        
        if (this.isFurigana(node)) {
            return null;
        }
        
        const text = node.textContent;
        const caret = range.startOffset;
        
        for (let offset of [caret, caret - 1, caret + 1]) {
            if (offset > 0 && /[\uDC00-\uDFFF]/.test(text[offset]) && /[\uD800-\uDBFF]/.test(text[offset - 1])) offset--;
            if (offset < 0 || offset >= text.length) {
                continue;
            }
            
            const charRange = document.createRange();
            charRange.setStart(node, offset);
            charRange.setEnd(node, offset + String.fromCodePoint(text.codePointAt(offset)).length);
            if (this.inCharRange(charRange, x, y)) {
                const char = String.fromCodePoint(text.codePointAt(offset));
                if (this.isScanBoundary(char)) {
                    return null;
                }
                if (window.scanNonJapaneseText === false && !this.isJapaneseChar(char)) {
                    return null;
                }
                return { node, offset };
            }
        }
        
        return null;
    },
    
    // Ruby can divide one OCR line between several text nodes. Verify that
    // walking the base glyphs yields exactly the canonical bubble before joining.
    mangaContextAt(walker, hit, box) {
        const text = box?.dataset.ocrText;
        if (!text || !box.dataset.hoshiBlock) return null;
        let offset = hit.offset;
        const parts = [hit.node.textContent];
        walker.currentNode = hit.node;
        let node;
        while ((node = walker.previousNode())) {
            parts.push(node.textContent);
            offset += node.textContent.length;
        }
        parts.reverse();
        walker.currentNode = hit.node;
        while ((node = walker.nextNode())) parts.push(node.textContent);
        return parts.join('') === text ? {id:box.dataset.hoshiBlock, text, offset} : null;
    },

    // A single CRLF or LF inside a bubble can split an inflection. A blank
    // line or adjacent whitespace still separates passages.
    ocrWrap(text, index) {
        let before = index - 1, after = index + 1;
        if (text[index] === '\n' && text[before] === '\r') before--;
        if (text[index] === '\r' && text[after] === '\n') after++;
        return before >= 0 && after < text.length && !/\s/.test(text[before] + text[after]);
    },

    getSentence(startNode, startOffset, manga) {
        // Keep the sentence used for mining consistent with the highlighted
        // word, even when the tap starts on the next OCR line.
        const walker = manga ? null : this.lineWalker(this.findParagraph(startNode) || document.body);
        const boundary = (text, i) => {
            if (!this.sentenceDelimiters.includes(text[i])) return false;
            if (text[i] === '.') {
                const before = text.slice(0, i) || walker?.neighbor('previousNode') || '';
                const after = text.slice(i + 1) || walker?.neighbor('nextNode') || '';
                return !/\p{Nd}$/u.test(before) || !/^\p{Nd}/u.test(after);
            }
            return !(manga && (text[i] === '\n' || text[i] === '\r') && this.ocrWrap(text, i));
        };
        
        if (walker) walker.currentNode = startNode;
        const partsBefore = [];
        let node = startNode;
        let limit = manga?.offset ?? startOffset;
        
        while (node) {
            const text = manga?.text ?? node.textContent;
            let foundStart = false;
            for (let i = limit - 1; i >= 0; i--) {
                if (boundary(text, i)) {
                    partsBefore.push(text.slice(i + 1, limit));
                    foundStart = true;
                    break;
                }
            }
            
            if (foundStart) {
                break;
            }
            
            partsBefore.push(text.slice(0, limit));
            node = walker?.previousNode();
            if (node) limit = node.textContent.length;
        }
        
        if (walker) walker.currentNode = startNode;
        const partsAfter = [];
        node = startNode;
        let start = manga?.offset ?? startOffset;
        
        while (node) {
            const text = manga?.text ?? node.textContent;
            let foundEnd = false;
            
            for (let i = start; i < text.length; i++) {
                if (boundary(text, i)) {
                    let end = i + 1;
                    
                    while (end < text.length) {
                        if (!this.trailingSentenceChars.includes(text[end])) break;
                        end += 1;
                    }
                    partsAfter.push(text.slice(start, end));
                    foundEnd = true;
                    break;
                }
            }
            
            if (foundEnd) {
                break;
            }
            
            partsAfter.push(text.slice(start));
            
            node = walker?.nextNode();
            start = 0;
        }
        
        let sentence = (partsBefore.reverse().join('') + partsAfter.join('')).trim();
        if (manga) sentence = sentence.replace(/[\n\r]/g, '');

        const closeBrackets = new Set(Object.values(this.brackets));
        const openBrackets = new Set(Object.keys(this.brackets));
        let stack = [];
        let unmatchedClose = [];
        
        for (let i = 0; i < sentence.length; i++) {
            const ch = sentence[i];
            if (openBrackets.has(ch)) {
                stack.push(ch);
            } else if (closeBrackets.has(ch)) {
                if (stack.length > 0 && this.brackets[stack[stack.length-1]] === ch) {
                    stack.pop();
                } else {
                    unmatchedClose.push(ch);
                }
            }
        }

        let startSlice = 0;
        while (stack.length > 0 && startSlice < sentence.length - 1) {
            // Stack consists of unmatched open brackets arranged from start to end
            if (stack[0] === sentence[startSlice]) {
                stack.shift();
            } else break;
            startSlice++;
        }

        let endSlice = sentence.length - 1;
        let endIdx = sentence.length - 1;
        while (unmatchedClose.length > 0 && endIdx > startSlice) {
            if (unmatchedClose[unmatchedClose.length - 1] === sentence[endIdx]) {     
                unmatchedClose.pop();
                endSlice = endIdx - 1;
            // sentenceDelimiters used as trailingSentenceDelimiters as it does not have any overlap with brackets
            } else if (!this.sentenceDelimiters.includes(sentence[endIdx])) break;
            endIdx--;
        }
        return sentence.slice(startSlice, endSlice + 1).trim();
    },
    
    // Collect only the raw text immediately before this glyph. The walker stays
    // in the same paragraph and excludes ruby readings and translation buttons.
    precedingText(walker, hit, manga) {
        walker.currentNode = hit.node;
        let node = hit.node, end = hit.offset;
        let cursor = manga?.offset;
        // The ranker needs three UTF-16 units after composing voiced kana.
        let left = '', units = 0;
        while (node) {
            const content = node.textContent;
            while (end > 0 && units < 3 && left.length < 6) {
                const unit = content[--end];
                if (manga) {
                    cursor--;
                    if (unit === '\n' || unit === '\r') {
                        if (this.ocrWrap(manga.text, cursor)) continue;
                        return left;
                    }
                }
                if (!/[\u3099\u309a\uff9e\uff9f]/.test(unit)) units++;
                left = unit + left;
            }
            if (units === 3 || left.length === 6) break;
            node = walker.previousNode();
            if (node) end = node.textContent.length;
        }
        // Never pass half a supplementary kanji across the WebKit bridge.
        left = left.split(/[\r\n\u0085\u2028\u2029]/).pop().replace(/^[\uDC00-\uDFFF]/, '');
        return /^[\s－–—―-]+$/.test(left) ? '' : left;
    },

    selectText(x, y, maxLength, resolvedHit) {
        // A sentence-translation button is handled here rather than with its own click listener:
        // the reader drives selection from a native tap recognizer, so a competing JS listener
        // would race it. Checking first means one tap does exactly one thing.
        const button = document.elementFromPoint(x, y)?.closest?.('.hoshi-tl');
        if (button) {
            this.clearSelection();
            try {
                webkit.messageHandlers.sentenceTranslate.postMessage({ id: button.dataset.tl || '' });
            } catch (e) {}
            return null;
        }

        const hit = resolvedHit ?? this.getCharacterAtPoint(x, y);
        
        if (!hit) {
            this.clearSelection();
            return null;
        }
        
        if (this.selection &&
            hit.node === this.selection.startNode &&
            hit.offset === this.selection.startOffset) {
            this.clearSelection();
            return null;
        }
        
        this.clearSelection();
        
        const container = this.findParagraph(hit.node) || document.body;
        const walker = this.lineWalker(container);
        const box = window.hoshiManga && container.closest?.('.ocr-box[data-hoshi-block]');
        const mangaContext = box ? this.mangaContextAt(walker, hit, box) : null;
        const precedingText = this.precedingText(walker, hit, mangaContext);
        let cursor = mangaContext?.offset;

        let text = '';
        let codePoints = 0;
        let node = hit.node;
        let offset = hit.offset;
        let ranges = [];
        
        walker.currentNode = node;
        while (codePoints < maxLength && node) {
            const content = node.textContent;
            let start = offset;

            while (offset < content.length && codePoints < maxLength) {
                const char = String.fromCodePoint(content.codePointAt(offset));
                // A manga line wrap can split one word. Leave it out of both the
                // dictionary string and highlight ranges. Never leave this bubble.
                if (mangaContext && (char === '\n' || char === '\r') && this.ocrWrap(mangaContext.text, cursor)) {
                    cursor++;
                    if (offset > start) ranges.push({ node, start, end: offset });
                    start = ++offset;
                    continue;
                }
                if (this.isScanBoundary(char)) {
                    // Only retain separators inside numbers, including across inline ruby or spans.
                    if (!'.,．，'.includes(char) || codePoints + 1 >= maxLength || !/\p{Nd}$/u.test(text)) break;
                    const after = content.slice(offset + 1) || walker.neighbor('nextNode');
                    if (!/^\p{Nd}/u.test(after)) break;
                }
                text += char;
                if (mangaContext) cursor += char.length;
                offset += char.length;
                codePoints++;
            }
            
            if (offset > start) {
                ranges.push({ node, start, end: offset });
            }
            
            if (offset < content.length || codePoints >= maxLength) {
                break;
            }
            
            node = walker.nextNode();
            offset = 0;
        }
        
        if (!text) {
            return null;
        }
        if (!this.allowsScanText(text)) {
            this.clearSelection();
            return null;
        }
        
        this.selection = {
            id: ++this.nextSelectionId,
            startNode: hit.node,
            startOffset: hit.offset,
            ranges,
            text
        };
        
        const sentence = this.getSentence(hit.node, hit.offset, mangaContext);
        const normalizedOffset = window.hoshiReader ? this.getNormalizedOffset(hit.node, hit.offset) : null;
        const rect = this.getSelectionRect(x, y);
        const message = {
            documentIdentity: window.hoshiMangaDocumentIdentity ?? null,
            selectionId: this.selection.id,
            text,
            sentence,
            rect,
            // Hosts with multiple paragraphs can pair the selection with its original line.
            paragraphId: container.id || null,
            precedingText,
            mangaContext,
            // Manga only (set by getSelectionRect): the tapped block's true writing
            // orientation from the mokuro data. The box aspect ratio is a bad proxy for
            // squat multi-column vertical bubbles (wider than tall), which the popup
            // layout would otherwise treat as horizontal text and cover the bubble.
            verticalBlock: this.lastBlockVertical ?? null,
            mangaBubbleRect: this.lastMangaBubbleRect ?? null,
            mangaGlyphRect: this.lastMangaGlyphRect ?? null,
            mangaLookupOnRight: this.lastMangaLookupOnRight ?? null,
            normalizedOffset
        };
        if (window.hoshiTranscript && container.id?.startsWith('podcast-text-')) {
            // Dictionary context is intentionally short. Count the full UTF-16
            // prefix of this transcript line, skipping the readings in ruby.
            message.lineOffset = hit.offset;
            walker.currentNode = hit.node;
            for (let prior; (prior = walker.previousNode());) {
                message.lineOffset += prior.textContent.length;
            }
        }
        webkit.messageHandlers.textSelected.postMessage(message);
        
        return text;
    },
    
    getPointSelectionRect(x, y) {
        if (!this.selection?.ranges.length) {
            return null;
        }

        const first = this.selection.ranges[0];
        const range = document.createRange();
        range.setStart(first.node, first.start);
        range.setEnd(first.node, first.start + String.fromCodePoint(first.node.textContent.codePointAt(first.start)).length);

        const rects = Array.from(range.getClientRects());
        const rect = rects.find(rect => x >= rect.left && x <= rect.right && y >= rect.top && y <= rect.bottom) ?? range.getBoundingClientRect();
        return { x: rect.x, y: rect.y, width: rect.width, height: rect.height };
    },

    inflateRect(rect, margin) {
        return {
            x: rect.x - margin,
            y: rect.y - margin,
            width: rect.width + 2 * margin,
            height: rect.height + 2 * margin
        };
    },

    getSelectionRect(x, y) {
        if (!this.selection?.ranges.length) {
            return null;
        }

        // Manga supplies both the painted bubble and the tapped glyph in host coordinates.
        // EPUB and dictionary-card text continue to report their original character rect.
        const selNode = this.selection.startNode;
        const selEl = selNode && (selNode.nodeType === 1 ? selNode : selNode.parentElement);
        const ocrBox = selEl && selEl.closest && selEl.closest('.ocr-box');
        this.lastBlockVertical = null;
        this.lastMangaBubbleRect = null;
        this.lastMangaGlyphRect = null;
        this.lastMangaLookupOnRight = null;
        if (ocrBox) {
            const pointRect = this.getPointSelectionRect(x, y);
            const manga = window.hoshiManga;
            if (manga) {
                this.lastMangaBubbleRect = manga.lookupBubbleRect(ocrBox);
                this.lastMangaGlyphRect = pointRect ? manga.hostRectFromViewportRect(pointRect) : null;
                this.lastMangaLookupOnRight = manga.lookupOpensOnRight(this.lastMangaBubbleRect);
            }
            this.lastBlockVertical = ocrBox.classList.contains('vertical');
            if (window.hoshiManga?.isHostZoomedOrPanned?.() && pointRect) {
                return manga.hostRectFromViewportRect(this.inflateRect(pointRect, 8));
            }
            return this.lastMangaBubbleRect ?? ocrBox.getBoundingClientRect().toJSON();
        }

        return this.getPointSelectionRect(x, y);
    },
    
    highlightSelection(charCount, selectionId, prefix = '') {
        if (!this.selection?.ranges.length || (selectionId !== undefined && this.selection.id !== selectionId)) {
            return false;
        }
        
        let ranges = this.selection.ranges;
        if (prefix) {
            // A verified manga token can start before the tap, even in another
            // ruby span. DOM offsets are UTF-16, dictionary lengths are scalars.
            if (!window.hoshiManga || Array.from(prefix).length >= charCount) return false;
            let node = this.selection.startNode, end = this.selection.startOffset;
            const walker = this.lineWalker(this.findParagraph(node) || document.body);
            walker.currentNode = node;
            const before = [];
            let left = prefix.length;
            while (node && left > 0) {
                const start = Math.max(0, end - left);
                if (start < end) before.unshift({node, start, end});
                left -= end - start;
                node = walker.previousNode();
                end = node?.textContent.length ?? 0;
            }
            if (left || before.map(r => r.node.textContent.slice(r.start, r.end)).join('') !== prefix) return false;
            ranges = before.concat(ranges);
        }
        const highlights = [];
        let remaining = charCount;
        
        for (const r of ranges) {
            if (remaining <= 0) {
                break;
            }
            
            let end = r.start;
            while (end < r.end && remaining > 0) {
                const char = String.fromCodePoint(r.node.textContent.codePointAt(end));
                end += char.length;
                remaining--;
            }
            
            const range = document.createRange();
            range.setStart(r.node, r.start);
            range.setEnd(r.node, end);
            highlights.push(range);
        }
        
        if (!highlights.length) {
            return false;
        }
        if (window.hoshiManga && !window.hoshiManga.paintWordHighlight(highlights)) {
            return false;
        }
        if (CSS.highlights) {
            CSS.highlights.set('hoshi-selection', new Highlight(...highlights));
        }
        return Boolean(window.hoshiManga || CSS.highlights);
    },
    
    getNormalizedOffset(targetNode, offset) {
        let count = window.hoshiReader.nodeStartOffsets.get(targetNode) ?? 0;
        const text = targetNode.textContent;
        for (let i = 0; i < offset;) {
            const char = String.fromCodePoint(text.codePointAt(i));
            if (window.hoshiReader.isMatchableChar(char)) {
                count++;
            }
            i += char.length;
        }
        return count;
    },
    
    clearSelection(selectionId) {
        if (selectionId !== undefined && this.selection?.id !== selectionId) {
            return;
        }
        window.getSelection()?.removeAllRanges();
        CSS.highlights?.get('hoshi-selection')?.clear();
        window.hoshiManga?.clearWordHighlight();
        this.selection = null;
    }
};

let lastHasSelection = false;
document.addEventListener('selectionchange', () => {
    const s = getSelection();
    const hasSelection = !!s && !s.isCollapsed;
    if (hasSelection === lastHasSelection) return;
    lastHasSelection = hasSelection;
    try { window.webkit?.messageHandlers?.selectionState?.postMessage(hasSelection); } catch {}
});
