//
//  highlights.js
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

window.hoshiHighlights = {
    wrappers: new Map(),
    
    createHighlight(color, id) {
        const selection = window.getSelection();
        if (!selection || selection.rangeCount === 0) {
            return null;
        }
        const range = selection.getRangeAt(0);
        
        const resolveEndpoint = (container, offset, isEnd) => {
            if (container.nodeType === Node.TEXT_NODE && window.hoshiReader.nodeStartRawOffsets.has(container)) {
                return { node: container, offset };
            }
            const walker = window.hoshiReader.createWalker();
            let firstInside = null;
            let lastInside = null;
            let node;
            while ((node = walker.nextNode())) {
                if (range.intersectsNode(node)) {
                    if (!firstInside) firstInside = node;
                    lastInside = node;
                }
            }
            if (isEnd && lastInside) {
                return { node: lastInside, offset: lastInside.textContent.length };
            }
            if (!isEnd && firstInside) {
                return { node: firstInside, offset: 0 };
            }
            return null;
        };
        
        const startPos = resolveEndpoint(range.startContainer, range.startOffset, false);
        const endPos = resolveEndpoint(range.endContainer, range.endOffset, true);
        if (!startPos || !endPos) {
            return null;
        }
        
        const startPrefix = startPos.node.textContent.substring(0, startPos.offset);
        const endPrefix = endPos.node.textContent.substring(0, endPos.offset);
        
        const baseStart = window.hoshiReader.nodeStartOffsets.get(startPos.node);
        const baseRawStart = window.hoshiReader.nodeStartRawOffsets.get(startPos.node);
        const baseRawEnd = window.hoshiReader.nodeStartRawOffsets.get(endPos.node);
        if (typeof baseStart !== 'number' || typeof baseRawStart !== 'number' || typeof baseRawEnd !== 'number') {
            return null;
        }
        
        const start = baseStart + window.hoshiReader.countChars(startPrefix);
        const rawStart = baseRawStart + window.hoshiReader.countRawChars(startPrefix);
        const rawEnd = baseRawEnd + window.hoshiReader.countRawChars(endPrefix);
        if (!Number.isFinite(start) || !Number.isFinite(rawStart) || !Number.isFinite(rawEnd) || rawEnd <= rawStart) {
            return null;
        }
        
        const fragment = range.cloneContents();
        fragment.querySelectorAll('rt, rp').forEach(el => el.remove());
        const text = fragment.textContent;
        
        selection.removeAllRanges();
        
        this.wrapHighlight({ id, color, offset: rawStart, text });
        window.hoshiReader.buildNodeOffsets();
        window.hoshiReader.refreshSasayakiCues?.();
        
        requestAnimationFrame(() => {
            document.body.style.transform = 'translateZ(0)';
            requestAnimationFrame(() => {
                document.body.style.transform = '';
            });
        });
        
        return { start, offset: rawStart, text };
    },
    
    collectSegments(offset, length) {
        const end = offset + length;
        const segments = [];
        let cursor = 0;
        let segment = null;
        
        const flushSegment = () => {
            if (!segment) {
                return;
            }
            
            segments.push(segment);
            segment = null;
        };
        
        let node;
        const walker = window.hoshiReader.createWalker();
        while (cursor < end && (node = walker.nextNode())) {
            const text = node.textContent;
            let i = 0;
            while (i < text.length && cursor < end) {
                const char = String.fromCodePoint(text.codePointAt(i));
                const next = i + char.length;
                
                if (cursor >= offset) {
                    if (!segment || segment.node !== node) {
                        flushSegment();
                        segment = { node, start: i, end: next };
                    } else {
                        segment.end = next;
                    }
                }
                cursor += 1;
                i = next;
            }
            flushSegment();
        }
        
        return segments;
    },
    
    wrapHighlight(highlight) {
        const { id, color, offset, text } = highlight;
        const segments = this.collectSegments(offset, Array.from(text).length);
        if (!segments.length) {
            return;
        }
        
        const range = document.createRange();
        const wrappers = [];
        for (let i = segments.length - 1; i >= 0; i--) {
            const s = segments[i];
            range.setStart(s.node, s.start);
            range.setEnd(s.node, s.end);
            
            const wrapper = document.createElement('span');
            wrapper.className = `hoshi-highlight hoshi-highlight-${color}`;
            wrapper.appendChild(range.extractContents());
            range.insertNode(wrapper);
            
            wrappers.push(wrapper);
        }
        wrappers.reverse();
        this.wrappers.set(id, wrappers);
    },
    
    applyHighlights(highlights) {
        for (const h of highlights) {
            this.wrapHighlight(h);
        }
        window.hoshiReader.buildNodeOffsets();
        window.hoshiReader.refreshSasayakiCues?.();
    },
    
    removeHighlight(id) {
        const wrappers = this.wrappers.get(id);
        if (!wrappers) {
            return;
        }
        
        window.hoshiReader.unwrap(wrappers);
        this.wrappers.delete(id);
        window.hoshiReader.buildNodeOffsets();
        window.hoshiReader.refreshSasayakiCues?.();
        
        requestAnimationFrame(() => {
            document.body.style.transform = 'translateZ(0)';
            requestAnimationFrame(() => {
                document.body.style.transform = '';
            });
        });
    }
};
