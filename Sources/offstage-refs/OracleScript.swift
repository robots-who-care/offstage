/// The oracle's scripts. All of them run in Offstage's private content world (`WebKitEngine.agentWorld`), never in the
/// page's world: page script can neither see the recorder nor remove it, and the recorder reaches the ref's element
/// through the reader script (`offstageReader.element`) in the same world, so no attribute or mark is ever written
/// into the page.
///
/// **The recorder** (`install`) is a document-start user script in every frame, added to the tab before its first
/// load, and installed lazily by `arm` in any frame that lacks it. Its listeners sit on the frame's `window` in the
/// capture phase, so they run before any listener on a node. A document-start script runs before every page script,
/// so they are also the first listeners on `window` itself:
///
/// - `click`, `auxclick`, `dblclick`, `contextmenu` and `mousedown` are cancelled (`preventDefault`): no link is
///   followed, no form submitted, no checkbox, radio or `<details>` toggled, no label forwards its click, no focus
///   or selection moves, and no `<select>` menu, date, color or datalist picker or file panel is asked for (the
///   native popup guard does the same for pickers in its own world; this covers the case where its listener runs
///   after this one).
/// - Those and the rest of the pointer sequence (`pointer*`, `mouse*`, `touch*`) are stopped with
///   `stopImmediatePropagation`: no page handler runs at all, so none can navigate by script, open a window, raise
///   a dialog, ask for fullscreen or change the page under the next sample. `stopPropagation` alone would still let
///   page listeners on `window` run; listeners of other worlds that run after this one are stopped too, which is
///   why `mousedown` is also cancelled here rather than left to the popup guard.
/// - Each `click` and `mousedown` is recorded with `event.composedPath()`, read in the listener on `window`. The
///   standard would leave out the nodes inside closed roots there, but this world is created with
///   `allowAccessingClosedShadowRoots`, and WebKit then builds the path as if every author root were open:
///   `composedPath()[0]` is the innermost node inside open and closed roots alike, where `event.target` seen from
///   `window` is retargeted to the outermost host (both are recorded, as `target` and `retargeted`; RefOracleTests
///   checks a script click and a trusted click inside a closed root). The path follows assigned slots, so it is the
///   flat tree, and it runs through every host on the way out, so a click inside a control's user-agent root is still
///   a click inside the control.
///
/// `document.open()` removes every listener on a window. A `MutationObserver` on the document (which survives it)
/// and every `arm` check that the listeners are still there with a probe event, and add them again if not.
///
/// **The judge**: a click hits when the ref's element is in the recorded click's composed path, that is, when the
/// innermost target is the element or a descendant of it in the flat tree. One extension, across documents: a frame's
/// document is the content of the `iframe`, `frame` or `object` element that holds it, so a click on such a ref that
/// lands in the frame it holds (or a frame inside that one) is a hit too. Which frame the element holds is asked of
/// WebKit (`heldWindow`, `documentId`; `RefOracle.heldFrameKey`), never worked out from the element's place.
enum OracleScript {
    static let globalName = "__offstageRefOracle"
    static let version = 1

