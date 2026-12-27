//
//  scrollreader.js
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

window.hoshiReader = {
    ttuRegexNegated: /[^0-9A-Za-z○◯々-〇〻ぁ-ゖゝ-ゞァ-ヺー０-９Ａ-Ｚａ-ｚｦ-ﾝ\p{Radical}\p{Unified_Ideograph}]+/gimu,
    ttuRegex: /[0-9A-Za-z○◯々-〇〻ぁ-ゖゝ-ゞァ-ヺー０-９Ａ-Ｚａ-ｚｦ-ﾝ\p{Radical}\p{Unified_Ideograph}]/iu,
    activeCueId: null,
    cueWrappers: new Map(),
    cueRanges: new Map(),
    cueRubyElements: new Map(),
    cueTargets: new Map(),
    sasayakiCues: [],
    nodeStartOffsets: new WeakMap(),
    nodeStartRawOffsets: new WeakMap(),
    layout: 0,
    isOpen: false,
    pendingPlace: null,

    isVertical() {
        return window.getComputedStyle(document.body).writingMode === "vertical-rl";
    },
    
    isFurigana(node) {
        const el = node.nodeType === Node.TEXT_NODE ? node.parentElement : node;
        return !!el?.closest('rt, rp');
    },
    
    countChars(text) {
        return Array.from(this.normalizeText(text)).length;
    },
    
    countRawChars(text) {
        return Array.from(text).length;
    },
    
    normalizeText(text) {
        return text.replace(this.ttuRegexNegated, '');
    },
    
    isMatchableChar(char) {
        return this.ttuRegex.test(char || '');
    },
    
    // Sentence-translation buttons are chrome, not text — see reader.js.
    isTranslationButton(node) {
        const el = node.nodeType === Node.TEXT_NODE ? node.parentElement : node;
        return !!el?.closest('.hoshi-tl');
    },

    createWalker(rootNode) {
        const root = rootNode || document.body;
        
        return document.createTreeWalker(root, NodeFilter.SHOW_TEXT, {
            acceptNode: (n) => (this.isFurigana(n) || this.isTranslationButton(n))
                ? NodeFilter.FILTER_REJECT
                : NodeFilter.FILTER_ACCEPT
        });
    },
    
    getRect(target) {
        const rect = target.getClientRects()[0];
        return rect || target.getBoundingClientRect();
    },
    
    // Scrolls, and once more a frame later: an earlier position still on its way from the native
    // view can undo the first time.
    moveTo(scroll, done) {
        scroll();
        requestAnimationFrame(() => {
            scroll();
            if (done) requestAnimationFrame(done);
        });
    },
    
    scrollToTarget(target) {
        const rect = this.getRect(target);
        const vertical = this.isVertical(), view = this.viewportSize();
        if (vertical) {
            if (rect.left >= 0 && rect.right <= view.width) {
                return false;
            }
        } else if (rect.top >= 0 && rect.bottom <= view.height) {
            return false;
        }
        if (typeof target.scrollIntoView === 'function') {
            this.moveTo(() => target.scrollIntoView({ block: 'start', inline: 'nearest' }));
        } else {
            // A CSS Highlight target is a Range, not an Element. Align the first line to the
            // leading edge in continuous mode, including negative horizontal scroll in vertical text.
            const root = document.scrollingElement || document.documentElement;
            if (vertical) {
                const current = window.scrollX || root.scrollLeft;
                const left = current + rect.right - view.width;
                this.moveTo(() => {
                    window.scrollTo({ left, top: window.scrollY, behavior: 'instant' });
                    root.scrollLeft = left;
                });
            } else {
                const current = root.scrollTop || window.scrollY;
                const top = current + rect.top;
                this.moveTo(() => {
                    window.scrollTo({ left: window.scrollX, top, behavior: 'instant' });
                    root.scrollTop = top;
                });
            }
        }
        return true;
    },
    
    buildNodeOffsets() {
        const offsets = new WeakMap();
        const rawOffsets = new WeakMap();
        const runs = [];
        const walker = this.createWalker();
        let count = 0;
        let rawCount = 0;
        let node;
        
        while (node = walker.nextNode()) {
            offsets.set(node, count);
            rawOffsets.set(node, rawCount);
            const length = this.countChars(node.textContent);
            if (length) runs.push({ node, length });
            count += length;
            rawCount += this.countRawChars(node.textContent);
        }
        
        this.nodeStartOffsets = offsets;
        this.nodeStartRawOffsets = rawOffsets;
        this.progressRuns = runs;
        this.totalChars = count;

        // Highlighting and translation edits rebuild the offsets themselves. Invalidate
        // the cache if a book changes its own text between those rebuilds.
        this.progressObserver ??= new MutationObserver(() => { this.progressRuns = null; });
        this.progressObserver.takeRecords();
        this.progressObserver.observe(document.body, { childList: true, characterData: true, subtree: true });
    },
    
    textOffsetForCharCount(node, count) {
        const text = node.textContent;
        let running = 0;
        for (let offset = 0; offset < text.length;) {
            const character = String.fromCodePoint(text.codePointAt(offset));
            if (this.isMatchableChar(character) && running++ >= count) return offset;
            offset += character.length;
        }
        return text.length;
    },
    
    characterRange(node, offset) {
        const range = document.createRange();
        range.setStart(node, offset);
        range.setEnd(node, offset + String.fromCodePoint(node.textContent.codePointAt(offset)).length);
        return range;
    },
    
    // The counted characters of a node that have scrolled out of view, as on Android. A
    // paragraph without kanji is one node, however long it is. Text runs in order, so the first
    // character still in view is found by halving. A line is out once most of it is: with the
    // next line at the edge, its furigana leaves a strip of the line before in view.
    countCharsBeforeView(node, vertical, viewWidth) {
        const text = node.textContent, offsets = [];
        for (let offset = 0; offset < text.length;) {
            const character = String.fromCodePoint(text.codePointAt(offset));
            if (this.isMatchableChar(character)) offsets.push(offset);
            offset += character.length;
        }
        let low = 0, high = offsets.length;
        while (low < high) {
            const middle = (low + high) >>> 1;
            const rect = this.getRect(this.characterRange(node, offsets[middle]));
            if (vertical ? (rect.left + rect.right) / 2 > viewWidth : (rect.top + rect.bottom) / 2 < 0) low = middle + 1;
            else high = middle;
        }
        return low;
    },
    
    calculateProgress() {
        // Reuse the normalized character counts. Only the visible boundary can cut
        // through a text node. Rectangles still come from the current layout.
        if (!this.progressRuns) this.buildNodeOffsets();
        const vertical = this.isVertical(), viewWidth = this.viewportSize().width;
        const range = document.createRange();
        let exploredChars = 0;
        for (const { node, length } of this.progressRuns) {
            range.selectNodeContents(node);
            const rect = range.getBoundingClientRect();
            if (vertical ? rect.left > viewWidth : rect.bottom < 0) {
                exploredChars += length;
            } else if (vertical ? rect.right > viewWidth : rect.top < 0) {
                exploredChars += this.countCharsBeforeView(node, vertical, viewWidth);
            }
        }
        return this.totalChars > 0 ? exploredChars / this.totalChars : 0;
    },

    collectSasayakiCueRanges(cues) {
        const cueRanges = new Map();
        if (!cues.length) {
            return [];
        }
        
        let index = 0;
        let current = cues[0];
        let start = current.start;
        let end = start + current.length;
        let cursor = 0;
        let segment = null;
        
        const flushSegment = (node) => {
            if (!segment) {
                return;
            }
            
            const ranges = cueRanges.get(segment.id) || [];
            ranges.push({ node, start: segment.start, end: segment.end });
            cueRanges.set(segment.id, ranges);
            segment = null;
        };
        
        const advanceCue = () => {
            index += 1;
            current = cues[index];
            if (current) {
                start = current.start;
                end = start + current.length;
            }
        };
        
        let node;
        const walker = this.createWalker();
        while (current && (node = walker.nextNode())) {
            const text = node.textContent;
            let i = 0;
            while (i < text.length && current) {
                const char = String.fromCodePoint(text.codePointAt(i));
                const next = i + char.length;
                if (this.isMatchableChar(char)) {
                    if (cursor >= start && cursor < end) {
                        if (!segment) {
                            segment = { id: current.id, start: i, end: next };
                        } else {
                            segment.end = next;
                        }
                    } else {
                        flushSegment(node);
                    }
                    cursor += 1;
                    if (cursor === end) {
                        flushSegment(node);
                        advanceCue();
                    }
                } else if (segment) {
                    segment.end = next;
                }
                i = next;
            }
            flushSegment(node);
        }
        
        return cues.map(cue => ({
            id: cue.id,
            ranges: cueRanges.get(cue.id) || []
        }));
    },
    
    supportsSasayakiRangeHighlights() {
        return !!(window.CSS && CSS.highlights && window.Highlight);
    },

    cueNeedsWrapper(cue) {
        return cue.ranges.some(segment => {
            let element = segment.node.parentElement;
            while (element && element !== document.body) {
                const style = window.getComputedStyle(element);
                const emphasis = style.webkitTextEmphasisStyle || style.textEmphasisStyle || 'none';
                if (emphasis !== 'none') return true;
                element = element.parentElement;
            }
            return false;
        });
    },

    applySasayakiCues(cues) {
        const active = this.activeCueId;
        this.resetSasayakiCues();
        this.sasayakiCues = cues;
        const cueRanges = this.collectSasayakiCueRanges([...cues].sort((a, b) => a.start - b.start));
        const fallback = [];
        for (const cue of cueRanges) {
            if (!this.supportsSasayakiRangeHighlights() || this.cueNeedsWrapper(cue)) {
                fallback.push(cue);
                continue;
            }
            const ranges = [], rubies = [], targets = [];
            for (const segment of cue.ranges) {
                const ruby = segment.node.parentElement?.closest('ruby');
                if (ruby) {
                    if (!rubies.includes(ruby)) { rubies.push(ruby); targets.push(ruby); }
                } else {
                    const range = document.createRange();
                    range.setStart(segment.node, segment.start);
                    range.setEnd(segment.node, segment.end);
                    ranges.push(range);
                    targets.push(range);
                }
            }
            this.cueRanges.set(cue.id, ranges);
            this.cueRubyElements.set(cue.id, rubies);
            this.cueTargets.set(cue.id, targets);
        }
        this.wrapSasayakiCueRanges(fallback);
        this.buildNodeOffsets();
        if (active) this.highlightSasayakiCue(active, false);
    },

    refreshSasayakiCues() {
        if (this.sasayakiCues.length) this.applySasayakiCues(this.sasayakiCues);
    },

    wrapSasayakiCueRanges(cueRanges) {
        const range = document.createRange();
        for (let i = cueRanges.length - 1; i >= 0; i--) {
            const { id, ranges } = cueRanges[i];
            if (!ranges.length) {
                continue;
            }
            
            const wrappers = [];
            for (let j = ranges.length - 1; j >= 0; j--) {
                const segment = ranges[j];
                range.setStart(segment.node, segment.start);
                range.setEnd(segment.node, segment.end);
                
                const wrapper = document.createElement('span');
                wrapper.className = 'hoshi-sasayaki-cue';
                wrapper.appendChild(range.extractContents());
                range.insertNode(wrapper);
                
                wrappers.push(wrapper);
            }
            wrappers.reverse();
            this.cueWrappers.set(id, wrappers);
        }
        
    },

    highlightSasayakiCue(cueId, reveal) {
        this.clearSasayakiCue();
        const wrappers = this.cueWrappers.get(cueId) || [];
        const targets = wrappers.length ? wrappers : this.cueTargets.get(cueId) || [];
        if (!targets.length) return null;
        this.activeCueId = cueId;
        wrappers.forEach(wrapper => wrapper.classList.add('hoshi-sasayaki-active'));
        const ranges = this.cueRanges.get(cueId) || [];
        if (ranges.length && this.supportsSasayakiRangeHighlights()) CSS.highlights.set('hoshi-sasayaki', new Highlight(...ranges));
        (this.cueRubyElements.get(cueId) || []).forEach(ruby => ruby.classList.add('hoshi-sasayaki-ruby-active'));
        if (reveal && this.scrollToTarget(targets[0])) return this.calculateProgress();
        return null;
    },

    clearSasayakiCue() {
        if (this.supportsSasayakiRangeHighlights()) CSS.highlights.delete('hoshi-sasayaki');
        (this.cueWrappers.get(this.activeCueId) || []).forEach(wrapper => wrapper.classList.remove('hoshi-sasayaki-active'));
        (this.cueRubyElements.get(this.activeCueId) || []).forEach(ruby => ruby.classList.remove('hoshi-sasayaki-ruby-active'));
        this.activeCueId = null;
    },

    resetSasayakiCues() {
        this.clearSasayakiCue();
        this.cueWrappers.forEach(wrappers => this.unwrap(wrappers));
        this.cueWrappers.clear();
        this.cueRanges.clear();
        this.cueRubyElements.clear();
        this.cueTargets.clear();
    },

    unwrap(wrappers) {
        wrappers.forEach(wrapper => {
            const parent = wrapper.parentNode;
            if (!parent) {
                return;
            }
            while (wrapper.firstChild) {
                parent.insertBefore(wrapper.firstChild, wrapper);
            }
            parent.removeChild(wrapper);
            parent.normalize();
        });
    },
    
    registerCopyText() {
        if (window.copyTextRegistered) {
            return;
        }
        window.copyTextRegistered = true
        document.addEventListener('copy', function (event) {
            const selection = window.getSelection();
            if (!selection || selection.rangeCount === 0) {
                return;
            }
            const fragment = selection.getRangeAt(0).cloneContents();
            fragment.querySelectorAll('rt, rp').forEach(el => el.remove());
            const text = fragment.textContent;
            if (!text) {
                return;
            }
            event.preventDefault();
            event.clipboardData.setData('text/plain', text);
        }, true);
    },
    
    setPageSize(width, height) {
        this.pageWidth = width;
        this.pageHeight = height;
    },
    
    // The size the page is laid out at. While a page opens or changes its size, innerWidth can
    // fall back to an earlier value, or to WebKit's default of 980 points, for some frames.
    viewportSize() {
        const root = document.compatMode === 'BackCompat' ? document.body : document.documentElement;
        return { width: root.clientWidth, height: root.clientHeight };
    },
    
    // The size the page was given, once the page itself has it: the native view tells its page
    // about a new size only after the script that announces it, and one that grows in an
    // animation gets there over many frames.
    async viewportSettled() {
        let before = '';
        for (let unchanged = 0; unchanged < 30; unchanged++) {
            const { width, height } = this.viewportSize();
            if (width === this.pageWidth && height === this.pageHeight) return;
            if (before !== width + 'x' + height) unchanged = 0;
            before = width + 'x' + height;
            await new Promise(resolve => requestAnimationFrame(resolve));
        }
    },
    
    // A fold, a rotation or a Split View divider gave the open page a new size. Lays the chapter
    // out for it and shows the place again. A newer size replaces one still being laid out, and
    // a chapter still opening uses the size it finds when it gets that far.
    async resize(layout, width, height, place) {
        this.layout = layout;
        this.pendingPlace = place;
        this.setPageSize(width, height);
        if (!this.isOpen) return;
        await this.viewportSettled();
        if (this.layout !== layout) return;
        let openAgain = false;
        try { openAgain = window.hoshiTextLayout?.resize(this) === true; }
        catch (error) { console.error('hoshiTextLayout', error); }
        if (openAgain) window.webkit.messageHandlers.openAgain.postMessage(layout);
        else this.showPendingPlace();
    },
    
    // Where to go once the chapter is laid out. A jump asked for until then replaces it.
    showPendingPlace() {
        const { fragment, progress } = this.pendingPlace;
        this.pendingPlace = null;
        if (this.fragmentTarget(fragment)) this.jumpToFragment(fragment);
        else this.restoreProgress(progress);
    },
    
    fragmentTarget(fragment) {
        const name = (fragment || '').trim();
        return name ? document.getElementById(name) || document.getElementsByName(name)[0] || null : null;
    },
    
    // Names the layout the place was shown in, so that one replaced meanwhile is not taken for
    // the one the reader waits for.
    notifyRestoreComplete(layout) {
        window.webkit?.messageHandlers?.restoreCompleted?.postMessage(layout);
    },
    
    async restoreProgress(progress) {
        if (this.pendingPlace) {
            this.pendingPlace = { fragment: null, progress };
            return;
        }
        const layout = this.layout;
        await document.fonts.ready;
        const shown = () => this.notifyRestoreComplete(layout);
        if (progress <= 0) {
            this.moveTo(() => {
                window.scrollTo(0, 0);
                if (document.scrollingElement) {
                    document.scrollingElement.scrollLeft = 0;
                    document.scrollingElement.scrollTop = 0;
                }
            });
            // At once: an audiobook also goes on to the next chapter in the background, where no
            // frame is drawn.
            shown();
            return;
        }
        
        var vertical = this.isVertical();
        var walker = this.createWalker();
        var totalChars = 0;
        var node;
        
        while (node = walker.nextNode()) {
            totalChars += this.countChars(node.textContent);
        }
        
        if (totalChars <= 0) {
            shown();
            return;
        }
        
        // A saved fraction times the total can land just above the count it was made from.
        var targetCharCount = Math.ceil(totalChars * progress - 1e-6);
        var runningSum = 0;
        var targetNode = null;
        
        walker = this.createWalker();
        while (node = walker.nextNode()) {
            runningSum += this.countChars(node.textContent);
            targetNode = node;
            if (runningSum > targetCharCount) {
                break;
            }
        }
        
        var el = targetNode?.parentElement;
        if (el && (progress >= 0.999999 || runningSum <= targetCharCount)) {
            this.moveTo(() => el.scrollIntoView({
                block: progress >= 0.999999 ? 'end' : 'start',
                behavior: 'instant'
            }), shown);
        } else if (el) {
            var charsBefore = targetCharCount - (runningSum - this.countChars(targetNode.textContent));
            var targetOffset = this.textOffsetForCharCount(targetNode, charsBefore);
            // The character itself, not its element: that can be a paragraph longer than the view.
            var rect = this.getRect(this.characterRange(targetNode, targetOffset));
            var edge = vertical ? rect.right : rect.top;
            // The line's furigana is drawn outside its characters, against this edge.
            document.querySelectorAll('rt').forEach(rt => {
                var box = this.getRect(rt);
                if (vertical && box.right > edge && box.left < edge + box.width / 2) edge = box.right;
                if (!vertical && box.top < edge && box.bottom > edge - box.height / 2) edge = box.top;
            });
            // Measured from the document's own start, whatever the view's width is.
            var start = document.documentElement.getBoundingClientRect();
            var left = edge - start.right, top = edge - start.top;
            this.moveTo(() => window.scrollTo({
                left: vertical ? left : window.scrollX,
                top: vertical ? window.scrollY : top,
                behavior: 'instant'
            }), shown);
        } else {
            shown();
        }
    },
    
    async jumpToFragment(fragment) {
        if (this.pendingPlace) {
            this.pendingPlace = { fragment, progress: 0 };
            return false;
        }
        const layout = this.layout;
        await document.fonts.ready;
        var target = this.fragmentTarget(fragment);
        
        if (!target) {
            this.notifyRestoreComplete(layout);
            return false;
        }
        
        this.moveTo(() => target.scrollIntoView(), () => this.notifyRestoreComplete(layout));
        return true;
    }
};
