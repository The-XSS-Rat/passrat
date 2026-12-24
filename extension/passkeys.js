// Runs in the page itself, because only there a site's own passkey calls can be answered. It holds nothing secret: it passes
// the site's question on and gives back a signed answer. When PassRat has nothing to offer, Chrome does what it always did.
(() => {
  const proto = window.CredentialsContainer?.prototype;
  if (!proto || !window.PublicKeyCredential || window.top !== window) return;
  const chromes = { create: proto.create, get: proto.get };
  const text = (bytes) => btoa(String.fromCharCode(...bytes)).replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '');
  const encode = (source) => text(ArrayBuffer.isView(source) ? new Uint8Array(source.buffer, source.byteOffset, source.byteLength) : new Uint8Array(source));
  const decode = (value) => Uint8Array.from(atob(value.replaceAll('-', '+').replaceAll('_', '/')), (c) => c.charCodeAt(0)).buffer;
  let count = 0;

  /** Undefined when the extension isn't listening, for example right after an update. */
  function ask(question, signal) {
    const n = `${Date.now()}-${++count}`;
    let heard = false;
    const hear = () => { heard = true; };
    addEventListener(`passrat-heard-${n}`, hear, { once: true });
    const answer = new Promise((resolve) => addEventListener(`passrat-answer-${n}`, (event) => resolve(JSON.parse(event.detail)), { once: true }));
    dispatchEvent(new CustomEvent('passrat-ask', { detail: JSON.stringify({ n, ...question }) }));
    signal?.addEventListener('abort', () => dispatchEvent(new CustomEvent('passrat-drop', { detail: n })), { once: true });
    return heard ? answer : undefined;
  }

  function credential(answer, creating, wantsProps) {
    const own = (object, values) => Object.defineProperties(object, Object.fromEntries(Object.entries(values).map(([key, value]) => [key, { value, enumerable: typeof value !== 'function' }])));
    const extensions = wantsProps ? { credProps: { rk: true } } : {};
    const json = { clientDataJSON: answer.clientData, authenticatorData: answer.authenticatorData };
    const parts = { clientDataJSON: decode(answer.clientData) };
    const data = decode(answer.authenticatorData);
    if (creating) {
      Object.assign(json, { attestationObject: answer.attestation, publicKey: answer.publicKey, publicKeyAlgorithm: -7, transports: ['internal'] });
      Object.assign(parts, { attestationObject: decode(answer.attestation), getAuthenticatorData: () => data, getPublicKey: () => decode(answer.publicKey), getPublicKeyAlgorithm: () => -7, getTransports: () => ['internal'] });
    } else {
      Object.assign(json, { signature: answer.signature, userHandle: answer.account });
      Object.assign(parts, { authenticatorData: data, signature: decode(answer.signature), userHandle: decode(answer.account) });
    }
    const response = own(Object.create((creating ? AuthenticatorAttestationResponse : AuthenticatorAssertionResponse).prototype), parts);
    return own(Object.create(PublicKeyCredential.prototype), {
      id: answer.credential, rawId: decode(answer.credential), type: 'public-key', authenticatorAttachment: 'platform', response,
      getClientExtensionResults: () => extensions,
      toJSON: () => ({ id: answer.credential, rawId: answer.credential, type: 'public-key', authenticatorAttachment: 'platform', clientExtensionResults: extensions, response: json }),
    });
  }

  function finish(reply, creating, wantsProps) {
    if (reply.ok) return credential(reply.passkey, creating, wantsProps);
    if (reply.code === 'exists') throw new DOMException('This account already has a passkey here.', 'InvalidStateError');
    if (reply.code === 'cancelled') throw new DOMException('The operation either timed out or was not allowed.', 'NotAllowedError');
    return null;
  }

  /** Stops waiting when the page does. */
  function orAborted(promise, signal) {
    if (!signal) return promise;
    return Promise.race([promise, new Promise((_, reject) => { signal.addEventListener('abort', () => reject(signal.reason), { once: true }); })]);
  }

  async function create(options) {
    const key = options?.publicKey, native = () => chromes.create.call(this, options);
    let waiting;
    try {
      const kinds = key?.pubKeyCredParams;
      // A security key, or a kind of key PassRat doesn't make, is for Chrome.
      if (!key || options.signal?.aborted || options.mediation === 'conditional' || document.visibilityState !== 'visible'
        || key.authenticatorSelection?.authenticatorAttachment === 'cross-platform' || (kinds.length && !kinds.some((p) => p.alg === -7))) return native();
      waiting = ask({ action: 'passkeyCreate', passkey: { site: key.rp.id ?? location.hostname, challenge: encode(key.challenge), account: encode(key.user.id),
        username: String(key.user.name || key.user.displayName || ''), credentials: (key.excludeCredentials ?? []).map((c) => encode(c.id)) } }, options.signal);
    } catch { return native(); }
    if (!waiting) return native();
    return finish(await orAborted(waiting, options.signal), true, key.extensions?.credProps) ?? native();
  }

  async function get(options) {
    const key = options?.publicKey, native = () => chromes.get.call(this, options), quiet = options?.mediation === 'conditional';
    let waiting;
    try {
      if (!key || options.signal?.aborted || (!quiet && document.visibilityState !== 'visible')) return native();
      waiting = ask({ action: 'passkeyGet', quiet, passkey: { site: key.rpId ?? location.hostname, challenge: encode(key.challenge), credentials: (key.allowCredentials ?? []).map((c) => encode(c.id)) } }, options.signal);
    } catch { return native(); }
    if (!waiting) return native();
    if (!quiet) return finish(await orAborted(waiting, options.signal), false) ?? native();
    // The page only offers passkeys in its login box. Chrome's own stay on offer next to PassRat's, until one is picked.
    const stop = new AbortController();
    options.signal?.addEventListener('abort', () => stop.abort(options.signal.reason), { once: true });
    return new Promise((resolve, reject) => {
      let ours = false;
      waiting.then((reply) => { if (reply.ok) { ours = true; resolve(credential(reply.passkey, false)); stop.abort(); } });
      chromes.get.call(this, { ...options, signal: stop.signal }).then(resolve, (error) => { if (!ours) reject(error); });
    });
  }

  for (const [name, value] of Object.entries({ create, get })) Object.defineProperty(proto, name, { value, writable: true, enumerable: true, configurable: true });
})();
