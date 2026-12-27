// Common fixture API. Every fixture page loads this first.
//   __fixture.report()  -> { page, events, frames, state, log }
//   __fixture.reset()   -> clears events, frames, state and log
//   __fixture.set(k,v) / .count(k) / .note(msg) for page scripts.
// events.<type> = { count, isTrusted (true only if every event was trusted),
//   untrusted, target (last), key (last) }. Events from child frames arrive by
// postMessage and are filed under frames.<name>.
(() => {
  const TYPES = ['pointerover', 'mouseover', 'pointermove', 'mousemove', 'pointerdown', 'mousedown',
    'pointerup', 'mouseup', 'click', 'focusin', 'focusout', 'keydown', 'keypress', 'keyup',
    'beforeinput', 'input', 'change', 'paste', 'wheel', 'visibilitychange'];
  const isTop = window.top === window;
  const frameName = window.name || location.pathname;
  let events = {}, frames = {}, state = {}, log = [];

  const targetName = n => (n && (n.id || n.nodeName)) || null;
  const bump = (bucket, rec) => {
    const e = bucket[rec.type] || (bucket[rec.type] = { count: 0, untrusted: 0, isTrusted: true });
    e.count += 1;
    if (!rec.isTrusted) { e.untrusted += 1; e.isTrusted = false; }
    e.target = rec.target; e.key = rec.key;
  };
  const record = rec => {
    if (isTop) { bump(events, rec); log.push(rec); return; }
    parent.postMessage({ __fixtureFrame: frameName, rec }, '*');
  };
  for (const type of TYPES) {
    document.addEventListener(type, e => record({ type, isTrusted: e.isTrusted, target: targetName(e.target),
      key: e.key ?? null, t: Math.round(performance.now()) }), true);
  }
  window.addEventListener('focus', () => record({ type: 'window-focus', isTrusted: true, target: 'window' }));
  window.addEventListener('blur', () => record({ type: 'window-blur', isTrusted: true, target: 'window' }));
  if (isTop) {
    window.addEventListener('message', e => {
      if (!e.data || !e.data.__fixtureFrame) return;
      bump(frames[e.data.__fixtureFrame] || (frames[e.data.__fixtureFrame] = {}), e.data.rec);
    });
  }

  const api = {
    otherOrigin() {
      const cfg = window.__fixtureConfig;
      return cfg.origins.find(o => o !== cfg.self) || cfg.origins[1];
    },
    set(key, value) { state[key] = value; },
    get(key) { return state[key]; },
    count(key) { state[key] = (state[key] || 0) + 1; },
    reset() { events = {}; frames = {}; state = {}; log = []; if (api.onReset) api.onReset(); },
    report() {
      return {
        page: location.pathname, origin: location.origin,
        events, frames, state: { ...state, ...(api.liveState ? api.liveState() : {}) },
        env: { visibility: document.visibilityState, hasFocus: document.hasFocus() },
        log: log.slice(-200),
      };
    },
  };
  window.__fixture = api;
})();
