// offstage-markdown.js: the read tool's markdown mode (ofs-5uz.5; docs/architecture.md, "Read tool, markdown mode").
// READ-PATH INVARIANT (ofs-vhe.35): the read tool runs this script as a pure read, so ClipboardCapture counts the session
// as a possible writer for only 1 s after it. It must stay free of DOM mutation, focus, scroll and event dispatch; a
// change that adds any of them must make the read count as ClipboardCapture.CallKind.mayAct (see ReadWindowTests).
//
// The user's ruling (docs/decisions.md, "Markdown read mode: a DOM converter in v1"): Markdown is built from the DOM in
// Offstage's private content world, never taken from WebKit's text extraction, whose Markdown failed the bar. One call
// converts one frame (`convert(base)`); FrameTextReader enumerates the frames as text mode does and labels each frame's
// section the same way.
//
// It runs only in the agent world, next to the reader script, whose helpers it uses (childrenOf, roleOf, nameOf). It
// reads the DOM and writes nothing: no attribute, no node, no property on a page object. It is installed lazily by the
// first call into a frame's world, like the DOM reader and the script input dispatcher.
//
// What it follows: innerText. The text, its reading order and its line breaks are innerText's rendered text collection
// steps (HTML, "innerText"), so markdown mode reads what text mode reads, with one difference: it walks the composed
// tree (shadow roots, closed ones included, and slots, as the reader walks them), where WebKit's innerText, which text
// mode reads, does not enter shadow trees. Left out as innerText leaves it out: display:none subtrees, visibility:hidden text (a
// visible descendant still counts), content-visibility:hidden content, a closed <details> past its <summary>, hidden
// inputs and every form control's own value, <script>, <style>, <template>, <noscript> and <head> content, iframes
// (each frame is its own section), and the inside of <svg>, <canvas>, <video>, <audio>, <object> and <embed>. Kept as
// innerText keeps it: aria-hidden, visually hidden, transparent, off-screen and inert content. CSS text-transform is
// applied, as innerText applies it; ::before and ::after content is not, as innerText leaves it out.
//
// What it adds, as Markdown:
//   - ATX headings for h1-h6 and role=heading (aria-level, else 2), one line each, without emphasis inside;
//   - paragraphs and blocks on their own lines, with innerText's line breaks (a blank line around <p>, as innerText);
//   - links as [text](target), the target in its shortest form that resolves to the link's own address against the
//     frame's base (`shortTarget`); a link the page shows with no text (an icon link) as [](target), so no rendered
//     link's target is lost;
//   - lists, nested, as "- " and "1. " items; blockquotes as "> "; <pre> as a fenced block; <code> as inline code;
//     <strong>/<b> as **...** and <em>/<i> as *...*; <hr> as ---;
//   - a small regular table (at most 10 columns and 100 rows, no spans, no nested table, no line break in a cell) as a
//     GFM pipe table; any other table as one line per row, its cells joined by " | ";
//   - an image as its alt text when that is not empty, never its URL.
// `convert`'s options are size trade-offs that only the corpus measurement sets (docs/architecture.md, "Read tool,
// markdown mode"); the read tool leaves them all off.
// Escaping is minimal: a character is escaped only where it would otherwise change what the Markdown means (`escapeText`,
// `escapeLineStart`), so the text stays close to innerText's size.
(() => {
  'use strict';
  const VERSION = 2;
  const installed = globalThis.offstageMarkdown;
  if (installed && installed.version === VERSION) return VERSION;
  const reader = globalThis.offstageReader;
  if (!reader || typeof reader.childrenOf !== 'function' || typeof reader.nameOf !== 'function') {
    throw new Error('offstage-markdown: the reader script is missing');
  }

  // MARK: Limits

  /** Element depth the walk follows; deeper content is left out (a page nested this deep is pathological). */
  const MAX_DEPTH = 1500;
  /** A simple table has at most this many columns and rows, and is then a GFM pipe table. */
  const TABLE_COLUMNS = 10;
  const TABLE_ROWS = 100;
  /** The accessible name an empty link takes as its text with the `names` option, cut to this many characters. */
  const NAME_LENGTH = 200;

  // MARK: Rules

  const SKIPPED = new Set(['script', 'style', 'template', 'noscript', 'head', 'title', 'meta', 'link', 'datalist', 'base']);
  /** Elements whose inside is not the page's text (innerText reads none of it). */
  const OPAQUE = new Set(['input', 'select', 'textarea', 'iframe', 'frame', 'frameset', 'object', 'embed', 'svg', 'canvas',
    'video', 'audio', 'map']);
  const HEADINGS = new Set(['h1', 'h2', 'h3', 'h4', 'h5', 'h6']);
  const LISTS = new Set(['ul', 'ol', 'menu']);
  /** Outer display types innerText counts as block-level (one required line break before and after). */
  const BLOCK_DISPLAYS = new Set(['block', 'list-item', 'flex', 'grid', 'table', 'flow-root', 'table-caption', '-webkit-box',
    'block flow', 'block flex', 'block grid', 'block table', 'block flow-root', 'block flow list-item']);
  /** CSS's document white space (not U+00A0, which `\s` would include). */
  const COLLAPSIBLE = /[ \t\n\r\f]+/g;

  const attr = (el, name) => (el && el.getAttribute ? el.getAttribute(name) : null);
  const norm = text => (text || '').replace(COLLAPSIBLE, ' ').trim();
  const styleOf = el => {
    try { return ((el.ownerDocument && el.ownerDocument.defaultView) || window).getComputedStyle(el); } catch (error) { return null; }
  };
  const isBlockDisplay = display => BLOCK_DISPLAYS.has(display) || display.startsWith('block ');
  /** Rendered at all (no display:none or content-visibility:hidden above it); visibility does not count here. */
  const isRendered = el => (typeof el.checkVisibility === 'function' ? el.checkVisibility() : el.getClientRects().length > 0);

  // MARK: Escaping

  const PUNCTUATION = /[!-/:-@[-`{-~]/;
  const isSpace = c => c === ' ' || c === '\t' || c === '\n';
  const isWordChar = c => c !== undefined && /[\p{L}\p{N}]/u.test(c);
  const ENTITY = /^&(#[0-9]{1,7}|#[xX][0-9a-fA-F]{1,6}|[A-Za-z][A-Za-z0-9]{1,31});/;

  /**
   * Plain text as Markdown text. `before` is the character before it on the line (a space at the start of a line),
   * undefined when unknown. Escaped only where Markdown would read the character as syntax:
   *   - `\` before punctuation (or at the end, where the next text may start with punctuation);
   *   - every backtick (a code span);
   *   - `*` and `~` unless spaces stand on both sides (emphasis and strikethrough need a flanking run);
   *   - `_` at a word's edge (CommonMark has no intraword `_` emphasis);
   *   - `]` before `(` or `[` (an inline or reference link);
   *   - `<` before a letter, `/`, `!` or `?` (an HTML tag or an autolink);
   *   - `&` that starts an entity or character reference.
   * The last three look at the next character, which at the end of `text` is not known yet: the writer decides them
   * there when the next text or markup comes (`Writer.guardJoin`), so text split across nodes cannot form them either.
   */
  const escapeText = (text, before) => {
    let out = '';
    for (let i = 0; i < text.length; i++) {
      const c = text[i];
      const prev = i === 0 ? before : text[i - 1];
      const next = text[i + 1];
      switch (c) {
        case '\\': out += next === undefined || PUNCTUATION.test(next) ? '\\\\' : '\\'; break;
        case '`': out += '\\`'; break;
        case '*': case '~': out += prev !== undefined && isSpace(prev) && next !== undefined && isSpace(next) ? c : '\\' + c; break;
        case '_': out += (prev !== undefined && isSpace(prev) && next !== undefined && isSpace(next))
          || (isWordChar(prev) && isWordChar(next)) ? '_' : '\\_'; break;
        case ']': out += next === '(' || next === '[' ? '\\]' : ']'; break;
        case '<': out += next !== undefined && /[A-Za-z/!?]/.test(next) ? '\\<' : '<'; break;
        case '&': out += ENTITY.test(text.slice(i)) ? '\\&' : '&'; break;
        default: out += c;
      }
    }
    return out;
  };

  /**
   * A line that starts with plain text, escaped where its start would read as a block: an ATX heading, a quote, a
   * list item, a code fence, a thematic break, a setext underline, an HTML block, a link reference definition or a GFM
   * table's delimiter row.
   */
  const escapeLineStart = line => {
    if (/^#{1,6}(\s|$)/.test(line) || /^>/.test(line) || /^\+(\s|$)/.test(line)) return '\\' + line;
    if (/^[-*](\s|$)/.test(line) || /^(`{3,}|~{3,})/.test(line)) return '\\' + line;
    if (/^(?:[-*_][ \t]*){3,}$/.test(line) || /^=+[ \t]*$/.test(line) || /^-+[ \t]*$/.test(line)) return '\\' + line;
    if (/^<[A-Za-z/!?]/.test(line) || /^\[[^\]]*\]:/.test(line)) return '\\' + line;
    if (isDelimiterRow(line)) return '\\' + line;
    const ordered = /^(\d{1,9})([.)])(\s|$)/.exec(line);
    if (ordered) return ordered[1] + '\\' + line.slice(ordered[1].length);
    return line;
  };

  /**
   * A GFM table's delimiter row (`--- | :---:`, `|---|`): cells of hyphens with optional colons between pipes. After a
   * line of cells it would make the two lines a table, so a page's text that reads like one is escaped.
   */
  const isDelimiterRow = line => {
    if (!line.includes('|')) return false;
    let body = line.trim();
    if (body.startsWith('|')) body = body.slice(1);
    if (body.endsWith('|')) body = body.slice(0, -1);
    return body.split('|').every(cell => /^[ \t]*:?-+:?[ \t]*$/.test(cell));
  };

  /**
   * A link target as a link destination: `\` escaped, and parentheses escaped when they do not balance. A target with a
   * space or an angle bracket (possible only outside http and https, such as a mailto: address) goes in `<...>`.
   */
  const escapeTarget = target => {
    // An entity reference in a destination is decoded (CommonMark), so "&amp;" in an address must stay as written.
    const entities = text => text.replace(/&(?=#[0-9]{1,7};|#[xX][0-9a-fA-F]{1,6};|[A-Za-z][A-Za-z0-9]{1,31};)/g, '\\&');
    if (/[\s<>]/.test(target)) return '<' + entities(target.replace(/[\\<>]/g, '\\$&')) + '>';
    let depth = 0;
    let balanced = true;
    for (const c of target) {
      if (c === '(') depth++;
      else if (c === ')' && --depth < 0) { balanced = false; break; }
    }
    if (depth !== 0) balanced = false;
    let out = entities(target.replace(/\\/g, '\\\\'));
    if (!balanced) out = out.replace(/[()]/g, '\\$&');
    return out;
  };

  /** The end of the backtick run of exactly `length` that closes a code span opened before `from`, or -1. */
  const closingRun = (text, from, length) => {
    for (let i = from; i < text.length;) {
      if (text[i] !== '`') { i++; continue; }
      let end = i;
      while (end < text.length && text[end] === '`') end++;
      if (end - i === length) return end;
      i = end;
    }
    return -1;
  };

  /**
   * Escapes the brackets of a link's text unless they pair up, so the text cannot close the link early. As CommonMark
   * counts them: an escaped bracket does not count, nor does one inside a code span (`codeSpan`'s, the only unescaped
   * backticks the writer makes), where a backslash would show and which binds tighter than the link's brackets.
   */
  const balanceBrackets = text => {
    const brackets = [];
    for (let i = 0; i < text.length;) {
      const c = text[i];
      if (c === '\\' && i + 1 < text.length && PUNCTUATION.test(text[i + 1])) { i += 2; continue; }
      if (c === '`') {
        let end = i;
        while (end < text.length && text[end] === '`') end++;
        const close = closingRun(text, end, end - i);
        i = close >= 0 ? close : end;
        continue;
      }
      if (c === '[' || c === ']') brackets.push(i);
      i++;
    }
    let depth = 0;
    let balanced = true;
    for (const at of brackets) {
      if (text[at] === '[') depth++;
      else if (--depth < 0) { balanced = false; break; }
    }
    if (balanced && depth === 0) return text;
    let out = '';
    let last = 0;
    for (const at of brackets) {
      out += text.slice(last, at) + '\\' + text[at];
      last = at + 1;
    }
    return out + text.slice(last);
  };

  // MARK: Link targets

  /**
   * The shortest form of `href` (an absolute URL, as the page resolved it) that resolves back to exactly `href` against
   * `base`: a fragment alone for the same document, a query, a path-relative or root-relative form on the same origin, a
   * protocol-relative form across origins of the same scheme, else the full URL. Every candidate is checked with the URL
   * parser before it is used, so a shorter form never changes where a link goes; without a usable base the URL stays full.
   */
  const makeTargets = baseText => {
    let base = null;
    try { base = baseText ? new URL(baseText) : null; } catch (error) { base = null; }
    const cache = new Map();
    const baseNoFragment = base ? base.href.split('#')[0] : null;
    const resolves = (candidate, href) => {
      try { return new URL(candidate, base).href === href; } catch (error) { return false; }
    };
    /** The path from the base's directory to `to`, or null when they share nothing. */
    const relativePath = (from, to) => {
      const fromParts = from.split('/');
      fromParts.pop();
      const toParts = to.split('/');
      const last = toParts.pop();
      let shared = 0;
      while (shared < fromParts.length && shared < toParts.length && fromParts[shared] === toParts[shared]) shared++;
      if (shared === 0) return null;
      const up = fromParts.length - shared;
      let path = '../'.repeat(up) + toParts.slice(shared).map(part => part + '/').join('') + last;
      if (path === '') path = './';
      else if (up === 0 && /^[^/?#]*:/.test(path)) path = './' + path;
      return path;
    };
    return href => {
      if (!base) return href;
      const known = cache.get(href);
      if (known !== undefined) return known;
      let best = href;
      let url = null;
      try { url = new URL(href); } catch (error) { url = null; }
      if (url) {
        const hashAt = href.indexOf('#');
        const fragment = hashAt >= 0 ? href.slice(hashAt) : '';
        const noFragment = hashAt >= 0 ? href.slice(0, hashAt) : href;
        const candidates = [];
        if (fragment && noFragment === baseNoFragment) candidates.push(fragment);
        if (url.protocol === base.protocol) {
          const prefix = url.protocol + '//';
          if (url.origin === base.origin && url.origin !== 'null' && url.username === base.username && url.password === base.password) {
            const queryAt = noFragment.indexOf('?');
            const query = queryAt >= 0 ? noFragment.slice(queryAt) : '';
            if (query && url.pathname === base.pathname) candidates.push(query + fragment);
            const relative = relativePath(base.pathname, url.pathname);
            if (relative !== null) candidates.push(relative + query + fragment);
            candidates.push(url.pathname + query + fragment);
          }
          if (href.startsWith(prefix)) candidates.push('//' + href.slice(prefix.length));
        }
        for (const candidate of candidates) {
          if (candidate && candidate.length < best.length && resolves(candidate, href)) best = candidate;
        }
      }
      cache.set(href, best);
      return best;
    };
  };

  // MARK: Writer

  /**
   * Builds the Markdown line by line. Content is written lazily: an opening marker (a link's `[`, `**`, a list item's
   * marker, a heading's `## `) is written only before the first content inside it, so an empty element leaves nothing,
   * and a required line break or a collapsible space is resolved only when content follows, as innerText resolves them.
   */
  class Writer {
    constructor(stats, singleLine) {
      this.stats = stats;
      /** A table cell's writer: every line break becomes a space. */
      this.singleLine = singleLine;
      this.lines = [];
      this.text = '';
      this.prefix = '';
      this.marker = '';
      this.startsWithText = false;
      this.breaks = 0;
      this.space = false;
      this.separator = '';
      this.containers = [];
      this.spans = [];
      this.pendingMarker = '';
      this.headingDepth = 0;
      this.lists = [];
    }

    /** A required line break count before the next content (innerText's 1 for a block, 2 for a paragraph). */
    requireBreak(count) {
      if (this.singleLine || this.headingDepth > 0) { this.space = true; return; }
      if (count > this.breaks) this.breaks = count;
    }

    /** A <br>: the next content starts a new line; a second one in a row leaves a blank line. */
    hardBreak() {
      if (this.singleLine || this.headingDepth > 0) { this.space = true; return; }
      if (this.text && this.breaks === 0) this.requireBreak(1);
      else if (this.text || this.lines.length) this.requireBreak(2);
    }

    /**
     * The prefix of a new line: each quote's `> `, each list item's marker on its first line, else its indent. A blank
     * line before a quote's first line is outside it (no `>`), so a quote does not open with an empty quoted line.
     */
    linePrefix(blank) {
      let prefix = '';
      for (const container of this.containers) {
        if (container.kind === 'quote') {
          if (blank && !container.used) break;
          prefix += '> ';
          if (!blank) container.used = true;
        } else if (!blank && !container.used) { prefix += container.marker; container.used = true; }
        else prefix += ' '.repeat(container.marker.length);
      }
      return blank ? prefix.trimEnd() : prefix;
    }

    /** Ends the current line: closes the spans written on it (a link is done; emphasis opens again on the next line). */
    flush() {
      if (!this.text) return;
      for (let i = this.spans.length - 1; i >= 0; i--) this.closeOnLine(this.spans[i]);
      let content = this.text;
      if (this.startsWithText && !this.marker) content = escapeLineStart(content);
      if (this.marker) {
        const closing = /(^|[ \t])(#+)$/.exec(content);
        if (closing) content = content.slice(0, content.length - closing[2].length) + '\\' + closing[2];
      }
      this.lines.push((this.prefix + this.marker + content).trimEnd());
      this.text = '';
      this.marker = '';
      this.startsWithText = false;
      this.separator = '';
    }

    /** Resolves pending breaks and spaces, then opens the spans that wait for content. */
    prepare(kind) {
      if (this.breaks > 0) {
        if (this.text) this.flush();
        if (this.lines.length) {
          for (let i = 1; i < this.breaks; i++) if (this.lines[this.lines.length - 1] !== '') this.lines.push(this.linePrefix(true));
        }
        this.breaks = 0;
        this.space = false;
        this.separator = '';
      }
      if (this.text) {
        if (this.separator) this.text += this.separator;
        else if (this.space) this.text += ' ';
      }
      this.space = false;
      this.separator = '';
      if (!this.text) {
        this.prefix = this.linePrefix(false);
        this.marker = this.pendingMarker;
        this.pendingMarker = '';
        this.startsWithText = kind === 'text';
      }
      for (const span of this.spans) {
        if (span.written || span.done) continue;
        if (span.kind === 'link') {
          this.guardJoin('[');
          span.start = this.text.length;
          this.text += '[';
        } else {
          this.guardJoin(span.mark);
          this.text += span.mark;
        }
        span.written = true;
        this.startsWithText = false;
      }
    }

    /** Collapsible or preserved text from a text node. */
    writeText(raw, preserve) {
      if (!raw) return;
      if (preserve === 'pre') {
        const parts = raw.split('\n');
        parts.forEach((part, index) => {
          if (index > 0) this.hardBreak();
          // Leading spaces at the start of a line would read as an indented code block.
          const text = !this.text || this.breaks ? part.replace(/^[ \t]+/, '') : part;
          if (text) this.writeContent(text.replace(/\t/g, '    '));
        });
        return;
      }
      if (preserve === 'pre-line') {
        raw.split('\n').forEach((part, index) => {
          if (index > 0) this.hardBreak();
          this.writeCollapsed(part);
        });
        return;
      }
      this.writeCollapsed(raw);
    }

    writeCollapsed(raw) {
      const text = raw.replace(COLLAPSIBLE, ' ');
      if (text === ' ' || text === '') { if (text) this.space = true; return; }
      if (text.startsWith(' ')) this.space = true;
      const body = text.trim();
      this.writeContent(body);
      if (text.endsWith(' ')) this.space = true;
    }

    writeContent(text) {
      this.prepare('text');
      const escaped = escapeText(text, this.text ? this.text[this.text.length - 1] : ' ');
      this.guardJoin(escaped);
      this.text += escaped;
    }

    /** Markdown written as it is (inline code, a fallback link). */
    writeMarkup(markup) {
      if (!markup) return;
      this.prepare('markup');
      this.guardJoin(markup);
      this.text += markup;
    }

    /**
     * Before `next` is added to the line: escapes the end of the line's text where `next` would join it into syntax,
     * which `escapeText` cannot see at the end of a text node. A `]` before `(` or `[` (a link), a `<` before a letter,
     * `/`, `!` or `?` (a tag or an autolink), a `!` before `[` (an image), and an `&` whose entity `next` completes. The
     * line's text ends in one of these only from page text (markup the writer adds ends in `)`, `*` or a backtick), and
     * one already escaped stays as it is.
     */
    guardJoin(next) {
      const text = this.text;
      if (!text || !next) return;
      const escapedAt = index => {
        let slashes = 0;
        for (let i = index - 1; i >= 0 && text[i] === '\\'; i--) slashes++;
        return slashes % 2 === 1;
      };
      const last = text[text.length - 1];
      const joins = (last === ']' && (next[0] === '(' || next[0] === '['))
        || (last === '<' && /[A-Za-z/!?]/.test(next[0]))
        || (last === '!' && next[0] === '[');
      if (joins) {
        if (!escapedAt(text.length - 1)) this.text = text.slice(0, -1) + '\\' + last;
        return;
      }
      // An entity's start is at most 33 characters long ("&" and a 32-character name).
      if (!/[A-Za-z0-9#&]/.test(last) || !/[A-Za-z0-9#;]/.test(next[0])) return;
      const tail = text.slice(-34);
      const entity = /&(?:#[0-9]{0,7}|#[xX][0-9a-fA-F]{0,6}|[A-Za-z][A-Za-z0-9]{0,31})?$/.exec(tail);
      if (!entity) return;
      const at = text.length - tail.length + entity.index;
      if (!escapedAt(at) && ENTITY.test(entity[0] + next)) this.text = text.slice(0, at) + '\\' + text.slice(at);
    }

    /** A whole line written as it is (a fence, a code line, a table row, a thematic break), with the containers' prefix. */
    writeLine(line) {
      if (this.text) this.flush();
      if (this.breaks > 0 && this.lines.length) {
        for (let i = 1; i < this.breaks; i++) if (this.lines[this.lines.length - 1] !== '') this.lines.push(this.linePrefix(true));
      }
      this.breaks = 0;
      this.space = false;
      this.separator = '';
      this.lines.push((this.linePrefix(false) + line).trimEnd());
    }

    openSpan(span) {
      this.spans.push(span);
      return span;
    }

    /** Closes a span on the line it was written on; a link is then done, emphasis waits to open again. */
    closeOnLine(span) {
      if (!span.written) return;
      if (span.kind === 'link') {
        const inside = balanceBrackets(this.text.slice(span.start + 1));
        this.text = this.text.slice(0, span.start + 1) + inside + '](' + escapeTarget(span.target) + ')';
        span.done = true;
        this.stats.links++;
        this.stats.written.add(span.target);
      } else {
        this.text += span.mark;
      }
      span.written = false;
    }

    closeSpan(span) {
      const index = this.spans.lastIndexOf(span);
      if (index < 0) return;
      for (let i = this.spans.length - 1; i > index; i--) this.closeOnLine(this.spans[i]);
      if (span.kind === 'link' && !span.written && !span.done) {
        // Nothing inside was written. A link the page shows (an icon link) is kept with empty text, or its accessible name
        // with the `names` option, so its target is not lost; one it does not show (visibility:hidden, as in a closed menu)
        // is left out, as innerText leaves out its text.
        this.spans.splice(index, 1);
        if (!span.shown()) return;
        const name = this.stats.names ? norm(span.name()).slice(0, NAME_LENGTH) : '';
        this.writeMarkup('[' + balanceBrackets(escapeText(name, ' ')) + '](' + escapeTarget(span.target) + ')');
        this.stats.links++;
        this.stats.written.add(span.target);
        return;
      }
      this.closeOnLine(span);
      this.spans.splice(index, 1);
    }

    finish() {
      this.flush();
      while (this.lines.length && this.lines[this.lines.length - 1] === '') this.lines.pop();
      while (this.lines.length && this.lines[0] === '') this.lines.shift();
      return this.lines.join('\n');
    }
  }

  // MARK: Walk

  const textTransform = (text, transform) => {
    switch (transform) {
      case 'uppercase': return text.toUpperCase();
      case 'lowercase': return text.toLowerCase();
      case 'capitalize': return text.replace(/(^|[\s\-])(\p{L})/gu, (match, lead, letter) => lead + letter.toUpperCase());
      default: return text;
    }
  };

  const whiteSpaceMode = cs => {
    if (!cs) return 'normal';
    const collapse = cs.whiteSpaceCollapse || '';
    if (collapse === 'preserve' || collapse === 'break-spaces') return 'pre';
    if (collapse === 'preserve-breaks') return 'pre-line';
    const ws = cs.whiteSpace || '';
    if (ws === 'pre' || ws === 'pre-wrap' || ws === 'break-spaces') return 'pre';
    if (ws === 'pre-line') return 'pre-line';
    return 'normal';
  };

  const headingLevel = (el, role) => {
    if (role !== 'heading') return 0;
    const aria = parseInt(norm(attr(el, 'aria-level')), 10);
    if (aria >= 1) return Math.min(aria, 6);
    if (HEADINGS.has(el.localName)) return Number(el.localName.slice(1));
    return 2;
  };

  const linkAddress = el => {
    if (el.namespaceURI !== 'http://www.w3.org/1999/xhtml' || !el.hasAttribute('href')) return null;
    const href = typeof el.href === 'string' ? el.href : '';
    if (!href || /^javascript:/i.test(href)) return null;
    return href;
  };

  const languageOf = el => {
    for (const candidate of [el, el.querySelector && el.querySelector('code')]) {
      const name = candidate && attr(candidate, 'class');
      if (!name) continue;
      const match = /(?:^|\s)(?:language|lang)-([\w+#.-]+)/.exec(name) || /brush:\s*([\w+#.-]+)/.exec(name);
      if (match) return match[1].toLowerCase();
    }
    return '';
  };

  /** A code span around `text`, with a fence longer than any backtick run inside. */
  const codeSpan = text => {
    const runs = text.match(/`+/g) || [];
    const fence = '`'.repeat(Math.max(0, ...runs.map(run => run.length)) + 1);
    const pad = text.startsWith('`') || text.endsWith('`') || (text.startsWith(' ') && text.endsWith(' ') && text.trim()) ? ' ' : '';
    return fence + pad + text + pad + fence;
  };

  /** The table's cells as a grid when it is small and regular enough for a GFM pipe table, else null. */
  const simpleTable = (el, cs) => {
    const role = norm(attr(el, 'role')).toLowerCase();
    if (role === 'presentation' || role === 'none' || cs.display !== 'table') return null;
    if (el.querySelector('table')) return null;
    const rows = Array.from(el.rows || []).filter(row => isRendered(row));
    if (rows.length < 2 || rows.length > TABLE_ROWS) return null;
    let columns = -1;
    const grid = [];
    for (const row of rows) {
      const cells = Array.from(row.cells).filter(cell => isRendered(cell));
      if (columns < 0) columns = cells.length;
      if (cells.length !== columns || columns < 1 || columns > TABLE_COLUMNS) return null;
      for (const cell of cells) {
        if (cell.colSpan > 1 || cell.rowSpan > 1) return null;
        if ((cell.innerText || '').trim().includes('\n')) return null;
      }
      grid.push(cells);
    }
    return grid;
  };

  /**
   * Converts the frame's document: `{markdown, links, elements, truncated}`. `base` is the URL the reader of the Markdown
   * resolves relative targets against (the page's URL, or the frame's as its section header gives it); null keeps every
   * target absolute. `options` are size trade-offs the product leaves at their defaults and the corpus measurement
   * varies (docs/architecture.md, "Read tool, markdown mode"): `repeats: 'first'` writes a target only at its first link
   * in the frame (later links to it are plain text), `alt: false` leaves image alt text out, `names: true` gives an
   * icon link its accessible name as its text instead of none.
   */
  const convert = (base, options) => {
    const targets = makeTargets(base);
    const settings = options || {};
    // Fields a secret was filled into (ofs-57v.5, offstage-reader.js's registry): nothing from inside one is written.
    const secretFields = globalThis.offstageSecretFields || null;
    let elements = 0;
    let truncated = false;
    const rowStack = [];

    const stats = { links: 0, written: new Set(), names: settings.names === true };
    const repeatsOnce = settings.repeats === 'first';
    const altText = settings.alt !== false;

    const walkChildren = (w, node, cs, depth) => {
      const visible = !cs || cs.visibility === 'visible';
      const mode = whiteSpaceMode(cs);
      const transform = cs ? cs.textTransform : 'none';
      for (const child of reader.childrenOf(node)) {
        if (child.nodeType === 3) {
          if (visible) w.writeText(textTransform(child.data, transform), mode);
        } else if (child.nodeType === 1) {
          element(w, child, depth + 1);
        }
      }
    };

    /** A cell's inline Markdown on one line, for a pipe table. */
    const cellMarkdown = (cell, depth) => {
      const w = new Writer(stats, true);
      walkChildren(w, cell, styleOf(cell), depth);
      return w.finish().replace(/\|/g, '\\|');
    };

    const pipeTable = (w, el, grid, depth) => {
      const rows = grid.map(cells => '| ' + cells.map(cell => cellMarkdown(cell, depth)).join(' | ') + ' |');
      if (el.caption && isRendered(el.caption)) {
        w.requireBreak(1);
        walkChildren(w, el.caption, styleOf(el.caption), depth);
      }
      w.requireBreak(2);
      w.writeLine(rows[0]);
      w.writeLine('|' + '---|'.repeat(grid[0].length));
      for (const row of rows.slice(1)) w.writeLine(row);
      w.requireBreak(2);
    };

    const element = (w, el, depth) => {
      if (depth > MAX_DEPTH) { truncated = true; return; }
      elements++;
      const tag = el.localName;
      if (SKIPPED.has(tag)) return;
      const cs = styleOf(el);
      if (!cs || cs.display === 'none') return;
      if (tag === 'input' && el.type === 'hidden') return;
      if (secretFields && secretFields.has(el)) {
        if (isBlockDisplay(cs.display)) w.requireBreak(1);
        return;
      }
      const display = cs.display;
      const visible = cs.visibility === 'visible';

      if (tag === 'br') { w.hardBreak(); return; }
      if (tag === 'img') {
        const alt = altText ? norm(attr(el, 'alt')) : '';
        if (!alt || !visible) return;
        if (isBlockDisplay(display)) w.requireBreak(1);
        w.writeText(textTransform(alt, cs.textTransform), 'normal');
        if (isBlockDisplay(display)) w.requireBreak(1);
        return;
      }
      if (OPAQUE.has(tag)) {
        if (isBlockDisplay(display)) w.requireBreak(1);
        return;
      }
      if (cs.contentVisibility === 'hidden') {
        if (isBlockDisplay(display)) w.requireBreak(1);
        return;
      }
      if (tag === 'hr') {
        if (w.singleLine || w.headingDepth > 0) { w.space = true; return; }
        w.requireBreak(2);
        w.writeLine('---');
        w.requireBreak(2);
        return;
      }

      const role = reader.roleOf(el);
      const level = headingLevel(el, role);
      const inHeading = w.headingDepth > 0;
      const block = isBlockDisplay(display) || tag === 'p';
      const breaks = tag === 'p' ? 2 : 1;

      // Headings: one ATX line.
      if (level > 0 && !inHeading && !w.singleLine) {
        w.requireBreak(1);
        w.pendingMarker = '#'.repeat(level) + ' ';
        w.headingDepth++;
        walkChildren(w, el, cs, depth);
        w.headingDepth--;
        w.pendingMarker = '';
        w.requireBreak(1);
        return;
      }

      // Preformatted text: a fenced block.
      if (tag === 'pre' && !inHeading && !w.singleLine) {
        const code = (el.innerText || '').replace(/\n$/, '');
        if (!code.trim()) { w.requireBreak(1); return; }
        const runs = code.match(/`{3,}/g) || [];
        const fence = '`'.repeat(Math.max(3, ...runs.map(run => run.length + 1)));
        w.requireBreak(1);
        w.writeLine(fence + languageOf(el));
        for (const line of code.split('\n')) w.writeLine(line);
        w.writeLine(fence);
        w.requireBreak(1);
        return;
      }

      // Inline code, unless it holds a link (a code span cannot).
      if (tag === 'code' && !block && !el.querySelector('a[href]')) {
        const code = norm(el.innerText || '');
        if (code && visible) w.writeMarkup(codeSpan(code));
        return;
      }

      // Tables: a pipe table when small and regular, else rows as lines (below, by display).
      if (tag === 'table' && !inHeading && !w.singleLine) {
        const grid = simpleTable(el, cs);
        if (grid) { pipeTable(w, el, grid, depth); return; }
      }

      // Lists and their items.
      if (LISTS.has(tag) && !inHeading && !w.singleLine) {
        const nested = w.containers.some(container => container.kind === 'item');
        const list = { ordered: tag === 'ol', next: 1, step: 1 };
        if (list.ordered) {
          const items = Array.from(el.children).filter(child => child.localName === 'li').length;
          list.step = el.reversed ? -1 : 1;
          list.next = el.hasAttribute('start') ? el.start : (el.reversed ? items : 1);
        }
        // An ordered list that starts at another number than 1 cannot interrupt a paragraph (CommonMark), so after an
        // item's own text it starts after a blank line.
        const container = w.containers[w.containers.length - 1];
        const interrupts = nested && list.ordered && list.next !== 1 && container && container.used;
        w.requireBreak(nested && !interrupts ? 1 : 2);
        w.lists.push(list);
        walkChildren(w, el, cs, depth);
        w.lists.pop();
        w.requireBreak(nested ? 1 : 2);
        return;
      }
      if (tag === 'li' && !inHeading && !w.singleLine && w.lists.length && el.parentElement && LISTS.has(el.parentElement.localName)) {
        const list = w.lists[w.lists.length - 1];
        let marker = '- ';
        if (list.ordered) {
          if (el.hasAttribute('value') && Number.isFinite(el.value)) list.next = el.value;
          marker = list.next + '. ';
          list.next += list.step;
        }
        w.requireBreak(1);
        w.containers.push({ kind: 'item', marker, used: false });
        walkChildren(w, el, cs, depth);
        w.requireBreak(1);
        w.containers.pop();
        return;
      }

      // Quotes.
      if (tag === 'blockquote' && !inHeading && !w.singleLine) {
        w.requireBreak(1);
        w.containers.push({ kind: 'quote', used: false });
        walkChildren(w, el, cs, depth);
        w.requireBreak(2);
        w.containers.pop();
        w.requireBreak(2);
        return;
      }

      // Rows and cells of a table that is not a pipe table, by display as innerText goes: a row per line, " | " between cells.
      if (display === 'table-row') {
        w.requireBreak(1);
        rowStack.push(0);
        walkChildren(w, el, cs, depth);
        rowStack.pop();
        w.requireBreak(1);
        return;
      }
      if (display === 'table-cell') {
        if (rowStack.length) {
          if (rowStack[rowStack.length - 1]++ > 0) {
            if (w.text && !w.breaks) w.separator = ' | ';
            else w.space = true;
          }
        } else {
          w.space = true;
        }
        walkChildren(w, el, cs, depth);
        w.space = true;
        return;
      }

      if (block) w.requireBreak(breaks);

      // Links and emphasis wrap what is inside them.
      let span = null;
      const href = tag === 'a' ? linkAddress(el) : null;
      const target = href ? targets(href) : null;
      if (target && !w.spans.some(open => open.kind === 'link' && !open.done) && !(repeatsOnce && stats.written.has(target))) {
        span = w.openSpan({ kind: 'link', target, written: false, done: false, start: 0,
          name: () => (reader.nameOf(el) || {}).name || '',
          shown: () => visible && (typeof el.checkVisibility === 'function' ? el.checkVisibility({ visibilityProperty: true }) : el.getClientRects().length > 0) });
      } else if (!inHeading && (tag === 'strong' || tag === 'b')) {
        span = w.openSpan({ kind: 'strong', mark: '**', written: false });
      } else if (!inHeading && (tag === 'em' || tag === 'i')) {
        span = w.openSpan({ kind: 'em', mark: '*', written: false });
      }
      walkChildren(w, el, cs, depth);
      if (span) w.closeSpan(span);

      if (block) w.requireBreak(breaks);
    };

    const w = new Writer(stats, false);
    const body = document.body;
    if (body) element(w, body, 0);
    return { markdown: w.finish(), links: stats.links, elements, truncated };
  };

  const api = { version: VERSION, convert, escapeText, escapeLineStart, shortTarget: (href, base) => makeTargets(base)(href) };
  Object.defineProperty(globalThis, 'offstageMarkdown', { value: Object.freeze(api), configurable: true, enumerable: false, writable: false });
  return VERSION;
})();
