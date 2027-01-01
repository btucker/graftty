// @vitest-environment node
import { expect, it } from 'vitest';
import { createIdentity, signChallenge, takeInvite, verificationCode } from './browserPairing';

it('keeps private keys non-exportable and signs a fresh challenge', async () => {
  const keys = await createIdentity();
  expect(keys.privateKey.extractable).toBe(false);
  const challenge = crypto.getRandomValues(new Uint8Array(32));
  const proof = await signChallenge(keys, btoa(String.fromCharCode(...challenge)));
  expect(await crypto.subtle.verify('Ed25519', keys.publicKey, Uint8Array.from(atob(proof), c => c.charCodeAt(0)), challenge)).toBe(true);
});

it('strips the invite fragment before booting the router', () => {
  let replaced = '';
  expect(takeInvite(new URL('https://example.test/#pair=abc'), url => { replaced = url; })).toBe('abc');
  expect(replaced).toBe('/');
});

it('matches the native pairing comparison number', async () => {
  const key = btoa(String.fromCharCode(...new Uint8Array(32).fill(1)));
  const message = btoa(String.fromCharCode(...new Uint8Array(32).fill(2)));
  expect(await verificationCode(key, message, 'my-invite')).toBe('305312');
});
