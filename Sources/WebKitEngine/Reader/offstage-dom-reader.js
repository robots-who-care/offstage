// offstage-dom-reader.js: Offstage's own DOM reader (ofs-xqd.23; docs/architecture.md, "DOM reader fallback").
// READ-PATH INVARIANT (ofs-vhe.35): the read tool runs this script as a pure read, so ClipboardCapture counts the session
// as a possible writer for only 1 s after it. It must stay free of DOM mutation, focus, scroll and event dispatch; a
// change that adds any of them must make the read count as ClipboardCapture.CallKind.mayAct (see ReadWindowTests).
//
// WebKit's text extraction is Offstage's reader (docs/decisions.md, "Reader: WebKit text extraction..."). It is private
// API, and it changed between macOS 27.0 and 27.3. When it is unusable (the capability record lacks it) or answers with
// JSON the reader cannot read, the read falls back to this script: a walk of the DOM in one frame, in Offstage's private
// content world, that gives the same kind of lines the renderer gives for the extraction. Never Playwright (the user's
// ruling): the names, roles and refs are the first-party reader script's own (offstage-reader.js), so a ref from this
// read resolves, hit-tests and guards exactly as an orphan's script ref does.
//
// It runs only in the agent world, next to the reader script, whose helpers it uses (roleOf, nameOf, refFor, isDisabled,
// childrenOf, rootsOf, boxesOf). It reads the DOM and writes nothing: no attribute, no node, no property on a page object.
// It is installed lazily by the first call into a frame's world, like the script input dispatcher.
//
// One call reads one frame (`read()`); the bridge enumerates the frames, calls each, and nests a frame's lines under the
// line of the iframe, frame or object element that holds it (`frame`, its index in `offstageReader.frames()` order).
//
// What becomes a line (the renderer's rules for the extraction, ReaderRenderer, as far as the DOM allows):
//   - every rendered element with an actionable role (offstage-reader.js's ACTIONABLE_ROLES: links, buttons, form
//     controls, tabs, options, menu items, ...) gets a line and a script ref;
//   - an element that takes clicks by the page's own signs gets a line and a ref too: an onclick attribute or an
//     explicit non-negative tabindex whatever its role (a listbox with tabindex=0; not a heading or a frame), or, with
//     no role of its own, the root of a cursor:pointer subtree outside any actionable element (WebKit numbers nodes with
//     click listeners; page listeners are invisible from this world, so these are the signs left);
//   - headings, an explicit role other than presentation, none or generic, a dialog, a named region, a named image, and
//     frame elements get a line without a ref;
//   - text between lines becomes text lines, adjacent runs merged; an element whose role takes its name from its content
//     (links, buttons, headings, ...) folds its content into its name, keeping only nested actionable elements as lines
//     of their own; a generic clickable folds only short plain text (80 characters, no nested line), as its inline text.
// Left out, as the production extraction leaves them out: display:none subtrees, visibility:hidden content (a visible
// descendant still counts), content an overflow ancestor clips away entirely (a part in view is kept; a clip with no
// area, such as a height:0 overflow:hidden box, hides all of its content), elements with no
// box with area of their own or their content's, <script>, <style>, <template>, <head> and the like, a native <select>'s
// options. Kept, as the extraction keeps them: aria-hidden content, nearly transparent content, content out of view,
// and inert content: the `inert` attribute is not looked at (measured on 27.3: the extraction keeps an inert subtree
// and the page behind a modal <dialog>, uids and all).
//
// Rects are viewport coordinates of this frame (CSS pixels); the bridge adds the frame's offset in the main frame.
(() => {
  'use strict';
  const VERSION = 2;
  const installed = globalThis.offstageDOMReader;
  if (installed && installed.version === VERSION) return VERSION;
  const reader = globalThis.offstageReader;
  if (!reader || typeof reader.childrenOf !== 'function' || typeof reader.nameOf !== 'function') {
    throw new Error('offstage-dom-reader: the reader script is missing');
  }

  // MARK: Limits

  /** Elements one read visits at most; past it the read stops and says it is truncated. */
  const MAX_ELEMENTS = 150000;
  /** Lines one read returns at most. */
  const MAX_LINES = 20000;
  /** A generic clickable folds its text into its line only up to this many characters (ReaderRenderer's rule). */
  const INLINE_FOLD = 80;

  // MARK: Rules (ReaderRenderer's sets, so both readers agree on what each role means)

  const SKIPPED = new Set(['script', 'style', 'template', 'noscript', 'head', 'title', 'meta', 'link', 'datalist', 'base']);
  const ACTIONABLE = new Set(['button', 'link', 'checkbox', 'radio', 'switch', 'tab', 'menuitem', 'menuitemcheckbox',
    'menuitemradio', 'option', 'slider', 'spinbutton', 'textbox', 'searchbox', 'combobox', 'gridcell', 'treeitem']);
  const NAME_FROM_CONTENT = new Set(['button', 'cell', 'checkbox', 'columnheader', 'gridcell', 'heading', 'link',
    'menuitem', 'menuitemcheckbox', 'menuitemradio', 'option', 'radio', 'row', 'rowheader', 'switch', 'tab', 'tooltip',
    'treeitem']);
  /** Roles whose line folds what is inside, keeping nested actionable elements only (ReaderRenderer's inputRoles). */
  const INPUT_ROLES = new Set(['textbox', 'searchbox', 'combobox', 'slider', 'spinbutton']);
  /** How many options of a select its line shows (SelectOption.snapshotLimit), and how much of each label. */
  const SELECT_LINE_OPTIONS = 10;
  const SELECT_LABEL_LENGTH = 60;

  /** Native controls whose inside is the control's own (options, the text area's text): never walked. */
  const NATIVE_CONTROLS = new Set(['input', 'select', 'textarea']);
  const FRAME_TAGS = new Set(['iframe', 'frame', 'object']);
  const HEADINGS = new Set(['h1', 'h2', 'h3', 'h4', 'h5', 'h6']);

  const attr = (el, name) => (el && el.getAttribute ? el.getAttribute(name) : null);
  const norm = text => (text || '').replace(/\s+/g, ' ').trim();
  const ariaTrue = (el, name) => norm(attr(el, name)).toLowerCase() === 'true';
  const styleOf = el => {
    try { return ((el.ownerDocument && el.ownerDocument.defaultView) || window).getComputedStyle(el); } catch (error) { return null; }
  };
  const hasArea = r => !!r && r.width > 0 && r.height > 0;
  const box = r => ({ x: r.left, y: r.top, width: r.width, height: r.height });
  const intersect = (a, b) => {
    if (!a) return b;
    if (!b) return a;
    const left = Math.max(a.left, b.left), top = Math.max(a.top, b.top);
    const right = Math.min(a.right, b.right), bottom = Math.min(a.bottom, b.bottom);
    return { left, top, right: Math.max(left, right), bottom: Math.max(top, bottom) };
  };
  /** A clip with no area (a height:0 overflow box) hides everything inside it, whatever spills past its edge. */
  const overlaps = (r, clip) => !clip || (clip.right > clip.left && clip.bottom > clip.top
    && r.left < clip.right && clip.left < r.right && r.top < clip.bottom && clip.top < r.bottom);

  /** The extraction's node type for the line's element, for the bridge's element state (ReaderLine.Element). */
  const typeOf = (el, role) => {
    const tag = el.localName;
    if (tag === 'input' || tag === 'textarea' || tag === 'select' || tag === 'iframe') return tag;
    if (role === 'link') return 'link';
    if (tag === 'button') return 'button';
    if (tag === 'img' || tag === 'svg') return 'image';
    if (el.isContentEditable === true && (!el.parentElement || el.parentElement.isContentEditable !== true)) return 'contentEditable';
    return 'container';
  };

  /** The line's states, in ReaderRenderer's order: checked, selected, expanded, disabled, pressed; level for a heading. */
  const statesOf = (el, role) => {
    const states = [];
    const tag = el.localName;
    if (role === 'heading') {
      const level = HEADINGS.has(tag) ? Number(tag.slice(1)) : Number(norm(attr(el, 'aria-level')));
      if (level >= 1) states.push('level=' + level);
    }
    const checkable = tag === 'input' && (el.type === 'checkbox' || el.type === 'radio');
    if (ariaTrue(el, 'aria-checked') || (checkable && el.checked)) states.push('checked');
    if (ariaTrue(el, 'aria-selected') || (tag === 'option' && el.selected)) states.push('selected');
    const details = tag === 'summary' && el.parentElement && el.parentElement.localName === 'details' ? el.parentElement : null;
    if (ariaTrue(el, 'aria-expanded') || (details && details.open)) states.push('expanded');
    if (ACTIONABLE.has(role) && reader.isDisabled(el)) states.push('disabled');
    else if (ariaTrue(el, 'aria-disabled')) states.push('disabled');
    if (ariaTrue(el, 'aria-pressed')) states.push('pressed');
    return states;
  };

  /** A link's address as the page resolves it; an SVG link's href is not a string. */
  const urlOf = el => {
    if (typeof el.href === 'string' && el.href) return el.href;
    const raw = attr(el, 'href') || attr(el, 'xlink:href');
    if (!raw) return null;
    try { return new URL(raw, el.baseURI).href; } catch (error) { return raw; }
  };

  // MARK: The read

  /**
   * Reads this frame: `{lines, truncated, elements}`. Each line is `{depth, role, name, source, inline, url, states,
   * rect, ref, tag, type, authorRole, frame, text}`: a text line carries only `depth` and `text`; `ref` is a script ref
   * (actionable lines only); `frame` is the frame element's index in `offstageReader.frames()` order (frame lines only);
   * `rect` is in this frame's viewport, or null.
   */
  const read = () => {
    const out = [];
    let pending = [];
    let pendingDepth = 0;
    let elements = 0;
    let truncated = false;
    const frameIndex = new Map();
    let index = 0;
    for (const root of reader.rootsOf(document)) for (const el of root.querySelectorAll('iframe, frame, object')) frameIndex.set(el, index++);

    const flush = () => {
      if (!pending.length) return;
      const text = norm(pending.join(' '));
      if (text) out.push({ depth: pendingDepth, text });
      pending = [];
    };
    const addText = (data, depth) => {
      const text = norm(data);
      if (!text) return;
      if (!pending.length) pendingDepth = depth;
      pending.push(text);
    };

    /**
     * `fold`: inside a line that folds its content (only nested actionable elements get lines, text is left out);
     * `clickable`: inside an actionable element or a cursor:pointer subtree (no generic clickable of its own);
     * `clip`: what the overflow ancestors leave visible, in this frame's viewport, or null; `textShown`: the parent shows
     * its text (rendered, visible, not clipped away).
     */
    const visit = (node, depth, fold, clickable, clip, textShown, parentCursor) => {
      for (const child of reader.childrenOf(node)) {
        if (truncated) return;
        if (child.nodeType === 3) {
          if (!fold && textShown) addText(child.data, depth);
        } else if (child.nodeType === 1) {
          element(child, depth, fold, clickable, clip, parentCursor);
        }
      }
    };

    const element = (el, depth, fold, clickable, clip, parentCursor) => {
      if (++elements > MAX_ELEMENTS || out.length >= MAX_LINES) { truncated = true; return; }
      const tag = el.localName;
      if (SKIPPED.has(tag)) return;
      const cs = styleOf(el);
      if (!cs || cs.display === 'none' || cs.contentVisibility === 'hidden') return;
      if (tag === 'input' && el.type === 'hidden') return;
      const visible = cs.visibility !== 'hidden' && cs.visibility !== 'collapse';
      const rect = el.getBoundingClientRect();
      const ownClip = cs.position === 'fixed' ? null : clip;
      const clippedAway = hasArea(rect) && !overlaps(rect, ownClip);
      let childClip = ownClip;
      const root = tag === 'html' || tag === 'body';
      if (!root && (cs.overflowX !== 'visible' || cs.overflowY !== 'visible')) {
        const left = rect.left + el.clientLeft, top = rect.top + el.clientTop;
        childClip = intersect(childClip, { left, top, right: left + el.clientWidth, bottom: top + el.clientHeight });
      }
      const cursor = cs.cursor;

      const role = reader.roleOf(el);
      const explicit = norm(attr(el, 'role')).toLowerCase().split(' ')[0] || '';
      let actionable = ACTIONABLE.has(role);
      let generic = false;
      if (!actionable && !clickable && tag !== 'label' && tag !== 'html' && tag !== 'body' && role !== 'heading' && !FRAME_TAGS.has(tag)) {
        // Focusable or with a click handler: WebKit numbers such an element whatever its role (a listbox with
        // tabindex=0); a cursor:pointer root counts only without a role of its own.
        const tabindex = attr(el, 'tabindex');
        const focusable = el.hasAttribute('onclick') || (tabindex !== null && tabindex.trim() !== '' && Number(tabindex) >= 0);
        generic = focusable || ((role === 'generic' || role === 'none') && cursor === 'pointer' && parentCursor !== 'pointer');
        actionable = generic;
      }
      let structural = false;
      if (!actionable && !fold) {
        if (role === 'heading' || role === 'dialog' || role === 'region') structural = true;
        else if (FRAME_TAGS.has(tag)) structural = tag !== 'object' || !!el.contentWindow;
        else if (explicit && !['presentation', 'none', 'generic'].includes(explicit)) structural = true;
        else if (role === 'img') structural = !!reader.nameOf(el).name;
      }
      if (tag === 'svg') {
        // An SVG's inside is drawing, not text: its name (title, aria-label) is all a line takes from it.
        if ((actionable || structural) && visible && !clippedAway) emit(el, role, depth, actionable, rect);
        return;
      }
      const isLine = (actionable || structural) && visible && !clippedAway
        && (!actionable || hasArea(rect) || reader.boxesOf(el).length > 0);
      if (!isLine) {
        if (NATIVE_CONTROLS.has(tag)) return;
        visit(el, depth, fold, clickable || actionable || cursor === 'pointer', childClip, visible && !clippedAway, cursor);
        return;
      }
      const line = emit(el, role, depth, actionable, rect);
      if (NATIVE_CONTROLS.has(tag) || FRAME_TAGS.has(tag)) return;
      const folds = actionable && (NAME_FROM_CONTENT.has(role) || INPUT_ROLES.has(role) || generic)
        || role === 'heading' || (!actionable && NAME_FROM_CONTENT.has(role));
      const start = out.length;
      visit(el, depth + 1, fold || (folds && !generic), clickable || actionable || cursor === 'pointer', childClip, true, cursor);
      flush();
      if (generic) {
        // A generic clickable keeps short plain text as its inline text; anything bigger keeps its own lines under it.
        const inner = out.slice(start);
        const text = norm(inner.map(entry => entry.text || '').join(' '));
        if (inner.every(entry => entry.text !== undefined) && text.length <= INLINE_FOLD) {
          out.length = start;
          line.inline = text;
        }
      }
    };

    const emit = (el, role, depth, actionable, rect) => {
      flush();
      const named = reader.nameOf(el);
      let place = hasArea(rect) ? rect : null;
      if (!place) {
        const boxes = reader.boxesOf(el);
        if (boxes.length) place = boxes[0].rect;
      }
      const explicit = norm(attr(el, 'role')).toLowerCase().split(' ')[0] || null;
      const line = {
        depth, role: FRAME_TAGS.has(el.localName) ? 'iframe' : role === 'none' ? 'generic' : role, name: named.name, source: named.source, inline: '',
        url: role === 'link' ? urlOf(el) : null, states: statesOf(el, role), rect: place ? box(place) : null,
        ref: actionable ? reader.refFor(el) : null, tag: el.localName, type: typeOf(el, role), authorRole: explicit,
        frame: frameIndex.has(el) ? frameIndex.get(el) : null,
      };
      if (FRAME_TAGS.has(el.localName)) {
        // Where the frame's own viewport starts in this one, for a frame WebKit cannot map (no frames.convert-rect).
        const cs = styleOf(el);
        const pad = name => (cs ? parseFloat(cs[name]) || 0 : 0);
        line.contentOrigin = { x: rect.left + el.clientLeft + pad('paddingLeft'), y: rect.top + el.clientTop + pad('paddingTop') };
      }
      if (el.localName === 'input' && el.type) line.controlType = el.type;
      if (el.localName === 'input' || el.localName === 'textarea') line.readonly = el.readOnly === true;
      if (el.matches && el.matches(':disabled')) line.disabled = true;
      // A select's options, as WebKit's extraction lists them (ofs-6kw): shown on the select's line.
      if (el.localName === 'select') {
        // Only what the line shows: the first SELECT_LINE_OPTIONS and as many selected ones past them, labels cut to
        // SELECT_LABEL_LENGTH; `optionCount` is the total when some are left out.
        const all = el.options;
        const kept = [];
        for (let i = 0; i < all.length && kept.length < 2 * SELECT_LINE_OPTIONS; i++) {
          const o = all[i];
          if (i >= SELECT_LINE_OPTIONS && o.selected !== true) continue;
          const label = String(o.label);
          kept.push({
            value: String(o.value).slice(0, SELECT_LABEL_LENGTH),
            label: label.length > SELECT_LABEL_LENGTH ? label.slice(0, SELECT_LABEL_LENGTH - 1) + '\u2026' : label,
            selected: o.selected === true,
          });
        }
        line.options = kept;
        if (all.length > kept.length) line.optionCount = all.length;
      }
      out.push(line);
      return line;
    };

    const start = document.documentElement;
    if (start) element(start, 0, false, false, null, '');
    flush();
    return { lines: out, truncated, elements };
  };

  const api = { version: VERSION, read };
  Object.defineProperty(globalThis, 'offstageDOMReader', { value: Object.freeze(api), configurable: true, enumerable: false, writable: false });
  return VERSION;
})();
