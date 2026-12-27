/// The spike's page scripts. Every body runs through `callAsyncJavaScript` and returns
/// `JSON.stringify(...)` (or a JS handle); none runs in the page's own world except the one-line
/// marker in `markInPageWorld`, which the input actor's marker bridge also uses.
enum Scripts {
    // MARK: Shared helpers (prepended to the bodies that need them)

    /// Text normalization, the "intended node" check and the input-target point. One copy serves
    /// both readers, so neither gets a friendlier judge.
    static let helpers = #"""
        const ofsNorm = s => (s == null ? '' : String(s)).replace(/\s+/g, ' ').trim().toLowerCase();
        const ofsSqueeze = s => s.replace(/\s+/g, '');
        const ofsStripEllipsis = s => s.replace(/(…|\.\.\.)$/, '').trim();

        function ofsRoleMatches(element, role) {
          const r = (role || '').toLowerCase();
          const tag = element.localName;
          const roleAttr = (element.getAttribute('role') || '').trim().split(/\s+/)[0];
          const type = (element.getAttribute('type') || '').toLowerCase();
          const buttonTypes = ['button', 'submit', 'reset', 'image'];
          const nonText = [...buttonTypes, 'checkbox', 'radio', 'hidden', 'range', 'color', 'file'];
          const textInput = tag === 'textarea' || (tag === 'input' && !nonText.includes(type)) || element.isContentEditable;
          const table = {
            link: tag === 'a' || tag === 'area' || roleAttr === 'link',
            button: tag === 'button' || (tag === 'input' && buttonTypes.includes(type)) || tag === 'summary' || roleAttr === 'button',
            textbox: textInput || ['textbox', 'searchbox', 'combobox'].includes(roleAttr),
            searchbox: textInput || ['textbox', 'searchbox', 'combobox'].includes(roleAttr),
            input: tag === 'input' || tag === 'textarea' || tag === 'select' || element.isContentEditable,
            textarea: tag === 'textarea',
            combobox: tag === 'select' || roleAttr === 'combobox' || textInput,
            select: tag === 'select' || roleAttr === 'combobox' || roleAttr === 'listbox',
            checkbox: (tag === 'input' && type === 'checkbox') || ['checkbox', 'switch'].includes(roleAttr),
            switch: (tag === 'input' && type === 'checkbox') || ['checkbox', 'switch'].includes(roleAttr),
            radio: (tag === 'input' && type === 'radio') || roleAttr === 'radio',
            heading: /^h[1-6]$/.test(tag) || roleAttr === 'heading',
            img: tag === 'img' || tag === 'svg' || ['img', 'image'].includes(roleAttr),
            image: tag === 'img' || tag === 'svg' || ['img', 'image'].includes(roleAttr),
            tab: roleAttr === 'tab',
            menuitem: roleAttr.startsWith('menuitem'),
            option: tag === 'option' || roleAttr === 'option',
            form: tag === 'form' || roleAttr === 'form',
            iframe: tag === 'iframe' || tag === 'frame',
          };
          return r in table ? table[r] : null;
        }

        // A line's link target against the element's: exact after resolving, or prefix and
        // suffix around the ellipsis text extraction puts in the middle of a long URL.
        function ofsHrefMatches(element, url) {
          if (url === null || url === undefined) return null;
          const anchor = element.closest('a[href], area[href]') || element.querySelector('a[href]');
          const href = anchor ? anchor.href : null;
          if (!href) return false;
          const elided = url.indexOf('…');
          if (elided >= 0) return href.startsWith(url.slice(0, elided)) && href.endsWith(url.slice(elided + 1));
          try { return new URL(url, document.baseURI).href === href; } catch (error) { return false; }
        }

        // Rendered and not inside display:none, content-visibility:hidden (a closed <details>)
        // or visibility:hidden, as checkVisibility() reports it.
        const ofsVisible = element => element.checkVisibility
          ? element.checkVisibility({ visibilityProperty: true })
          : element.getClientRects().length > 0;

