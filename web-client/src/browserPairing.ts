const encode = (data: ArrayBuffer) => btoa(String.fromCharCode(...new Uint8Array(data)));
const decode = (value: string) => Uint8Array.from(atob(value), c => c.charCodeAt(0));

export function takeInvite(url: URL, replace: (path: string) => void) {
  if (!url.hash.startsWith('#pair=')) return;
  replace(url.pathname + url.search);
  return url.hash.slice(6);
}

export function createIdentity() {
  return crypto.subtle.generateKey('Ed25519', false, ['sign', 'verify']) as Promise<CryptoKeyPair>;
}

export async function signChallenge(keys: CryptoKeyPair, message: string) {
  return encode(await crypto.subtle.sign('Ed25519', keys.privateKey, decode(message)));
}

// Match PairingVerificationCode.nearby's length-prefixed transcript.
export async function verificationCode(key: string, message: string, invite: string) {
  const transcript = new Uint8Array([...decode(key), ...decode(message), ...new TextEncoder().encode(invite)]);
  const input = new Uint8Array(4 + transcript.length);
  new DataView(input.buffer).setUint32(0, transcript.length);
  input.set(transcript, 4);
  const material = await crypto.subtle.importKey('raw', input, 'HKDF', false, ['deriveBits']);
  const salt = new TextEncoder().encode('graftty-pair-nearby-1');
  const bytes = await crypto.subtle.deriveBits({ name: 'HKDF', hash: 'SHA-256', salt, info: new Uint8Array() }, material, 64);
  return String(new DataView(bytes).getBigUint64(0) % 1000000n).padStart(6, '0');
}

async function identity(invited: boolean): Promise<CryptoKeyPair | undefined> {
  const db = await new Promise<IDBDatabase>((resolve, reject) => {
    const open = indexedDB.open('graftty.web', 1);
    open.onupgradeneeded = () => open.result.createObjectStore('keys');
    open.onerror = () => reject(open.error);
    open.onsuccess = () => resolve(open.result);
  });
  try {
    const candidate = invited ? await createIdentity() : undefined;
    return await new Promise<CryptoKeyPair | undefined>((resolve, reject) => {
      const tx = db.transaction('keys', 'readwrite');
      const keys = tx.objectStore('keys');
      const read = keys.get('identity');
      read.onsuccess = () => {
        if (!read.result && candidate) keys.add(candidate, 'identity');
      };
      tx.oncomplete = () => resolve(read.result ?? candidate);
      tx.onabort = () => reject(tx.error);
    });
  } finally {
    db.close();
  }
}

export const isolated = { mode: 'same-origin', credentials: 'omit', redirect: 'error', cache: 'no-store' } as const;

export async function connectBrowser(invite: string | undefined, showCode: (code: string) => void, signal: AbortSignal) {
  const keys = await identity(!!invite);
  if (!keys) return;
  const key = encode(await crypto.subtle.exportKey('raw', keys.publicKey));
  const post = (path: string, data: object) => fetch('/browser/' + path, {
    ...isolated, method: 'POST', signal, body: JSON.stringify(data),
    headers: { 'X-Graftty-Request': '1', 'Content-Type': 'application/json' },
  });
  const challenge = await post('challenge', { key, invite });
  if (!challenge.ok) return;
  const { message, pairing } = await challenge.json();
  if (pairing && invite) showCode(await verificationCode(key, message, invite));
  const signature = await signChallenge(keys, message);
  const browser = /Edg/.test(navigator.userAgent) ? 'Edge' : /Firefox|FxiOS/.test(navigator.userAgent) ? 'Firefox'
    : /Chrome|CriOS/.test(navigator.userAgent) ? 'Chrome' : /Safari/.test(navigator.userAgent) ? 'Safari' : 'Browser';
  const name = browser + (navigator.platform ? ' · ' + navigator.platform : '');
  const answer = await post('authenticate', { message, signature, name });
  if (answer.ok) return await answer.json() as { token: string; remaining: number };
}
