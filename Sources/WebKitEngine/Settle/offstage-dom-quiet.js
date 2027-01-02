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
// Rendering waits (ofs-od0, version 2): `rendering()` says what a hidden page is waiting on that a hidden tab never does.
// A hidden tab runs no animation frames and holds every animation at its start (pending, its end events never fired),
// while timers, IntersectionObserver and ResizeObserver callbacks still run (measured on macOS 27.3). Two counts, read
// without touching the page:
//   - frames asked: the document's frame-request counter is shared by every world, so a request made here and canceled
//     at once returns the next id, and the ids before it that were not this script's are the page's requests. Only
//     requests made while the document is hidden count: the count restarts whenever the document goes hidden. A
//     request the page canceled itself still counts. The page sees one id skipped per reading; the request is canceled
//     before anything could run it, and a hidden page's process still suspends as before (4.4 s against 4.1 s).
//   - held animations: `document.getAnimations()` (CSS animations, CSS transitions, script animations) that are pending
//     or running with a finite end, so an end event or a finished promise waits on them. Endless ones (a spinner) are
//     left out: nothing waits for their end.
// While the document is visible both counts are 0 and nothing is requested.
//
// Page requests (ofs-78w, version 3): the page's own fetch and XMLHttpRequest calls in flight, for network quiet. The page
// world's half (PageRequestsScript, a Proxy over fetch and over XMLHttpRequest's open and send, installed at document start
// in every frame) announces each call's start and end as a DOM event on the window whose name is random for the process
// (EVENTS below is replaced before install), with a number as its only detail; the counter lives here, in
// Offstage's world. The page can send the same events, so the count is a signal only: it can make a wait end early or run
// to its cap, never read or change anything. Each start names a new id; an end for an id not open is ignored; at most
// MAX_OPEN ids are held (the oldest dropped past that). `read()` gives the open requests' ages (oldest first), when the last
// start or end was, and the last finished requests' lengths; null until the page half has said it is there (a frame that
// missed it, or a document it cannot wrap). EventSource and WebSocket are not wrapped, so they never count.
//
// Loading: one expression statement, like the reader script; it installs `offstageDOMQuiet` on this world's global
// object and evaluates to the version. The same version is kept, any other replaced.
(() => {
  'use strict';
  const VERSION = 3;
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

  const frameRequests = { own: 0, before: 0 };
  const noFrame = () => {};
  /** The page's frame requests in this document so far: the counter's next id less this script's own requests. */
  const pageFrameRequests = () => {
    const id = requestAnimationFrame(noFrame);
    cancelAnimationFrame(id);
    frameRequests.own += 1;
    return id - frameRequests.own;
  };
  // On the window in the capture phase, so no page listener can stop it first.
  window.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'hidden') frameRequests.before = pageFrameRequests();
  }, true);

  /** Animations that are pending or running and will end: an end event or a finished promise waits on each. */
  const heldAnimations = () => {
    if (typeof document.getAnimations !== 'function') return 0;
    let held = 0;
    for (const animation of document.getAnimations()) {
      if (!animation.pending && animation.playState !== 'running') continue;
      if (animation.playbackRate === 0) continue;
      const effect = animation.effect;
      const timing = effect && typeof effect.getComputedTiming === 'function' ? effect.getComputedTiming() : null;
      if (timing && Number.isFinite(timing.endTime)) held += 1;
    }
    return held;
  };

  // Page requests (version 3).
  const EVENTS = '__OFFSTAGE_REQUEST_EVENTS__';
  const MAX_OPEN = 512;
  const MAX_FINISHED = 64;
  const MAX_LISTED = 32;
  const KINDS = { fetch: 'fetch', xhr: 'xhr' };
  const requests = { live: false, open: new Map(), last: null, started: 0, ended: 0, finished: [] };
  const idOf = event => {
    const id = event.detail;
    return typeof id === 'number' && Number.isSafeInteger(id) && id > 0 ? id : 0;
  };
  const begin = kind => event => {
    const id = idOf(event);
    requests.live = true;
    if (!id || requests.open.has(id)) return;
    if (requests.open.size >= MAX_OPEN) requests.open.delete(requests.open.keys().next().value);
    const t = now();
    requests.open.set(id, { start: t, kind });
    requests.last = t;
    requests.started += 1;
  };
  window.addEventListener(EVENTS + '-fetch', begin(KINDS.fetch), true);
  window.addEventListener(EVENTS + '-xhr', begin(KINDS.xhr), true);
  window.addEventListener(EVENTS + '-end', event => {
    const id = idOf(event);
    const entry = id ? requests.open.get(id) : undefined;
    if (!entry) return;
    requests.open.delete(id);
    const t = now();
    requests.last = t;
    requests.ended += 1;
    requests.finished.push([entry.start, t]);
    if (requests.finished.length > MAX_FINISHED) requests.finished.shift();
  }, true);
  window.addEventListener(EVENTS + '-hello', () => { requests.live = true; }, true);
  // The page half may have run first: it answers this with hello.
  try { window.dispatchEvent(new CustomEvent(EVENTS + '-probe')); } catch (_) {}

  /**
   * `{open, openCount, sinceMs, finished, started, ended}`: the open requests as `[ageMs, kind]`, oldest first (at most
   * MAX_LISTED; the rest are younger), how many are open, milliseconds since the last start or end (null for none), the
   * last finished requests as `[lengthMs, endedAgoMs]` (at most MAX_LISTED), and the starts and ends counted; null while
   * the page half has not been heard from.
   */
  const requestReading = t => {
    if (!requests.live) return null;
    const open = [];
    for (const entry of requests.open.values()) {
      if (open.length >= MAX_LISTED) break;
      open.push([t - entry.start, entry.kind]);
    }
    const finished = requests.finished.slice(-MAX_LISTED).map(([start, end]) => [end - start, t - end]);
    return {
      open, openCount: requests.open.size, sinceMs: requests.last === null ? null : t - requests.last,
      finished, started: requests.started, ended: requests.ended,
    };
  };

  const api = {
    version: VERSION,
    /**
     * `{hidden, framesAsked, heldAnimations}`: whether the document is hidden, the animation frames the page asked for
     * since it last went hidden (or since it began, if it began hidden), and the animations held at their start that will
     * end. Both counts are 0 while it is visible.
     */
    rendering: () => {
      const hidden = document.visibilityState === 'hidden';
      if (!hidden) return { hidden, framesAsked: 0, heldAnimations: 0 };
      return { hidden, framesAsked: Math.max(0, pageFrameRequests() - frameRequests.before), heldAnimations: heldAnimations() };
    },
    /**
     * `{sinceMs, changes, roots, ageMs, requests}`: milliseconds since the last change (since installation when there was
     * none), the changes counted, the roots watched, how long ago this script was installed in this document, and the
     * page's own requests (`requestReading`, null when the page half is not there).
     */
    read: () => {
      const t = now();
      return { sinceMs: t - state.last, changes: state.changes, roots: state.roots, ageMs: t - state.installedAt,
               requests: requestReading(t) };
    },
  };
  Object.defineProperty(globalThis, 'offstageDOMQuiet', { value: Object.freeze(api), configurable: true, enumerable: false, writable: false });
  return VERSION;
})();