        function ofsDescribe(element, name, role, url) {
          if (!element) return { resolved: false };
          const labels = element.labels ? [...element.labels].map(label => label.textContent) : [];
          const labelledBy = (element.getAttribute('aria-labelledby') || '').split(/\s+/).filter(Boolean)
            .map(id => { const node = element.ownerDocument.getElementById(id); return node ? node.textContent : ''; });
          // An accessible name leaves out aria-hidden content ("Issues (20)" over "Issues 20 (20)").
          const unhidden = element.cloneNode(true);
          for (const node of unhidden.querySelectorAll('[aria-hidden="true"]')) node.remove();
          const inner = [...element.querySelectorAll('img[alt],[aria-label],[title]')].slice(0, 20)
            .map(node => node.getAttribute('alt') || node.getAttribute('aria-label') || node.getAttribute('title'));
          const candidates = [element.innerText, element.textContent, unhidden.textContent, element.getAttribute('aria-label'),
            element.getAttribute('title'), element.getAttribute('alt'), element.getAttribute('placeholder'),
            typeof element.value === 'string' ? element.value : '', element.getAttribute('name'),
            element.getAttribute('href'), ...labels, ...labelledBy, ...inner].map(ofsNorm).filter(Boolean);
          const wanted = ofsStripEllipsis(ofsNorm(name)).slice(0, 80);
          const nameMatches = wanted ? candidates.some(text => text.includes(wanted) || ofsSqueeze(text).includes(ofsSqueeze(wanted))) : null;
          const rect = element.getBoundingClientRect();
          return {
            resolved: true, connected: element.isConnected, tag: element.localName, visible: ofsVisible(element),
            roleAttr: element.getAttribute('role'), id: element.id || null,
            nameMatches, roleMatches: ofsRoleMatches(element, role), hrefMatches: ofsHrefMatches(element, url),
            text: ofsNorm(element.innerText || element.textContent).slice(0, 80),
            rect: [rect.x, rect.y, rect.width, rect.height].map(Math.round),
          };
        }

        const ofsInView = r => r.width > 0 && r.height > 0 && r.right > 0 && r.bottom > 0 && r.left < innerWidth && r.top < innerHeight;

        // Scrolls the element to the middle of the viewport when none of its boxes is in it.
        // `instant`: without it, GitHub's elements stayed off the viewport on a hidden page (a
        // smooth scroll the page never renders, most likely). Returns whether it scrolled.
        function ofsScrollIntoViewIfNeeded(element) {
          if ([...element.getClientRects()].some(ofsInView)) return false;
          element.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
          return true;
        }

        // The main-frame point an input route would use: the center of the element's first box
        // inside the viewport, after scrolling it into view if needed. The hit test is Playwright's
        // own idea: the topmost element there must be the target or inside it.
        function ofsTargetPoint(element) {
          const scrolled = ofsScrollIntoViewIfNeeded(element);
          const rects = [...element.getClientRects()];
          const box = rects.find(ofsInView);
          if (!box) return { point: null, reason: rects.length ? 'outside-viewport' : 'no-box', scrolled };
          const x = (Math.max(box.left, 0) + Math.min(box.right, innerWidth)) / 2;
          const y = (Math.max(box.top, 0) + Math.min(box.bottom, innerHeight)) / 2;
          const hit = document.elementFromPoint(x, y);
          return { point: [x, y], scrolled, hitOk: !!hit && (hit === element || element.contains(hit)),
                   hitTag: hit ? hit.localName : null };
        }

        function ofsFindMarked(marker) {
          const search = root => {
            const hit = root.querySelector('[data-ofs-spike="' + marker + '"]');
            if (hit) return hit;
            for (const host of root.querySelectorAll('*')) {
              const inner = host.shadowRoot && search(host.shadowRoot);
              if (inner) return inner;
            }
            return null;
          };
          return search(document);
        }

