//
//  popup.js
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  Copyright © 2023-2025 Yomitan Authors.
//  Copyright © 2021-2022 Yomichan Authors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

const KANA_PATTERN = /[\u3040-\u30FF\uFF66-\uFF9F]/;
const DEFAULT_HARMONIC_RANK = '9999999';
const SMALL_KANA_SET = new Set('ぁぃぅぇぉゃゅょゎァィゥェォャュョヮ');
const NUMERIC_TAG = /^\d+$/;
// this might not cover every tag
const POS_TAGS = new Set(['n', 'adj-i', 'adj-na', 'adj-no', 'v1', 'vk', 'vs', 'vs-i', 'vs-s', 'vz', 'vi', 'vt']);
let audioUrls = {};
let lastSelection = '';
let currentDictionaryMedia = null;
let selectedDictionaries = {};
let renderGeneration = 0;
let pendingSections = null;
const STRUCTURED_CONTENT_TAGS = new Set(['br', 'ruby', 'rt', 'rp', 'table', 'thead', 'tbody', 'tfoot', 'tr', 'td', 'th',
    'span', 'div', 'ol', 'ul', 'li', 'details', 'summary', 'a']);

const COMPACT_GLOSSARIES_ANKI = `.yomitan-glossary ul[data-sc-content="glossary"] > li:not(:first-child)::before, .yomitan-glossary .glossary-list > li:not(:first-child)::before { white-space: pre-wrap; content: " | "; display: inline; color: rgb(119, 119, 119); }
.yomitan-glossary ul[data-sc-content="glossary"] > li, .yomitan-glossary .glossary-list > li { display: inline; }
.yomitan-glossary ul[data-sc-content="glossary"], .yomitan-glossary .glossary-list { display: inline; list-style: none; padding-left: 0px; }`;

// https://github.com/yomidevs/yomitan/blob/d810b2f0842536d24ab82b6cd75d00841710e57b/ext/js/display/structured-content-generator.js#L64

// ai slop

// https://github.com/yomidevs/yomitan/blob/c0abb9e98a15aeb6b6f8f6e2d91fe5e54240b54a/ext/js/data/anki-note-data-creator.js#L177-L221

// In Split View the reader can stay active while AnkiMobile still has the draft open.
// Only the x-success callback for this attempt confirms the save.
const mobileDrafts = new Map();
window.confirmAnkiDraft = id => mobileDrafts.get(id)?.();

async function mineEntry(expression, reading, frequencies, pitches, rules, matched, entryIndex, popupSelectionText, mobileDraft = '') {
    const ankiRevision = window.ankiRevision || '';
    const idx = entryIndex || 0;
    const furiganaPlain = constructFuriganaPlain(expression, reading);
    currentDictionaryMedia = new Map();
    const glossary = constructGlossaryHtml(idx);
    const freqHarmonicRank = getFrequencyHarmonicRank(frequencies);
    const frequenciesHtml = constructFrequencyHtml(frequencies);
    const singleGlossaries = constructSingleGlossaryHtml(idx);
    const dictionaryMedia = currentDictionaryMedia;
    currentDictionaryMedia = null;
    const glossaryFirst = Object.values(singleGlossaries)[0] || '';
    const pitchPositions = constructPitchPositionHtml(pitches);
    const pitchCategories = constructPitchCategories(pitches, reading, rules);
    
    // Following a glossary link swaps both dictionaries and recordings. Keep this card
    // tied to the lookup the user tapped even if the next lookup has the same index.
    const recordings = audioUrls;
    const selectedDictionary = selectedDictionaries[idx]?.name || '';
    if (!recordings[idx] && window.audioSources?.length && window.needsAudio) {
        recordings[idx] = await fetchAudioUrl(expression, reading);
    }
    
    const audio = recordings[idx] || '';
    
    return await webkit.messageHandlers.mineEntry.postMessage({
        ankiRevision,
        mobileDraft,
        expression,
        reading,
        matched,
        furiganaPlain,
        frequenciesHtml,
        freqHarmonicRank,
        glossary,
        glossaryFirst,
        singleGlossaries: JSON.stringify(singleGlossaries),
        pitchPositions,
        pitchCategories,
        popupSelectionText,
        audio,
        selectedDictionary,
        dictionaryMedia: JSON.stringify([...dictionaryMedia.values()])
    });
}

function glossaryTagName(node) {
    const tagName = STRUCTURED_CONTENT_TAGS.has(node.tag) ? node.tag : 'span';
    return tagName;
}

