// Offstage's passkey shim, private half (ofs-0y0.18; docs/architecture.md, "Agent-owned passkeys").
//
// Runs at document start in every frame, in Offstage's passkey content world, which page scripts cannot see or reach.
// It takes the request the page-world half dispatched (a DOM event the two worlds share), describes the frame from here
// (where the page cannot alter what it reads), and posts both to Offstage, whose message handler only this world can
// see. WebKit tells Offstage which frame posted, and Offstage takes the origin from that frame, not from this
// description, which it uses only to cross-check and to find the frame's ancestors.
//
// The description: the frame's origin as this world reads it (an opaque origin reads "null"), whether it is a secure
// context, whether it has a user activation now, and for each ancestor up to the top a JS handle to its window (WebKit
// resolves the handle to the ancestor's frame), the index of the frame below it among its frames, and whether this
// world could read the ancestor's origin and found it the same.
//
// A refusal made here carries WebKit's generic NotAllowedError message, as every refusal the page reads does; the
// reason is never sent toward the page.
//
// The placeholders (__OFFSTAGE_PASSKEY_REQUEST__, __OFFSTAGE_PASSKEY_RESPONSE__, __OFFSTAGE_PASSKEY_CANCEL__,
// __OFFSTAGE_PASSKEY_HANDLER__, __OFFSTAGE_PASSKEY_MAX_DEPTH__, __OFFSTAGE_PASSKEY_MAX_REQUEST__, and
// __OFFSTAGE_PASSKEY_NOT_ALLOWED__, the generic message as a JSON string) are replaced before the script is installed.
(() => {
  'use strict';
  const REQUEST = '__OFFSTAGE_PASSKEY_REQUEST__';
  const RESPONSE = '__OFFSTAGE_PASSKEY_RESPONSE__';
  const CANCEL = '__OFFSTAGE_PASSKEY_CANCEL__';
  const MAX_DEPTH = __OFFSTAGE_PASSKEY_MAX_DEPTH__;
  const MAX_REQUEST = __OFFSTAGE_PASSKEY_MAX_REQUEST__;
  const REFUSED = { ok: false, name: 'NotAllowedError', message: __OFFSTAGE_PASSKEY_NOT_ALLOWED__ };
  const webkit = globalThis.webkit;
  const handler = webkit?.messageHandlers?.__OFFSTAGE_PASSKEY_HANDLER__;
  if (!handler || typeof webkit.createJSHandle !== 'function') return;
  const doc = document;
  // The page's request id for each request in flight, mapped to this world's own token: a cancel names the page's id,
  // and Offstage hears only the token, so a page can cancel only its own frame's requests.
  const tokens = Object.create(null);

  const respond = (id, answer) => {
    doc.dispatchEvent(new CustomEvent(RESPONSE, { detail: JSON.stringify({ ...answer, id }) }));
  };

  const newToken = () => {
    const bytes = new Uint8Array(16);
    crypto.getRandomValues(bytes);
    return Array.from(bytes, (byte) => byte.toString(16).padStart(2, '0')).join('');
  };

  const describe = () => {
    const chain = [];
    let truncated = false;
    let child = window;
    while (child.parent !== child) {
      if (chain.length >= MAX_DEPTH) {
        truncated = true;
        break;
      }
      const parent = child.parent;
      let index = -1;
      try {
        const count = parent.length;
        for (let i = 0; i < count; i++) {
          if (parent[i] === child) {
            index = i;
            break;
          }
        }
      } catch (_) {}
      let same = false;
      try { same = String(parent.origin) === String(self.origin) && String(self.origin) !== 'null'; } catch (_) {}
      chain.push({ frame: webkit.createJSHandle(parent), index, same });
      child = parent;
    }
    let activation = false;
    try { activation = navigator.userActivation?.isActive === true; } catch (_) {}
    return { origin: String(self.origin), secure: globalThis.isSecureContext === true, activation, chain, truncated };
  };

  doc.addEventListener(REQUEST, (event) => {
    const detail = event.detail;
    if (typeof detail !== 'string') return;
    let request;
    try { request = JSON.parse(detail); } catch (_) { return; }
    if (!request || typeof request.id !== 'string' || (request.kind !== 'create' && request.kind !== 'get')) return;
    // Taken: the page-world half waits for the answer.
    event.preventDefault();
    // Too large to forward.
    if (detail.length > MAX_REQUEST) {
      respond(request.id, REFUSED);
      return;
    }
    let context;
    try {
      context = describe();
    } catch (error) {
      // The calling frame could not be described.
      respond(request.id, REFUSED);
      return;
    }
    const token = newToken();
    tokens[request.id] = token;
    handler.postMessage({ kind: request.kind, token, options: JSON.stringify(request.options ?? {}), context }).then(
      (reply) => {
        if (tokens[request.id] !== token) return;
        delete tokens[request.id];
        let answer = null;
        try { answer = JSON.parse(reply); } catch (_) {}
        respond(request.id, answer && typeof answer === 'object' ? answer : REFUSED);
      },
      () => {
        // The message handler failed; its error's words stay here.
        if (tokens[request.id] !== token) return;
        delete tokens[request.id];
        respond(request.id, REFUSED);
      },
    );
  });

  doc.addEventListener(CANCEL, (event) => {
    const id = event.detail;
    if (typeof id !== 'string') return;
    const token = tokens[id];
    if (!token) return;
    delete tokens[id];
    handler.postMessage({ kind: 'cancel', token }).catch(() => {});
  });
})();
