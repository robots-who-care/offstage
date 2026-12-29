// offstage-script-input.js: the script input route's dispatcher (ofs-vhe.9; docs/architecture.md, "Script input route").
//
// The floor under the trusted routes: when WebKit's interaction SPI is missing (or a test forces it), Offstage acts on a
// page with synthetic DOM events dispatched from its private content world. The page sees every one of them with
// isTrusted false. What WebKit itself fires in reaction (focus and blur, a checkbox's input and change, a form's submit,
// a details' toggle, scroll) stays trusted, as it is for any input.
//
// It runs only in Offstage's agent world, next to the reader script (offstage-reader.js), whose helpers it uses: refs,
// the private world's hit test and the flat tree. Page script cannot see it, call it, or reach the constructors and
// prototypes it uses (each world has its own); page overrides of dispatchEvent, the value setters or focus change nothing
// here. A call is one synchronous turn in the element's frame: the hit test, the refusals and every event of an action
// happen together, so the page gets no turn in between, and the whole action runs inside the call's user gesture.
//
// What it does, measured on macOS 27.3 (ScriptInputMeasureTests):
//   - click: the pointer and mouse sequence a trusted click makes (out and leave from where the script pointer was, over
//     and enter down to the hit, move, down, focus as WebKit on macOS focuses on a mouse press, up, click), at the
//     point's client coordinates, to the hit element. WebKit runs the click's activation itself: links, checkboxes,
//     radios, labels, submit buttons and summaries all act on a synthetic click;
//   - hover: the over, enter and move part only. CSS :hover does not follow synthetic events;
//   - fill: beforeinput, the value through this world's own prototype setter (a page's value tracker on the node, as
//     React installs, never sees the write, so it counts the change), input and change; maxlength cut as a keyboard
//     would; an editing host edited through the selection (a ref inside an editor: its contents edited, the host
//     focused and given the events);
//   - select: the option chosen, then input and change;
//   - scroll: the nearest area that can move, scrolled at once.
// It refuses, before any event: covered or clipped targets, disabled ones, clicks on a <select> or a picker input
// (file, color, date, time and their kin) or on a label of a picker input, and fills of what takes no text.
//
// The text of a fill arrives as a call argument only and never leaves this file: no result, error or log carries it.
(() => {
  'use strict';
  const VERSION = 4;
  const installed = globalThis.offstageScriptInput;
  if (installed && installed.version === VERSION) return VERSION;
  const reader = globalThis.offstageReader;
  if (!reader || typeof reader.hitAt !== 'function' || typeof reader.isDisabled !== 'function' || typeof reader.hitReaches !== 'function') {
    throw new Error('offstage-script-input: the reader script is missing');
  }

  /** Inputs whose click opens native UI (a file panel, a colour or date picker); the route never clicks them. */
  const PICKER_TYPES = new Set(['file', 'color', 'date', 'datetime-local', 'month', 'week', 'time']);
  /** Inputs that take typed text, with maxlength where `MAXLENGTH_TYPES` says so. */
  const TEXT_TYPES = new Set(['text', 'search', 'email', 'url', 'tel', 'password', 'number']);
  const MAXLENGTH_TYPES = new Set(['text', 'search', 'email', 'url', 'tel', 'password']);
  /** Inputs that take a value in a fixed form (a date, a colour, a number in a range): set as a whole, never cut. */
  const VALUE_TYPES = new Set(['date', 'datetime-local', 'month', 'week', 'time', 'color', 'range']);
  /** Inputs a mouse press focuses on macOS (measured: text fields do, buttons, links and checkboxes do not). */
  const MOUSE_FOCUS_TYPES = new Set([...TEXT_TYPES, ...VALUE_TYPES]);
  MOUSE_FOCUS_TYPES.delete('range');
  MOUSE_FOCUS_TYPES.delete('color');

  const up = node => reader.flatParent(node);
  const isElement = node => !!node && node.nodeType === 1;
  const viewOf = el => (el.ownerDocument && el.ownerDocument.defaultView) || window;

  /** Disabled and read-only as Offstage counts them everywhere (the reader's `isDisabled` and `isReadOnly`, ofs-vhe.13):
   *  the actionability checks judge them before the route runs, and this dispatcher judges them again in the same turn
   *  as its events, so a page that disables a control in between gets nothing. */
  const disabledAt = node => reader.isDisabled(node);

  /** 'select' for a select and its parts, the input type for a picker input, else null. */
  const pickerKind = node => {
    if (!isElement(node)) return null;
    const tag = node.localName;
    if (tag === 'select' || tag === 'option' || tag === 'optgroup' || tag === 'datalist') return 'select';
    if (tag === 'input' && PICKER_TYPES.has(node.type)) return node.type;
    return null;
  };

  /** What a click at `hit` would work that the route refuses: the hit or a flat-tree ancestor is a select or a picker
   *  input, or a label whose control is a picker input (its activation clicks the control). A label of a select only
   *  focuses the select, so it passes. */
  const clickPicker = hit => {
    for (let n = hit, depth = 0; isElement(n) && depth < 4096; n = up(n), depth++) {
      const kind = pickerKind(n);
      if (kind) return kind;
      if (n.localName === 'label' && n.control) {
        const control = pickerKind(n.control);
        if (control && control !== 'select') return control;
      }
    }
    return null;
  };

  // MARK: Events

  const mouseInit = (el, x, y, extra) => Object.assign({
    bubbles: true, cancelable: true, composed: true, view: viewOf(el), detail: 0,
    clientX: x, clientY: y, screenX: x, screenY: y, button: 0, buttons: 0,
  }, extra);
  const pointerInit = (el, x, y, extra) => Object.assign(mouseInit(el, x, y, {}), {
    pointerId: 1, pointerType: 'mouse', isPrimary: true, width: 1, height: 1, pressure: 0,
  }, extra);
  /** Enter and leave events neither bubble nor cancel, and stay inside their shadow tree. */
  const boundary = { bubbles: false, cancelable: false, composed: false };

  /** Dispatches a pointer or mouse event of this world's own constructors; false when a listener cancelled it. */
  const fire = (el, type, init) => {
    const View = viewOf(el);
    const Ctor = type.startsWith('pointer') ? View.PointerEvent : View.MouseEvent;
    return el.dispatchEvent(new Ctor(type, init));
  };

  /** The element and its flat-tree ancestors, innermost first. */
  const chain = el => {
    const out = [];
    for (let n = el, depth = 0; isElement(n) && depth < 4096; n = up(n), depth++) out.push(n);
    return out;
  };

  /** Where this document's script pointer is: the element the last hover or click went to. */
  let pointer = null;

  /**
   * Moves the script pointer to `target` at (x, y), in the order a trusted move makes them (measured): out and then
   * leave (innermost first, pointer and mouse interleaved) on what it leaves, over on the target, enter (outermost
   * first, interleaved) on what it enters, then pointermove and mousemove.
   */
  const moveTo = (target, x, y) => {
    let previous = pointer ? pointer.deref() : null;
    if (previous && (!previous.isConnected || previous.ownerDocument !== target.ownerDocument)) previous = null;
    if (previous !== target) {
      const oldChain = previous ? chain(previous) : [];
      const newChain = chain(target);
      const oldSet = new Set(oldChain);
      const newSet = new Set(newChain);
      if (previous) {
        fire(previous, 'pointerout', pointerInit(previous, x, y, { relatedTarget: target }));
        fire(previous, 'mouseout', mouseInit(previous, x, y, { relatedTarget: target }));
        for (const n of oldChain) {
          if (newSet.has(n)) break;
          fire(n, 'pointerleave', pointerInit(n, x, y, Object.assign({ relatedTarget: target }, boundary)));
          fire(n, 'mouseleave', mouseInit(n, x, y, Object.assign({ relatedTarget: target }, boundary)));
        }
      }
      fire(target, 'pointerover', pointerInit(target, x, y, { relatedTarget: previous }));
      fire(target, 'mouseover', mouseInit(target, x, y, { relatedTarget: previous }));
      const entering = [];
      for (const n of newChain) {
        if (oldSet.has(n)) break;
        entering.push(n);
      }
      for (const n of entering.reverse()) {
        fire(n, 'pointerenter', pointerInit(n, x, y, Object.assign({ relatedTarget: previous }, boundary)));
        fire(n, 'mouseenter', mouseInit(n, x, y, Object.assign({ relatedTarget: previous }, boundary)));
      }
    }
    fire(target, 'pointermove', pointerInit(target, x, y));
    fire(target, 'mousemove', mouseInit(target, x, y));
    pointer = new WeakRef(target);
  };

  /** The editing host of an editable element: the outermost of its run of editable ancestors. A person who clicks into a
   *  child of an editor and types focuses the host, and the host gets the input events. */
  const editingHost = el => {
    let host = el;
    for (let depth = 0; host.parentElement && host.parentElement.isContentEditable && depth < 4096; depth++) host = host.parentElement;
    return host;
  };

  /** The focused element of `doc`, through shadow roots. */
  const deepActive = doc => {
    let active = doc.activeElement;
    while (active && active.shadowRoot && active.shadowRoot.activeElement) active = active.shadowRoot.activeElement;
    return active;
  };

  /**
   * What a mouse press focuses in WebKit on macOS (measured with trusted clicks): text fields, text areas, selects,
   * editing hosts, a details' summary and any element with a tabindex attribute. Buttons, links, checkboxes, radios
   * and labels are not focused by a press (Safari's behaviour), and neither is plain content.
   */
  const mouseFocusable = el => {
    if (!isElement(el) || (typeof el.matches === 'function' && el.matches(':disabled'))) return false;
    if (el.hasAttribute('tabindex')) return true;
    const tag = el.localName;
    if (tag === 'textarea' || tag === 'select') return true;
    if (tag === 'input') return MOUSE_FOCUS_TYPES.has(el.type);
    if (tag === 'summary') return !!el.parentElement && el.parentElement.localName === 'details'
      && el.parentElement.querySelector(':scope > summary') === el;
    if (el.isContentEditable) return editingHost(el) === el;
    return false;
  };

  /** A mouse press's focus: the nearest mouse-focusable element at or above the hit, else nothing (the focused element
   *  is blurred, as a press on plain content does). */
  const focusFor = hit => {
    for (let n = hit, depth = 0; isElement(n) && depth < 4096; n = up(n), depth++) {
      if (!mouseFocusable(n)) continue;
      if (deepActive(n.ownerDocument) !== n) n.focus({ preventScroll: true });
      return;
    }
    const active = deepActive(hit.ownerDocument);
    if (active && active !== hit.ownerDocument.body && active !== hit.ownerDocument.documentElement && typeof active.blur === 'function') active.blur();
  };

  /** A click at (x, y) on `target`. A cancelled pointerdown stops the compatibility mousedown and mouseup (Pointer
   *  Events) and with them the focus; a cancelled mousedown stops the focus. Both measured with trusted clicks. The
   *  click goes out either way, and WebKit runs its activation. */
  const press = (target, x, y) => {
    moveTo(target, x, y);
    const pointerDown = fire(target, 'pointerdown', pointerInit(target, x, y, { buttons: 1, pressure: 0.5 }));
    const mouseDown = pointerDown ? fire(target, 'mousedown', mouseInit(target, x, y, { buttons: 1, detail: 1 })) : true;
    if (pointerDown && mouseDown) focusFor(target);
    fire(target, 'pointerup', pointerInit(target, x, y));
    if (pointerDown) fire(target, 'mouseup', mouseInit(target, x, y, { detail: 1 }));
    const clicked = fire(target, 'click', mouseInit(target, x, y, { detail: 1 }));
    return { pointerDownCancelled: !pointerDown, mouseDownCancelled: !mouseDown, clickCancelled: !clicked };
  };

  // MARK: Targets

  /** The ref's element, or its stale state (`{status: 'stale', reason}` or invalid). */
  const elementFor = ref => {
    const found = reader.resolve([ref])[0];
    if (found.status !== 'ok') return { found };
    return { element: reader.element({ ref }) };
  };

  /**
   * The hit at (x, y) in this frame, checked against `el` (the ref's element; null for a point target, where the hit is
   * the target): `{hit}` or a refusal (`out-of-view`, `covered` with its cover). A hit inside one of `el`'s own labels
   * that hands the click on reaches it (the reader's `hitReaches`, ofs-vhe.37): the events then go to the hit, and the
   * label's activation clicks or focuses the control, as for a person's click.
   */
  const checkedHit = (el, x, y) => {
    if (!(x >= 0 && y >= 0 && x < window.innerWidth && y < window.innerHeight)) return { status: 'out-of-view' };
    const hit = reader.hitAt(document, x, y);
    if (!hit) return { status: 'covered', cover: reader.describeCover(null, el) };
    if (el && !reader.hitReaches(el, hit)) return { status: 'covered', cover: reader.describeCover(hit, el) };
    return { hit: hit.nodeType === 3 ? hit.parentElement : hit };
  };

  const pointerAction = (kind, ref, x, y) => {
    let el = null;
    if (ref !== null && ref !== undefined) {
      const target = elementFor(ref);
      if (!target.element) return target.found;
      el = target.element;
    }
    const checked = checkedHit(el, x, y);
    if (!checked.hit) return checked;
    const hit = checked.hit;
    const subject = el || hit;
    if (kind === 'click') {
      if (disabledAt(hit) || disabledAt(subject)) return { status: 'disabled' };
      const picker = clickPicker(hit) || pickerKind(subject);
      if (picker) return { status: 'picker', kind: picker };
      const result = press(hit, x, y);
      return Object.assign({ status: 'ok', role: reader.roleOf(subject), tag: subject.localName }, result);
    }
    moveTo(hit, x, y);
    return { status: 'ok', role: reader.roleOf(subject), tag: subject.localName };
  };

  // MARK: Fill

  /** The grapheme clusters of `text`: WebKit counts maxlength in them. */
  const segmenter = typeof Intl !== 'undefined' && Intl.Segmenter ? new Intl.Segmenter(undefined, { granularity: 'grapheme' }) : null;
  const graphemes = text => (segmenter ? Array.from(segmenter.segment(text), part => part.segment) : Array.from(text));

  /** The value an input of `el`'s type keeps for `value`, from a scratch input that is never attached. */
  const sanitized = (el, value) => {
    const probe = el.ownerDocument.createElement('input');
    probe.type = el.type;
    for (const name of ['min', 'max', 'step']) if (el.hasAttribute(name)) probe.setAttribute(name, el.getAttribute(name));
    probe.value = value;
    return probe.value;
  };

  /** How `el` takes text: 'value' (input or textarea), 'editable' (an editing host or inside one), or why not ('file',
   *  'not-text'; a select is 'not-text' here: choose its option with select). The reader's `typingKind`, shared with the
   *  actionability checks. */
  const fillKind = el => {
    const kind = reader.typingKind(el);
    if (kind === 'value' || kind === 'editable' || kind === 'file') return kind;
    return 'not-text';
  };

  const inputEvent = (type, inputType, data, cancelable, targetRanges) => {
    const init = { bubbles: true, cancelable, composed: true, inputType, data };
    if (targetRanges) {
      try { return new InputEvent(type, Object.assign({ targetRanges }, init)); } catch (error) { /* no targetRanges here */ }
    }
    return new InputEvent(type, init);
  };

  const fill = (ref, text, replacing, secret) => {
    const target = elementFor(ref);
    if (!target.element) return target.found;
    const el = target.element;
    const kind = fillKind(el);
    if (kind === 'file') return { status: 'file' };
    if (kind === 'not-text') return { status: 'not-text', role: reader.roleOf(el) };
    if (disabledAt(el)) return { status: 'disabled' };
    if (reader.isReadOnly(el)) return { status: 'read-only' };
    const wanted = String(text);
    const role = reader.roleOf(el);

    if (kind === 'editable') {
      // The text replaces (or follows) the ref's own contents; the focus and the input events go to its editing host,
      // which is the ref itself unless the ref is a child inside an editor.
      const host = editingHost(el);
      if (deepActive(el.ownerDocument) !== host) host.focus({ preventScroll: true });
      const range = el.ownerDocument.createRange();
      range.selectNodeContents(el);
      if (!replacing) range.collapse(false);
      const selection = viewOf(el).getSelection();
      selection.removeAllRanges();
      selection.addRange(range);
      const inputType = wanted || !replacing ? 'insertText' : 'deleteContent';
      const data = inputType === 'insertText' ? wanted : null;
      let ranges = null;
      try {
        ranges = [new StaticRange({ startContainer: range.startContainer, startOffset: range.startOffset,
                                    endContainer: range.endContainer, endOffset: range.endOffset })];
      } catch (error) { ranges = null; }
      if (!host.dispatchEvent(inputEvent('beforeinput', inputType, data, true, ranges))) return { status: 'cancelled' };
      range.deleteContents();
      if (wanted) {
        const node = el.ownerDocument.createTextNode(wanted);
        range.insertNode(node);
        range.setStartAfter(node);
        range.collapse(true);
        selection.removeAllRanges();
        selection.addRange(range);
      }
      host.dispatchEvent(inputEvent('input', inputType, data, false));
      return { status: 'ok', kind, role, typed: graphemes(wanted).length, wanted: graphemes(wanted).length, cut: 0, adjusted: false };
    }

    // A text field or text area.
    const isTextArea = el.localName === 'textarea';
    const type = isTextArea ? 'textarea' : el.type;
    const current = el.value;
    let insert = wanted;
    let adjusted = false;
    if (!isTextArea && VALUE_TYPES.has(type)) {
      // A fixed-form value is taken whole or not at all (a date field cannot hold half a date).
      const next = replacing ? wanted : current + wanted;
      const kept = sanitized(el, next);
      if (type === 'color' ? kept.toLowerCase() !== next.toLowerCase() : kept !== next) return { status: 'rejected-value', type };
    } else if (!isTextArea) {
      // A single-line field drops line breaks (and an email or URL field trims), as it does for pasted text.
      const next = replacing ? wanted : current + wanted;
      const kept = sanitized(el, next);
      if (kept !== next) {
        if (type === 'number' || (!replacing && !kept.startsWith(current))) return { status: 'rejected-value', type };
        adjusted = true;
        insert = replacing ? kept : kept.slice(current.length);
      }
    }
    const insertCount = graphemes(insert).length;
    let cut = 0;
    if ((isTextArea || MAXLENGTH_TYPES.has(type)) && el.maxLength >= 0) {
      const room = Math.max(0, el.maxLength - (replacing ? 0 : graphemes(current).length));
      if (insertCount > room) {
        if (secret) return { status: 'too-long' };
        cut = insertCount - room;
        insert = graphemes(insert).slice(0, room).join('');
      }
    }
    if (deepActive(el.ownerDocument) !== el) el.focus({ preventScroll: true });
    if (replacing && typeof el.select === 'function') el.select();
    const inputType = insert || !replacing ? 'insertText' : 'deleteContent';
    const data = inputType === 'insertText' ? insert : null;
    if (!el.dispatchEvent(inputEvent('beforeinput', inputType, data, true))) return { status: 'cancelled' };
    const next = replacing ? insert : current + insert;
    const proto = isTextArea ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
    Object.getOwnPropertyDescriptor(proto, 'value').set.call(el, next);
    try { el.setSelectionRange(next.length, next.length); } catch (error) { /* number, email and value fields have no caret */ }
    el.dispatchEvent(inputEvent('input', inputType, data, false));
    el.dispatchEvent(new Event('change', { bubbles: true }));
    return { status: 'ok', kind, role, typed: graphemes(insert).length, wanted: graphemes(wanted).length, cut, adjusted };
  };

  // MARK: Select

  const select = (ref, wanted) => {
    const target = elementFor(ref);
    if (!target.element) return target.found;
    const el = target.element;
    if (el.localName !== 'select') return { status: 'not-select' };
    if (disabledAt(el)) return { status: 'disabled' };
    const options = Array.from(el.options);
    const want = String(wanted);
    const byValue = options.find(o => o.value === want);
    const byLabel = options.find(o => o.label.trim() === want.trim());
    const match = byValue || byLabel;
    if (!match) return { status: 'no-option' };
    if (match.disabled || (match.parentElement && match.parentElement.localName === 'optgroup' && match.parentElement.disabled)) {
      return { status: 'option-disabled' };
    }
    if (deepActive(el.ownerDocument) !== el) el.focus({ preventScroll: true });
    if (el.multiple) for (const option of options) option.selected = option === match;
    else match.selected = true;
    el.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
    el.dispatchEvent(new Event('change', { bubbles: true }));
    // How the text matched (ofs-vhe.19): an option's label (also when its value is its label), else its value, noting when
    // another option is labelled with the text.
    const by = !byValue || byValue.label.trim() === want.trim() ? 'label' : byLabel ? 'value over label' : 'value';
    return { status: 'ok', index: options.indexOf(match), count: options.length, by };
  };

  // MARK: Scroll

  const canScroll = (el, dx, dy) => {
    const style = viewOf(el).getComputedStyle(el);
    const scrolls = value => value === 'auto' || value === 'scroll' || value === 'overlay';
    const vertical = dy !== 0 && scrolls(style.overflowY) && el.scrollHeight > el.clientHeight
      && (dy > 0 ? el.scrollTop + el.clientHeight < el.scrollHeight - 1 : el.scrollTop > 0);
    const horizontal = dx !== 0 && scrolls(style.overflowX) && el.scrollWidth > el.clientWidth
      && (dx > 0 ? el.scrollLeft + el.clientWidth < el.scrollWidth - 1 : el.scrollLeft > 0);
    return vertical || horizontal;
  };

  /** Scrolls the nearest area at or above the start (the ref's element, or the hit at the point) that can move by
   *  (dx, dy), else the frame's document. */
  const scroll = (ref, x, y, dx, dy) => {
    let start = null;
    if (ref !== null && ref !== undefined) {
      const target = elementFor(ref);
      if (!target.element) return target.found;
      start = target.element;
    } else {
      const checked = checkedHit(null, x, y);
      if (!checked.hit) return checked;
      start = checked.hit;
    }
    const doc = start.ownerDocument;
    const root = doc.scrollingElement || doc.documentElement;
    let area = null;
    for (let n = start, depth = 0; isElement(n) && depth < 4096; n = up(n), depth++) {
      if (n === root || n === doc.body) break;
      if (canScroll(n, dx, dy)) { area = n; break; }
    }
    const scroller = area || root;
    const before = [scroller.scrollLeft, scroller.scrollTop];
    if (area) area.scrollBy({ left: dx, top: dy, behavior: 'instant' });
    else viewOf(start).scrollBy({ left: dx, top: dy, behavior: 'instant' });
    const after = [scroller.scrollLeft, scroller.scrollTop];
    return { status: 'ok', area: area ? 'element' : 'document', moved: Math.abs(after[0] - before[0]) + Math.abs(after[1] - before[1]) };
  };

  const api = {
    version: VERSION,
    /** A click at (x, y) of this frame's viewport on the ref's element (null: whatever is hit there). */
    click: (ref, x, y) => pointerAction('click', ref, x, y),
    /** A hover at (x, y): the over, enter and move part of a click. */
    hover: (ref, x, y) => pointerAction('hover', ref, x, y),
    fill,
    select,
    scroll,
  };
  Object.defineProperty(globalThis, 'offstageScriptInput', { value: Object.freeze(api), configurable: true, enumerable: false, writable: false });
  return VERSION;
})();