        """#

    // MARK: Playwright

    /// Installs Playwright's injected script once per document in the reader world, with the
    /// options Playwright's WebKit backend passes (stableRafCount 1).
    static func installPlaywright(source: String) -> String {
        """
        if (globalThis.__ofsReader) return JSON.stringify({ installed: false, present: true });
        const ofsStarted = performance.now();
        const module = {};
        \(source)
        globalThis.__ofsReader = new (module.exports.InjectedScript())(globalThis, {
          isUnderTest: false, sdkLanguage: 'javascript', frameSeq: 0, testIdAttributeName: 'data-testid',
          stableRafCount: 1, browserName: 'webkit', shouldPrependErrorPrefix: false, isUtilityWorld: true,
          customEngines: [],
        });
        return JSON.stringify({ installed: true, ms: performance.now() - ofsStarted });
        """
    }

    /// `ariaSnapshot(body, { mode: 'ai' })`, the call behind Playwright MCP's snapshot, for the
    /// main frame. Child frames are stitched by Playwright's server side, which Offstage would
    /// have to port; the frame count is reported instead.
    static let playwrightSnapshot = """
        const reader = globalThis.__ofsReader;
        if (!reader) return JSON.stringify({ error: 'not-installed' });
        const started = performance.now();
        const text = reader.ariaSnapshot(document.body || document.documentElement, { mode: 'ai' });
        return JSON.stringify({ text, ms: performance.now() - started, frames: document.querySelectorAll('iframe,frame').length });
        """

    /// Resolves `ref` through Playwright's own `aria-ref` engine, judges it against the line,
    /// computes the input point and arms the hover recorder. Arguments: ref, name, role, url.
    static let playwrightPrepare = helpers + """
        const reader = globalThis.__ofsReader;
        if (!reader) return JSON.stringify({ error: 'not-installed' });
        let element = null;
        try {
          element = reader.querySelector(reader.parseSelector('aria-ref=' + ref), document, false) || null;
        } catch (error) {
          return JSON.stringify({ error: String(error) });
        }
        const description = ofsDescribe(element, name, role, url);
        const target = element ? ofsTargetPoint(element) : null;
        globalThis.__ofsPending = element;
        globalThis.__ofsHover && globalThis.__ofsHover.reset();
        return JSON.stringify({ description, target });
        """

    /// A JS handle (reader world) to the element behind `ref`, or null. Argument: ref.
    static let playwrightHandle = """
        const reader = globalThis.__ofsReader;
        const element = reader ? reader.querySelector(reader.parseSelector('aria-ref=' + ref), document, false) : null;
        return element ? window.webkit.createJSHandle(element) : null;
        """

    // MARK: Extraction (the marker bridge)

    /// Page world, one line: tags the element behind an extraction handle with a nonce, because
    /// the handle is null in any other world. Arguments: element (a WKJSHandle), marker.
    static let markInPageWorld = """
        if (!element) return 'null';
        element.setAttribute('data-ofs-spike', marker);
        return element.isConnected ? 'connected' : 'detached';
        """

    /// Reader world: finds the marked element, removes the marker, judges it against the line,
    /// scrolls it into view if needed, computes the point route's target and arms the hover
    /// recorder. WebKit does not scroll for a hover by node id (an off-viewport target gets no
    /// event; results/lifetime.json), so both routes scroll first, from this world.
    /// Arguments: marker, name, role, url.
    static let extractionPrepare = helpers + """
        const element = ofsFindMarked(marker);
        if (element) element.removeAttribute('data-ofs-spike');
        const description = ofsDescribe(element, name, role, url);
        const target = element ? ofsTargetPoint(element) : null;
        globalThis.__ofsPending = element;
        globalThis.__ofsHover && globalThis.__ofsHover.reset();
        return JSON.stringify({ description, target });
        """

    // MARK: Hover recorder

    /// Records the innermost target of the latest mouse event, once per document.
    static let installHoverRecorder = """
        if (!globalThis.__ofsHover) {
          const state = { target: null, retargeted: null, trusted: null, type: null, count: 0,
                          reset() { this.target = null; this.retargeted = null; this.trusted = null; this.type = null; this.count = 0; } };
          for (const type of ['mousemove', 'mouseover', 'pointermove', 'pointerover']) {
            window.addEventListener(type, event => {
              state.target = event.composedPath ? event.composedPath()[0] : event.target;
              state.retargeted = event.target;
              state.trusted = event.isTrusted;
              state.type = event.type;
              state.count += 1;
            }, true);
          }
          globalThis.__ofsHover = state;
        }
        return JSON.stringify(true);
        """

    /// After a hover: did the event land on the pending element or inside it?
    static let hoverVerdict = """
        const state = globalThis.__ofsHover, element = globalThis.__ofsPending;
        globalThis.__ofsPending = null;
        if (!state) return JSON.stringify({ error: 'no-recorder' });
        const inside = node => !!node && !!element && (node === element || element.contains(node));
        return JSON.stringify({
          events: state.count, trusted: state.trusted, type: state.type,
          targetTag: state.target && state.target.localName ? state.target.localName : null,
          hit: inside(state.target) || inside(state.retargeted),
        });
        """

    // MARK: Text and DOM facts

    static let innerText = """
        const started = performance.now();
        const text = document.body ? document.body.innerText : '';
        return JSON.stringify({ text, ms: performance.now() - started });
        """

    /// h1-h3 texts and a[href] targets of the main document, each with whether it is rendered.
    static let domFacts = #"""
        const norm = s => (s == null ? '' : String(s)).replace(/\s+/g, ' ').trim();
        // checkVisibility: a link inside a closed <details> has client rects but is not rendered.
        const rendered = element => element.checkVisibility
          ? element.checkVisibility({ visibilityProperty: true })
          : element.getClientRects().length > 0 && getComputedStyle(element).visibility !== 'hidden';
        const headings = [...document.querySelectorAll('h1, h2, h3')]
          .map(h => ({ level: h.localName, text: norm(h.innerText || h.textContent), rendered: rendered(h) }));
        const links = [...document.querySelectorAll('a[href]')]
          .map(a => ({ href: a.href, raw: a.getAttribute('href'), rendered: rendered(a) }));
        return JSON.stringify({ headings, links, baseURI: document.baseURI, url: location.href });
        """#
}
