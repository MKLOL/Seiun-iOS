// Podcast navigation around the EPUB reader's existing ruby layout and word selection.
// Text and readings enter through DOM text nodes, never through parsed episode HTML.
window.hoshiTranscript = {
    lines: [],
    layoutRevision: 0,
    state: { current: null, following: true, showEnglish: false },

    setDocument(lines, anchor = null) {
        this.layoutRevision++;
        this._lastAnchor = this._reloadAnchor = anchor;
        this.pendingReadings = null;
        this.clearSelection();
        this.lines = lines;
        delete document.documentElement.dataset.readingsReady;
        const container = document.getElementById('transcript');
        container.replaceChildren();
        lines.forEach((line, index) => {
            const article = document.createElement('article');
            article.id = 'podcast-line-' + index;
            article.dataset.index = index;
            const button = document.createElement('button');
            button.id = 'podcast-time-' + index;
            const stamp = document.createElement('span');
            stamp.textContent = line.time;
            button.append(stamp);
            button.setAttribute('aria-label', line.playLabel);
            button.addEventListener('click', () => {
                this.clearSelection();
                webkit.messageHandlers.podcastPlay.postMessage(index);
            });
            const text = document.createElement('p');
            text.id = 'podcast-text-' + index;
            text.className = 'japanese';
            text.dataset.index = index;
            text.textContent = line.text;
            article.append(button, text);
            if (line.english) {
                const english = document.createElement('div');
                english.className = 'english';
                english.textContent = line.english;
                article.append(english);
            }
            container.append(article);
        });
        this.update(this.state, true);
    },

    setReadings(readingsByLine) {
        // A lookup can start before a long recording finishes generating furigana.
        // Keep its text nodes and anchor in place until the reader closes the card.
        if (window.hoshiSelection.selection) {
            this.pendingReadings = readingsByLine;
            return;
        }
        // Reflow must not jump a reader who has scrolled away from the playing line.
        this.layoutRevision++;
        // A plain-text page may be too short for the original offset until ruby is laid out.
        const anchor = this._reloadAnchor ?? this.visibleAnchor();
        this._reloadAnchor = null;
        readingsByLine.forEach((annotations, index) => {
            const paragraph = document.getElementById('podcast-text-' + index);
            const original = this.lines[index]?.text;
            if (!paragraph || typeof original !== 'string') return;
            const content = document.createDocumentFragment();
            let offset = 0;
            for (const annotation of annotations) {
                const {start, length, reading} = annotation;
                if (!Number.isInteger(start) || !Number.isInteger(length) ||
                    start < offset || length <= 0 || start > original.length ||
                    length > original.length - start || typeof reading !== 'string') continue;
                content.append(document.createTextNode(original.slice(offset, start)));
                const base = original.slice(start, start + length);
                for (const [text, kana] of segmentFurigana(base, reading, {strict: true})) {
                    if (!kana) {
                        content.append(document.createTextNode(text));
                    } else {
                        // The same native HTML ruby structure used by EPUB chapters.
                        const ruby = document.createElement('ruby');
                        const span = document.createElement('span');
                        span.textContent = text;
                        const rt = document.createElement('rt');
                        rt.textContent = kana;
                        ruby.append(span, rt);
                        content.append(ruby);
                    }
                }
                offset = start + length;
            }
            content.append(document.createTextNode(original.slice(offset)));
            paragraph.replaceChildren(content);
        });
        document.documentElement.dataset.readingsReady = 'true';
        if (this.state.following) this.revealCurrent();
        else this.restoreAnchor(anchor);
    },

    update(state, force = false) {
        const previous = this.state;
        const anchor = previous.showEnglish !== state.showEnglish ? this.visibleAnchor() : null;
        this.state = state;
        if (previous.showEnglish !== state.showEnglish) this.layoutRevision++;
        document.body.classList.toggle('show-english', state.showEnglish);
        if (previous.current !== state.current || force) {
            const old = document.querySelector('article.current');
            old?.classList.remove('current');
            old?.removeAttribute('aria-current');
            const current = document.getElementById('podcast-line-' + state.current);
            current?.classList.add('current');
            current?.setAttribute('aria-current', 'time');
        }
        const moved = !previous.following || previous.current !== state.current;
        if (state.following && (moved || (state.current != null && (force || previous.showEnglish !== state.showEnglish)))) {
            this.revealCurrent();
        } else if (!state.following && this._reloadAnchor) {
            this.restoreAnchor(this._reloadAnchor);
        } else if (previous.showEnglish !== state.showEnglish) {
            this.restoreAnchor(anchor);
        }
    },

    visibleAnchor() {
        // The centered transcript has wide margins on iPad. Probe past the 12px gap if needed.
        const at = y => document.elementFromPoint(window.innerWidth / 2, y)?.closest('article');
        const text = at(24) || at(40);
        return text ? {id: text.id, top: text.getBoundingClientRect().top} : null;
    },
    restoreAnchor(anchor) {
        const line = anchor && document.getElementById(anchor.id);
        if (line) window.scrollBy(0, line.getBoundingClientRect().top - anchor.top);
    },
    userScrolled() {
        this._reloadAnchor = null;
        this.layoutRevision++;
        this.state = {...this.state, following: false};
        this.clearSelection();
    },
    revealCurrent() {
        this._reloadAnchor = null;
        this.layoutRevision++;
        // During leading silence there isn't a current line yet. Follow and
        // rewind should still return to the start without marking a future line.
        if (this.state.current == null) {
            window.scrollTo(0, 0);
            return;
        }
        const line = document.getElementById('podcast-line-' + this.state.current);
        if (line) window.scrollBy(0, line.getBoundingClientRect().top - window.innerHeight * 0.2);
    },

    selectAt(x, y, maxLength = 16) {
        const element = document.elementFromPoint(x, y);
        // Buttons use their ordinary browser activation, including VoiceOver.
        if (element?.closest('button')) return;
        const paragraph = element?.closest('p.japanese');
        if (!paragraph) {
            this.clearSelection();
            webkit.messageHandlers.podcastOutside.postMessage(null);
            return;
        }
        if (!window.hoshiSelection.selectText(x, y, maxLength)) {
            webkit.messageHandlers.podcastOutside.postMessage(null);
        }
    },
    clearSelection(selectionId) {
        window.hoshiSelection.clearSelection(selectionId);
        if (!window.hoshiSelection.selection && this.pendingReadings) {
            const readings = this.pendingReadings;
            this.pendingReadings = null;
            this.setReadings(readings);
        }
    },
    _lastWidth: 0,
    _lastHeight: 0,
    _lastAnchor: null,
    _recordAnchor() {
        const anchor = this.visibleAnchor();
        if (!anchor) return;
        this._lastAnchor = anchor;
        if (!this.state.following && !this._reloadAnchor) {
            webkit.messageHandlers.podcastAnchor.postMessage(anchor);
        }
    },
    handleResize() {
        const width = window.innerWidth, height = window.innerHeight;
        if (width <= 0 || height <= 0) return;
        const reflow = Math.abs(width - this._lastWidth) > 1;
        if (!reflow && Math.abs(height - this._lastHeight) <= 1) return;
        this._lastHeight = height;
        if (reflow) {
            this._lastWidth = width;
            this.clearSelection();
        }
        // Near the end, shortening the window alone can put the active row below the viewport.
        if (this.state.following && this.state.current != null) {
            this.revealCurrent();
        } else if (reflow && this._lastAnchor) {
            this.restoreAnchor(this._lastAnchor);
        }
        this._recordAnchor();
    }
};

window.hoshiTranscript._lastWidth = window.innerWidth;
window.hoshiTranscript._lastHeight = window.innerHeight;
window.addEventListener('scroll', () => window.hoshiTranscript._recordAnchor(), { passive: true });
window.addEventListener('resize', () => window.hoshiTranscript.handleResize());
if (typeof ResizeObserver !== 'undefined') {
    new ResizeObserver(() => window.hoshiTranscript.handleResize()).observe(document.documentElement);
}