function configureGlossaryLink(element, tagName, node, exporting) {
    if (node.href && !/^(?:[a-z][a-z0-9+.-]*:|\/\/)/i.test(node.href)) {
        // Only dictionary-internal lookup references are interactive.
        const index = node.href.indexOf('?');
        const query = index < 0 ? null : new URLSearchParams(node.href.slice(index + 1)).get('query');
        if (query) {
            element.setAttribute('href', '#');
            element.onclick = async (event) => {
                event.preventDefault();
                event.stopPropagation();
                await openPopupLookupLink(query);
            };
        }
    }
}

// https://github.com/yomidevs/yomitan/blob/c24d4c9b39ceec1b5fd133df774c41972e9ebbdc/ext/js/language/ja/japanese.js#L350

// https://github.com/yomidevs/yomitan/blob/c24d4c9b39ceec1b5fd133df774c41972e9ebbdc/ext/js/language/ja/japanese.js#L406

// this might be unreliable

// https://github.com/yomidevs/yomitan/blob/c24d4c9b39ceec1b5fd133df774c41972e9ebbdc/ext/js/language/ja/japanese.js#L366

// https://github.com/yomidevs/yomitan/blob/c24d4c9b39ceec1b5fd133df774c41972e9ebbdc/ext/js/display/pronunciation-generator.js#L38

async function fetchAudioUrl(expression, reading) {
    const templates = window.audioSources;
    if (!templates?.length) return null;
    
    for (const template of templates) {
        const url = template
        .replace('{term}', encodeURIComponent(expression))
        .replace('{reading}', encodeURIComponent(reading || expression));
        try {
            const response = await fetch(`audio://?url=${encodeURIComponent(url)}`);
            const data = await response.json();
            if (data.type !== 'audioSourceList' || !Array.isArray(data.audioSources)) continue;
            for (const source of data.audioSources) {
                if (typeof source?.url !== 'string') continue;
                const link = source.url.trim();
                if (!URL.canParse(link)) continue;
                if (['http:', 'https:'].includes(new URL(link).protocol)) return link;
            }
        } catch {}
    }
    return null;
}

function createAudioButton(expression, reading, entryIndex) {
    const button = el('button', {
        className: 'audio-button',
        textContent: '♪',
        onclick: async () => {
            const autoplay = button.dataset.autoplay || '0';
            const recordings = audioUrls;
            const speaker = window.webkit?.messageHandlers?.pronounce;
            // Finding the recording can take seconds. If the sentence is played in the meantime, the
            // word stays quiet, so the app is told about the tap now.
            const asked = speaker?.postMessage({ asked: '1' }).catch(() => null);
            if (!recordings[entryIndex]) {
                recordings[entryIndex] = await fetchAudioUrl(expression, reading);
            }
            if (recordings !== audioUrls) return;
            if (speaker) {
                try {
                    const played = await speaker.postMessage({
                        expression, reading: reading || '', audio: recordings[entryIndex] || '',
                        mode: window.audioPlaybackMode || 'interrupt', autoplay, silences: await asked || ''
                    });
                    if (!played && recordings === audioUrls) showAudioError(button);
                } catch { showAudioError(button); }
            } else if (!recordings[entryIndex] || !playWordAudio(recordings[entryIndex])) {
                showAudioError(button);
            }
        }
    });
    button.setAttribute('aria-label', 'Play pronunciation for ' + expression);
    return button;
}

function createEntryHeader(entry, idx, duplicates = null) {
    const { expression, reading } = entry;
    const header = el('div', { className: 'entry-header' });
    
    const expressionSpan = el('span', { className: 'expression' });
    let needsScroll = false;
    if (reading && reading !== expression) {
        needsScroll = buildFuriganaEl(expressionSpan, expression, reading);
    } else {
        expressionSpan.textContent = expression;
    }
    if (needsScroll) {
        const expressionScroll = el('div', { className: 'expression-scroll' });
        expressionScroll.appendChild(expressionSpan);
        header.appendChild(expressionScroll);
    } else {
        header.appendChild(expressionSpan);
    }
    
    const buttonsContainer = el('div', { className: 'header-buttons' });
    
    if (window.audioSources?.length || window.webkit?.messageHandlers?.pronounce) {
        buttonsContainer.appendChild(createAudioButton(expression, reading, idx));
    }

    header.appendChild(buttonsContainer);
    header.updateAnki = batch => {
        header.recheckMobileWord = null;
        buttonsContainer.querySelector('.mine-button')?.remove();
        header.querySelector('.anki-offline')?.remove();
        header.style.removeProperty('flex-wrap');
        if (header.nextElementSibling?.classList.contains('anki-warning')) header.nextElementSibling.remove();
        addAnkiButton(header, buttonsContainer, entry, idx, batch);
    };
    header.updateAnki(duplicates);
    return header;
}

