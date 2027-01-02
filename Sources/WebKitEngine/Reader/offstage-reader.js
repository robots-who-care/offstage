// offstage-reader.js: Offstage's first-party reader script (ofs-vhe.1; docs/architecture.md, "Reader script").
// READ-PATH INVARIANT (ofs-vhe.35): the read tool runs this script as a pure read, so ClipboardCapture counts the session
// as a possible writer for only 1 s after it. It must stay free of DOM mutation, focus, scroll and event dispatch; a
// change that adds any of them must make the read count as ClipboardCapture.CallKind.mayAct (see ReadWindowTests).
//
// It runs only in Offstage's private content world, never in the page's world, so page script cannot see it,
// call it or change the prototypes it uses. It reads the DOM and writes nothing into it: no attribute, no node,
// no property on a page object. WebKit's text extraction is the reader; this
// script fills in what the extraction leaves out:
//
//   - names (the spike 6 notes, "What the first-party name filler must close", gaps 1 to 5): CSS
//     ::before and ::after content, the full text of aria-labelledby, a control's <label> elements, visually
//     hidden text, and aria-hidden subtrees left out, each name with the step that produced it;
//   - script refs for widgets WebKit gives no uid (options under a delegated listener, a role=tab in a shadow
//     root, <summary>), found from the extraction's own descriptions of those nodes or, for nodes the extraction
//     folds into text, as the read's actionable candidates no uid covers; refs live in a registry per document,
//     so an element keeps its ref across reads and a ref to a gone element reports stale;
//   - a point for a ref, for the point route (ofs-vhe.8): the element's boxes, then its children's, each hit-tested
//     here, with what covers the element named when no point reaches it; the hit test in a parent frame over a
//     subframe; a handle for WebKit's identity check; and a guard that stops a pointer sequence whose first event
//     lands outside the element (the page changed between the hit test and the input);
//   - the element's actionability state (ofs-vhe.13): visible, enabled, editable, and whether it can take typing at all,
//     with the one definition of disabled and read-only that the reader's element state and the script input route's
//     dispatcher use too;
//   - the script half of the uid join (the spike 6 uid join): candidate elements become handles of
//     this world, Swift tags each with a client attribute before the extraction, and the extraction's JSON then
//     carries the candidate's index next to the uid. No page-world mark is needed.
//
// Elements whose role comes only from ElementInternals stay generic: page script cannot read another element's
// internals (an accepted gap, ofs-vhe.26, tracked in ofs-xqd.38).
//
// Loading: the file is one expression statement, so the same text works as a user script and at the start of a
// callAsyncJavaScript body. It installs `offstageReader` on this world's global object and evaluates to the
// version. Loading the same version again keeps the installed object, and with it the document's refs; any other
// version is replaced. Offstage installs it as a document-start user script in every frame (ofs-vhe.2) and again,
// lazily, in a frame the user script missed (docs/architecture.md, "Reader world and frames").
(() => {
  'use strict';
  const VERSION = 13;
  const installed = globalThis.offstageReader;
  if (installed && installed.version === VERSION) return VERSION;

  // MARK: Fields holding a filled secret (ofs-57v.5)

  // `offstageSecretFields`: the elements of this document that a secret fill (an action carrying a secret) went into, one
  // registry per document in this world, created by the first version of this script that runs here and kept by every
  // later one, so a reinstall never forgets a field. Text entry (offstage-text-entry.js) adds a field before any of the
  // secret crosses into it and forgets it when an ordinary fill replaces its value; the reads consult it: names never take
  // a registered field's value (`embeddedValue`, `textOf`), the markdown converter writes nothing from inside one, and the
  // text read leaves its text out (`scrub`); evaluate is refused while one still holds a value (`heldCount`). It keeps
  // elements, never a value: `holds` and `heldCount` read the value through this world's own getters, which page script
  // cannot replace, and answer only whether it is empty. The registry dies with the document; a document restored from
  // the back-forward cache brings its own back.
  //
  // A page that renders its form again replaces a filled input or text area with a new element, often carrying the value
  // over. Such a replacement is registered too (`adopt`) when it is found (`has`, `holds`, and `heldCount`, which looks
  // through the document and its shadow roots whenever a registered field has left the document still holding a value):
  // an input or text area in the document with the departed field's tag, type and value, and, when the departed field had
  // a name, id or autocomplete attribute, the same value in at least one of them. A replacement that differs in those, and
  // editable content rendered again, are not found; a form taken away with nothing in its place leaves nothing held.
  if (!globalThis.offstageSecretFields) {
    const fields = new Set();
    const isValueField = el => el.localName === 'input' || el.localName === 'textarea';
    const valueOf = el => (isValueField(el) ? String(el.value || '') : String(el.textContent || ''));
    const typeOf = el => (el.getAttribute('type') || '').toLowerCase();
    const namesOf = el => ['name', 'id', 'autocomplete'].map(attribute => el.getAttribute(attribute) || '');
    const departed = el => isValueField(el) && !el.isConnected && valueOf(el) !== '';
    /** Whether `el`, in the document, looks like the re-rendered `old`, which left it (see above). */
    const replaces = (el, old) => {
      if (old.localName !== el.localName || typeOf(old) !== typeOf(el) || valueOf(old) !== valueOf(el)) return false;
      const was = namesOf(old), now = namesOf(el);
      return was.every(name => name === '') || was.some((name, index) => name !== '' && name === now[index]);
    };
    /** Registers `el` when it replaces a registered field that left the document; whether it did. */
    const adopt = el => {
      if (!el || el.nodeType !== 1 || !isValueField(el) || !el.isConnected || valueOf(el) === '') return false;
      for (const old of fields) {
        if (old !== el && departed(old) && replaces(el, old)) {
          fields.add(el);
          return true;
        }
      }
      return false;
    };
    /** The document's inputs and text areas, its author shadow roots' included. */
    const valueFieldsOf = doc => {
      const out = [];
      const walk = root => {
        for (const el of root.querySelectorAll('*')) {
          if (isValueField(el)) out.push(el);
          const inner = el.shadowRoot;
          if (inner && (inner.mode === 'open' || inner.mode === 'closed')) walk(inner);
        }
      };
      walk(doc);
      return out;
    };
    const has = el => fields.has(el) || (fields.size > 0 && adopt(el));
    const holds = el => has(el) && el.isConnected && valueOf(el) !== '';
    Object.defineProperty(globalThis, 'offstageSecretFields', {
      value: Object.freeze({
        add: el => { if (el && el.nodeType === 1) fields.add(el); },
        forget: el => { fields.delete(el); },
        /** Whether `el` is registered, or replaces a registered field that left the document (and is registered now). */
        has,
        /** Whether `el` is registered (or a replacement, as for `has`), still in the document, and not empty. */
        holds,
        /** How many registered fields are still in the document and not empty, replacements found first. */
        heldCount: () => {
          if ([...fields].some(departed)) {
            for (const el of valueFieldsOf(document)) if (!fields.has(el)) adopt(el);
          }
          let count = 0;
          for (const el of fields) if (el.isConnected && valueOf(el) !== '') count += 1;
          return count;
        },
        /** How many registered fields still hold a value, are in the document but empty, or left it, replacements found
         *  first (ofs-m0j): `{holding, empty, gone}`. Counts only, never a value. */
        summary: () => {
          if ([...fields].some(departed)) {
            for (const el of valueFieldsOf(document)) if (!fields.has(el)) adopt(el);
          }
          const out = { holding: 0, empty: 0, gone: 0 };
          for (const el of fields) {
            if (!el.isConnected) out.gone += 1;
            else if (valueOf(el) !== '') out.holding += 1;
            else out.empty += 1;
          }
          return out;
        },
        /** `text` (a frame's innerText) without the text of any registered editable content in the document; an input's or
         *  text area's value is never in innerText. Each line of the content is removed wherever it appears. */
        scrub: text => {
          let out = String(text);
          for (const el of fields) {
            if (isValueField(el) || !el.isConnected) continue;
            const inner = typeof el.innerText === 'string' ? el.innerText : String(el.textContent || '');
            const parts = [inner, ...inner.split('\n')].map(part => part.trim()).filter(Boolean);
            for (const part of parts) out = out.split(part).join('');
          }
          return out;
        },
      }),
      configurable: false, enumerable: false, writable: false,
    });
  }
  const secretFields = globalThis.offstageSecretFields;

  // MARK: Limits

  /** Nodes one name may visit; a name that hits it is marked `truncated`. */
  const NAME_NODE_BUDGET = 2000;
  /** Candidate lists kept at once, one per read in flight; the oldest is dropped first. */
  const MAX_READS = 4;
  /** Descendants the point search looks at for boxes of the element's children. */
  const POINT_DESCENDANTS = 200;
  /** Candidate boxes the point route hit-tests at most, own boxes first. */
  const POINT_CANDIDATES = 24;
  /** A guard removes itself at its first event after this many milliseconds, judged or not. */
  const GUARD_LIFETIME_MS = 5000;
  /** The join's candidates: what page script can tell is interactive (measured in the spike 6 uid join). */
  const CANDIDATES = 'a[href],area[href],img,svg,td,th,button,input,select,textarea,summary,details,option,' +
    'iframe,frame,label,[role],[tabindex],[contenteditable],[onclick],[aria-labelledby],[aria-label]';

  // MARK: DOM helpers

  const viewOf = node => (node.ownerDocument && node.ownerDocument.defaultView) || window;
  const styleOf = (el, pseudo) => {
    try { return viewOf(el).getComputedStyle(el, pseudo || null); } catch (error) { return null; }
  };
  const attr = (el, name) => (el && el.getAttribute ? el.getAttribute(name) : null);
  const norm = text => (text || '').replace(/\s+/g, ' ').trim();
  const SKIPPED_TAGS = new Set(['script', 'style', 'template', 'noscript', 'head', 'title', 'meta', 'link']);
  const NO_PSEUDO_TAGS = new Set(['input', 'img', 'select', 'textarea', 'iframe', 'frame', 'br', 'hr', 'video', 'audio']);

  /** Hosts an author shadow root can have besides custom elements (DOM, attachShadow). */
  const SHADOW_HOSTS = new Set(['article', 'aside', 'blockquote', 'body', 'div', 'footer', 'h1', 'h2', 'h3', 'h4', 'h5',
    'h6', 'header', 'main', 'nav', 'p', 'section', 'span']);
  const HTML_NAMESPACE = 'http://www.w3.org/1999/xhtml';

  /**
   * The element's author shadow root, or null. In a world created with allowAccessingClosedShadowRoots (as
   * ofs-vhe.2 plans the reader's world) `shadowRoot` gives closed roots too, and also WebKit's user-agent roots, the
   * insides of built-in controls (measured on 27.3: <input>, <select>, <textarea> and <details>, with mode
   * "user-agent"). Those are not the page's content, so a root counts only when its mode is open or closed and its
   * host is one attachShadow accepts (a custom element or a listed tag). In any other world closed roots and
   * everything in them are invisible to this script.
   */
  const shadowOf = el => {
    const root = el.shadowRoot;
    if (!root || (root.mode !== 'open' && root.mode !== 'closed') || el.namespaceURI !== HTML_NAMESPACE) return null;
    const tag = el.localName;
    return tag.includes('-') || SHADOW_HOSTS.has(tag) ? root : null;
  };

  /** The document, then every author shadow root this world can read (see `shadowOf`), depth first. */
  const rootsOf = doc => {
    const out = [];
    const walk = root => {
      out.push(root);
      for (const el of root.querySelectorAll('*')) {
        const inner = shadowOf(el);
        if (inner) walk(inner);
      }
    };
    walk(doc);
    return out;
  };

  /** The parent across shadow boundaries: a shadow root's parent is its host. */
  const composedParent = node => {
    const parent = node.parentNode;
    return parent && parent.nodeType === 11 && parent.host ? parent.host : parent;
  };
  const composedContains = (ancestor, node) => {
    for (let n = node; n; n = composedParent(n)) if (n === ancestor) return true;
    return false;
  };
  /**
   * The flat-tree parent: a slotted node's assigned slot, else the composed parent. The point route judges hits by it,
   * so a light-DOM label slotted into a shadow button is inside the button. `assignedSlot` is null for a slot in a
   * closed root under the standard, so a child of a shadow host with no `assignedSlot` looks for its slot in the
   * host's root (this world reads closed roots, `shadowOf`); only a slotted node, or an unrendered one, gets there.
   */
  const flatParent = node => {
    if (node.assignedSlot) return node.assignedSlot;
    const parent = node.parentNode;
    const root = parent && parent.nodeType === 1 ? shadowOf(parent) : null;
    if (root) {
      for (const slot of root.querySelectorAll('slot')) if (slot.assignedNodes().includes(node)) return slot;
    }
    return composedParent(node);
  };
  const flatContains = (ancestor, node) => {
    for (let n = node, depth = 0; n && depth < 4096; n = flatParent(n), depth++) if (n === ancestor) return true;
    return false;
  };
  /** A `<select>` that opens a native menu when clicked (not a list box). */
  const isMenuList = el => !!el && el.nodeType === 1 && el.localName === 'select' && !el.multiple && el.size <= 1;
  /** True when `node` or a flat-tree ancestor is a menu-style `<select>`: a click there would open its menu. */
  const inMenuList = node => {
    for (let n = node, depth = 0; n && depth < 4096; n = flatParent(n), depth++) if (isMenuList(n)) return true;
    return false;
  };

  // Hits through a control's own label (ofs-vhe.37). A styled checkbox or radio often sits under its own <label>
  // (opacity 0 or clipped, with the label drawing the box), or the label lays a drawn control over it. A person clicks
  // there, and the label's activation clicks (or focuses) the control, so a hit inside one of the element's own labels
  // counts as a hit on it, as long as the label would hand the click on: WebKit's label does nothing when the click's
  // target is interactive content inside it (a link in "I accept the terms"), so such a hit stays a cover. Selects
  // (their menus), file inputs and the picker inputs are left out: their label clicks open native UI, which the point
  // route's gates judge only on the control itself.

  /** Input types whose label click activates them (checkbox, radio, buttons) or focuses them (the text types). */
  const LABEL_CLICK_INPUT_TYPES = new Set(['checkbox', 'radio', 'button', 'submit', 'reset',
    'text', 'search', 'email', 'url', 'tel', 'password', 'number']);
  /** A control a click on its own label reaches: a checkbox, radio, button or text-taking input, a text area or a button. */
  const labelClickReaches = el => {
    if (!el || el.nodeType !== 1) return false;
    if (el.localName === 'input') return LABEL_CLICK_INPUT_TYPES.has(el.type);
    return el.localName === 'textarea' || el.localName === 'button';
  };
  /** HTML interactive content, as WebKit's label counts it (`isInteractiveContent`): a click on one stays with it. */
  const isInteractiveContent = n => {
    if (!n || n.nodeType !== 1) return false;
    switch (n.localName) {
      case 'a': return n.hasAttribute('href');
      case 'button': case 'details': case 'summary': case 'embed': case 'iframe': case 'label': case 'select': case 'textarea':
        return true;
      case 'input': return n.type !== 'hidden';
      case 'img': case 'object': return n.hasAttribute('usemap');
      case 'audio': case 'video': return n.hasAttribute('controls');
      default: return false;
    }
  };
  /**
   * The label of `el`'s own (`el.labels`) that a hit at `node` is in, when that label would hand a click there on to
   * `el` (no interactive content between the hit and the label), else null. Null too for a control `labelClickReaches`
   * leaves out.
   */
  const ownLabelAt = (el, node) => {
    if (!labelClickReaches(el) || !node) return null;
    const labels = el.labels ? Array.from(el.labels) : [];
    if (!labels.length) return null;
    const start = node.nodeType === 3 ? node.parentElement : node;
    for (let n = start, depth = 0; n && n.nodeType === 1 && depth < 4096; n = flatParent(n), depth++) {
      if (labels.includes(n)) return n;
      if (isInteractiveContent(n)) return null;
    }
    return null;
  };
  /** A hit at `node` reaches `el`: it is `el` or inside it in the flat tree, or inside one of `el`'s own labels. */
  const hitReaches = (el, node) => !!el && !!node && (flatContains(el, node) || ownLabelAt(el, node) !== null);
  /** True when the element or an ancestor across shadow boundaries has aria-hidden="true". */
  const inAriaHidden = el => {
    for (let n = el; n && n.nodeType === 1; n = composedParent(n)) if (attr(n, 'aria-hidden') === 'true') return true;
    return false;
  };

  /** Children in the composed tree: a slot's assigned nodes, a host's shadow tree, a closed <details>'s summary. */
  const childrenOf = el => {
    if (el.localName === 'slot') {
      const assigned = el.assignedNodes({ flatten: true });
      return assigned.length ? assigned : el.childNodes;
    }
    const shadow = shadowOf(el);
    if (shadow) return shadow.childNodes;
    if (el.localName === 'details' && !el.open) {
      const summary = Array.from(el.children).find(child => child.localName === 'summary');
      return summary ? [summary] : [];
    }
    return el.childNodes;
  };

  const isHiddenStyle = cs => !!cs && (cs.display === 'none' || cs.visibility === 'hidden' || cs.visibility === 'collapse');
  /** visibility:hidden or collapse. Unlike display:none it hides only the element's own boxes and text: a descendant that sets visibility:visible renders. */
  const isInvisible = cs => !!cs && (cs.visibility === 'hidden' || cs.visibility === 'collapse');
  const isInlineStyle = cs => !cs || cs.display.startsWith('inline') || cs.display === 'contents';
  /** Rendered at all: false for display:none (self or an ancestor), visibility:hidden and the hidden attribute. */
  const isRendered = el => {
    if (typeof el.checkVisibility === 'function') return el.checkVisibility({ visibilityProperty: true });
    return el.getClientRects().length > 0;
  };
  /** The screen-reader-only pattern: a zero clip, clip-path inset(50%), or a 1 px box that hides its overflow. */
  const isVisuallyHidden = cs => {
    if (!cs) return false;
    if (cs.clip && cs.clip !== 'auto' && /^rect\(\s*0(px)?[\s,]+0(px)?[\s,]+0(px)?[\s,]+0(px)?\s*\)$/.test(cs.clip)) return true;
    if (cs.clipPath && /inset\(\s*50%/.test(cs.clipPath)) return true;
    const tiny = parseFloat(cs.width) <= 1 && parseFloat(cs.height) <= 1;
    return tiny && (cs.position === 'absolute' || cs.position === 'fixed') && /hidden|clip/.test(cs.overflow);
  };

  // MARK: Roles

  const TEXT_INPUT_TYPES = new Set(['', 'text', 'email', 'password', 'tel', 'url']);
  const HEADINGS = new Set(['h1', 'h2', 'h3', 'h4', 'h5', 'h6']);

  /** The first token of the role attribute, lowercased, or ''. */
  const roleAttribute = el => {
    const role = norm(attr(el, 'role')).toLowerCase();
    return role ? role.split(' ')[0] : '';
  };

  /**
   * The role from the role attribute, else the implicit role of the tag (HTML-AAM, as the extraction renderer
   * maps it). Custom elements are generic: a role set through ElementInternals is invisible to page script.
   */
  const roleOf = el => {
    const explicit = roleAttribute(el);
    if (explicit) return explicit === 'presentation' ? 'none' : explicit;
    const tag = el.localName;
    if (HEADINGS.has(tag)) return 'heading';
    switch (tag) {
      case 'a': case 'area': return el.hasAttribute('href') ? 'link' : 'generic';
      case 'button': case 'summary': return 'button';
      case 'input': {
        const type = (attr(el, 'type') || '').toLowerCase();
        if (type === 'checkbox') return el.hasAttribute('switch') ? 'switch' : 'checkbox';
        if (type === 'radio') return 'radio';
        if (type === 'button' || type === 'submit' || type === 'reset' || type === 'image') return 'button';
        if (type === 'range') return 'slider';
        if (type === 'number') return 'spinbutton';
        if (type === 'hidden') return 'none';
        if (type === 'search') return el.hasAttribute('list') ? 'combobox' : 'searchbox';
        if (TEXT_INPUT_TYPES.has(type)) return el.hasAttribute('list') ? 'combobox' : 'textbox';
        return 'textbox';
      }
      case 'select': return el.multiple || el.size > 1 ? 'listbox' : 'combobox';
      case 'textarea': return 'textbox';
      case 'option': return 'option';
      case 'img': return attr(el, 'alt') === '' ? 'none' : 'img';
      case 'svg': return 'img';
      case 'dialog': return 'dialog';
      case 'details': case 'fieldset': case 'optgroup': return 'group';
      case 'table': return 'table';
      case 'tr': return 'row';
      case 'td': return el.closest('table[role=grid],table[role=treegrid]') ? 'gridcell' : 'cell';
      case 'th': return attr(el, 'scope') === 'row' ? 'rowheader' : 'columnheader';
      case 'ul': case 'ol': case 'menu': return 'list';
      case 'li': return 'listitem';
      case 'nav': return 'navigation';
      case 'main': return 'main';
      case 'aside': return 'complementary';
      case 'article': return 'article';
      case 'form': return 'form';
      case 'section': return attr(el, 'aria-label') || attr(el, 'aria-labelledby') ? 'region' : 'generic';
      case 'hr': return 'separator';
      case 'progress': return 'progressbar';
      case 'meter': return 'meter';
      case 'output': return 'status';
      case 'p': return 'paragraph';
      case 'iframe': case 'frame': return 'iframe';
      default: break;
    }
    if (el.hasAttribute('contenteditable') && el.isContentEditable) return 'textbox';
    return 'generic';
  };

  // MARK: Names (accname 1.2, the parts the extraction misses)

  const NAME_FROM_CONTENT = new Set(['button', 'cell', 'checkbox', 'columnheader', 'gridcell', 'heading', 'link',
    'menuitem', 'menuitemcheckbox', 'menuitemradio', 'option', 'radio', 'row', 'rowheader', 'switch', 'tab',
    'tooltip', 'treeitem']);
  const PLACEHOLDER_ROLES = new Set(['textbox', 'searchbox', 'combobox']);
  const LABELABLE_TAGS = new Set(['input', 'select', 'textarea', 'button', 'meter', 'progress', 'output']);

  /** What one name computation noticed along the way, reported with the name. */
  const newContext = () => ({ budget: NAME_NODE_BUDGET, css: false, visuallyHidden: false, ariaHidden: false, truncated: false });

  /** A CSS string token starting at `start` (a quote): its text with escapes decoded, and the index after it. */
  const readCSSString = (value, start) => {
    const quote = value[start];
    let out = '';
    let i = start + 1;
    while (i < value.length && value[i] !== quote) {
      if (value[i] !== '\\') { out += value[i++]; continue; }
      const hex = /^[0-9a-fA-F]{1,6}/.exec(value.slice(i + 1, i + 7));
      if (hex) {
        const code = parseInt(hex[0], 16);
        out += code > 0 && code <= 0x10FFFF ? String.fromCodePoint(code) : '\uFFFD';
        i += 1 + hex[0].length;
        if (value[i] === ' ') i++;
      } else if (value[i + 1] === '\n') {
        i += 2;
      } else {
        out += value[i + 1] || '';
        i += 2;
      }
    }
    return [out, i + 1];
  };

  /** Index after the parenthesized group that opens at or after `start` (nested groups and strings skipped). */
  const skipGroup = (value, start) => {
    let depth = 0;
    for (let i = start; i < value.length; i++) {
      const c = value[i];
      if (c === '"' || c === "'") { i = readCSSString(value, i)[1] - 1; continue; }
      if (c === '(') depth++;
      else if (c === ')' && --depth <= 0) return i + 1;
    }
    return value.length;
  };

  /**
   * The text of a computed `content` value: strings and attr() are kept; counters, quotes and images are left out,
   * as Playwright leaves them. With CSS alternative text (`content: "x" / "alt"`) the alternative replaces the rest.
   */
  const cssContentText = (value, el) => {
    let items = value;
    for (let i = 0, depth = 0; i < value.length; i++) {
      const c = value[i];
      if (c === '"' || c === "'") { i = readCSSString(value, i)[1] - 1; continue; }
      if (c === '(') depth++;
      else if (c === ')') depth--;
      else if (c === '/' && depth === 0) items = value.slice(i + 1);
    }
    let out = '';
    for (let i = 0; i < items.length;) {
      const c = items[i];
      if (c === '"' || c === "'") {
        const [text, next] = readCSSString(items, i);
        out += text;
        i = next;
      } else if (items.startsWith('attr(', i)) {
        const end = skipGroup(items, i);
        const name = items.slice(i + 5, end - 1).trim().split(/[\s,]+/)[0];
        out += (name && attr(el, name)) || '';
        i = end;
      } else if (/[A-Za-z-]/.test(c)) {
        let j = i;
        while (j < items.length && /[A-Za-z0-9_-]/.test(items[j])) j++;
        i = items[j] === '(' ? skipGroup(items, j) : j;
      } else {
        i++;
      }
    }
    return out;
  };

  /** The text an element's ::before or ::after adds, spaced like a block when the pseudo-element is one. */
  const pseudoText = (el, pseudo, ctx) => {
    if (NO_PSEUDO_TAGS.has(el.localName)) return '';
    const cs = styleOf(el, pseudo);
    if (!cs || isHiddenStyle(cs)) return '';
    const content = cs.content;
    if (!content || content === 'none' || content === 'normal') return '';
    const text = cssContentText(content, el);
    if (!norm(text)) return '';
    ctx.css = true;
    return isInlineStyle(cs) ? text : ' ' + text + ' ';
  };

  /** An embedded control's value as it reads inside another element's name (accname step 2C), or null. */
  const embeddedValue = el => {
    const tag = el.localName;
    if (tag === 'input') {
      const type = (attr(el, 'type') || '').toLowerCase();
      if (['checkbox', 'radio', 'button', 'submit', 'reset', 'image', 'hidden', 'file', 'color'].includes(type)) return null;
      if (type === 'range') return attr(el, 'aria-valuetext') || String(el.value);
      // A password field's value, or any field a secret was filled into, never becomes part of a name (ofs-57v.5).
      if (type === 'password' || secretFields.has(el)) return '';
      return el.value || '';
    }
    if (tag === 'textarea') return secretFields.has(el) ? '' : el.value || '';
    if (tag === 'select') return Array.from(el.selectedOptions || []).map(option => option.textContent).join(' ');
    const role = roleAttribute(el);
    if (role === 'slider' || role === 'spinbutton' || role === 'scrollbar') {
      return attr(el, 'aria-valuetext') || attr(el, 'aria-valuenow') || '';
    }
    return null;
  };

  /** The host language's own text alternative: alt, an input button's value, an SVG <title>; or null. */
  const nativeAlternative = el => {
    const tag = el.localName;
    if (tag === 'img' || tag === 'area') return el.hasAttribute('alt') ? { text: attr(el, 'alt') || '', source: 'alt' } : null;
    if (tag === 'input') {
      const type = (attr(el, 'type') || '').toLowerCase();
      if (type === 'image') {
        const alt = attr(el, 'alt') || attr(el, 'value');
        return alt ? { text: alt, source: 'alt' } : { text: 'Submit', source: 'default' };
      }
      if (type === 'button' || type === 'submit' || type === 'reset') {
        const value = attr(el, 'value');
        if (value) return { text: value, source: 'value' };
        if (type !== 'button') return { text: type === 'submit' ? 'Submit' : 'Reset', source: 'default' };
      }
      return null;
    }
    if (tag === 'svg') {
      const title = Array.from(el.children).find(child => child.localName === 'title');
      return title && norm(title.textContent) ? { text: title.textContent, source: 'svg-title' } : null;
    }
    return null;
  };

  /**
   * The element's ::before, composed children and ::after, in order. Text directly inside an element whose own
   * visibility is hidden is left out (`cs` is its computed style when the caller has it), while a child element
   * that sets visibility:visible still counts; a walk that includes hidden content keeps both.
   */
  const contentText = (el, ctx, opts, cs) => {
    const skipText = !opts.includeHidden && isInvisible(cs === undefined ? styleOf(el) : cs);
    let out = pseudoText(el, '::before', ctx);
    for (const child of childrenOf(el)) {
      if (skipText && child.nodeType === 3) continue;
      out += textOf(child, ctx, opts);
    }
    return out + pseudoText(el, '::after', ctx);
  };

  /**
   * One node's contribution to a name built from content (accname step 2 for a descendant). `opts`:
   * `inLabeledBy` (this walk follows an aria-labelledby), `includeHidden` (the node aria-labelledby referenced was
   * itself hidden, so every hidden part below it counts too: accname 1.2 step 2A, as Playwright implements it),
   * `skip` (the control being labeled, which adds nothing to its own label). Otherwise display:none and
   * aria-hidden subtrees are left out whole, and visibility is judged node by node.
   */
  const textOf = (node, ctx, opts) => {
    if (ctx.budget-- <= 0) { ctx.truncated = true; return ''; }
    if (node.nodeType === 3) return node.data;
    if (node.nodeType !== 1) return '';
    const el = node;
    if (SKIPPED_TAGS.has(el.localName) || el === opts.skip) return '';
    // Editable content a secret was filled into adds nothing to a name (ofs-57v.5).
    if (secretFields.has(el)) return '';
    const cs = styleOf(el);
    if (!opts.includeHidden) {
      if (cs && cs.display === 'none') return '';
      if (attr(el, 'aria-hidden') === 'true') {
        if (norm(el.textContent)) ctx.ariaHidden = true;
        return '';
      }
    }
    const text = descendantText(el, ctx, opts, cs);
    if (norm(text) && isVisuallyHidden(cs)) ctx.visuallyHidden = true;
    return isInlineStyle(cs) ? text : ' ' + text + ' ';
  };

  const descendantText = (el, ctx, opts, cs) => {
    // An invisible element adds only what its visible descendants render: none of its own label, value or title.
    if (!opts.includeHidden && isInvisible(cs)) return contentText(el, ctx, opts, cs);
    if (!opts.inLabeledBy) {
      const labeled = labeledByText(el, ctx, opts);
      if (labeled !== null) return labeled;
    }
    const embedded = embeddedValue(el);
    if (embedded !== null) return embedded;
    const label = norm(attr(el, 'aria-label'));
    if (label) return label;
    const native = nativeAlternative(el);
    if (native) return native.text;
    const content = contentText(el, ctx, opts, cs);
    if (norm(content)) return content;
    return attr(el, 'title') || '';
  };

  /** The text of the elements aria-labelledby names, in order (accname step 2B); null when it names none or is empty. */
  const labeledByText = (el, ctx, opts) => {
    const ids = norm(attr(el, 'aria-labelledby')).split(' ').filter(Boolean);
    if (!ids.length) return null;
    const root = el.getRootNode();
    const parts = [];
    for (const id of ids) {
      const target = root && typeof root.getElementById === 'function' ? root.getElementById(id) : null;
      if (!target) continue;
      // Hidden for accname: not rendered, or inside an aria-hidden subtree (which rendering ignores).
      const hidden = !isRendered(target) || inAriaHidden(target);
      const inner = { inLabeledBy: true, includeHidden: opts.includeHidden || hidden, skip: opts.skip };
      // A control referenced for another element's name gives its value, not its own label (accname 1.2, 2C/2E).
      const embedded = target === el ? null : embeddedValue(target);
      if (embedded !== null) { parts.push(embedded); continue; }
      const label = norm(attr(target, 'aria-label'));
      if (label) { parts.push(label); continue; }
      const native = nativeAlternative(target);
      if (native) { parts.push(native.text); continue; }
      const content = contentText(target, ctx, inner);
      parts.push(norm(content) ? content : attr(target, 'title') || '');
    }
    const text = parts.join(' ');
    return norm(text) ? text : null;
  };

  /** The text of a control's <label> elements, the control itself left out (gap 3); null when none has text. */
  const labelsText = (el, ctx) => {
    const labels = el.labels ? Array.from(el.labels) : [];
    if (!labels.length) return null;
    const text = labels.map(label => contentText(label, ctx, { inLabeledBy: false, includeHidden: false, skip: el })).join(' ');
    return norm(text) ? text : null;
  };

  /** The caption-like child that names a fieldset, figure or table, or null. */
  const captionText = (el, ctx) => {
    const wanted = { fieldset: 'legend', figure: 'figcaption', table: 'caption' }[el.localName];
    if (!wanted) return null;
    const caption = Array.from(el.children).find(child => child.localName === wanted);
    if (!caption) return null;
    const text = contentText(caption, ctx, { inLabeledBy: false, includeHidden: false, skip: null });
    return norm(text) ? text : null;
  };

  /**
   * The accessible name of `el` and the step that produced it: labelledby, aria-label, alt, value, default,
   * svg-title, label, caption, content, title, placeholder or none. Flags, present only when true: `css`
   * (generated content is part of it), `visuallyHidden` (visually hidden text is), `ariaHidden` (aria-hidden text
   * was left out), `inAriaHidden` (the element itself is inside an aria-hidden subtree: accname, and Playwright,
   * would give it no name at all, but the extraction still shows it, so the name is computed as if it were not;
   * the merge decides), `truncated` (the node budget ran out).
   */
  const computeName = el => {
    const ctx = newContext();
    const found = rootName(el, ctx);
    const name = norm(found.text);
    const result = { name, source: name ? found.source : 'none' };
    if (ctx.css) result.css = true;
    if (ctx.visuallyHidden) result.visuallyHidden = true;
    if (ctx.ariaHidden) result.ariaHidden = true;
    if (inAriaHidden(el)) result.inAriaHidden = true;
    if (ctx.truncated) result.truncated = true;
    return result;
  };

  const rootName = (el, ctx) => {
    const opts = { inLabeledBy: false, includeHidden: false, skip: null };
    const labeled = labeledByText(el, ctx, opts);
    if (labeled !== null) return { text: labeled, source: 'labelledby' };
    const label = norm(attr(el, 'aria-label'));
    if (label) return { text: label, source: 'aria-label' };
    const native = nativeAlternative(el);
    if (native) return native;
    const tag = el.localName;
    if (LABELABLE_TAGS.has(tag)) {
      const labels = labelsText(el, ctx);
      if (labels !== null) return { text: labels, source: 'label' };
    }
    const caption = captionText(el, ctx);
    if (caption !== null) return { text: caption, source: 'caption' };
    const role = roleOf(el);
    if (NAME_FROM_CONTENT.has(role)) {
      const content = contentText(el, ctx, opts);
      if (norm(content)) return { text: content, source: 'content' };
    }
    const title = attr(el, 'title');
    if (norm(title)) return { text: title, source: 'title' };
    if (PLACEHOLDER_ROLES.has(role)) {
      const placeholder = attr(el, 'placeholder') || attr(el, 'aria-placeholder');
      if (norm(placeholder)) return { text: placeholder, source: 'placeholder' };
    }
    return { text: '', source: 'none' };
  };

  // MARK: Script refs (a registry per document)

  const newDocumentId = () => {
    const words = new Uint32Array(1);
    crypto.getRandomValues(words);
    return words[0].toString(36);
  };
  const newRegistry = () => ({ documentId: newDocumentId(), next: 1, byId: new Map(), byElement: new WeakMap(), sweepAt: 4096 });
  let registry = newRegistry();
  /**
   * Candidate lists by read token, oldest first, each a list of WeakRefs: a read nobody releases (or one the page
   * outlives through same-document navigations) never keeps a removed element alive. A connected element cannot be
   * collected, so a read in progress loses nothing.
   */
  const reads = new Map();
  /**
   * The latest candidate list `enumerate` made in this document, `{token, refs}`, kept past `release` (its WeakRefs pin
   * nothing), so the next read can ask whether its list is the same one (`enumerate`'s `previous`).
   */
  let latest = null;
  /** The live elements of read `token`, in candidate order; a collected one is null. */
  const readElements = token => (reads.get(String(token)) || []).map(weak => weak.deref() || null);

  /** Drops entries whose element was collected, so the map tracks live elements only. */
  const sweep = () => {
    for (const [ref, weak] of registry.byId) if (!weak.deref()) registry.byId.delete(ref);
    registry.sweepAt = Math.max(4096, registry.byId.size * 2);
  };

  /** The element's ref, made on first use: `s<document id>.<n>`, which no WebKit uid can look like. */
  const refFor = el => {
    let ref = registry.byElement.get(el);
    if (ref) return ref;
    ref = 's' + registry.documentId + '.' + registry.next++;
    registry.byElement.set(el, ref);
    registry.byId.set(ref, new WeakRef(el));
    if (registry.byId.size > registry.sweepAt) sweep();
    return ref;
  };

  /** `{status: 'ok', element}`, or `{status: 'stale', reason}` (document, unknown, collected, detached), or invalid. */
  const lookup = ref => {
    const match = typeof ref === 'string' ? /^s([0-9a-z]+)\.(\d+)$/.exec(ref) : null;
    if (!match) return { status: 'invalid' };
    if (match[1] !== registry.documentId) return { status: 'stale', reason: 'document' };
    const weak = registry.byId.get(ref);
    if (!weak) return { status: 'stale', reason: 'unknown' };
    const element = weak.deref();
    if (!element) {
      registry.byId.delete(ref);
      return { status: 'stale', reason: 'collected' };
    }
    if (!element.isConnected) return { status: 'stale', reason: 'detached' };
    return { status: 'ok', element };
  };

  // A document restored from the back-forward cache keeps this world's objects; its old refs must not work again
  // (ofs-vhe.3 keeps its own document counter for the same reason), so it gets a new document id. document.open()
  // erases every listener on the window, this one included (measured on 27.3, ofs-vhe.2). It then empties the
  // document, which a mutation observer sees: an observer is not a listener, so it survives, and it adds the listener
  // again. Reading `documentId` adds it too. Adding the same listener twice is a no-op. The observer watches only the
  // document's own children (the root element and doctype), which change at parse start and on document.open, and
  // it writes nothing.
  const onPageShow = event => {
    if (!event.persisted) return;
    registry = newRegistry();
    reads.clear();
    latest = null;
  };
  const armRestoreListener = () => window.addEventListener('pageshow', onPageShow, true);
  armRestoreListener();
  new MutationObserver(armRestoreListener).observe(document, { childList: true });

  // MARK: Targets

  /** A selector led by `#id` with the id escaped; an id holds no whitespace, so it runs to the first space. */
  const escapeLeadingId = selector => {
    const match = /^#(\S+)([\s\S]*)$/.exec(selector);
    return match && typeof CSS !== 'undefined' && CSS.escape ? '#' + CSS.escape(match[1]) + match[2] : null;
  };

  /**
   * WebKit's selector path data (JSON) resolved here. The outer list steps through shadow hosts (a closed root only
   * in a world that may read closed roots); each inner list holds alternative selectors, each made by WebKit to
   * match the element alone in that root. A step resolves only when its alternatives agree: at least one matches
   * exactly one element, every other matches that element or nothing, and none matches several. Anything else is
   * `ambiguous` (the DOM changed since WebKit made the path) or `none`, never a guess. WebKit writes ids into its
   * selectors unescaped, so a selector led by an id with a colon, an apostrophe or a dot before a digit does not
   * parse (measured: all 7 unresolved paths on the corpus, React's `:r1:` ids and two Wikipedia ids); such a
   * selector is tried again with that id escaped (`repaired`). One that still does not parse counts in `errors` and
   * decides nothing. Returns `{status, element?, step?, alternatives?, errors, repaired}` with status ok, ambiguous,
   * none, no-shadow-root (also for a user-agent root, see `shadowOf`) or invalid.
   */
  const resolveSelectorPath = json => {
    let data = null;
    try { data = JSON.parse(json); } catch (error) { return { status: 'invalid' }; }
    const steps = data && Array.isArray(data.selectors) ? data.selectors : null;
    if (!steps || !steps.length) return { status: 'invalid' };
    let root = document;
    let el = null;
    let errors = 0;
    let repaired = 0;
    const query = selector => {
      try { return root.querySelectorAll(selector); } catch (error) { /* an unescaped id, perhaps */ }
      const escaped = escapeLeadingId(selector);
      if (escaped) {
        try {
          const list = root.querySelectorAll(escaped);
          repaired++;
          return list;
        } catch (error) { /* not that either */ }
      }
      errors++;
      return null;
    };
    for (let k = 0; k < steps.length; k++) {
      const alternatives = Array.isArray(steps[k]) ? steps[k].filter(s => typeof s === 'string') : [];
      const unique = new Set();
      let several = false;
      for (const selector of alternatives) {
        const list = query(selector);
        if (!list) continue;
        if (list.length === 1) unique.add(list[0]);
        else if (list.length > 1) several = true;
      }
      if (unique.size !== 1 || several) {
        return { status: unique.size > 1 || several ? 'ambiguous' : 'none', step: k, alternatives: alternatives.length, errors, repaired };
      }
      el = unique.values().next().value;
      if (k < steps.length - 1) {
        root = shadowOf(el);
        if (!root) return { status: 'no-shadow-root', step: k };
      }
    }
    return { status: 'ok', element: el, errors, repaired };
  };

  /**
   * The element a target names: a number (an index into the read `token`'s candidates), `{path}` (WebKit's
   * selector path data, the join's fallback in the main frame) or `{ref}` (a script ref). Null when gone.
   */
  const targetElement = (target, token) => {
    let el = null;
    if (typeof target === 'number') {
      const list = reads.get(String(token));
      const weak = list ? list[target] : null;
      el = weak ? weak.deref() || null : null;
    } else if (target && typeof target === 'object') {
      if (typeof target.path === 'string') el = resolveSelectorPath(target.path).element || null;
      else if (typeof target.ref === 'string') el = lookup(target.ref).element || null;
    }
    return el && el.isConnected ? el : null;
  };

  // MARK: Orphans (widgets WebKit gives no uid)

  /**
   * The element's box in its frame's viewport, the space of the extraction's `rect` (measured: after scrolling the
   * main frame 2,857 px, a node's rect equals its viewport box within 0.4 px and is off its document box by the
   * scroll). So a description must be matched before the page scrolls; after a scroll its element is `far`.
   */
  const viewportRect = el => {
    const box = el.getBoundingClientRect();
    return { x: box.left, y: box.top, width: box.width, height: box.height };
  };

  const rectDistance = (a, b) =>
    Math.abs(a.x - b.x) + Math.abs(a.y - b.y) + Math.abs(a.width - b.width) + Math.abs(a.height - b.height);

  const squash = text => text.replace(/\s+/g, '');
  /**
   * How well the element's text fits `want` (the extraction's text of a node, which splits text at element
   * boundaries and includes generated content): 2 equal, 1 equal or containing with spaces ignored, 0 neither.
   */
  const textScore = (el, want) => {
    const fit = text => {
      if (!text) return 0;
      if (text === want) return 2;
      const a = squash(text);
      const b = squash(want);
      return a === b || a.includes(b) || b.includes(a) ? 1 : 0;
    };
    const plain = fit(norm(el.innerText || el.textContent));
    if (plain === 2) return 2;
    const rendered = fit(norm(contentText(el, newContext(), { inLabeledBy: false, includeHidden: false, skip: null })));
    return Math.max(plain, rendered);
  };

  /** Overlap two boxes with area need, as intersection over union, to count as the same place. */
  const NEAR_OVERLAP = 0.5;
  /** How far (summed over x, y, width and height) a box without area may be and still count as the same place. */
  const NEAR_PIXELS = 16;
  /** Whether `box` (an element's) is where the extraction put `rect`. */
  const isNear = (rect, box) => {
    const areaA = rect.width * rect.height;
    const areaB = box.width * box.height;
    if (areaA > 0 && areaB > 0) {
      const w = Math.min(rect.x + rect.width, box.x + box.width) - Math.max(rect.x, box.x);
      const h = Math.min(rect.y + rect.height, box.y + box.height) - Math.max(rect.y, box.y);
      if (w <= 0 || h <= 0) return false;
      return (w * h) / (areaA + areaB - w * h) >= NEAR_OVERLAP;
    }
    return rectDistance(rect, box) <= NEAR_PIXELS;
  };

  /**
   * Finds the element behind each node description from the extraction JSON (`{nodeName?, role?, rect?, text?}`,
   * for nodes without a uid) and gives it a ref. Every condition the description carries must hold: the tag, the
   * role, the text (equal, or one containing the other) and the place (the element's box overlaps the rect by half
   * of their union; within 16 px for a box without area). Of the elements that pass, equal text beats contained
   * text, then the closer box wins; a tie is `ambiguous`. So an element that moved, changed its text or is gone is
   * `none` (reason far or text), never another element of the same kind elsewhere. What cannot be told apart is an
   * element of the same tag, role and text that took the gone one's place. Rects are viewport coordinates
   * (`viewportRect`). `options.offset` ({x, y}) is subtracted from each rect first, for a subframe whose nodes the
   * extraction placed in the main frame's viewport (not measured yet: frames come with ofs-vhe.2).
   */
  const orphans = (descriptions, options) => {
    const offset = (options && options.offset) || { x: 0, y: 0 };
    const roots = rootsOf(document);
    const bySelector = new Map();
    const elementsMatching = selector => {
      if (!bySelector.has(selector)) {
        const list = [];
        for (const root of roots) for (const el of root.querySelectorAll(selector)) list.push(el);
        bySelector.set(selector, list);
      }
      return bySelector.get(selector);
    };
    const matches = (Array.isArray(descriptions) ? descriptions : []).map(description => {
      const tag = String((description && description.nodeName) || '').toLowerCase();
      const role = norm(description && description.role).toLowerCase().split(' ')[0];
      if (tag && !/^[a-z][a-z0-9-]*$/.test(tag)) return { status: 'none', reason: 'node-name' };
      if (!tag && !/^[a-z]+$/.test(role)) return { status: 'none', reason: 'node-name' };
      const want = norm(description.text);
      const rect = description.rect && typeof description.rect.x === 'number'
        ? { x: description.rect.x - offset.x, y: description.rect.y - offset.y, width: description.rect.width || 0, height: description.rect.height || 0 }
        : null;
      const scored = [];
      let kind = 0;
      let far = 0;
      let unlike = 0;
      for (const el of elementsMatching(tag || '[role~="' + role + '"]')) {
        if (role && roleAttribute(el) !== role && roleOf(el) !== role) continue;
        kind++;
        const box = rect ? viewportRect(el) : null;
        if (rect && !isNear(rect, box)) { far++; continue; }
        const score = want ? textScore(el, want) : 0;
        if (want && !score) { unlike++; continue; }
        scored.push({ el, score, distance: rect ? rectDistance(rect, box) : 0 });
      }
      if (!kind) return { status: 'none', reason: 'no-candidate' };
      if (!scored.length) return { status: 'none', reason: unlike ? 'text' : 'far', candidates: kind, far, unlike };
      // Sorted by score, then distance: if the first two can be told apart, no later one ties with the first.
      scored.sort((a, b) => b.score - a.score || a.distance - b.distance);
      const [best, next] = scored;
      if (next && next.score === best.score && Math.abs(next.distance - best.distance) < 1) {
        return { status: 'ambiguous', candidates: scored.length };
      }
      return { status: 'ok', el: best.el, candidates: scored.length, distance: Math.round(best.distance) };
    });
    // Two descriptions that land on one element: the closer keeps it.
    const owner = new Map();
    matches.forEach((match, index) => {
      if (match.status !== 'ok') return;
      const other = owner.get(match.el);
      if (other === undefined) { owner.set(match.el, index); return; }
      const loser = matches[other].distance <= match.distance ? index : other;
      if (loser === other) owner.set(match.el, index);
      matches[loser] = { status: 'none', reason: 'duplicate', candidates: matches[loser].candidates };
    });
    return matches.map(match => {
      if (match.status !== 'ok') return match;
      const named = computeName(match.el);
      return Object.assign({ status: 'ok', ref: refFor(match.el), role: roleOf(match.el), tag: match.el.localName,
                             candidates: match.candidates, distance: match.distance }, named);
    });
  };

  const ACTIONABLE_ROLES = new Set(['button', 'link', 'checkbox', 'radio', 'switch', 'tab', 'menuitem', 'menuitemcheckbox',
    'menuitemradio', 'option', 'slider', 'spinbutton', 'textbox', 'searchbox', 'combobox', 'gridcell', 'treeitem']);

  /**
   * The other way to find orphans, which needs no description: the candidates of read `token` that have an
   * actionable role, are rendered (any box with area, not display:none, not inside a closed <details>) and whose
   * index is not in `covered` (the indexes the extraction tagged on a uid node). It also finds what the extraction
   * folds into plain text, such as a <summary> in a read without client attributes (with them, the summary keeps a
   * node of its own). Each: `{index, ref, role, tag, name, ...}`.
   */
  const uncovered = (token, covered) => {
    const skip = new Set(Array.isArray(covered) ? covered : []);
    const out = [];
    readElements(token).forEach((el, index) => {
      if (skip.has(index) || !el || !el.isConnected) return;
      const role = roleOf(el);
      if (!ACTIONABLE_ROLES.has(role) || !isRendered(el)) return;
      if (!Array.from(el.getClientRects()).some(r => r.width > 0 && r.height > 0)) return;
      out.push(Object.assign({ index, ref: refFor(el), role, tag: el.localName }, computeName(el)));
    });
    return out;
  };

  // MARK: Points (the point route)

  /**
   * The deepest element at (x, y) in this frame's viewport, through every shadow root this world can read: open
   * roots always, closed roots only in a world created with allowAccessingClosedShadowRoots (elsewhere a hit in a
   * closed root stops at its host, so a point for an element inside one reports `hit: false`).
   */
  const hitAt = (doc, x, y) => {
    let hit = doc.elementFromPoint(x, y);
    for (let depth = 0; hit && shadowOf(hit) && depth < 32; depth++) {
      const inner = shadowOf(hit).elementFromPoint(x, y);
      if (!inner || inner === hit) break;
      hit = inner;
    }
    return hit;
  };

  /** Boxes with area: the element's own client rects, else those of its descendants (elements and text). */
  const boxesOf = el => {
    const own = Array.from(el.getClientRects()).filter(r => r.width > 0 && r.height > 0);
    if (own.length) return own.map(rect => ({ rect, via: 'box' }));
    const out = [];
    const queue = Array.from(childrenOf(el));
    for (let seen = 0; queue.length && seen < POINT_DESCENDANTS; seen++) {
      const node = queue.shift();
      if (node.nodeType === 3) {
        if (!norm(node.data)) continue;
        const range = node.ownerDocument.createRange();
        range.selectNodeContents(node);
        for (const rect of range.getClientRects()) if (rect.width > 0 && rect.height > 0) out.push({ rect, via: 'child' });
      } else if (node.nodeType === 1) {
        const rects = Array.from(node.getClientRects()).filter(r => r.width > 0 && r.height > 0);
        if (rects.length) for (const rect of rects) out.push({ rect, via: 'child' });
        else queue.push(...childrenOf(node));
      }
    }
    return out;
  };

  /**
   * A point for the element in its frame's viewport (CSS pixels): the center of the visible part of its first box
   * whose hit test lands on the element or inside it (or inside one of its own labels, `hitReaches`), trying its own
   * boxes, then its children's. `hit` is false
   * when every visible candidate is covered, null when none is in the viewport.
   */
  const pointOf = el => {
    const view = viewOf(el);
    const width = view.innerWidth;
    const height = view.innerHeight;
    const boxes = boxesOf(el);
    const bounds = el.getBoundingClientRect();
    const rect = { x: bounds.left, y: bounds.top, width: bounds.width, height: bounds.height };
    if (!boxes.length) return { status: 'no-box', rect };
    let first = null;
    let covered = null;
    for (const { rect: box, via } of boxes) {
      const left = Math.max(box.left, 0);
      const top = Math.max(box.top, 0);
      const right = Math.min(box.right, width);
      const bottom = Math.min(box.bottom, height);
      const inViewport = right > left && bottom > top;
      const point = inViewport
        ? { x: (left + right) / 2, y: (top + bottom) / 2, via, inViewport }
        : { x: box.left + box.width / 2, y: box.top + box.height / 2, via, inViewport };
      if (!first) first = point;
      if (!inViewport) continue;
      const hit = hitAt(el.ownerDocument, point.x, point.y);
      if (hitReaches(el, hit)) return Object.assign({ status: 'ok', hit: true, rect }, point);
      if (!covered) covered = Object.assign({ hitTag: hit ? hit.localName : null }, point);
    }
    if (covered) return Object.assign({ status: 'ok', hit: false, rect }, covered);
    return Object.assign({ status: 'ok', hit: null, rect }, first);
  };

  // MARK: The point route (ofs-vhe.8)
  //
  // Everything here runs in this private world: page script cannot replace getClientRects, elementFromPoint or
  // scrollIntoView for it (each world has its own prototypes and wrappers), and the hit test is the layout's own,
  // the same one a pointer event takes. Page script can still change the page itself (move, cover, re-render), which
  // is what the hit test and the guard are for.

  /** A short label for an element: its tag, and its id cut to 24 characters. No page text beyond the id. */
  const tagLabel = el => {
    if (!el || el.nodeType !== 1) return el ? String(el.nodeName || '').toLowerCase() : 'nothing';
    const id = el.id ? '#' + String(el.id).slice(0, 24) : '';
    return el.localName + id;
  };

  /**
   * What covers an element: the nearest element at or above `hit` (at most 8 levels, across shadow roots, never the
   * body or the root element, never one that contains `el`) that has a role other than generic, none or paragraph,
   * or a name; else `hit` itself. So a consent dialog's text or button names the dialog, and a bare overlay div names
   * itself. `containsTarget`: `hit` contains `el`, so `el` itself does not take the pointer at that point. The name
   * is page text, cut to 80 characters here and to 40 in Swift.
   */
  const describeCover = (hit, el) => {
    let node = hit && hit.nodeType === 3 ? hit.parentElement : hit;
    if (!node || node.nodeType !== 1) return { role: 'none', name: '', tag: 'nothing', containsTarget: false };
    const containsTarget = !!el && flatContains(node, el);
    let chosen = node;
    let chosenName = '';
    for (let n = node, depth = 0; n && n.nodeType === 1 && depth < 8; n = flatParent(n), depth++) {
      if (n !== node && (n.localName === 'body' || n.localName === 'html' || (el && flatContains(n, el)))) break;
      const role = roleOf(n);
      const name = computeName(n).name;
      if ((role !== 'generic' && role !== 'none' && role !== 'paragraph') || name) {
        chosen = n;
        chosenName = name;
        break;
      }
    }
    return { role: roleOf(chosen), name: chosenName.slice(0, 80), tag: tagLabel(chosen), containsTarget };
  };

  /**
   * The point route's candidate boxes, in order: the element's own client rects with area, then the boxes of its
   * descendants (elements with a box, text ranges), so an element whose own box is empty, or covered where its
   * content is not, still has a point. At most POINT_CANDIDATES.
   */
  const candidateBoxes = el => {
    const out = Array.from(el.getClientRects()).filter(r => r.width > 0 && r.height > 0).map(rect => ({ rect, via: 'box' }));
    const queue = Array.from(childrenOf(el));
    for (let seen = 0; queue.length && seen < POINT_DESCENDANTS && out.length < POINT_CANDIDATES; seen++) {
      const node = queue.shift();
      if (node.nodeType === 3) {
        if (!norm(node.data)) continue;
        const range = node.ownerDocument.createRange();
        range.selectNodeContents(node);
        for (const rect of range.getClientRects()) if (rect.width > 0 && rect.height > 0) out.push({ rect, via: 'child' });
      } else if (node.nodeType === 1) {
        const rects = Array.from(node.getClientRects()).filter(r => r.width > 0 && r.height > 0);
        for (const rect of rects) out.push({ rect, via: 'child' });
        queue.push(...childrenOf(node));
      }
    }
    return out.slice(0, POINT_CANDIDATES);
  };

  /**
   * One pass of the point route in this frame, no scrolling: for each candidate box in order, the center of its part
   * inside the viewport, hit-tested here; the first point whose hit is the element or inside it (flat tree, open and
   * closed shadow roots), or inside one of its own labels that hands the click on (`hitReaches`, ofs-vhe.37), wins.
   * `{status: 'ok', x, y, via, opensMenu}` (`opensMenu`: the hit is in a menu-style
   * `<select>`, so a click there opens its menu), `{status: 'covered', x, y, via, cover}` (the first
   * covered candidate's point and cover), `{status: 'out-of-view'}` (no candidate inside the viewport) or
   * `{status: 'no-box'}` (no candidate at all). Coordinates are this frame's viewport, CSS pixels.
   */
  const routePoint = el => {
    const view = viewOf(el);
    const width = view.innerWidth;
    const height = view.innerHeight;
    const boxes = candidateBoxes(el);
    if (!boxes.length) return { status: 'no-box' };
    // The first point covered by something else, and the first whose hit contains the element (it is clipped or
    // truncated there): an overlay is the better answer, so it wins when both occur.
    let covered = null;
    let contained = null;
    for (const { rect: box, via } of boxes) {
      const left = Math.max(box.left, 0);
      const top = Math.max(box.top, 0);
      const right = Math.min(box.right, width);
      const bottom = Math.min(box.bottom, height);
      if (!(right > left && bottom > top)) continue;
      const x = (left + right) / 2;
      const y = (top + bottom) / 2;
      const hit = hitAt(el.ownerDocument, x, y);
      if (hitReaches(el, hit)) return { status: 'ok', x, y, via, opensMenu: inMenuList(hit) };
      const cover = describeCover(hit, el);
      if (cover.containsTarget) { if (!contained) contained = { status: 'covered', x, y, via, cover }; }
      else if (!covered) covered = { status: 'covered', x, y, via, cover };
    }
    return covered || contained || { status: 'out-of-view' };
  };

  /**
   * The point route for a ref in this frame: `routePoint`, and when no point is in view or every point is covered,
   * the element scrolled to the center of the viewport (instantly, from this world) and one more pass. A sticky
   * header or footer over an element near the edge is the usual cover this clears. `scrolled` says whether it
   * scrolled. `options.scroll === false` never scrolls; `options.force` scrolls before the first pass (Swift asks for
   * it when a frame above this one has the element's point outside its viewport or covered: scrollIntoView scrolls
   * every frame above too).
   */
  const routeTarget = (ref, options) => {
    const found = lookup(ref);
    if (found.status !== 'ok') return found;
    const el = found.element;
    const scroll = () => el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
    let scrolled = false;
    if (options && options.force) { scroll(); scrolled = true; }
    let result = routePoint(el);
    if (!scrolled && (result.status === 'out-of-view' || result.status === 'covered') && !(options && options.scroll === false)) {
      scroll();
      scrolled = true;
      result = routePoint(el);
    }
    return Object.assign(result, { scrolled, tag: el.localName });
  };

  /**
   * The hit test of a frame above the element's frame, at (x, y) in this frame's viewport: what is there, and when it
   * is a frame element, a handle of this world for the window it holds (Swift asks WebKit which frame that is) and a
   * script ref for the element (for the guard). `{status: 'out-of-view'}` outside the viewport, `{status: 'none'}`
   * when nothing is hit.
   */
  const frameHit = (x, y) => {
    if (!(x >= 0 && y >= 0 && x < window.innerWidth && y < window.innerHeight)) return { status: 'out-of-view' };
    const hit = hitAt(document, x, y);
    if (!hit) return { status: 'none' };
    const isFrame = hit.nodeType === 1 && (hit.localName === 'iframe' || hit.localName === 'frame' || hit.localName === 'object');
    const out = { status: 'ok', isFrame, cover: describeCover(hit, null) };
    if (isFrame && hit.contentWindow && window.webkit && typeof window.webkit.createJSHandle === 'function') {
      out.window = window.webkit.createJSHandle(hit.contentWindow);
      out.ref = refFor(hit);
    }
    return out;
  };

  // The guard: between the hit test and the input the page gets turns (a scroll event, a timer), and may move or
  // cover the element. A guard sits on this frame's window in the capture phase, which runs before every listener on
  // a node, and judges the first trusted event of the sequence (pointerdown or mousedown for a click; the first over,
  // enter or move for a hover): when its composed path does not contain the element, that event and every later one
  // of the sequence are canceled and stopped, so no link, form, focus, toggle or page handler on a node acts on
  // them. Page listeners on `window` itself that were added before the guard still see them. A frame the input never
  // reaches sees no event and judges nothing.
  //
  // Only the first event is judged: a page that moves the element after the press began (between mousedown and
  // mouseup) is out of scope. The press already landed on the element, and what its click then does is the page's
  // own handlers' business, as it is for a user's click. A scroll at a point has no guard: WebKit's scroll
  // interaction sends the page no wheel event (measured: 0, PointRouteTests.orphanKeysAndScroll), so there is
  // nothing to judge or cancel before it scrolls.
  const GUARD_FIRST = {
    click: ['pointerdown', 'mousedown'],
    hover: ['pointerover', 'pointerenter', 'pointermove', 'mouseover', 'mouseenter', 'mousemove'],
  };
  const GUARD_STOPPED = {
    click: ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click', 'auxclick', 'dblclick', 'contextmenu'],
    hover: ['pointerover', 'pointerenter', 'pointermove', 'mouseover', 'mouseenter', 'mousemove', 'pointerout',
      'pointerleave', 'mouseout', 'mouseleave'],
  };
  const guards = new Map();
  let guardCount = 0;
  const removeGuard = (token, state) => {
    if (state.removed) return;
    state.removed = true;
    for (const type of state.types) removeEventListener(type, state.listener, true);
    guards.delete(token);
  };
  const armGuard = (ref, kind) => {
    const found = lookup(ref);
    if (found.status !== 'ok') return found;
    for (const [token, old] of guards) removeGuard(token, old);
    const el = found.element;
    const first = new Set(GUARD_FIRST[kind] || GUARD_FIRST.click);
    const token = 'g' + String(++guardCount);
    const state = { judged: null, blocked: 0, cover: null, armedAt: performance.now(), removed: false,
                    types: GUARD_STOPPED[kind] || GUARD_STOPPED.click };
    state.listener = event => {
      if (!event.isTrusted) return;
      // A guard nobody released (its action timed out, a dialog paused the page) never outlives its action by long.
      if (performance.now() - state.armedAt > GUARD_LIFETIME_MS) { removeGuard(token, state); return; }
      if (state.judged === null) {
        if (!first.has(event.type)) return;
        const path = event.composedPath();
        // On the element, or (ofs-vhe.37) inside one of its own labels that hands the click on to it.
        state.judged = path.includes(el) || ownLabelAt(el, path[0] || event.target) !== null;
        if (!state.judged) state.cover = describeCover(path[0] || event.target, el);
      }
      if (state.judged === false) {
        event.preventDefault();
        event.stopImmediatePropagation();
        state.blocked += 1;
      }
    };
    for (const type of state.types) addEventListener(type, state.listener, true);
    guards.set(token, state);
    return { status: 'ok', token };
  };
  const releaseGuard = token => {
    const state = guards.get(String(token));
    if (!state) return { status: 'none' };
    removeGuard(String(token), state);
    return { status: 'ok', judged: state.judged, blocked: state.blocked, cover: state.cover };
  };

  // MARK: Actionability (ofs-vhe.13)
  //
  // The element's state for the actionability checks, read here in Offstage's private world, never by page script: a
  // page that replaces matches, getAttribute or getComputedStyle in its own world changes nothing these call. The same
  // predicates serve the reader's element state (ReaderBridge.Script.state) and the script input route's dispatcher,
  // so every route judges disabled and read-only alike.

  /** Inputs that take typed text, and those that take a value in a fixed form (a date, a color, a number in a range). */
  const TYPING_TEXT_TYPES = new Set(['text', 'search', 'email', 'url', 'tel', 'password', 'number']);
  const TYPING_VALUE_TYPES = new Set(['date', 'datetime-local', 'month', 'week', 'time', 'color', 'range']);

  /**
   * Disabled as Offstage counts it: `:disabled` on the node or a flat-tree ancestor other than a fieldset (a control in a
   * disabled fieldset, outside its first legend, matches `:disabled` itself; the fieldset's own match would wrongly take
   * in its legend), or aria-disabled="true" on the node or a flat-tree ancestor.
   */
  const isDisabled = node => {
    for (let n = node, depth = 0; n && n.nodeType === 1 && depth < 4096; n = flatParent(n), depth++) {
      if (n.localName !== 'fieldset' && typeof n.matches === 'function' && n.matches(':disabled')) return true;
      if (attr(n, 'aria-disabled') === 'true') return true;
    }
    return false;
  };

  /** The editing host `el` is in (the outermost editable ancestor), or null when it is not editable content. */
  const editingHostOf = el => {
    if (!el || el.isContentEditable !== true) return null;
    let host = el;
    for (let depth = 0; host.parentElement && host.parentElement.isContentEditable && depth < 4096; depth++) host = host.parentElement;
    return host;
  };

  /**
   * How `el` takes typing: 'value' (a text area, an input of a text or fixed-form type), 'select', 'editable' (an editing
   * host or content inside one), 'file' (a file input: it takes files), or 'none' (it never takes typing: a button, a
   * checkbox, a hidden input, plain content, contenteditable=false).
   */
  const typingKind = el => {
    if (!el || el.nodeType !== 1) return 'none';
    const tag = el.localName;
    if (tag === 'textarea') return 'value';
    if (tag === 'select') return 'select';
    if (tag === 'input') {
      if (el.type === 'file') return 'file';
      return TYPING_TEXT_TYPES.has(el.type) || TYPING_VALUE_TYPES.has(el.type) ? 'value' : 'none';
    }
    return el.isContentEditable === true ? 'editable' : 'none';
  };

  /** Read-only as Offstage counts it: the readonly attribute of an input or text area, or aria-readonly="true" on the
   *  element or on the editing host it is inside. */
  const isReadOnly = el => {
    if (!el || el.nodeType !== 1) return false;
    if ((el.localName === 'input' || el.localName === 'textarea') && el.readOnly) return true;
    if (attr(el, 'aria-readonly') === 'true') return true;
    const host = editingHostOf(el);
    return !!host && host !== el && attr(host, 'aria-readonly') === 'true';
  };

  // MARK: Select options (ofs-6kw, ofs-pel)
  //
  // Which option of a <select> an agent's text names, for every route that chooses one (ReaderBridge.Script.findOption,
  // the input actor's node path, the script input route's select): one rule, read here, so every route gives the same
  // answer. It only reads.

  /** The most options an answer that chose nothing lists (OptionMismatch.listLimit). */
  const OPTION_LIST_LIMIT = 30;

  /** The longest label or value an answer lists (OptionMismatch.listTextLength); longer text is cut with an ellipsis. */
  const OPTION_LIST_TEXT = 80;
  const cutListText = text => (text.length > OPTION_LIST_TEXT ? text.slice(0, OPTION_LIST_TEXT - 1) + '\u2026' : text);

  /** An option as an answer lists it: its label and value (page text), and whether it is selected or cannot be chosen. */
  const optionEntry = option => ({
    label: cutListText(String(option.label)), value: cutListText(String(option.value)), selected: option.selected === true,
    disabled: typeof option.matches === 'function' && option.matches(':disabled'),
  });

  /**
   * The option of `select` that `wanted` names, in two tiers: the options whose value is the text exactly; only when none
   * is, the options whose label, trimmed, is the text trimmed. Matches in that tier with more than one value leave the text
   * ambiguous; matches that share one value name the first of them that is enabled (the form sends the same value).
   * Returns `{status: 'ok', index, value, by, selectedBefore}` (`by` as OptionMatch names it: 'label', 'value' or
   * 'value over label'; `selectedBefore` the indices selected now), or, choosing nothing, `{status: 'no-option' |
   * 'option-disabled' | 'ambiguous', tier, matches, count, pool, poolCount, options}`: `count` the select's options and
   * `options` at most OPTION_LIST_LIMIT entries of the pool, in page order. The pool is the select's options (`all`); for a
   * text that matches nothing in a select with more options than the limit, those whose label or value contains the text
   * ignoring case (`containing`), when some do; for an ambiguous text, the matches themselves (`matching`).
   */
  const matchOption = (select, wanted) => {
    const options = Array.from(select.options);
    const want = String(wanted);
    const trimmed = want.trim();
    let tier = 'value';
    let matches = options.filter(o => o.value === want);
    if (!matches.length) {
      tier = 'label';
      matches = options.filter(o => o.label.trim() === trimmed);
    }
    const listing = (pool, poolName, extra) => Object.assign({
      count: options.length, pool: poolName, poolCount: pool.length, options: pool.slice(0, OPTION_LIST_LIMIT).map(optionEntry),
    }, extra);
    if (!matches.length) {
      const none = { status: 'no-option', tier: null, matches: 0 };
      if (options.length > OPTION_LIST_LIMIT && trimmed) {
        const needle = trimmed.toLowerCase();
        const near = options.filter(o => o.label.toLowerCase().includes(needle) || o.value.toLowerCase().includes(needle));
        if (near.length) return listing(near, 'containing', none);
      }
      return listing(options, 'all', none);
    }
    if (new Set(matches.map(o => o.value)).size > 1) return listing(matches, 'matching', { status: 'ambiguous', tier, matches: matches.length });
    const match = matches.find(o => !(typeof o.matches === 'function' && o.matches(':disabled')));
    // Every match is disabled: the select's options, so the agent can see what else it can choose.
    if (!match) return listing(options, 'all', { status: 'option-disabled', tier, matches: matches.length });
    const by = tier === 'label' || match.label.trim() === trimmed ? 'label'
      : options.some(o => o.label.trim() === trimmed) ? 'value over label' : 'value';
    return { status: 'ok', index: match.index, value: match.value, by,
             selectedBefore: options.filter(o => o.selected).map(o => o.index) };
  };

  /**
   * The actionability state of the ref's element for the checks `wanted` names (`typeable`, `visible`, `enabled`,
   * `editable`), in that order, stopping at the first that fails: `{status: 'ok'}`, `{status: 'untypeable', kind, role}`
   * (`kind` is typingKind's `none` or `file`: the element can never take typing, which no wait changes), `{status:
   * 'hidden'}` (computed visibility hidden or collapse), `{status: 'no-box'}` (no box with area, own or its content's),
   * `{status: 'disabled'}`, `{status: 'read-only'}`, or the ref's stale state. Visible as Playwright counts it: opacity 0
   * is visible, and so is an element out of view (the point route scrolls it in).
   */
  const actionState = (ref, wanted) => {
    const found = lookup(ref);
    if (found.status !== 'ok') return found;
    const el = found.element;
    const want = wanted || {};
    if (want.typeable) {
      const kind = typingKind(el);
      if (kind === 'none' || kind === 'file') return { status: 'untypeable', kind, role: roleOf(el) };
    }
    if (want.visible) {
      if (isInvisible(styleOf(el))) return { status: 'hidden' };
      if (!candidateBoxes(el).length) return { status: 'no-box' };
    }
    if ((want.enabled || want.editable) && isDisabled(el)) return { status: 'disabled' };
    if (want.editable && isReadOnly(el)) return { status: 'read-only' };
    return { status: 'ok' };
  };

  // MARK: The stable check (ofs-vhe.4)
  //
  // Whether an element holds still, judged with timers only. Playwright counts animation frames, and a hidden page
  // renders none (0 frames in 2 s on macOS 27.3), so that check never answers there; this script never asks for a
  // frame. The samples are taken inside one call, because a pending call keeps the page's process running and its own
  // timers firing alongside ours (measured: the process read foreground for the whole of every call, up to 10 s), while
  // separate calls let it be suspended in between, and the first calls after a wake can see an element frozen where it
  // was (docs/architecture.md, "Stable check", has the measurements). Swift turns the hidden page's timer throttling off
  // for the call and chooses the parameters; the defaults here only guard against a call that passes none.

  /** The boxes the check compares: the element's own client rects with area, else its descendants' (`candidateBoxes`). */
  const stableBoxes = el => {
    const own = Array.from(el.getClientRects()).filter(r => r.width > 0 && r.height > 0);
    return (own.length ? own : candidateBoxes(el).map(candidate => candidate.rect)).map(r => [r.left, r.top, r.width, r.height]);
  };

  const sameBoxes = (a, b) => a.length === b.length && a.every((box, i) => box.every((value, k) => value === b[i][k]));

  /** The largest change of any coordinate between two samples, box by box (as many boxes as both have). */
  const boxDelta = (a, b) => {
    let largest = 0;
    for (let i = 0; i < Math.min(a.length, b.length); i++) {
      for (let k = 0; k < 4; k++) largest = Math.max(largest, Math.abs(a[i][k] - b[i][k]));
    }
    return largest;
  };

  /**
   * Running animations on the element or any element above it in the flat tree (an ancestor's transform moves the
   * element too), counted only when the document's timeline did not advance during the check: a hidden page's
   * timeline stands still (measured on 27.3), so its CSS transitions and keyframe animations do not move the element.
   * When the timeline advanced, their motion shows in the boxes and this is 0.
   */
  const pausedAnimations = (el, timelineAtStart) => {
    const timeline = document.timeline;
    if (!timeline || timeline.currentTime !== timelineAtStart) return 0;
    let count = 0;
    for (let n = el; n; n = flatParent(n)) {
      if (n.nodeType !== 1 || typeof n.getAnimations !== 'function') continue;
      for (const animation of n.getAnimations()) if (animation.playState === 'running') count += 1;
    }
    return count;
  };

  const clampNumber = (value, fallback, low, high) =>
    (typeof value === 'number' && Number.isFinite(value) ? Math.min(Math.max(value, low), high) : fallback);

  /**
   * Samples the element's boxes every `sampleMs` (setTimeout, this frame's clock) until they are unchanged across
   * `samples` consecutive samples spanning at least `spanMs` (`stable`), or `boundMs` passes (`unstable`). The first
   * sample is taken at once. `{status: 'stable' | 'unstable' | 'no-box' | 'detached', samples, changes, largestDelta,
   * countChanged, sinceLastChangeMs, elapsedMs, runMs, runSamples, largestGapMs, pausedAnimations}`, or the ref's
   * stale state. `no-box`: no box at the first sample, or none at the verdict. `detached`: the element left the page
   * mid-check (removed, or replaced by another element). `largestDelta` is in CSS pixels; `countChanged` says the
   * number of boxes changed (a wrap, or the element lost its boxes); `largestGapMs` is the longest wait between two
   * samples, which shows how often this page's timers really ran.
   */
  const stableCheck = (ref, options) => new Promise(resolve => {
    const found = lookup(ref);
    if (found.status !== 'ok') { resolve(found); return; }
    const el = found.element;
    const given = options || {};
    const sampleMs = clampNumber(given.sampleMs, 50, 10, 1000);
    const needed = Math.round(clampNumber(given.samples, 3, 2, 100));
    const spanMs = clampNumber(given.spanMs, 250, 0, 10000);
    const boundMs = clampNumber(given.boundMs, 2000, 0, 10000);
    const timelineAtStart = document.timeline ? document.timeline.currentTime : null;
    const start = performance.now();
    let previous = null;
    let previousAt = start;
    let runStart = start;
    let runSamples = 0;
    let samples = 0;
    let changes = 0;
    let largestDelta = 0;
    let countChanged = false;
    let lastChangeAt = null;
    let largestGapMs = 0;
    const finish = (status, now) => resolve({
      status, samples, changes, largestDelta, countChanged,
      sinceLastChangeMs: lastChangeAt === null ? null : now - lastChangeAt,
      elapsedMs: now - start, runMs: now - runStart, runSamples, largestGapMs,
      pausedAnimations: status === 'detached' ? 0 : pausedAnimations(el, timelineAtStart),
    });
    const tick = () => {
      const now = performance.now();
      if (samples > 0) largestGapMs = Math.max(largestGapMs, now - previousAt);
      previousAt = now;
      if (!el.isConnected) { finish('detached', now); return; }
      const boxes = stableBoxes(el);
      samples += 1;
      if (samples === 1 && !boxes.length) { finish('no-box', now); return; }
      if (previous && sameBoxes(previous, boxes)) {
        runSamples += 1;
      } else {
        if (previous) {
          changes += 1;
          lastChangeAt = now;
          largestDelta = Math.max(largestDelta, boxDelta(previous, boxes));
          if (previous.length !== boxes.length) countChanged = true;
        }
        runStart = now;
        runSamples = 1;
      }
      previous = boxes;
      if (runSamples >= needed && now - runStart >= spanMs) { finish(boxes.length ? 'stable' : 'no-box', now); return; }
      if (now - start >= boundMs) { finish(boxes.length ? 'unstable' : 'no-box', now); return; }
      setTimeout(tick, sampleMs);
    };
    tick();
  });

  // MARK: The API

  /**
   * The join's first step in this frame: every candidate element, in the document and every shadow root this world
   * can read (closed ones only with allowAccessingClosedShadowRoots), kept weakly under `token` until `release` (or
   * until MAX_READS newer reads), returned as handles of this world in the same order. Swift tags handle i with a
   * client attribute whose value carries i, so the extraction names each candidate's uid. The caller releases the
   * read when it is done with it.
   *
   * With `first` (a number), only the first `first` candidates get handles, and the reply is `{count, handles}`: the
   * read's candidate count and those handles. `handles` gives the rest, in slices: WebKit decodes a reply's handles on the
   * app's main thread, and a page with thousands of candidates held it for about 11 ms in one reply (ofs-7xb).
   *
   * With `previous` (a token, with `first`), the reply is `{count, same: true, handles: []}` when the list is the one
   * `enumerate` last made in this document and it was made under `previous`: the same elements, in the same order. The
   * caller then tags the candidates with the handles it kept from that read, and none is made.
   */
  const enumerate = (token, first, previous) => {
    if (!window.webkit || typeof window.webkit.createJSHandle !== 'function') {
      throw new Error('offstageReader.enumerate: this content world cannot create JS handles');
    }
    const list = [];
    for (const root of rootsOf(document)) for (const el of root.querySelectorAll(CANDIDATES)) list.push(el);
    const key = String(token);
    const last = latest;
    const same = typeof first === 'number' && typeof previous === 'string' && previous !== '' && last !== null
      && last.token === previous && last.refs.length === list.length && list.every((el, i) => last.refs[i].deref() === el);
    const refs = same ? last.refs : list.map(el => new WeakRef(el));
    reads.delete(key);
    reads.set(key, refs);
    latest = { token: key, refs };
    while (reads.size > MAX_READS) reads.delete(reads.keys().next().value);
    if (typeof first !== 'number') return list.map(el => window.webkit.createJSHandle(el));
    if (same) return { count: list.length, same: true, handles: [] };
    return { count: list.length, handles: list.slice(0, Math.max(0, first)).map(el => window.webkit.createJSHandle(el)) };
  };

  /**
   * Handles for candidates `start` to `start + count - 1` of read `token` (`enumerate`), in order, null for one that has
   * been collected since; fewer when the read has fewer, none for a read this document does not have.
   */
  const handles = (token, start, count) => {
    if (!window.webkit || typeof window.webkit.createJSHandle !== 'function') {
      throw new Error('offstageReader.handles: this content world cannot create JS handles');
    }
    // Slices the weak list first, so a call dereferences only its own slice, not the whole read.
    const from = Math.max(0, start);
    return (reads.get(String(token)) || []).slice(from, from + Math.max(0, count))
      .map(weak => {
        const el = weak.deref();
        return el ? window.webkit.createJSHandle(el) : null;
      });
  };

  /**
   * The frames this document holds, for frame enumeration (ofs-vhe.2): a handle of this world for each frame's
   * window, which Swift turns into the frame's WKFrameInfo (WKJSHandle's windowProxyFrame), or null for one that has
   * no window (an <object> showing an image, say). Frames are iframe, frame and object elements: the document's come
   * first, then those of each author shadow root this world can read (closed ones too with
   * allowAccessingClosedShadowRoots), each in tree order. Throws when the world cannot make handles.
   */
  const frames = () => {
    if (!window.webkit || typeof window.webkit.createJSHandle !== 'function') {
      throw new Error('offstageReader.frames: this content world cannot create JS handles');
    }
    const out = [];
    for (const root of rootsOf(document)) {
      for (const el of root.querySelectorAll('iframe, frame, object')) {
        out.push(el.contentWindow ? window.webkit.createJSHandle(el.contentWindow) : null);
      }
    }
    return out;
  };

  /**
   * Candidates of read `token` whose name the extraction gets wrong in ways its JSON cannot show: `ariaHidden`,
   * the indexes of candidates with aria-hidden text inside (the extraction keeps that text; gap 5).
   */
  const hints = token => {
    const list = readElements(token);
    const marked = new Set();
    for (const root of rootsOf(document)) {
      for (const hidden of root.querySelectorAll('[aria-hidden="true"]')) {
        if (!norm(hidden.textContent)) continue;
        for (let n = composedParent(hidden); n && n.nodeType === 1 && !marked.has(n); n = composedParent(n)) marked.add(n);
      }
    }
    const ariaHidden = [];
    list.forEach((el, index) => { if (marked.has(el)) ariaHidden.push(index); });
    return { ariaHidden };
  };

  const api = {
    version: VERSION,
    /**
     * This document's id, the middle of every script ref and the frame key; new for each document and after a
     * back-forward restore. Reading it re-arms the restore listener, which document.open() erases (the document
     * observer re-arms it as well).
     */
    get documentId() {
      armRestoreListener();
      return registry.documentId;
    },
    enumerate,
    handles,
    frames,
    hints,
    /** Forgets read `token`'s candidates; true when there was such a read. */
    release: token => reads.delete(String(token)),
    /** How a selector path (the join's fallback) resolves here: `{status, step?, alternatives?, errors?}`, no element. */
    pathStatus: json => {
      const { element, ...status } = resolveSelectorPath(json);
      return status;
    },
    /** Names for targets (see `targetElement`): `{name, source, css?, visuallyHidden?, ariaHidden?, truncated?}` or null. */
    names: (token, targets) => (Array.isArray(targets) ? targets : []).map(target => {
      const el = targetElement(target, token);
      return el ? computeName(el) : null;
    }),
    /** Script refs for targets, or null for a target that is gone. */
    refs: (token, targets) => (Array.isArray(targets) ? targets : []).map(target => {
      const el = targetElement(target, token);
      return el ? refFor(el) : null;
    }),
    orphans,
    uncovered,
    /** Each ref's state: `{status: 'ok', role, name, source, tag}` or `{status: 'stale', reason}` or invalid. */
    resolve: refs => (Array.isArray(refs) ? refs : [refs]).map(ref => {
      const found = lookup(ref);
      if (found.status !== 'ok') return found;
      return Object.assign({ status: 'ok', role: roleOf(found.element), tag: found.element.localName }, computeName(found.element));
    }),
    /**
     * A point for the point route: `{status: 'ok', x, y, via, inViewport, hit, rect}` in the frame's viewport, or
     * the ref's stale state. `options.scroll` scrolls the element into view first when no point is in the viewport
     * (an action the page can observe, so reads never set it).
     */
    point: (ref, options) => {
      const found = lookup(ref);
      if (found.status !== 'ok') return found;
      let point = pointOf(found.element);
      if (options && options.scroll && point.status === 'ok' && !point.inViewport) {
        found.element.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
        point = Object.assign(pointOf(found.element), { scrolled: true });
      }
      return point;
    },
    /**
     * The point route for a ref (ofs-vhe.8): `{status: 'ok', x, y, via, opensMenu, scrolled, tag}`, `{status: 'covered', x, y,
     * via, cover: {role, name, tag, containsTarget}, scrolled, tag}`, `{status: 'out-of-view' | 'no-box', scrolled,
     * tag}`, or the ref's stale state. Scrolls the element into view when needed unless `options.scroll` is false.
     */
    target: (ref, options) => routeTarget(ref, options),
    /**
     * The element's box for a screenshot (ofs-5uz.11): `{status: 'ok', rect: {x, y, width, height}, viewport: {width,
     * height}, scrolled}` in this frame's viewport, CSS pixels, or the ref's stale state. `rect` is the border box
     * (`getBoundingClientRect`, so an inline element's lines are one box). `options.scroll` first scrolls the element to
     * the center (instant), which scrolls every frame above it too: an action the page can observe, which the screenshot
     * tool asks for only when no part of the element is in the viewport.
     */
    box: (ref, options) => {
      const found = lookup(ref);
      if (found.status !== 'ok') return found;
      const scrolled = !!(options && options.scroll);
      if (scrolled) found.element.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
      const view = viewOf(found.element);
      const bounds = found.element.getBoundingClientRect();
      return {
        status: 'ok',
        rect: { x: bounds.left, y: bounds.top, width: bounds.width, height: bounds.height },
        viewport: { width: view.innerWidth, height: view.innerHeight },
        scrolled,
      };
    },
    /** This frame's viewport size in CSS pixels, for clipping a box from a frame below (the screenshot tool). */
    viewportSize: () => ({ width: window.innerWidth, height: window.innerHeight }),
    /**
     * The videos and canvases of this frame with a box, for the screenshot tool (ofs-5uz.11): `{viewport: {width, height},
     * items: [{kind: 'video' | 'canvas', rect: {x, y, width, height}, wantsToPlay?, hasFrame?}]}` in this frame's viewport,
     * CSS pixels, at most 64, from the document and the author shadow roots this world reads. A video wants to play when
     * the page started it or set it to autoplay and it has a source; it has a frame from HAVE_CURRENT_DATA on. It only
     * reads: no context is asked of a canvas (getContext would make one), nothing is played or loaded.
     */
    media: () => {
      const items = [];
      for (const root of rootsOf(document)) {
        for (const el of root.querySelectorAll('video, canvas')) {
          if (items.length >= 64) break;
          const bounds = el.getBoundingClientRect();
          if (!(bounds.width > 0 && bounds.height > 0)) continue;
          const item = { kind: el.localName, rect: { x: bounds.left, y: bounds.top, width: bounds.width, height: bounds.height } };
          if (el.localName === 'video') {
            const hasSource = !!(el.srcObject || el.getAttribute('src') || el.querySelector('source[src]'));
            item.wantsToPlay = hasSource && !el.ended && (!el.paused || el.autoplay);
            item.hasFrame = el.readyState >= 2;
          }
          items.push(item);
        }
      }
      return { viewport: { width: window.innerWidth, height: window.innerHeight }, items };
    },
    /** The hit test at (x, y) of this frame, for a frame above the element's (see `frameHit`). */
    frameHit,
    /** A handle of this world for the ref's element, for WebKit's identity check; null when stale. */
    handle: ref => {
      const found = lookup(ref);
      return found.status === 'ok' ? window.webkit.createJSHandle(found.element) : null;
    },
    /** Arms the guard for a click or hover on the ref's element: `{status: 'ok', token}` or its stale state. */
    guard: (ref, kind) => armGuard(ref, kind),
    /** Removes a guard: `{status: 'ok', judged: true | false | null, blocked, cover}`, or `{status: 'none'}`. */
    unguard: token => releaseGuard(token),
    /**
     * The stable check for a ref (ofs-vhe.4): a promise of `{status: 'stable' | 'unstable' | 'no-box' | 'detached', ...}`
     * or the ref's stale state (see `stableCheck`). `options`: `sampleMs`, `samples`, `spanMs`, `boundMs`.
     */
    stable: (ref, options) => stableCheck(ref, options),
    /**
     * The actionability state of a ref's element (ofs-vhe.13): `{status: 'ok' | 'untypeable' | 'hidden' | 'no-box' |
     * 'disabled' | 'read-only', ...}` or the ref's stale state (see `actionState`). `wanted`: `typeable`, `visible`,
     * `enabled`, `editable`.
     */
    actionState: (ref, wanted) => actionState(ref, wanted),
    // For other scripts of this world (the select and fill paths, the DOM reader fallback, the script input route's
    // dispatcher in offstage-script-input.js), never for Swift.
    element: (target, token) => targetElement(target, token),
    nameOf: el => computeName(el),
    roleOf,
    refFor,
    /** The deepest element at (x, y) in `doc`'s viewport, through every author shadow root this world can read. */
    hitAt,
    /** The flat-tree parent (a slotted node's slot, else the composed parent) and containment by it. */
    flatParent,
    flatContains,
    /** Whether a hit reaches an element: on it or inside it, or inside one of its own labels that hands the click on. */
    hitReaches,
    /** What covers `el` at a hit: `{role, name, tag, containsTarget}` (see `describeCover`). */
    describeCover,
    /** A `<select>` that opens a native menu (not a list box), and whether a node is in one in the flat tree. */
    isMenuList,
    inMenuList,
    /** Disabled and read-only as Offstage counts them, how an element takes typing, and its editing host (ofs-vhe.13). */
    isDisabled,
    isReadOnly,
    typingKind,
    editingHostOf,
    /** The option of a `<select>` an agent's text names, or why none (ofs-6kw, ofs-pel; see `matchOption`). */
    matchOption,
    /**
     * For the DOM reader (offstage-dom-reader.js, ofs-xqd.23), which walks the page when WebKit's text extraction is
     * unusable: the composed-tree children of an element (a slot's assigned nodes, an author shadow root, a closed
     * <details>'s summary), the document and its readable author shadow roots in the order `frames()` lists frames by,
     * and an element's boxes with area (its own, else its descendants').
     */
    childrenOf,
    rootsOf,
    boxesOf,
  };
  Object.defineProperty(globalThis, 'offstageReader', { value: Object.freeze(api), configurable: true, enumerable: false, writable: false });
  return VERSION;
})();
