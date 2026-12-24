import { describe, expect, it } from 'vitest';
import wire from '../../../Tests/GrafttyProtocolTests/Fixtures/agent-chat-wire.json';
import { applyUpdate, slashMatches, submissionProblem, type ChatSnapshot, type ServerMessage } from './transcript';

const messages = wire.server as unknown as ServerMessage[];
const start = (messages[0] as { snapshot: { _0: ChatSnapshot } }).snapshot._0;
const updates = messages.flatMap((message) => ('update' in message ? [message.update._0] : []));

describe('applyUpdate over the host fixture', () => {
  it('streams text, replaces it with the finished item, and tracks requests, commands and the queue', () => {
    const chat = updates.slice(0, -1).reduce(applyUpdate, start);
    expect(chat.items.map((item) => item.text)).toEqual(['Hello', 'Hello.']);
    expect(chat.turnState).toBe('active');
    expect(chat.requests.map((request) => request.id)).toEqual(['r2']);
    expect(chat.commands[0].name).toBe('compact');
    expect(chat.queuedMessages?.[0].text).toBe('Next');
  });
  it('clears everything pending when the conversation ends', () => {
    const chat = updates.reduce(applyUpdate, start);
    expect(chat).toMatchObject({ endedReason: 'Closed', requests: [], turnState: 'idle' });
    expect(chat.queuedMessages).toBeUndefined();
  });
  it('ignores updates already in the snapshot and a late start of a finished item', () => {
    expect(applyUpdate(start, { sequence: 4, event: { turnState: { _0: 'active' } } })).toBe(start);
    const late = { sequence: 5, event: { item: { _0: { ...start.items[0], text: '', isComplete: false } } } };
    expect(applyUpdate(start, late).items).toEqual(start.items);
  });
});

it('explains why a message was not sent', () => {
  const results = messages.flatMap((message) => ('submitted' in message ? [submissionProblem(message.submitted.result)] : []));
  expect(results).toEqual([null, expect.stringContaining('unsent text'), expect.stringContaining('could not confirm')]);
});

it('matches slash commands by prefix first and only while naming one', () => {
  const commands = ['recompact', 'compact'].map((name) => ({ name, description: '', invocation: `/${name}` }));
  expect(slashMatches('/com', commands).map((command) => command.name)).toEqual(['compact', 'recompact']);
  expect(slashMatches('/compact now', commands)).toEqual([]);
  expect(slashMatches('hi', commands)).toEqual([]);
});

it('covers unsent terminal text when the host reports a busy agent', () => {
  // The host sends `busy` for a draft conflict to viewers without `terminalDraft`.
  expect(submissionProblem({ rejected: { _0: 'busy' } })).toMatch(/busy.*unsent text/);
});
