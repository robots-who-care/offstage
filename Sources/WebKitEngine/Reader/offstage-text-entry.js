// offstage-text-entry.js: text entry's private-world half (ofs-vhe.11; docs/architecture.md, "Text entry").
//
// It runs only in Offstage's agent world, next to the reader script (offstage-reader.js), whose refs and predicates it uses
// (typingKind, editingHostOf, isDisabled, isReadOnly). Page script cannot see it or reach the constructors, prototypes and
// value getters it calls (each world has its own), so a page that replaces `value`, `focus`, `execCommand` or
// `querySelectorAll` in its own world changes nothing here. Both input routes call it:
//   - judge: what the target is (a field that takes text, a one-time-code field, one box of a one-time-code group), its
//     maxlength and its value now;
//   - eraseStep: one step of emptying fields by key, for a page that undoes the editing command's deletion (the caller
//     presses Backspace after each step);
//   - begin, focusState, end: the focus and caret for typing per key, where the focus is before each key (no key is sent
//     once it has left the target field or its group), and the key guard, which cancels any of Offstage's keys that reaches
//     another element anyway (the page moved the focus between the check and the key, or in its keydown handler);
//   - clear: empties fields with WebKit's editing command `delete` after selecting their contents (trusted beforeinput and
//     input of type deleteContentBackward; no paste and no pasteboard);
//   - paste: the script route's paste-style entry, WebKit's editing command `insertText` at the focused field (trusted
//     beforeinput and input of type insertText);
//   - verify: reads the value back after the page's own handlers have had two turns, and compares it with what the fill
//     should have produced.
//
// A field the page replaces with a copy of itself as it is typed into (a framework that renders the input again on each
// key) is followed (ofs-03s): once a field this script has looked up is out of the document, the focused element takes its
// place when it is the page's copy of it (`isSuccessor`: the same tag, type, id and name, at least one of the two set, in the
// same document, taking text), for the focus check, the key guard and the read-back. Anything else that takes the focus is
// still another element: no key goes to it, and the guard cancels any that does.
//
// The text of a fill arrives as a call argument only. For a secret, nothing here returns, logs or stores it, or any value
// read back: `verify` answers only whether the value matches.
//
// Fields a secret went into (ofs-57v.5): `judge` adds the target (and a one-time-code group's boxes) to the document's
// `offstageSecretFields` registry (offstage-reader.js) before any of the secret is sent, and `verify` marks a field that
// holds a value afterward as autofilled and obscured, WebKit's own marking (public on macOS 27: the
// `autofillScriptingEnabled` switch of this world exposes `autofilled` and `autofilledAndObscured`; where they are
// missing only the registry marks it). Obscured, a text field draws its value as discs, as a password field does, and
// WebKit's text extraction leaves an autofilled field's text out. An ordinary fill into a field that still holds a
// filled secret is answered as a secret fill is: `judge` returns no old value for it (`held`), `verify` only whether
// the value matches; when such a fill replaces the value and matches, the field leaves the registry and loses the mark.
// An empty fill into one box of a one-time-code group whose boxes hold a filled secret clears the whole group (ofs-5uz.12):
// clearing one box alone would leave the rest of the code in the others, and the page fill-locked.
//
// A one-time code's fill (ofs-m0j) also finds a group whose boxes carry no maxlength, because the page's own script keeps one
// character per box (`codeGroupOf`): the same adjacency, boxes that are narrow for their font, and exactly as many of them
// as the code has characters. Such a group is remembered for the document, so an empty fill into any of its boxes clears
// all of them afterward.
(() => {
  'use strict';
  const VERSION = 5;
  const installed = globalThis.offstageTextEntry;
  if (installed && installed.version === VERSION) return VERSION;
  const reader = globalThis.offstageReader;
  if (!reader || typeof reader.typingKind !== 'function' || typeof reader.editingHostOf !== 'function') {
    throw new Error('offstage-text-entry: the reader script is missing');
  }
  const secretFields = globalThis.offstageSecretFields;
  if (!secretFields || typeof secretFields.holds !== 'function') throw new Error('offstage-text-entry: the secret field registry is missing');

  /** Input types a one-time-code box can be. */
  const BOX_TYPES = new Set(['text', 'tel', 'number', 'password', 'search']);
  /** The inputmode values that make a size-1 input a box (with no maxlength 1). */
  const BOX_INPUTMODES = new Set(['numeric', 'text']);
  /** The fewest adjacent boxes that make a group, and how far up the tree to look for them. */
  const GROUP_MINIMUM = 4;
  const GROUP_LEVELS = 4;
  /** A box of a code whose page keeps one character per box by script, with no maxlength (ofs-m0j): at most this many times
   *  its font size wide, and at most CODE_BOX_WIDTH CSS pixels; the boxes of one code differ in width by at most
   *  CODE_BOX_SPREAD pixels. */
  const CODE_BOX_EMS = 4;
  const CODE_BOX_WIDTH = 96;
  const CODE_BOX_SPREAD = 4;
  /** Inputs that take a value in a fixed form: never typed as keys, never a box. */
  const FIXED_TYPES = new Set(['date', 'datetime-local', 'month', 'week', 'time', 'color', 'range']);
  /** Inputs whose maxlength the browser applies to typing (and a text area). */
  const MAXLENGTH_TYPES = new Set(['text', 'search', 'email', 'url', 'tel', 'password']);
  /** The most characters of a value read back that a reply carries. */
  const SHOWN_LIMIT = 1000;

  const segmenter = typeof Intl !== 'undefined' && Intl.Segmenter ? new Intl.Segmenter(undefined, { granularity: 'grapheme' }) : null;
  const graphemes = text => (segmenter ? Array.from(segmenter.segment(text), part => part.segment) : Array.from(text));
  const viewOf = el => (el.ownerDocument && el.ownerDocument.defaultView) || window;

  /** The ref's element, or its stale state. */
  const lookup = ref => {
    const found = reader.resolve([ref])[0];
    if (found.status !== 'ok') return { found };
    return { element: reader.element({ ref }) };
  };

  /** The focused element of `doc`, through shadow roots. */
  const deepActive = doc => {
    let active = doc.activeElement;
    while (active && active.shadowRoot && active.shadowRoot.activeElement) active = active.shadowRoot.activeElement;
    return active;
  };

  /**
   * Whether `candidate` is the page's copy of `original`, which the page took out of the document: the same tag (and type
   * for an input), the same id and name with at least one of them set, connected in the same document, taking text the same
   * way, and neither disabled nor read-only. A password field the page turns into a text field is not its copy.
   */
  const isSuccessor = (original, candidate) => {
    if (!original || !candidate || original === candidate || original.isConnected || !candidate.isConnected) return false;
    if (candidate.ownerDocument !== original.ownerDocument || candidate.localName !== original.localName) return false;
    if (candidate.localName === 'input' && candidate.type !== original.type) return false;
    const id = original.id || '';
    const name = original.getAttribute('name') || '';
    if (!id && !name) return false;
    if ((candidate.id || '') !== id || (candidate.getAttribute('name') || '') !== name) return false;
    return kindOf(candidate) === kindOf(original) && !reader.isDisabled(candidate) && !reader.isReadOnly(candidate);
  };

  /** The element each ref was last found as, the page's copy once it replaced the field; at most FOLLOW_LIMIT refs, held
   *  weakly so a field the page dropped is not kept alive. */
  const FOLLOW_LIMIT = 64;
  const followed = new Map();
  const remember = (ref, el) => {
    followed.delete(ref);
    followed.set(ref, new WeakRef(el));
    while (followed.size > FOLLOW_LIMIT) followed.delete(followed.keys().next().value);
  };
  const remembered = ref => (followed.has(ref) ? followed.get(ref).deref() : undefined);

  /** As `lookup`, following a field the page replaced with its copy: the copy it was followed to before, or the focused
   *  element when that is the copy of the element the ref was last found as. A document that changed is never followed. */
  const lookupFollowing = ref => {
    const target = lookup(ref);
    if (target.element) {
      remember(ref, target.element);
      return target;
    }
    if (target.found.reason === 'document') return target;
    const known = remembered(ref);
    if (known && known.isConnected) return { element: known, followed: true };
    const active = deepActive(document);
    if (isSuccessor(known, active)) {
      remember(ref, active);
      return { element: active, followed: true };
    }
    return target;
  };

  /** 'value' (an input or text area that takes typed text), 'fixed' (a date, time, color or range input), 'editable'
   *  (editable content), 'file', or 'not-text'. */
  const kindOf = el => {
    const kind = reader.typingKind(el);
    if (kind === 'value') return el.localName === 'input' && FIXED_TYPES.has(el.type) ? 'fixed' : 'value';
    if (kind === 'editable' || kind === 'file') return kind;
    return 'not-text';
  };

  /** The text of editable content as a person reads it: no-break spaces as spaces, line breaks as \n, no final break. */
  const normalizeText = text => String(text).replace(/\u00A0/g, ' ').replace(/\r\n?/g, '\n').replace(/\n$/, '');

  /** The field's value now: an input's or text area's value, editable content's text. */
  const valueOf = el => {
    const kind = kindOf(el);
    if (kind === 'editable') return normalizeText(el.innerText);
    return typeof el.value === 'string' ? el.value : '';
  };

  /** The maxlength the browser applies to typing into `el`, or -1. */
  const maxLengthOf = el => {
    const applies = el.localName === 'textarea' || (el.localName === 'input' && MAXLENGTH_TYPES.has(el.type));
    return applies && el.maxLength >= 0 ? el.maxLength : -1;
  };

  const rendered = el => el.getClientRects().length > 0 && viewOf(el).getComputedStyle(el).visibility !== 'hidden';

  /** A one-time-code box: a rendered input of a text type that takes one character (maxlength 1, or size 1 with a numeric
   *  or text inputmode). */
  const isBox = el => {
    if (!el || el.localName !== 'input' || !BOX_TYPES.has(el.type)) return false;
    const inputmode = (el.getAttribute('inputmode') || '').trim().toLowerCase();
    const single = el.maxLength === 1 || (el.getAttribute('size') === '1' && BOX_INPUTMODES.has(inputmode));
    return single && rendered(el);
  };

  /** Whether `el` takes text at all, for the list of fields around a box. */
  const takesText = el => {
    const kind = kindOf(el);
    return (kind === 'value' || kind === 'fixed' || kind === 'editable') && (kind !== 'editable' || reader.editingHostOf(el) === el);
  };

  /** A box of a code whose page keeps one character per box by script (ofs-m0j): a rendered input of a box type with no
   *  maxlength, or one of 1 or 2, narrow for its font (CODE_BOX_EMS) and at most CODE_BOX_WIDTH pixels wide. */
  const isCodeBox = el => {
    if (!el || el.localName !== 'input' || !BOX_TYPES.has(el.type) || !rendered(el)) return false;
    if (el.maxLength === 0 || el.maxLength > 2) return false;
    const width = el.getBoundingClientRect().width;
    const font = parseFloat(viewOf(el).getComputedStyle(el).fontSize) || 16;
    return width > 0 && width <= Math.min(CODE_BOX_WIDTH, CODE_BOX_EMS * font);
  };

  /**
   * The run of adjacent boxes (`boxTest`) around `target`, in document order, or null. Adjacency: the fields that take text
   * inside a container (an input, a text area, a fixed-form input or an editing host, rendered), in document order, and the
   * run of consecutive boxes around the target among them, all owned by the target's form (or none). Other elements between
   * boxes (a dash, a wrapper) do not break a run; another field does. The container starts at the target's parent and climbs
   * at most GROUP_LEVELS levels, stopping at a form or the body, until the run has GROUP_MINIMUM boxes: so boxes each wrapped
   * in their own element are found together, and a lone box, or three, is no group.
   */
  const runOf = (target, boxTest) => {
    if (!boxTest(target)) return null;
    const form = target.form;
    const sameGroup = el => boxTest(el) && el.form === form;
    let container = target.parentElement;
    for (let level = 0; container && level < GROUP_LEVELS; level++, container = container.parentElement) {
      const fields = Array.from(container.querySelectorAll('input, textarea, [contenteditable]')).filter(el => takesText(el) && rendered(el));
      const at = fields.indexOf(target);
      if (at >= 0) {
        let start = at;
        let end = at;
        while (start > 0 && sameGroup(fields[start - 1])) start -= 1;
        while (end < fields.length - 1 && sameGroup(fields[end + 1])) end += 1;
        if (end - start + 1 >= GROUP_MINIMUM) return fields.slice(start, end + 1);
      }
      if (container.localName === 'form' || container === container.ownerDocument.body) break;
    }
    return null;
  };

  /** The one-time-code group `target` is a box of (single-character boxes, `isBox`), in document order, or null. */
  const groupOf = target => runOf(target, isBox);

  /**
   * For a one-time code of `length` characters (ofs-m0j): the group of boxes with no maxlength `target` is one of, or null.
   * The run of adjacent code boxes (`isCodeBox`) around it must have exactly `length` boxes of about one width
   * (CODE_BOX_SPREAD), so a row of ordinary short fields, or a code split in fewer or more parts than it has characters, is no
   * group.
   */
  const codeGroupOf = (target, length) => {
    const run = runOf(target, isCodeBox);
    if (!run || run.length !== length) return null;
    const widths = run.map(el => el.getBoundingClientRect().width);
    return Math.max(...widths) - Math.min(...widths) <= CODE_BOX_SPREAD ? run : null;
  };

  /** The code groups found by `codeGroupOf` in this document, by each of their boxes, for clearing them afterward. */
  const codeGroups = new WeakMap();
  const rememberCodeGroup = group => { for (const box of group) codeGroups.set(box, group); };
  /** The remembered code group `target` is a box of, when all of its boxes are still in the document; else null. */
  const rememberedCodeGroup = target => {
    const group = codeGroups.get(target);
    return group && group.every(box => box.isConnected) ? group : null;
  };

  const tokens = value => String(value || '').trim().toLowerCase().split(/\s+/).filter(Boolean);

  /**
   * What the ref's element is, for the fill: `{status: 'ok', kind, tag, maxLength, old, oldLength, oneTimeCode, held,
   * group?}` or its stale state. `old` is the value now (page text), empty when the field (or a box of its group) still
   * holds a filled secret (`held`); `group` (`{refs, index, count}`, the boxes' script refs in order) only when replacing
   * with a text of at least two characters, or when an ordinary fill empties a box of a group that holds a filled secret
   * (the whole group is cleared). With `code` (a one-time code's fill, ofs-m0j), a group of boxes with no maxlength counts
   * too when it has as many boxes as the code has characters (`codeGroupOf`), and is remembered for clearing. With
   * `secret`, the field and its group's boxes join the secret field registry here, before anything is sent.
   */
  const judge = (ref, length, replacing, secret, code) => {
    const target = lookup(ref);
    if (!target.element) return target.found;
    const el = target.element;
    remember(ref, el);
    const kind = kindOf(el);
    let group = replacing && length >= 2 ? groupOf(el) : null;
    if (!group && replacing && code && length >= GROUP_MINIMUM) {
      group = codeGroupOf(el, length);
      if (group) rememberCodeGroup(group);
    }
    if (!group && replacing && length === 0 && !secret) {
      const boxes = groupOf(el) || rememberedCodeGroup(el);
      if (boxes && boxes.some(box => secretFields.holds(box))) group = boxes;
    }
    const held = secretFields.holds(el) || (group ? group.some(box => secretFields.holds(box)) : false);
    const value = kind === 'value' || kind === 'fixed' || kind === 'editable' ? valueOf(el) : '';
    const out = {
      status: 'ok', kind, tag: el.localName, role: reader.roleOf(el), maxLength: maxLengthOf(el), old: held ? '' : value,
      oldLength: graphemes(value).length,
      oneTimeCode: el.localName === 'input' && tokens(el.getAttribute('autocomplete')).includes('one-time-code'),
      disabled: reader.isDisabled(el), readOnly: reader.isReadOnly(el), held,
    };
    if (group) out.group = { refs: group.map(box => reader.refFor(box)), index: group.indexOf(el), count: group.length };
    if (secret) for (const field of group || [el]) secretFields.add(field);
    return out;
  };

  /** Marks a field that holds a secret as WebKit marks an autofilled one, obscured, where this world has the properties. */
  const markFilled = el => {
    if (el.localName !== 'input' || !('autofilledAndObscured' in el)) return;
    try {
      el.autofilled = true;
      el.autofilledAndObscured = true;
    } catch (error) { /* a WebKit without the setters: the registry alone marks it */ }
  };

  /** Takes WebKit's autofill mark off a field that no longer holds a filled secret. */
  const unmarkFilled = el => {
    if (el.localName !== 'input' || !('autofilled' in el)) return;
    try {
      el.autofilledAndObscured = false;
      el.autofilled = false;
    } catch (error) { /* as above */ }
  };

  /** Focuses `el` (its editing host for editable content) from this world, with no click, and places the caret: 'end' after
   *  its contents, 'all' selecting them. False when the focus did not land on it (a page handler moved it). */
  const focusField = (el, caret) => {
    const host = reader.editingHostOf(el) || el;
    const doc = el.ownerDocument;
    if (deepActive(doc) !== host) host.focus({ preventScroll: true });
    if (deepActive(doc) !== host) return false;
    if (el.localName === 'input' || el.localName === 'textarea') {
      try {
        if (caret === 'all') el.select();
        else if (caret === 'end') el.setSelectionRange(el.value.length, el.value.length);
      } catch (error) { /* number and email fields have no caret */ }
    } else if (caret === 'all' || caret === 'end') {
      const range = doc.createRange();
      range.selectNodeContents(el);
      if (caret === 'end') range.collapse(false);
      const selection = viewOf(el).getSelection();
      selection.removeAllRanges();
      selection.addRange(range);
    }
    return true;
  };

  /** `{status: 'ok', focused}` after focusing the ref's element with the caret at `caret`, or its stale state. */
  const focus = (ref, caret) => {
    const target = lookupFollowing(ref);
    if (!target.element) return target.found;
    return { status: 'ok', focused: focusField(target.element, caret) };
  };

  /**
   * The key guard, on while Offstage types per key into a field or group (`begin` to `end`). In this frame, a trusted
   * keydown, keypress, keyup or beforeinput whose target is not the field (a box of the group, their editing host, or a
   * shadow host holding them) is canceled and stopped: a key the page takes the focus from as it is sent types nothing in
   * another element, whether the page moved the focus between Offstage's focus check and the key, or in its own keydown
   * handler (WebKit then sends the character to the new focus). Its listeners are on the window, in the capture phase, so they
   * run before the page's listeners on the document and the elements; page listeners added to the window earlier still see
   * the event first (and only a page that stops it there, on purpose, could keep the guard from seeing it). Per-key entry
   * runs only in the main frame, and WebKit's key press goes to the main frame's document whatever has the focus (measured),
   * so every key of the entry passes here: a focus moved into a frame leaves the main document's focus on the frame or the
   * body, which the guard cancels, and a keydown handler that moves the focus into a frame makes WebKit send that key no
   * further. Only trusted events are touched, and the hidden view gets no trusted input but Offstage's own. The guard lapses
   * by itself GUARD_TTL ms after the last focus check, so an entry that never ends it cannot leave it behind.
   */
  const GUARD_TTL = 3000;
  const GUARD_TYPES = ['keydown', 'keypress', 'keyup', 'beforeinput'];
  let keyGuard = null;

  /** Ends the key guard; the number of keys it canceled. */
  const stopGuard = () => {
    const guard = keyGuard;
    if (!guard) return 0;
    keyGuard = null;
    for (const type of GUARD_TYPES) guard.view.removeEventListener(type, guard.handler, true);
    return guard.stopped;
  };

  const startGuard = (elements, refs) => {
    stopGuard();
    const allowed = [];
    const allow = el => {
      allowed.push(el);
      const host = reader.editingHostOf(el);
      if (host) allowed.push(host);
      for (let root = el.getRootNode(); root && root.host; root = root.host.getRootNode()) allowed.push(root.host);
    };
    const current = elements.slice();
    for (const el of current) allow(el);
    /** The page's copy of one of the entry's fields, which the page took out of the document: now that field. */
    const adopt = target => {
      const index = current.findIndex(el => isSuccessor(el, target));
      if (index < 0) return false;
      current[index] = target;
      remember(refs[index], target);
      allow(target);
      return true;
    };
    const guard = { view: viewOf(elements[0]), stopped: 0, keyStopped: false, until: performance.now() + GUARD_TTL };
    guard.handler = event => {
      if (keyGuard !== guard) return;
      if (performance.now() > guard.until) { stopGuard(); return; }
      if (!event.isTrusted) return;
      const target = event.composedPath()[0] || event.target;
      const ok = allowed.includes(target) || adopt(target);
      // One key is a keydown, then keypress and beforeinput at the focus as it is after the keydown, then keyup: count each
      // key once, at the first of its events that is canceled.
      if (event.type === 'keydown') guard.keyStopped = false;
      if (ok) return;
      event.preventDefault();
      event.stopImmediatePropagation();
      if (event.type !== 'keyup' && !guard.keyStopped) {
        guard.keyStopped = true;
        guard.stopped += 1;
      }
    };
    for (const type of GUARD_TYPES) guard.view.addEventListener(type, guard.handler, true);
    keyGuard = guard;
  };

  /** Starts a per-key entry into `refs` (a field, or a group's boxes in order): focuses the first with the caret after its
   *  contents and, when the focus lands there, turns the key guard on for them. `{status: 'ok', focused}` or a stale state. */
  const begin = refs => {
    const elements = [];
    for (const ref of refs) {
      const target = lookupFollowing(ref);
      if (!target.element) return target.found;
      elements.push(target.element);
    }
    if (!focusField(elements[0], 'end')) return { status: 'ok', focused: false };
    startGuard(elements, refs);
    return { status: 'ok', focused: true };
  };

  /** Ends a per-key entry: the key guard off. `{status: 'ok', stopped}`, the keys it canceled. */
  const end = () => ({ status: 'ok', stopped: stopGuard() });

  /** Where the focus is among `refs` (a field, or a group's boxes in order, each followed to the page's copy when the page
   *  replaced it): `{status: 'ok', index, full, canceled}`, index -1 when it is on none of them (or in another frame), `full`
   *  when that element holds as many characters as its maxlength allows (for a group's box, one character), `canceled` the
   *  keys the key guard has canceled so far. */
  const focusState = (refs, group) => {
    if (keyGuard) keyGuard.until = performance.now() + GUARD_TTL;
    const canceled = keyGuard ? keyGuard.stopped : 0;
    const active = deepActive(document);
    for (let index = 0; index < refs.length; index++) {
      const target = lookupFollowing(refs[index]);
      if (!target.element) continue;
      const host = reader.editingHostOf(target.element) || target.element;
      if (active === host) {
        const limit = group ? 1 : maxLengthOf(target.element);
        return { status: 'ok', index, full: limit >= 0 && graphemes(valueOf(target.element)).length >= limit, canceled };
      }
    }
    return { status: 'ok', index: -1, full: false, canceled };
  };

  /** Empties each of `refs` that holds anything: focus, select its contents, WebKit's editing command `delete`. Then
   *  `{status: 'ok', empty, deleted}` (every one reads empty; how many it emptied, 0 when all were empty already, which
   *  sends nothing), or a stale state. Never a paste, never the pasteboard. */
  const clear = refs => {
    const elements = [];
    for (const ref of refs) {
      const target = lookupFollowing(ref);
      if (!target.element) return target.found;
      elements.push(target.element);
    }
    let deleted = 0;
    for (const el of elements) {
      if (valueOf(el) === '') continue;
      if (!focusField(el, 'all')) return { status: 'ok', empty: false, deleted };
      el.ownerDocument.execCommand('delete');
      deleted += 1;
    }
    return { status: 'ok', empty: elements.every(el => valueOf(el) === ''), deleted };
  };

  /**
   * One step of emptying `refs` by key (ofs-m0j), for fields whose page undoes WebKit's editing command `delete` (a
   * controlled component that takes a digit's removal only from a Backspace key): the last of them that holds anything is
   * focused from this world with the caret after its contents, and the key guard is on for all of them (`first` starts
   * it), so the Backspace the caller presses next reaches only these fields. `{status: 'ok', index, focused}`, index -1
   * when every one is empty (the guard is then left to the caller's `end`), or a stale state.
   */
  const eraseStep = (refs, first) => {
    const elements = [];
    for (const ref of refs) {
      const target = lookupFollowing(ref);
      if (!target.element) return target.found;
      elements.push(target.element);
    }
    let index = elements.length - 1;
    while (index >= 0 && valueOf(elements[index]) === '') index -= 1;
    if (index < 0) return { status: 'ok', index: -1, focused: false };
    if (first || !keyGuard) startGuard(elements, refs);
    else keyGuard.until = performance.now() + GUARD_TTL;
    return { status: 'ok', index, focused: focusField(elements[index], 'end') };
  };

  /**
   * The script route's paste-style entry: the field focused from this world (its editing host for editable content), its
   * contents selected (replacing) or the caret after them (appending), then WebKit's editing command `insertText` with the
   * whole text (`delete` for an empty replacement). WebKit fires trusted beforeinput and input of type insertText and applies
   * maxlength itself. `{status: 'ok', kind, canceled}` (`canceled`: the page canceled the beforeinput, so any change is
   * the page's own), `{status: 'focus-moved'}` (nothing typed), a refusal before anything is typed (`not-text`, `file`,
   * `fixed`, `disabled`, `read-only`, `too-long` for a secret maxlength would cut), or a stale state.
   */
  const paste = (ref, text, replacing, secret) => {
    const target = lookup(ref);
    if (!target.element) return target.found;
    const el = target.element;
    const kind = kindOf(el);
    if (kind !== 'value' && kind !== 'editable') return { status: kind };
    if (reader.isDisabled(el)) return { status: 'disabled' };
    if (reader.isReadOnly(el)) return { status: 'read-only' };
    const wanted = String(text);
    const max = maxLengthOf(el);
    if (secret && max >= 0 && graphemes(wanted).length > Math.max(0, max - (replacing ? 0 : graphemes(el.value).length))) {
      return { status: 'too-long' };
    }
    if (!focusField(el, replacing ? 'all' : 'end')) return { status: 'focus-moved' };
    const view = viewOf(el);
    let canceled = false;
    // On the window, bubbling: after the page's own listeners on the field have run.
    const watch = event => { if (event.defaultPrevented) canceled = true; };
    view.addEventListener('beforeinput', watch);
    try {
      if (wanted !== '') el.ownerDocument.execCommand('insertText', false, wanted);
      else if (replacing && valueOf(el) !== '') el.ownerDocument.execCommand('delete');
    } finally {
      view.removeEventListener('beforeinput', watch);
    }
    return { status: 'ok', kind, canceled };
  };

  const turn = () => new Promise(resolve => setTimeout(resolve, 0));

  /**
   * The value read back after the page's handlers have had two turns (a mask or a framework's re-render), compared with what
   * the fill should have produced: `text` when replacing, `old` followed by `text` when appending; editable content compared
   * as a person reads it, a text area with its line breaks as \n. A group's value is its boxes' values joined. A promise of
   * `{status: 'ok', match}`, plus for an ordinary fill (`secret` false) `shown` (cut to SHOWN_LIMIT characters), `shownLength`
   * and `expectedLength`; or a stale state. For a secret only `match` leaves this function. `mark`: 'remember' after a
   * secret fill (each field that holds a value is marked autofilled and obscured, and stays in the registry, match or not),
   * 'forget' after an ordinary fill that replaced a held field's value (on a match the fields leave the registry and the
   * mark), anything else nothing.
   */
  const verify = async (refs, old, text, replacing, secret, mark) => {
    await turn();
    await turn();
    const elements = [];
    for (const ref of refs) {
      const target = lookupFollowing(ref);
      if (!target.element) return target.found;
      elements.push(target.element);
    }
    const first = elements[0];
    const editable = kindOf(first) === 'editable';
    const normalize = value => (editable ? normalizeText(value) : first.localName === 'textarea' ? String(value).replace(/\r\n?/g, '\n') : String(value));
    const shown = elements.length > 1 ? elements.map(el => (typeof el.value === 'string' ? el.value : '')).join('') : valueOf(first);
    const expected = replacing ? String(text) : String(old) + String(text);
    const match = normalize(shown) === normalize(expected);
    if (mark === 'remember') {
      for (const el of elements) {
        secretFields.add(el);
        if (valueOf(el) !== '') markFilled(el);
      }
    } else if (mark === 'forget' && match) {
      for (const el of elements) {
        secretFields.forget(el);
        unmarkFilled(el);
      }
    }
    if (secret) return { status: 'ok', match };
    const parts = graphemes(shown);
    return { status: 'ok', match, shown: parts.length > SHOWN_LIMIT ? parts.slice(0, SHOWN_LIMIT).join('') : shown,
             shownLength: parts.length, expectedLength: graphemes(normalize(expected)).length };
  };

  /** Focuses the ref's element from this world, for a group whose page did not move the focus on: `{status: 'ok', focused}`. */
  const moveTo = ref => focus(ref, 'end');

  const api = { version: VERSION, judge, focus, begin, focusState, end, clear, eraseStep, paste, verify, moveTo };
  Object.defineProperty(globalThis, 'offstageTextEntry', { value: Object.freeze(api), configurable: true, enumerable: false, writable: false });
  return VERSION;
})();
