// Offstage's passkey shim, page-world half (ofs-0y0.18; docs/architecture.md, "Agent-owned passkeys").
//
// Runs at document start in every frame, in the page's own world, because that is where the page calls
// navigator.credentials. It decides nothing: it turns a publicKey request into JSON (binary values as base64url) and
// hands it to Offstage's half in a private content world through a DOM event, then turns the answer back into a
// PublicKeyCredential. The origin a passkey is bound to is taken by Offstage from the frame WebKit says sent the request,
// never from anything here, so a page that tampers with this script can only spoil its own requests.
//
// Requests without publicKey go to WebKit's own implementation unchanged. Everything this script uses is captured before
// any page script runs. The functions it replaces are Proxies over WebKit's, so their names, lengths and native
// toString stay. No message handler is added to the page world: window.webkit stays as WebKit leaves it.
//
// Every NotAllowedError the page gets carries WebKit's own generic message, whoever refused and why, so a site learns
// nothing of the reason (the screen lock, the person's answer, its frames' policy); Offstage tells the agent and its log.
//
// __OFFSTAGE_PASSKEY_REQUEST__, __OFFSTAGE_PASSKEY_RESPONSE__ and __OFFSTAGE_PASSKEY_CANCEL__ are replaced with event names
// random for the process before the script is installed, and __OFFSTAGE_PASSKEY_NOT_ALLOWED__ with the generic message
// as a JSON string.
(() => {
  'use strict';
  const REQUEST = '__OFFSTAGE_PASSKEY_REQUEST__';
  const RESPONSE = '__OFFSTAGE_PASSKEY_RESPONSE__';
  const CANCEL = '__OFFSTAGE_PASSKEY_CANCEL__';
  const NOT_ALLOWED = __OFFSTAGE_PASSKEY_NOT_ALLOWED__;

  const Container = globalThis.CredentialsContainer;
  // No CredentialsContainer: not a secure context, so there is no API to answer.
  if (typeof Container !== 'function' || !Container.prototype) return;
  const proto = Container.prototype;
  const originalCreate = proto.create;
  const originalGet = proto.get;
  if (typeof originalCreate !== 'function' || typeof originalGet !== 'function') return;

  const ObjectCreate = Object.create;
  const defineProperty = Object.defineProperty;
  const getOwnPropertyDescriptor = Object.getOwnPropertyDescriptor;
  const ObjectPrototype = Object.prototype;
  const objectToString = Object.prototype.toString;
  const ReflectApply = Reflect.apply;
  const ProxyType = Proxy;
  const PromiseType = Promise;
  const promiseResolve = (value) => new PromiseType((resolve) => resolve(value));
  const promiseReject = (error) => new PromiseType((_, reject) => reject(error));
  const ArrayBufferType = ArrayBuffer;
  const Uint8ArrayType = Uint8Array;
  const isView = ArrayBuffer.isView;
  const arrayIsArray = Array.isArray;
  const arrayFrom = Array.from;
  const TypeErrorType = TypeError;
  const DOMExceptionType = DOMException;
  const CustomEventType = CustomEvent;
  const dispatch = EventTarget.prototype.dispatchEvent;
  const listen = EventTarget.prototype.addEventListener;
  const stringify = JSON.stringify;
  const parse = JSON.parse;
  const mathRandom = Math.random;
  const NumberType = Number;
  const StringType = String;
  const doc = document;
  const PublicKeyCredentialType = globalThis.PublicKeyCredential;
  const AttestationResponseType = globalThis.AuthenticatorAttestationResponse;
  const AssertionResponseType = globalThis.AuthenticatorAssertionResponse;
  const signalProto = globalThis.AbortSignal && AbortSignal.prototype;
  const abortedGetter = signalProto && getOwnPropertyDescriptor(signalProto, 'aborted')?.get;
  const reasonGetter = signalProto && getOwnPropertyDescriptor(signalProto, 'reason')?.get;

  // MARK: base64url, without btoa, atob or regular expressions a page could replace

  const ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
  const DECODE = ObjectCreate(null);
  for (let i = 0; i < 64; i++) DECODE[ALPHABET[i]] = i;

  const encode = (bytes) => {
    let out = '';
    let i = 0;
    for (; i + 2 < bytes.length; i += 3) {
      const n = (bytes[i] << 16) | (bytes[i + 1] << 8) | bytes[i + 2];
      out += ALPHABET[(n >> 18) & 63] + ALPHABET[(n >> 12) & 63] + ALPHABET[(n >> 6) & 63] + ALPHABET[n & 63];
    }
    if (bytes.length - i === 1) {
      const n = bytes[i] << 16;
      out += ALPHABET[(n >> 18) & 63] + ALPHABET[(n >> 12) & 63];
    } else if (bytes.length - i === 2) {
      const n = (bytes[i] << 16) | (bytes[i + 1] << 8);
      out += ALPHABET[(n >> 18) & 63] + ALPHABET[(n >> 12) & 63] + ALPHABET[(n >> 6) & 63];
    }
    return out;
  };

  const decode = (text) => {
    const values = [];
    for (let i = 0; i < text.length; i++) {
      const value = DECODE[text[i]];
      if (value === undefined) throw new TypeErrorType('Offstage sent a malformed value.');
      values[values.length] = value;
    }
    const out = new Uint8ArrayType(((values.length * 3) / 4) | 0);
    let o = 0;
    for (let i = 0; i < values.length; i += 4) {
      const n = (values[i] << 18) | ((values[i + 1] || 0) << 12) | ((values[i + 2] || 0) << 6) | (values[i + 3] || 0);
      if (o < out.length) out[o++] = (n >> 16) & 255;
      if (o < out.length) out[o++] = (n >> 8) & 255;
      if (o < out.length) out[o++] = n & 255;
    }
    return out.buffer;
  };

  // MARK: Reading the page's options, as WebIDL converts them

  const bytesOf = (value, name) => {
    if (value !== null && typeof value === 'object') {
      if (objectToString.call(value) === '[object ArrayBuffer]') return new Uint8ArrayType(value);
      if (isView(value)) return new Uint8ArrayType(value.buffer, value.byteOffset, value.byteLength);
    }
    throw new TypeErrorType(`${name} is not an ArrayBuffer or ArrayBufferView.`);
  };
  const required = (value, name) => {
    if (value === undefined) throw new TypeErrorType(`Member ${name} is required.`);
    return value;
  };
  const dictionary = (value, name) => {
    if (value === undefined || value === null) return undefined;
    if (typeof value !== 'object' && typeof value !== 'function') throw new TypeErrorType(`${name} is not an object.`);
    return value;
  };
  const sequence = (value, name) => {
    if (value === null || typeof value !== 'object') throw new TypeErrorType(`${name} is not a sequence.`);
    if (arrayIsArray(value)) return value;
    try { return arrayFrom(value); } catch (_) { throw new TypeErrorType(`${name} is not a sequence.`); }
  };
  const text = (value) => (value === undefined ? undefined : StringType(value));
  const number = (value, name) => {
    if (value === undefined) return undefined;
    const converted = NumberType(value);
    if (converted !== converted) throw new TypeErrorType(`${name} is not a number.`);
    return converted;
  };
  const descriptors = (value, name) => {
    if (value === undefined) return [];
    const list = sequence(value, name);
    const out = [];
    for (let i = 0; i < list.length; i++) {
      const entry = required(dictionary(list[i], name), name);
      out[out.length] = { type: StringType(required(entry.type, `${name}.type`)), id: encode(bytesOf(required(entry.id, `${name}.id`), `${name}.id`)) };
    }
    return out;
  };
  const extensionRequests = (value) => {
    const extensions = dictionary(value, 'extensions');
    return { credProps: !!(extensions && extensions.credProps) };
  };

  const creationOptions = (options) => {
    const publicKey = required(dictionary(options.publicKey, 'publicKey'), 'publicKey');
    const rp = required(dictionary(publicKey.rp, 'rp'), 'PublicKeyCredentialCreationOptions.rp');
    const user = required(dictionary(publicKey.user, 'user'), 'PublicKeyCredentialCreationOptions.user');
    const params = sequence(required(publicKey.pubKeyCredParams, 'PublicKeyCredentialCreationOptions.pubKeyCredParams'), 'pubKeyCredParams');
    const out = {
      rp: { id: text(rp.id), name: StringType(required(rp.name, 'PublicKeyCredentialRpEntity.name')) },
      user: {
        id: encode(bytesOf(required(user.id, 'PublicKeyCredentialUserEntity.id'), 'user.id')),
        name: StringType(required(user.name, 'PublicKeyCredentialUserEntity.name')),
        displayName: StringType(required(user.displayName, 'PublicKeyCredentialUserEntity.displayName')),
      },
      challenge: encode(bytesOf(required(publicKey.challenge, 'PublicKeyCredentialCreationOptions.challenge'), 'challenge')),
      pubKeyCredParams: [],
      timeout: number(publicKey.timeout, 'timeout'),
      excludeCredentials: descriptors(publicKey.excludeCredentials, 'excludeCredentials'),
      attestation: text(publicKey.attestation),
      extensions: extensionRequests(publicKey.extensions),
    };
    for (let i = 0; i < params.length; i++) {
      const param = required(dictionary(params[i], 'pubKeyCredParams'), 'pubKeyCredParams');
      out.pubKeyCredParams[i] = {
        type: StringType(required(param.type, 'PublicKeyCredentialParameters.type')),
        alg: number(required(param.alg, 'PublicKeyCredentialParameters.alg'), 'alg'),
      };
    }
    const selection = dictionary(publicKey.authenticatorSelection, 'authenticatorSelection');
    if (selection) {
      out.authenticatorSelection = {
        authenticatorAttachment: text(selection.authenticatorAttachment),
        residentKey: text(selection.residentKey),
        userVerification: text(selection.userVerification),
      };
    }
    return out;
  };

  const requestOptions = (options) => {
    const publicKey = required(dictionary(options.publicKey, 'publicKey'), 'publicKey');
    return {
      challenge: encode(bytesOf(required(publicKey.challenge, 'PublicKeyCredentialRequestOptions.challenge'), 'challenge')),
      timeout: number(publicKey.timeout, 'timeout'),
      rpId: text(publicKey.rpId),
      allowCredentials: descriptors(publicKey.allowCredentials, 'allowCredentials'),
      userVerification: text(publicKey.userVerification),
      extensions: extensionRequests(publicKey.extensions),
    };
  };

  // MARK: Building the answer

  const hidden = (object, name, value) => {
    defineProperty(object, name, { value, writable: false, enumerable: false, configurable: true });
  };
  const method = (object, name, body) => {
    defineProperty(object, name, { value: body, writable: true, enumerable: false, configurable: true });
  };

  const credentialFrom = (answer) => {
    const isCreate = answer.kind === 'create';
    const responseProto = isCreate ? AttestationResponseType && AttestationResponseType.prototype : AssertionResponseType && AssertionResponseType.prototype;
    const response = ObjectCreate(responseProto || ObjectPrototype);
    hidden(response, 'clientDataJSON', decode(answer.clientDataJSON));
    if (isCreate) {
      hidden(response, 'attestationObject', decode(answer.attestationObject));
      const transports = answer.transports.slice();
      method(response, 'getTransports', function getTransports() { return transports.slice(); });
      method(response, 'getAuthenticatorData', function getAuthenticatorData() { return decode(answer.authenticatorData); });
      method(response, 'getPublicKey', function getPublicKey() { return decode(answer.publicKey); });
      method(response, 'getPublicKeyAlgorithm', function getPublicKeyAlgorithm() { return answer.publicKeyAlgorithm; });
    } else {
      hidden(response, 'authenticatorData', decode(answer.authenticatorData));
      hidden(response, 'signature', decode(answer.signature));
      hidden(response, 'userHandle', answer.userHandle === null ? null : decode(answer.userHandle));
    }
    const credential = ObjectCreate((PublicKeyCredentialType && PublicKeyCredentialType.prototype) || ObjectPrototype);
    hidden(credential, 'id', answer.id);
    hidden(credential, 'rawId', decode(answer.id));
    hidden(credential, 'type', 'public-key');
    hidden(credential, 'authenticatorAttachment', 'platform');
    hidden(credential, 'response', response);
    const extensions = parse(stringify(answer.clientExtensionResults || {}));
    method(credential, 'getClientExtensionResults', function getClientExtensionResults() { return parse(stringify(extensions)); });
    method(credential, 'toJSON', function toJSON() {
      const json = {
        id: answer.id,
        rawId: answer.id,
        type: 'public-key',
        authenticatorAttachment: 'platform',
        clientExtensionResults: parse(stringify(extensions)),
        response: { clientDataJSON: answer.clientDataJSON },
      };
      if (isCreate) {
        json.response.attestationObject = answer.attestationObject;
        json.response.authenticatorData = answer.authenticatorData;
        json.response.transports = answer.transports.slice();
        json.response.publicKey = answer.publicKey;
        json.response.publicKeyAlgorithm = answer.publicKeyAlgorithm;
      } else {
        json.response.authenticatorData = answer.authenticatorData;
        json.response.signature = answer.signature;
        if (answer.userHandle !== null) json.response.userHandle = answer.userHandle;
      }
      return json;
    });
    return credential;
  };

  const notAllowed = () => new DOMExceptionType(NOT_ALLOWED, 'NotAllowedError');

  const errorFrom = (answer) => {
    const name = typeof answer.name === 'string' ? answer.name : 'NotAllowedError';
    // The generic message whatever the answer says: the one place every refusal Offstage sends becomes the page's error.
    if (name === 'NotAllowedError') return notAllowed();
    const message = typeof answer.message === 'string' ? answer.message : 'The request was refused.';
    if (name === 'TypeError') return new TypeErrorType(message);
    return new DOMExceptionType(message, name);
  };

  // MARK: Requests

  const pending = ObjectCreate(null);
  let counter = 0;
  const newId = () => `${(counter += 1)}.${StringType(mathRandom()).slice(2)}`;

  listen.call(doc, RESPONSE, (event) => {
    const detail = event.detail;
    if (typeof detail !== 'string') return;
    let answer;
    try { answer = parse(detail); } catch (_) { return; }
    if (!answer || typeof answer.id !== 'string') return;
    const entry = pending[answer.id];
    if (!entry) return;
    delete pending[answer.id];
    if (answer.ok !== true) return entry.reject(errorFrom(answer));
    try {
      entry.resolve(credentialFrom(answer.credential));
    } catch (_) {
      entry.reject(new DOMExceptionType('Offstage sent an answer that could not be read.', 'UnknownError'));
    }
  });

  const isAborted = (signal) => !!(abortedGetter && ReflectApply(abortedGetter, signal, []));
  const reasonOf = (signal) => (reasonGetter ? ReflectApply(reasonGetter, signal, []) : new DOMExceptionType('The operation was aborted.', 'AbortError'));
  const signalOf = (options) => {
    const signal = options.signal;
    if (signal === undefined || signal === null) return null;
    if (!signalProto || objectToString.call(signal) !== '[object AbortSignal]') throw new TypeErrorType('signal is not an AbortSignal.');
    return signal;
  };

  // A conditional request waits for a person to pick a passkey from autofill, which an agent's page never shows: it stays
  // pending until the page aborts it, as in a browser that has no passkey to offer.
  const conditional = (signal) => new PromiseType((_, reject) => {
    if (signal) listen.call(signal, 'abort', () => reject(reasonOf(signal)), { once: true });
  });

  const answer = (kind, options) => {
    let payload;
    let signal;
    try {
      signal = signalOf(options);
      if (signal && isAborted(signal)) return promiseReject(reasonOf(signal));
      if (options.mediation === 'conditional') {
        if (kind === 'get') return conditional(signal);
        // No conditional creation: refused as every request is.
        return promiseReject(notAllowed());
      }
      payload = kind === 'create' ? creationOptions(options) : requestOptions(options);
    } catch (error) {
      return promiseReject(error);
    }
    const id = newId();
    return new PromiseType((resolve, reject) => {
      pending[id] = { resolve, reject };
      if (signal) {
        listen.call(signal, 'abort', () => {
          if (!pending[id]) return;
          delete pending[id];
          reject(reasonOf(signal));
          ReflectApply(dispatch, doc, [new CustomEventType(CANCEL, { detail: id })]);
        }, { once: true });
      }
      const event = new CustomEventType(REQUEST, { detail: stringify({ id, kind, options: payload }), cancelable: true });
      // Offstage's half cancels the event to say it took the request. An event nobody took (the document was reopened and
      // its listeners erased) fails at once instead of leaving the page waiting.
      if (ReflectApply(dispatch, doc, [event])) {
        delete pending[id];
        reject(notAllowed());
      }
    });
  };

  const replace = (target, name, handler) => {
    const descriptor = getOwnPropertyDescriptor(target, name);
    if (!descriptor || typeof descriptor.value !== 'function') return;
    defineProperty(target, name, { ...descriptor, value: new ProxyType(descriptor.value, { apply: handler }) });
  };

  replace(proto, 'create', (target, self, args) => {
    const options = args[0];
    if (options === null || typeof options !== 'object' || options.publicKey === undefined) return ReflectApply(target, self, args);
    return answer('create', options);
  });
  replace(proto, 'get', (target, self, args) => {
    const options = args[0];
    if (options === null || typeof options !== 'object' || options.publicKey === undefined) return ReflectApply(target, self, args);
    return answer('get', options);
  });

  if (PublicKeyCredentialType) {
    replace(PublicKeyCredentialType, 'isUserVerifyingPlatformAuthenticatorAvailable', () => promiseResolve(true));
    replace(PublicKeyCredentialType, 'isConditionalMediationAvailable', () => promiseResolve(false));
    replace(PublicKeyCredentialType, 'getClientCapabilities', () => promiseResolve({
      conditionalCreate: false,
      conditionalGet: false,
      hybridTransport: false,
      passkeyPlatformAuthenticator: true,
      userVerifyingPlatformAuthenticator: true,
      relatedOrigins: false,
      signalAllAcceptedCredentials: false,
      signalCurrentUserDetails: false,
      signalUnknownCredential: false,
      'extension:credProps': true,
    }));
    // The signal calls tell a passkey provider about the relying party's accounts. Offstage's store does not act on them
    // yet; they resolve, as they do in a browser whose provider ignores them, and never reach WebKit's provider.
    replace(PublicKeyCredentialType, 'signalUnknownCredential', () => promiseResolve(undefined));
    replace(PublicKeyCredentialType, 'signalAllAcceptedCredentials', () => promiseResolve(undefined));
    replace(PublicKeyCredentialType, 'signalCurrentUserDetails', () => promiseResolve(undefined));
  }
})();
