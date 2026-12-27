// offstage-dom-quiet.js: the DOM-quiet half of the settle signals (ofs-vhe.14; docs/architecture.md, "Settle signals").
//
// It runs only in Offstage's private content world, in every frame, from document start (the same world and install
// as offstage-reader.js), and writes nothing into the page. A MutationObserver on the document, and on every author
// shadow root it can reach, notes when the DOM last changed, in this document's performance.now() time. Swift asks
// `offstageDOMQuiet.read()` when it needs the answer, so nothing here waits on a timer: a hidden page's timers run
// about once a second (WebKit's hidden-page DOM timer throttling), which would make a timer-based quiet check see
// quiet between ticks. MutationObserver callbacks are microtasks, which throttling does not delay.
//
// What counts as a change: nodes added or removed, attributes, and text, anywhere under the document or a shadow
// root this world can read (open, and closed ones too in a world with allowAccessingClosedShadowRoots), except
// Offstage's own element mark (data-offstage-ref, ElementMarker). Shadow roots are found on the elements each
// change adds, and once over the whole document when this script is installed late (the lazy path); a shadow root
// attached to an element already in the page, with nothing else changing, is missed until something under it is
// added again. A change inside a cross-origin frame is that frame's own document: Swift reads every frame.
//
// Loading: one expression statement, like the reader script; it installs `offstageDOMQuiet` on this world's global
// object and evaluates to the version. The same version is kept, any other replaced.
(() => {
  'use strict';
  const VERSION = 1;
  const installed = globalThis.offstageDOMQuiet;
  if (installed && installed.version === VERSION) return VERSION;

  /** Elements one change record's added nodes may visit looking for shadow roots; the rest are not scanned. */
  const SCAN_BUDGET = 2000;
  /** The same for the whole-document scan when the script is installed into a loaded page. */
  const INSTALL_SCAN_BUDGET = 20000;
  const MARK_ATTRIBUTE = 'data-offstage-ref';
  const OPTIONS = { subtree: true, childList: true, attributes: true, characterData: true };

  const now = () => performance.now();
  const state = { installedAt: now(), last: now(), changes: 0, roots: 0 };
  const watched = new WeakSet();

  /** An author shadow root this world can read; never WebKit's user-agent roots (built-in controls). */
  const shadowOf = el => {
    const root = el.shadowRoot;
    return root && (root.mode === 'open' || root.mode === 'closed') ? root : null;
  };

  let observer = null;
  const watch = root => {
    if (watched.has(root)) return;
    watched.add(root);
    state.roots += 1;
    observer.observe(root, OPTIONS);
  };

  /** Watches the shadow roots under `node` (the node included), visiting at most `budget` elements. */
  const scan = (node, budget) => {
    const stack = [node];
    while (stack.length && budget > 0) {
      const el = stack.pop();
      if (!el || el.nodeType !== 1) continue;
      budget -= 1;
      const root = shadowOf(el);
      if (root) {
        watch(root);
        for (let child = root.lastElementChild; child; child = child.previousElementSibling) stack.push(child);
      }
      for (let child = el.lastElementChild; child; child = child.previousElementSibling) stack.push(child);
    }
    return budget;
  };

  observer = new MutationObserver(records => {
    let counted = 0;
    let budget = SCAN_BUDGET;
    for (const record of records) {
      if (record.type === 'attributes' && record.attributeName === MARK_ATTRIBUTE) continue;
      counted += 1;
      if (record.type === 'childList' && budget > 0) {
        for (const added of record.addedNodes) if (added.nodeType === 1 && budget > 0) budget = scan(added, budget);
      }
    }
    if (counted === 0) return;
    state.last = now();
    state.changes += counted;
  });
  watch(document);
  if (document.documentElement) scan(document.documentElement, INSTALL_SCAN_BUDGET);

  const api = {
    version: VERSION,
    /**
     * `{sinceMs, changes, roots, ageMs}`: milliseconds since the last change (since installation when there was
     * none), the changes counted, the roots watched, and how long ago this script was installed in this document.
     */
    read: () => {
      const t = now();
      return { sinceMs: t - state.last, changes: state.changes, roots: state.roots, ageMs: t - state.installedAt };
    },
  };
  Object.defineProperty(globalThis, 'offstageDOMQuiet', { value: Object.freeze(api), configurable: true, enumerable: false, writable: false });
  return VERSION;
})();
