/// The JavaScript the probe runs in its own content world. Each is a function body for
/// `callAsyncJavaScript`; arguments arrive as named variables.
enum ProbeScripts {
    /// How many frame elements the document has.
    static let childFrameCount = "return document.querySelectorAll('iframe, frame').length;"

    /// A JS handle on the `index`th frame element's window, which resolves to its WKFrameInfo
    /// across origins (spike 9). Null when the frame has no window yet.
    static let childFrameHandle = """
        const element = document.querySelectorAll('iframe, frame')[index];
        if (!element || !element.contentWindow) return null;
        return window.webkit.createJSHandle(element.contentWindow);
        """

    /// Scrolls the `index`th frame element into the middle of its document's viewport.
    static let scrollFrameElement = """
        const element = document.querySelectorAll('iframe, frame')[index];
        if (element) element.scrollIntoView({ block: 'center', inline: 'center' });
        return !!element;
        """

    static let innerText = "return document.body ? document.body.innerText : '';"

    /// After `type`, once the page's handlers have had two turns (ofs-03s): whether the focused element takes text, its
    /// length in characters and whether its value ends with the typed `text`. Never the value itself.
    static let typedReadBack = """
        await new Promise(resolve => setTimeout(resolve, 0));
        await new Promise(resolve => setTimeout(resolve, 0));
        let active = document.activeElement;
        while (active && active.shadowRoot && active.shadowRoot.activeElement) active = active.shadowRoot.activeElement;
        if (!active || active === document.body) return { field: false };
        const value = typeof active.value === 'string' ? active.value : active.isContentEditable ? active.innerText : null;
        if (value === null) return { field: false, tag: active.localName };
        return { field: true, tag: active.localName, characters: Array.from(value).length, endsWithText: value.endsWith(text) };
        """

    /// What the page reports about itself; nothing here changes it.
    static let pageState = """
        const navigation = performance.getEntriesByType('navigation')[0];
        const active = document.activeElement;
        return {
          visibilityState: document.visibilityState, hasFocus: document.hasFocus(),
          readyState: document.readyState, scrollX: Math.round(scrollX), scrollY: Math.round(scrollY),
          historyLength: history.length, timeOrigin: performance.timeOrigin,
          navigationType: navigation ? navigation.type : null,
          activeElement: active ? (active.id ? active.tagName + '#' + active.id : active.tagName) : null,
          frameElements: document.querySelectorAll('iframe, frame').length
        };
        """

    /// Animation frames and 10 ms timer ticks over `ms` milliseconds.
    static let cadence = """
        let frames = 0, ticks = 0;
        const start = performance.now();
        const interval = setInterval(() => { ticks += 1; }, 10);
        const step = () => { frames += 1; if (performance.now() - start < ms) requestAnimationFrame(step); };
        requestAnimationFrame(step);
        await new Promise(resolve => setTimeout(resolve, ms));
        clearInterval(interval);
        const elapsed = performance.now() - start;
        return { fps: frames * 1000 / elapsed, ticksPerSecond: ticks * 1000 / elapsed, elapsedMs: elapsed,
                 visibilityState: document.visibilityState };
        """

    /// Finds an element by CSS `selector` (`a >>> b` pierces open shadow roots) or by visible
    /// `text` (exact before contained, interactive before not, then the smallest), picks the
    /// `nth`, and when `scroll` is set scrolls it to the middle of the viewport. Returns its
    /// rect in this frame's viewport.
    static let findElement = """
        const norm = s => (s || '').replace(/\\s+/g, ' ').trim().toLowerCase();
        const interactive = 'a,button,input,textarea,select,label,summary,option,[role=button],[role=link],' +
          '[role=tab],[role=menuitem],[role=checkbox],[role=radio],[role=option],[onclick],[tabindex]';
        const isVisible = el => {
          const r = el.getBoundingClientRect();
          if (r.width < 1 || r.height < 1) return false;
          const style = getComputedStyle(el);
          return style.visibility !== 'hidden' && style.display !== 'none' && Number(style.opacity) > 0.01;
        };
        const everything = (root, out = []) => {
          for (const el of root.querySelectorAll('*')) { out.push(el); if (el.shadowRoot) everything(el.shadowRoot, out); }
          return out;
        };
        const bySelector = sel => {
          let roots = [document], found = [];
          for (const part of sel.split('>>>').map(s => s.trim())) {
            found = roots.flatMap(root => Array.from(root.querySelectorAll(part)));
            roots = found.map(el => el.shadowRoot).filter(Boolean);
          }
          return found.filter(isVisible);
        };
        const labelsOf = el => [el.getAttribute('aria-label'), el.tagName === 'INPUT' ? el.value : null,
          el.getAttribute('placeholder'), el.innerText || el.textContent, el.getAttribute('title'),
          el.getAttribute('alt')].map(norm).filter(Boolean);
        const labelOf = el => labelsOf(el)[0] || '';
        const byText = wanted => {
          const want = norm(wanted), scored = [];
          for (const el of everything(document)) {
            const labels = labelsOf(el);
            if (!labels.some(label => label.includes(want)) || !isVisible(el)) continue;
            const r = el.getBoundingClientRect();
            const exact = labels.includes(want);
            scored.push({ el, score: (exact ? 0 : 2) + (el.matches(interactive) ? 0 : 1), area: r.width * r.height });
          }
          scored.sort((a, b) => a.score - b.score || a.area - b.area);
          return scored.map(entry => entry.el);
        };
        const matches = selector ? bySelector(selector) : byText(text);
        const el = matches[nth];
        if (!el) return { found: false, matches: matches.length };
        if (scroll) el.scrollIntoView({ block: 'center', inline: 'center' });
        const r = el.getBoundingClientRect();
        const type = (el.getAttribute('type') || '').toLowerCase();
        const pickerTypes = ['date', 'time', 'datetime-local', 'month', 'week', 'color'];
        return {
          found: true, matches: matches.length, left: r.left, top: r.top, width: r.width, height: r.height,
          tag: el.tagName.toLowerCase(), type, label: labelOf(el).slice(0, 80),
          picker: el.tagName === 'SELECT' || (el.tagName === 'INPUT' && (pickerTypes.includes(type) || !!el.getAttribute('list')))
        };
        """
}