function addAnkiButton(header, buttonsContainer, entry, idx, duplicates) {
    const { expression, reading, matched, frequencies, pitches, rules } = entry;
    const revision = window.ankiRevision;
    if (!window.canMine && (window.canReconnectAnki || window.connectingAnki)) {
        const connecting = window.connectingAnki;
        const label = connecting ? 'Connecting to Anki' : 'Reconnect to Anki';
        const retry = el('button', {
            className: 'mine-button', textContent: connecting ? '…' : '↻',
            disabled: connecting, title: label, 'aria-label': label,
            onclick: async () => {
                if (retry.disabled || revision !== window.ankiRevision) return;
                retry.disabled = true;
                try {
                    await webkit.messageHandlers.reconnectAnki.postMessage(revision);
                } catch {} finally {
                    if (revision === window.ankiRevision) retry.disabled = false;
                }
            }
        });
        buttonsContainer.appendChild(retry);
        if (!connecting && idx === 0) {
            const hint = el('small', {className: 'anki-offline', role: 'status',
                textContent: 'Anki offline. Tap ↻ to reconnect.'});
            hint.style.flexBasis = '100%';
            header.style.flexWrap = 'wrap';
            header.appendChild(hint);
        }
        return;
    }
    
    const markAdded = wasAdded => {
        mineButton.textContent = wasAdded ? '✓' : '+';
        mineButton.classList.toggle('duplicate', wasAdded);
        mineButton.disabled = wasAdded && !window.allowDupes;
        mineButton.setAttribute('aria-label', wasAdded ? (window.allowDupes ? 'Add another card to Anki' : 'In Anki') : 'Add to Anki');
    };
    const saveWarning = el('small', {className: 'anki-warning', role: 'alert', textContent: 'Save not confirmed'});
    const unconfirmed = (pictureFailed = false) => {
        if (revision !== window.ankiRevision) return;
        saveWarning.textContent = pictureFailed ? 'Couldn’t attach the video frame. Tap + to retry.' : 'Save not confirmed';
        markAdded(false);
        mineButton.setAttribute('aria-label', 'Retry saving to Anki');
        header.after(saveWarning);
    };
    let probe = 0;
    const checkDuplicate = async () => {
        const current = ++probe;
        mineButton.disabled = true;
        let found = false;
        try {
            found = duplicates ? (await duplicates).has(expression)
                : await webkit.messageHandlers.duplicateCheck.postMessage(expression);
        } catch {} // A failed probe must not permanently disable the button.
        if (current === probe) markAdded(Boolean(found));
    };

    let currentDraft;
    // Without a deck and a note type there is nowhere to add a card.
    const mineButton = window.canMine !== false && el('button', {
        className: 'mine-button',
        textContent: '+',
        disabled: true,
        ontouchstart: () => {
            lastSelection = window.getSelection()?.toString() || '';
        },
        onclick: async () => {
            if (mineButton.disabled || revision !== window.ankiRevision) return;
            mineButton.disabled = true;
            mineButton.textContent = '…';
            mineButton.setAttribute('aria-label', 'Saving to Anki');
            saveWarning.remove();
            mobileDrafts.delete(currentDraft);
            const draft = Array.from(crypto.getRandomValues(new Uint32Array(4))).join('-');
            currentDraft = draft;
            mobileDrafts.set(draft, () => {
                mobileDrafts.delete(draft);
                saveWarning.remove();
                markAdded(true);
            });
            let result;
            // Finding the recording can take seconds, and a card is lost with the page that makes it.
            const progress = webkit.messageHandlers.cardInProgress;
            progress?.postMessage({draft, making: true});
            try {
                result = await mineEntry(expression, reading, frequencies, pitches, rules, matched, idx, lastSelection, draft);
            } catch {} // Treat a missing reply the same as a failed handoff.
            finally { progress?.postMessage({draft, making: false}); }
            if (!mobileDrafts.has(draft)) return;
            if (!result?.added && !result?.pending) {
                mobileDrafts.delete(draft);
                return unconfirmed(result?.pictureFailed);
            }
            const audioButton = buttonsContainer.querySelector('.audio-button');
            if (result?.lacksAudio && audioButton) {
                showAudioError(audioButton);
            } else if (result?.lacksAudio) {
                // Audiobook clips can be missing even without a word pronunciation source.
                const warning = el('small', {role: 'status', textContent: 'Missing audio'});
                buttonsContainer.prepend(warning);
                setTimeout(() => warning.remove(), 2500);
            }
            
            if (result?.added) {
                // AnkiConnect returned a note ID. An expression-only duplicate probe
                // can disagree for first fields containing a reading or formatting.
                mobileDrafts.get(draft)();
            } else {
                // Allow a retry after cancellation, but keep listening for a late save.
                setTimeout(() => { if (mobileDrafts.has(draft)) unconfirmed(); }, 1000);
            }
        }
    });
    if (mineButton) {
        buttonsContainer.appendChild(mineButton);
        if (!window.useAnkiConnect) {
            header.recheckMobileWord = () => {
                // A duplicate match cannot confirm or cancel a pending save.
                if (!mobileDrafts.has(currentDraft)) checkDuplicate();
            };
        }
        checkDuplicate();
    }
    
}

