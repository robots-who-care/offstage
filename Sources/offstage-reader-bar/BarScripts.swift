/// Page scripts. The ones for production lines run in Offstage's world through `checkedScript` (expressions, with
/// `offstageReader` in scope: a ref resolves to its element there, closed shadow roots included). The ones for
/// Playwright's lines run in the Playwright world (function bodies). Every script returns JSON text. The judging rules
/// are the confirming bake-off's (confirm/Judge.swift, Sampler.swift, ScriptsCopied.swift, ScriptsNew.swift).
enum BarScripts {
    /// The census hit test, shadow-aware (the user's ruling of 2026-12-24 on ofs-vhe.33), for both readers and every
    /// frame. Each world that runs it defines these functions itself.
    ///
    /// - `barDeepHit(doc, x, y)`: the document's `elementFromPoint`, then, while the hit is the host of an open shadow
    ///   root, that root's `elementFromPoint` at the same point (at most 32 levels): the deepest element a pointer at
    ///   the point reaches. A closed root is never entered, in any world: Offstage's world can read closed roots
    ///   (`allowAccessingClosedShadowRoots`), so the mode is checked, and a hit that stops at a host with a closed root
    ///   says so (`closedStop`; in a world that cannot see closed roots, `shadowRoot` is null there and the caller asks
    ///   Offstage's world afterwards). WebKit's user-agent roots (inside `<input>`, `<details>`) are not entered either.
    ///   `flat` is the document's own hit, the hit test before the ruling.
    /// - `barInside(el, node)`: the element or inside it, across shadow boundaries, by the event path's parent rule: a
    ///   slotted node's assigned slot when that slot's root is open, else its parent node, and a shadow root's host.
    ///   So a slotted label counts as inside the shadow button whose slot shows it, and a hit inside an open root counts
    ///   as inside the host's ancestors. Upward from a closed root to its host is allowed (the hover recorder can see a
    ///   target there in Offstage's world); down into one never is.
    /// - `barPoint(el, kids)`: the element's first box with area inside the viewport, after scrolling it into view when
    ///   none is; with `kids`, the first descendant with a box when the element has none, then its text's boxes (the
    ///   bake-off's "point with the children fallback", the production point route). `hitOk`: the deep hit is the
    ///   element or inside it; `hitOkDocument`: the rule before the ruling (the document's hit is the element or a DOM
    ///   descendant), for information.
    static let helpers = #"""
        const barBoxes = el => [...el.getClientRects()].filter(b => b.width > 0 && b.height > 0);
        const barInView = (b, win) => b.right > 0 && b.bottom > 0 && b.left < win.innerWidth && b.top < win.innerHeight;
        const barVisible = el => el.checkVisibility ? el.checkVisibility({ visibilityProperty: true }) : el.getClientRects().length > 0;
        const barUp = n => {
          const slot = n.assignedSlot;
          if (slot) { const root = slot.getRootNode(); if (root && root.mode === 'open') return slot; }
          const parent = n.parentNode;
          return parent && parent.nodeType === 11 && parent.host ? parent.host : parent;
        };
        const barInside = (el, node) => {
          for (let a = node, depth = 0; a && depth < 100000; a = barUp(a), depth++) if (a === el) return true;
          return false;
        };
        function barDeepHit(doc, x, y) {
          const flat = doc.elementFromPoint(x, y);
          let hit = flat, descended = 0, closedStop = false;
          while (hit && descended < 32) {
            const root = hit.shadowRoot;
            if (!root) break;
            if (root.mode !== 'open') { closedStop = root.mode === 'closed'; break; }
            const inner = root.elementFromPoint(x, y);
            if (!inner || inner === hit) break;
            hit = inner; descended++;
          }
          return { hit, flat, descended, closedStop };
        }
        function barKidBoxes(el) {
          const own = barBoxes(el);
          if (own.length) return { carrier: el, boxes: own, viaChildren: false };
          for (const c of el.querySelectorAll('*')) { const b = barBoxes(c); if (b.length) return { carrier: c, boxes: b, viaChildren: true }; }
          const range = el.ownerDocument.createRange(); range.selectNodeContents(el);
          const rb = [...range.getClientRects()].filter(b => b.width > 0 && b.height > 0);
          return { carrier: null, boxes: rb, viaChildren: rb.length > 0 };
        }
        function barPoint(el, kids) {
          const doc = el.ownerDocument, win = doc.defaultView || window;
          const find = () => kids ? barKidBoxes(el) : { carrier: el, boxes: barBoxes(el), viaChildren: false };
          let found = find(), scrolled = false;
          if (!found.boxes.length) return { point: null, reason: 'no-box', scrolled };
          if (!found.boxes.some(b => barInView(b, win))) {
            (found.carrier || el).scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
            scrolled = true; found = find();
          }
          const box = found.boxes.find(b => barInView(b, win));
          if (!box) return { point: null, reason: 'outside-viewport', scrolled };
          const x = (Math.max(box.left, 0) + Math.min(box.right, win.innerWidth)) / 2;
          const y = (Math.max(box.top, 0) + Math.min(box.bottom, win.innerHeight)) / 2;
          const deep = barDeepHit(doc, x, y);
          return { point: [x, y], scrolled, viaChildren: found.viaChildren, hitOk: !!deep.hit && barInside(el, deep.hit),
                   hitOkDocument: !!deep.flat && (deep.flat === el || el.contains(deep.flat)),
                   hitTag: deep.hit ? deep.hit.localName : null, descended: deep.descended, closedStop: deep.closedStop, hitNode: deep.hit };
        }
        """#

    /// The hover recorder (the bake-off's): the last pointer or mouse move or over event seen on this window, its
    /// innermost target (composedPath) and its retargeted target.
    static let recorder = """
        if (!globalThis.__barHover) {
          const state = { target: null, retargeted: null, trusted: null, count: 0,
                          reset() { this.target = null; this.retargeted = null; this.trusted = null; this.count = 0; } };
          for (const type of ['mousemove', 'mouseover', 'pointermove', 'pointerover']) {
            window.addEventListener(type, event => {
              state.target = event.composedPath ? event.composedPath()[0] : event.target;
              state.retargeted = event.target;
              state.trusted = event.isTrusted;
              state.count += 1;
            }, true);
          }
          globalThis.__barHover = state;
        }
        """

    /// The hover's verdict: the recorded target (innermost, or retargeted) is the pending element or inside it, by the
    /// same relation as the hit test (`barInside`, across shadow boundaries); `hitByContains`, the DOM-descendant rule
    /// before the ruling, for information.
    static let verdictBody = helpers + """
        const state = globalThis.__barHover, element = globalThis.__barPending;
        globalThis.__barPending = null;
        if (!state) return JSON.stringify({ error: 'no-recorder' });
        const inside = node => !!node && !!element && barInside(element, node);
        const contained = node => !!node && !!element && (node === element || element.contains(node));
        return JSON.stringify({ events: state.count, trusted: state.trusted, hit: inside(state.target) || inside(state.retargeted),
                                hitByContains: contained(state.target) || contained(state.retargeted),
                                targetTag: state.target && state.target.localName ? state.target.localName : null });
        """

    // MARK: Offstage's world (expressions)

    /// `refs`: per ref, null when it does not resolve, else rendered (checkVisibility), tag and the fixture's data-fx.
    static let describeRefs = """
        (() => JSON.stringify(refs.map(ref => {
          const el = offstageReader.element({ ref });
          if (!el) return null;
          const visible = el.checkVisibility ? el.checkVisibility({ visibilityProperty: true }) : el.getClientRects().length > 0;
          return { v: visible, t: el.localName, fx: el.getAttribute ? el.getAttribute('data-fx') : null };
        })))()
        """

    /// `refs`, `ids`, `attr`: writes `attr` = id on each ref's element (the identity cross-check's marks).
    static let mark = """
        (() => { let n = 0; refs.forEach((ref, i) => { const el = offstageReader.element({ ref }); if (el) { el.setAttribute(attr, String(ids[i])); n++; } });
                 return JSON.stringify(n); })()
        """

    static let unmark = """
        (() => { refs.forEach(ref => { const el = offstageReader.element({ ref }); if (el) el.removeAttribute(attr); }); return JSON.stringify(true); })()
        """

    /// The fixture's expectations in this frame: every `[data-expect]` in the document and its shadow roots.
    static let expected = """
        (() => {
          const out = [];
          const collect = root => {
            for (const el of root.querySelectorAll('[data-expect]')) out.push({ fx: el.getAttribute('data-fx'), expect: el.getAttribute('data-expect'),
              kind: el.getAttribute('data-kind'), aria: el.hasAttribute('role') });
            for (const el of root.querySelectorAll('*')) if (el.shadowRoot) collect(el.shadowRoot);
          };
          collect(document);
          return JSON.stringify(out);
        })()
        """

    static let installRecorder = "(() => { \(recorder) return JSON.stringify(true); })()"
    static let scrollTop = "(() => { window.scrollTo({ top: 0, left: 0, behavior: 'instant' }); return JSON.stringify(true); })()"
    /// From a subframe: brings its frame element into the parent's viewport (the frame's own scripts see only its
    /// viewport). False when the frame element is out of reach (a cross-origin frame).
    static let showFrame = """
        (() => { const fe = window.frameElement; if (fe) fe.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
                 return JSON.stringify(!!fe); })()
        """

    /// `ref`: resets the frame's scroll, resolves the element, finds its point (children fallback) and hit-tests it
    /// (shadow-aware, `helpers`); in a subframe whose parent is the main frame, adds the frame's offset and checks that
    /// the main frame's deep hit there is the frame element (a frame inside an open shadow root is found the same way).
    /// Arms the recorder for the hover. `hitOkDocument`: the same two checks with the document's own hit, as before the
    /// ruling. `closedStop`: the deep hit in the element's frame, or in the main frame at the frame's point, stopped at a
    /// host with a closed root (this world can read closed roots, so it knows).
    static let prepare = """
        (() => {
          \(helpers)
          const el = offstageReader.element({ ref });
          if (!el) return JSON.stringify({ resolved: false });
          window.scrollTo({ top: 0, left: 0, behavior: 'instant' });
          const visible = barVisible(el);
          const target = barPoint(el, true);
          globalThis.__barPending = el;
          globalThis.__barHover && globalThis.__barHover.reset();
          const framed = window !== window.top;
          let point = target.point, hitOk = !!target.hitOk, hitOkDocument = !!target.hitOkDocument, offset = false;
          let descended = target.descended || 0, closedStop = !!target.closedStop;
          if (framed && point) {
            const fe = window.frameElement;
            if (fe && fe.ownerDocument.defaultView === window.top) {
              const r = fe.getBoundingClientRect(), cs = fe.ownerDocument.defaultView.getComputedStyle(fe);
              point = [point[0] + r.left + fe.clientLeft + parseFloat(cs.paddingLeft), point[1] + r.top + fe.clientTop + parseFloat(cs.paddingTop)];
              const outer = barDeepHit(fe.ownerDocument, point[0], point[1]);
              hitOk = hitOk && outer.hit === fe;
              hitOkDocument = hitOkDocument && outer.flat === fe;
              descended += outer.descended;
              closedStop = closedStop || outer.closedStop;
              offset = true;
            } else { point = null; hitOk = false; hitOkDocument = false; }
          }
          return JSON.stringify({ resolved: true, visible, tag: el.localName, point, hitOk, hitOkDocument, reason: target.reason || null,
                                  viaChildren: !!target.viaChildren, hitTag: target.hitTag || null, framed, offset, descended, closedStop });
        })()
        """

    static let verdict = "(() => { \(verdictBody) })()"

    // MARK: Playwright's world (function bodies)

    /// Installs the recorder and starts an empty list of possible closed hosts (`pwPrepare`).
    static let pwInstallRecorder = recorder + "\nglobalThis.__barHosts = { list: [], index: new Map() };\nreturn JSON.stringify(true);"
    static let pwScrollTop = "window.scrollTo({ top: 0, left: 0, behavior: 'instant' }); return JSON.stringify(true);"

    /// `ref`: Playwright's route, the element's own first box in the viewport (the bake-off's `playwright` route), hit-
    /// tested shadow-aware (`helpers`). This world cannot see closed roots, so a deep hit that stops on an element that
    /// could host one (a custom element or a tag `attachShadow` accepts) and shows no root is kept as a possible closed
    /// host (`host`: its index in `__barHosts`); `pwHostMarks` and Offstage's world settle which ones are.
    static let pwPrepare = helpers + """
        const reader = globalThis.__ofsReader;
        if (!reader) return JSON.stringify({ error: 'not-installed' });
        let el = null;
        try { el = reader.querySelector(reader.parseSelector('aria-ref=' + ref), document, false) || null; }
        catch (error) { return JSON.stringify({ error: String(error) }); }
        if (!el) return JSON.stringify({ resolved: false });
        window.scrollTo({ top: 0, left: 0, behavior: 'instant' });
        const visible = barVisible(el);
        const target = barPoint(el, false);
        globalThis.__barPending = el;
        globalThis.__barHover && globalThis.__barHover.reset();
        const hosts = ['article', 'aside', 'blockquote', 'body', 'div', 'footer', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'header', 'main',
                       'nav', 'p', 'section', 'span'];
        const node = target.hitNode;
        let host = null;
        if (node && !node.shadowRoot && node.namespaceURI === 'http://www.w3.org/1999/xhtml'
            && (node.localName.includes('-') || hosts.includes(node.localName)) && globalThis.__barHosts) {
          const known = globalThis.__barHosts;
          if (!known.index.has(node)) { known.index.set(node, known.list.length); known.list.push(node); }
          host = known.index.get(node);
        }
        return JSON.stringify({ resolved: true, visible, tag: el.localName, point: target.point, hitOk: !!target.hitOk,
                                hitOkDocument: !!target.hitOkDocument, reason: target.reason || null, hitTag: target.hitTag || null,
                                descended: target.descended || 0, closedStop: false, host });
        """

    /// `attr`, `on`: writes (`on` true) or removes `attr` = index on every possible closed host `pwPrepare` kept, so
    /// Offstage's world can find them (`hostModes`). Returns how many.
    static let pwHostMarks = """
        const known = globalThis.__barHosts;
        if (!known) return JSON.stringify(0);
        known.list.forEach((el, i) => { if (on) el.setAttribute(attr, String(i)); else el.removeAttribute(attr); });
        return JSON.stringify(known.list.length);
        """

    /// `attr` (Offstage's world, main frame, a function body): per marked element, the mode of its shadow root as this
    /// world sees it (`closed`, `open`, `user-agent`, or `none`), searching the document and every shadow root.
    static let hostModes = """
        const out = {};
        const walk = root => {
          for (const el of root.querySelectorAll('[' + attr + ']')) { const r = el.shadowRoot; out[el.getAttribute(attr)] = r ? r.mode : 'none'; }
          for (const el of root.querySelectorAll('*')) if (el.shadowRoot && el.shadowRoot.mode !== 'user-agent') walk(el.shadowRoot);
        };
        walk(document);
        return JSON.stringify(out);
        """

    /// `refs`, `attr`: per Playwright interactive ref, rendered, and the production line of the same element: its own
    /// mark, an ancestor's, or a descendant's (confirm/Judge.swift's identity cross-check); with the reasons the
    /// bake-off recorded for a Playwright line no extraction line covers.
    static let pwJudge = #"""
        const up = n => n.parentElement || (n.parentNode && n.parentNode.host) || null;
        const style = el => (el.ownerDocument.defaultView || window).getComputedStyle(el);
        const minOpacity = el => { let m = 1; for (let a = el; a && a.nodeType === 1; a = up(a)) { const o = parseFloat(style(a).opacity); if (o < m) m = o; } return m; };
        const vis = el => el.checkVisibility ? el.checkVisibility({ visibilityProperty: true }) : el.getClientRects().length > 0;
        const boxes = el => [...el.getClientRects()].filter(b => b.width > 0 && b.height > 0);
        const reader = globalThis.__ofsReader;
        const out = [];
        for (const ref of refs) {
          let el = null;
          try { el = reader ? reader.querySelector(reader.parseSelector('aria-ref=' + ref), document, false) : null; } catch (e) {}
          if (!el) { out.push({ r: ref, ok: false }); continue; }
          let rel = null;
          if (el.hasAttribute(attr)) rel = ['same', +el.getAttribute(attr)];
          if (!rel) for (let p = up(el); p && p.nodeType === 1; p = up(p)) if (p.hasAttribute && p.hasAttribute(attr)) { rel = ['ancestor', +p.getAttribute(attr)]; break; }
          if (!rel) { const d = el.querySelector('[' + attr + ']'); if (d) rel = ['descendant', +d.getAttribute(attr)]; }
          if (!rel && el.shadowRoot) { const d = el.shadowRoot.querySelector('[' + attr + ']'); if (d) rel = ['descendant', +d.getAttribute(attr)]; }
          const rects = boxes(el);
          let clipped = false;
          if (rects.length) {
            const r0 = el.getBoundingClientRect();
            for (let p = up(el); p && p.nodeType === 1 && p !== document.documentElement && p !== document.body; p = up(p)) {
              const cs = style(p);
              if (!/(hidden|clip|scroll|auto)/.test(cs.overflowX + cs.overflowY)) continue;
              const pr = p.getBoundingClientRect();
              if (r0.right <= pr.left || r0.left >= pr.right || r0.bottom <= pr.top || r0.top >= pr.bottom || pr.width < 1 || pr.height < 1) { clipped = true; break; }
            }
          }
          out.push({ r: ref, ok: true, v: vis(el), t: el.localName, lo: minOpacity(el) < 0.05, sh: el.getRootNode() instanceof ShadowRoot,
                     zero: rects.length === 0, clip: clipped, rel });
        }
        return JSON.stringify(out);
        """#

    /// `refs`: why a name differs, from features of Playwright's element (confirm/Judge.swift, `Diagnose`). Booleans
    /// and lengths only, no text.
    static let pwDiagnose = #"""
        const reader = globalThis.__ofsReader;
        const win = el => el.ownerDocument.defaultView || window;
        const style = el => win(el).getComputedStyle(el);
        const pseudo = (el, p) => { const c = win(el).getComputedStyle(el, p).content; return !!c && !['none', 'normal', '""', "''"].includes(c); };
        const clipHidden = el => {
          const cs = style(el), r = el.getBoundingClientRect();
          return /rect\(0/.test(cs.clip || '') || /inset\(50%\)/.test(cs.clipPath || '') || (r.width <= 1 && r.height <= 1 && cs.overflow === 'hidden');
        };
        return JSON.stringify(refs.map(ref => {
          let el = null;
          try { el = reader.querySelector(reader.parseSelector('aria-ref=' + ref), document, false); } catch (e) {}
          if (!el) return null;
          const all = [el, ...el.querySelectorAll('*')];
          const text = n => (n.textContent || '').trim().length > 0;
          const lb = (el.getAttribute('aria-labelledby') || '').split(/\s+/).filter(Boolean)
            .map(id => { const t = el.ownerDocument.getElementById(id); return t ? t.textContent : ''; }).join(' ').replace(/\s+/g, ' ').trim();
          return {
            cssContent: all.some(n => pseudo(n, '::before') || pseudo(n, '::after')),
            hiddenText: all.some(n => n !== el && clipHidden(n) && text(n)),
            labelledby: lb.length, ariaLabel: el.hasAttribute('aria-label'),
            ariaHiddenText: all.some(n => n !== el && n.getAttribute('aria-hidden') === 'true' && text(n)),
            title: el.hasAttribute('title'), select: el.localName === 'select', labels: el.labels ? el.labels.length : 0,
            svgTitle: all.some(n => n.localName === 'title' && !!n.closest('svg')), tag: el.localName,
          };
        }));
        """#
}