    /// Installs the recorder in the frame unless this version is there. An expression: true when it installed it.
    static let install = #"""
    (() => {
      'use strict';
      const NAME = '__offstageRefOracle', VERSION = 1, PROBE = 'offstage-ref-oracle-probe';
      const present = globalThis[NAME];
      if (present && present.version === VERSION) return false;
      const state = { generation: 0, clicks: [], presses: [], blocked: 0, alive: false, relistens: 0 };
      const CANCELLED = ['click', 'auxclick', 'dblclick', 'contextmenu', 'mousedown'];
      const STOPPED = ['pointerdown', 'pointerup', 'pointermove', 'pointerover', 'pointerout', 'pointerenter',
        'pointerleave', 'pointercancel', 'gotpointercapture', 'lostpointercapture', 'mouseup', 'mousemove',
        'mouseover', 'mouseout', 'mouseenter', 'mouseleave', 'touchstart', 'touchmove', 'touchend', 'touchcancel'];
      const record = (list, event) => {
        const path = event.composedPath();
        list.push({ generation: state.generation, trusted: event.isTrusted, target: path[0] || event.target,
                    retargeted: event.target, path, x: event.clientX, y: event.clientY });
      };
      const cancel = event => {
        event.preventDefault();
        event.stopImmediatePropagation();
        state.blocked += 1;
        if (event.type === 'click') record(state.clicks, event);
        else if (event.type === 'mousedown') record(state.presses, event);
      };
      const stop = event => { event.stopImmediatePropagation(); state.blocked += 1; };
      const probe = event => { event.stopImmediatePropagation(); state.alive = true; };
      const listen = () => {
        for (const type of CANCELLED) addEventListener(type, cancel, true);
        for (const type of STOPPED) addEventListener(type, stop, true);
        addEventListener(PROBE, probe, true);
      };
      const isListening = () => { state.alive = false; dispatchEvent(new Event(PROBE)); return state.alive; };
      const relisten = () => { if (!isListening()) { listen(); state.relistens += 1; return true; } return false; };
      listen();
      new MutationObserver(relisten).observe(document, { childList: true });

      // The flat-tree parent: the assigned slot, else the parent, crossing out of a shadow root to its host.
      const up = node => node.assignedSlot
        || (node.parentNode && node.parentNode.nodeType === 11 ? node.parentNode.host : node.parentNode) || null;
      const ancestors = node => { const out = []; for (let n = node; n; n = up(n)) out.push(n); return out; };
      // A short label for a node: tag, id and two classes, and the kind of shadow root it is in. No page text.
      const describe = node => {
        if (!node) return null;
        if (node.nodeType === 3) node = node.parentNode;
        if (!node) return null;
        if (node.nodeType !== 1) return String(node.nodeName || '').toLowerCase() || null;
        let label = node.localName;
        if (node.id) label += '#' + String(node.id).slice(0, 30);
        const classes = typeof node.className === 'string' ? node.className.trim().split(/\s+/).filter(Boolean) : [];
        if (classes.length) label += '.' + classes.slice(0, 2).map(c => c.slice(0, 24)).join('.');
        const root = node.getRootNode();
        if (root && root.nodeType === 11) label += ' (' + (root.mode || 'shadow') + ' shadow)';
        return label.length > 90 ? label.slice(0, 87) + '...' : label;
      };
      const ofGeneration = (list, generation) => list.filter(entry => entry.generation === generation);

      const api = {
        version: VERSION,
        /** Starts sample `generation`: forgets earlier events and checks the listeners are still there. */
        arm(generation) {
          const relistened = relisten();
          state.generation = generation;
          state.clicks = [];
          state.presses = [];
          return { relistened };
        },
        /** Where sample `generation`'s first click landed, judged against `el` (null: unresolved). */
        verdict(el, generation) {
          const clicks = ofGeneration(state.clicks, generation);
          const presses = ofGeneration(state.presses, generation);
          const out = { clicks: clicks.length, presses: presses.length, element: describe(el) };
          const first = clicks[0];
          if (first) {
            out.trusted = first.trusted;
            out.target = describe(first.target);
            if (first.retargeted !== first.target) out.retargeted = describe(first.retargeted);
            out.hit = !!el && first.path.includes(el);
            out.relation = !el ? 'unresolved' : first.target === el ? 'self' : out.hit ? 'descendant'
              : ancestors(el).includes(first.target) ? 'ancestor' : 'other';
            out.x = first.x;
            out.y = first.y;
          }
          if (presses[0]) out.pressTarget = describe(presses[0].target);
          return out;
        },
        /** The clicks of sample `generation` in this frame, for a click that missed the ref's frame. */
        summary(generation) {
          const clicks = ofGeneration(state.clicks, generation);
          return { clicks: clicks.length, target: clicks[0] ? describe(clicks[0].target) : null,
                   trusted: clicks[0] ? clicks[0].trusted : null };
        },
        get blocked() { return state.blocked; },
        get relistens() { return state.relistens; },
      };
      Object.defineProperty(globalThis, NAME, { value: Object.freeze(api), configurable: true, enumerable: false, writable: false });
      return true;
    })()
    """#

    /// `generation`: arms the frame for one sample, installing the recorder first when the frame lacks it.
    static let arm = """
    (() => {
      const installedNow = \(install);
      return Object.assign({ installedNow }, globalThis.\(globalName).arm(generation));
    })()
    """

    /// `ref` (a script ref): the element's point and the frame's own hit test there, without scrolling, and the frame's
    /// scroll offset. Read before an SPI click, to tell an element out of view from a covered one.
    static let geometry = """
    (() => {
      const point = offstageReader.point(ref);
      return { status: point.status, inViewport: point.inViewport === true, hit: point.hit === true, via: point.via || null,
               scrollX, scrollY };
    })()
    """

    /// `ref`: the script route. A click event dispatched on the resolved element from this world: untrusted, so pages
    /// can tell, and blind to covers and geometry. It checks that the ref resolves to a live element.
    static let dispatchClick = """
    (() => {
      const el = offstageReader.element({ ref });
      if (!el) return { status: 'gone' };
      const box = el.getBoundingClientRect();
      el.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, composed: true, view: window, detail: 1,
        button: 0, clientX: box.left + box.width / 2, clientY: box.top + box.height / 2 }));
      return { status: 'ok' };
    })()
    """

    /// `ref`, `generation`: the verdict in the ref's frame.
    static let verdict = """
    (() => {
      const oracle = globalThis.\(globalName);
      if (!oracle) return { status: 'no-recorder' };
      const el = offstageReader.element({ ref });
      return Object.assign({ status: 'ok', connected: !!el, scrollX, scrollY }, oracle.verdict(el, generation));
    })()
    """

    /// `generation`: this frame's clicks for the sample.
    static let summary = """
    (() => {
      const oracle = globalThis.\(globalName);
      return oracle ? oracle.summary(generation) : { clicks: 0, target: null, missing: true };
    })()
    """

    /// `ref` (a frame element's script ref): a handle of this world for the window the element holds, which Swift turns
    /// into that frame's `WKFrameInfo` (`WKJSHandle.windowProxyFrame`, as `offstageReader.frames()` does for the
    /// reader's frame enumeration). Null when the element is gone or holds no window (an `<object>` showing an image).
    static let heldWindow = """
    (() => {
      const el = offstageReader.element({ ref });
      return el && el.contentWindow ? window.webkit.createJSHandle(el.contentWindow) : null;
    })()
    """

    /// A function body for `callAsyncJavaScript` in a frame: the reader script's document id there, which is the
    /// frame's key in a read (`ReaderFrame.key`); null without the reader script.
    static let documentId = "return globalThis.offstageReader ? String(offstageReader.documentId) : null;"

    /// The main frame's fullscreen switch, as pages see it.
    static let fullscreen = "({ enabled: document.fullscreenEnabled === true || document.webkitFullscreenEnabled === true })"
}