// Whether a dictionary's section starts open, from the Collapse Dictionaries settings.
function dictionaryStartsOpen(dictName, isFirst) {
    const collapsed = window.collapseMode === 'Collapse All'
        || (window.collapseMode === 'Custom' && (window.collapsedDictionaries || []).includes(dictName));
    return !collapsed || Boolean(window.expandFirstDictionary && isFirst);
}

function createGlossarySection(dictName, contents, isFirst, entryIdx) {
    const details = el('details', { className: 'glossary-group' });
    details.open = dictionaryStartsOpen(dictName, isFirst);
    
    const summary = el('summary', { className: 'dict-label' });
    summary.appendChild(el('span', { className: 'dict-name', textContent: dictName }));
    let timer = null, longPressed = false;
    const toggleSelection = () => {
        longPressed = true;
        const selected = selectedDictionaries[entryIdx];
        selected?.label.classList.remove('selected');
        if (selected?.name === dictName) {
            delete selectedDictionaries[entryIdx];
        } else {
            selectedDictionaries[entryIdx] = { name: dictName, label: summary };
            summary.classList.add('selected');
        }
    };
    summary.addEventListener('pointerdown', () => {
        longPressed = false;
        timer = setTimeout(toggleSelection, 400);
    });
    const cancel = () => { clearTimeout(timer); };
    summary.addEventListener('pointerup', cancel);
    summary.addEventListener('pointercancel', cancel);
    summary.addEventListener('click', (e) => { if (longPressed) e.preventDefault(); });
    details.appendChild(summary);
    
    const dictWrapper = document.createElement('div');
    dictWrapper.setAttribute('data-dictionary', dictName);
    
    const dictStyle = window.dictionaryStyles?.[dictName] ?? '';
    const escapedDictName = String(dictName).replace(/\\/g, '\\\\').replace(/"/g, '\\"');
    dictWrapper.appendChild(el('style', {
        textContent: `
            [data-dictionary="${escapedDictName}"] {
                @media (prefers-color-scheme: light) { color: #000; }
                @media (prefers-color-scheme: dark) { color: #fff; }
                ${dictStyle}
            }
        `.trim()
    }));
    
    const termTags = [...new Set(parseTags(contents[0]?.termTags))];
    const renderContent = (parent, content) => {
        try {
            renderStructuredContent(parent, JSON.parse(content), null, dictName);
        } catch {
            renderStructuredContent(parent, content, null, dictName);
        }
    };
    
    const termTagsRow = createGlossaryTags(termTags);
    if (termTagsRow) {
        dictWrapper.appendChild(termTagsRow);
    }
    
    if (contents.length > 1) {
        const ol = el('ol');
        let prevTags = null;
        contents.forEach((item) => {
            const li = el('li');
            const parsedTags = parseTags(item.definitionTags).filter(tag => !NUMERIC_TAG.test(tag));
            const posTags = [...new Set(parsedTags.filter(isPartOfSpeech))].sort();
            const currentTags = JSON.stringify(posTags);
            const filteredTags = parsedTags.filter(tag => !isPartOfSpeech(tag) || !(prevTags !== null && prevTags === currentTags));
            const tags = createGlossaryTags(filteredTags);
            if (tags) {
                li.appendChild(tags);
            }
            const content = el('div', { className: 'glossary-content' });
            renderContent(content, item.content);
            li.appendChild(content);
            ol.appendChild(li);
            prevTags = currentTags;
        });
        dictWrapper.appendChild(ol);
    } else {
        contents.forEach((item) => {
            const wrapper = el('div');
            const tags = createGlossaryTags(parseTags(item.definitionTags).filter(tag => !NUMERIC_TAG.test(tag)));
            if (tags) {
                wrapper.appendChild(tags);
            }
            const content = el('div', { className: 'glossary-content' });
            renderContent(content, item.content);
            wrapper.appendChild(content);
            dictWrapper.appendChild(wrapper);
        });
    }
    
    details.appendChild(dictWrapper);
    return details;
}

// History retains the rendered nodes and the iterator for any sections still to paint.
const backStack = [];
const forwardStack = [];

function snapshot() {
    const container = document.getElementById('entries-container');
    return {
        nodes: [...container.childNodes],
        scrollTop: document.scrollingElement.scrollTop,
        lookupEntries: window.lookupEntries,
        pendingSections,
        audioUrls,
        selectedDictionaries,
        ankiRevision: window.ankiRevision,
        duplicateBatch,
    };
}

function paintSections(generation) {
    if (generation !== renderGeneration || !pendingSections) return;
    if (pendingSections.next().done) {
        pendingSections = null;
    } else {
        requestAnimationFrame(() => paintSections(generation));
    }
}

function restore(snap) {
    ++renderGeneration;
    const container = document.getElementById('entries-container');
    container.replaceChildren(...snap.nodes);
    window.lookupEntries = snap.lookupEntries;
    window.entryCount = snap.lookupEntries.length;
    pendingSections = snap.pendingSections;
    audioUrls = snap.audioUrls;
    selectedDictionaries = snap.selectedDictionaries;
    if (snap.ankiRevision !== window.ankiRevision) refreshAnkiButtons();
    else {
        duplicateBatch = snap.duplicateBatch;
        if (snap.recheckMobile) recheckVisibleMobileWords();
    }
    lastSelection = '';
    updateNavControls();
    document.scrollingElement.scrollTop = snap.scrollTop;
    paintSections(renderGeneration);
}

function navigate(origin, destination) {
    if (!origin.length) {
        return;
    }
    closeOverlay();
    destination.push(snapshot());
    restore(origin.pop());
}

window.navigateBack = () => navigate(backStack, forwardStack);
window.navigateForward = () => navigate(forwardStack, backStack);

function redirect(entries) {
    closeOverlay();
    backStack.push(snapshot());
    forwardStack.length = 0;
    window.lookupEntries = entries;
    window.entryCount = entries.length;
    audioUrls = {};
    selectedDictionaries = {};
    lastSelection = '';
    document.getElementById('entries-container').replaceChildren();
    window.renderPopup();
    document.scrollingElement.scrollTop = 0;
}

let duplicateBatch = null;
function checkAnkiEntries(entries) {
    // One request per lookup, including entries painted on later animation frames.
    // Keep the single-result and offline paths local to their existing handler.
    duplicateBatch = null;
    if (window.canMine && window.useAnkiConnect && entries.length > 1) {
        const words = [...new Set(entries.map(entry => entry.expression))];
        duplicateBatch = (async () => {
            try {
                const response = await webkit.messageHandlers.duplicateCheck.postMessage(words);
                return new Set(Array.isArray(response) ? response : []);
            } catch { return new Set(); }
        })();
    }
}

function refreshAnkiButtons() {
    checkAnkiEntries(window.lookupEntries || []);
    document.querySelectorAll('#entries-container > .entry > .entry-header')
        .forEach(header => header.updateAnki(duplicateBatch));
}

function recheckVisibleMobileWords() {
    document.querySelectorAll('#entries-container > .entry > .entry-header')
        .forEach(header => header.recheckMobileWord?.());
}

window.recheckMobileWords = () => {
    if (window.useAnkiConnect) return;
    for (const page of [...backStack, ...forwardStack]) page.recheckMobile = true;
    recheckVisibleMobileWords();
};

window.updateAnkiButtons = (flags, revision) => {
    Object.assign(window, flags);
    window.ankiRevision = revision;
    refreshAnkiButtons();
};

window.renderPopup = function() {
    const container = document.getElementById('entries-container');
    const entries = window.lookupEntries;
    if (!entries?.length) return;
    const generation = ++renderGeneration;
    // Redrawing a typed result after Settings should be silent. Redirects are new lookups.
    const autoplay = window.audioEnableAutoplay && !(generation === 1 && window.refreshingResult);
    checkAnkiEntries(entries);

    pendingSections = (function* () {
        for (const [idx, entry] of entries.entries()) {
            if (idx > 0) {
                container.appendChild(document.createElement('hr'));
            }

            const entryDiv = el('div', { className: 'entry' });
            entryDiv.appendChild(createEntryHeader(entry, idx, duplicateBatch));

            if (autoplay && idx === 0) {
                setTimeout(() => {
                    const audioButton = entryDiv.querySelector('.audio-button');
                    if (generation === renderGeneration && audioButton?.isConnected) {
                        audioButton.dataset.autoplay = '1';
                        audioButton.click();
                        delete audioButton.dataset.autoplay;
                    }
                }, 70);
            }

            const tags = createTags(entry);
            if (tags) {
                entryDiv.appendChild(tags);
            }

            const grouped = Object.create(null);
            entry.glossaries.forEach(g => {
                (grouped[g.dictionary] ??= []).push({
                    content: g.content,
                    definitionTags: g.definitionTags,
                    termTags: g.termTags
                });
            });

            const dictNames = Object.keys(grouped);
            const [first, ...remaining] = dictNames;
            if (first !== undefined) {
                entryDiv.appendChild(createGlossarySection(first, grouped[first], true, idx));
            }
            container.appendChild(entryDiv);
            for (const dictionary of remaining) {
                yield;
                entryDiv.appendChild(createGlossarySection(dictionary, grouped[dictionary], false, idx));
            }
            yield;
        }

        container.querySelectorAll('.glossary-content ruby').forEach(ruby => {
            ruby.childNodes.forEach(node => {
                if (node.nodeType === Node.TEXT_NODE && node.textContent.trim()) {
                    const span = document.createElement('span');
                    span.textContent = node.textContent;
                    node.replaceWith(span);
                }
            });
        });
    })();
    paintSections(generation);
    updateNavControls();

    // The popup is rendered again when it is restored, so each style is added once.
    if (window.compactGlossaries && !document.getElementById('popup-compact-glossaries')) {
        const glossaryStyle = document.createElement('style');
        glossaryStyle.id = 'popup-compact-glossaries';
        glossaryStyle.textContent = `
            ul[data-sc-content="glossary"],
            ol[data-sc-content="glossary"],
            .glossary-list {
                list-style: none;
                padding-left: 0;
                margin: 0;
            }
            ul[data-sc-content="glossary"] > li,
            ol[data-sc-content="glossary"] > li,
            .glossary-list > li {
                display: inline;
            }
            ul[data-sc-content="glossary"] > li:not(:last-child)::after,
            ol[data-sc-content="glossary"] > li:not(:last-child)::after,
            .glossary-list > li:not(:last-child)::after {
                content: " | ";
                opacity: 0.6;
            }
        `;
        document.body.appendChild(glossaryStyle);
    }

    if (window.compactPitchAccents && !document.getElementById('popup-compact-pitch')) {
        const pitchStyle = document.createElement('style');
        pitchStyle.id = 'popup-compact-pitch';
        pitchStyle.textContent = `
            .pitch-entries, .pitch-entries > li { display: inline; }
            .pitch-entries > li { white-space: nowrap; }
            .pitch-entries > li:not(:last-child)::after { content: " | "; opacity: 0.6; white-space: normal; }
            .pitch-dict-label { margin-right: 4px; }
        `;
        document.body.appendChild(pitchStyle);
    }

    if (window.customCSS && !document.getElementById('popup-custom-css')) {
        const customStyle = document.createElement('style');
        customStyle.id = 'popup-custom-css';
        customStyle.textContent = window.customCSS;
        document.body.appendChild(customStyle);
    }

    if (container.clickAttached) {
        return;
    }
    container.clickAttached = true;
    container.addEventListener('click', (e) => {
        const target = e.target?.nodeType === Node.TEXT_NODE ? e.target.parentElement : e.target;
        if (target?.closest('summary')) {
            return;
        }
        if (!target?.closest('.glossary-content') && !target?.closest('.expr-tag')) {
            webkit.messageHandlers.tapOutside.postMessage(null);
            return;
        }
        const selected = window.hoshiSelection?.selectText(e.clientX, e.clientY, 16);
        if (!selected) {
            webkit.messageHandlers.tapOutside.postMessage(null);
            return;
        }
    });
};
