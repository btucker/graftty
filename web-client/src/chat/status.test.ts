import { describe, expect, it } from 'vitest';
import fixture from '../../../Tests/GrafttyProtocolTests/Fixtures/chat-activity-rows.json';
import { liveLabel, progressOf, rowsOf, stepLabel, type ActivityRow } from './activity';
import type { ChatItem, ChatRequest, ChatSnapshot } from './transcript';

const OUTCOMES = ['declined', 'failed', 'interrupted'];

/** `state` is `done`, `open` or `waiting`, an outcome, or `open` with an outcome. */
function item(id: string, [kind, text, state]: string[], turnID = 't'): ChatItem {
  const outcome = state.split(' ').find((word) => OUTCOMES.includes(word)) as ChatItem['outcome'];
  return { id, turnID, kind: kind as ChatItem['kind'], text, isComplete: !/open|waiting/.test(state), outcome };
}

// @spec WEB-15.11: While showing an agent's conversation, the web client shall word each step's status as the Mac does, and shall say that a step happened only when the agent reported its result.
describe('step status shared with native Chat', () => {
  it.each(fixture.progress)('$name', ({ turnState, items: listed, headline, statuses }) => {
    const items = listed.map((row, index) => item(String(index), row));
    const requests = listed.flatMap(([, , state], index) => (state === 'waiting' ? [{ id: `r${index}`, itemID: String(index) } as ChatRequest] : []));
    const chat = { items, requests, turnState } as ChatSnapshot;
    const row = rowsOf(items, fixture.worktreePath).at(-1) as ActivityRow;
    expect(progressOf(row, chat)).toEqual({ headline, statuses });
  });

  it('does not call a command from an earlier turn running', () => {
    const items = [item('a', ['command', 'make', 'open'], 'one'), item('u', ['user', 'Go on', 'done'], 'two'), item('b', ['command', 'ls', 'open'], 'two')];
    const chat = { items, requests: [], turnState: 'active' } as unknown as ChatSnapshot;
    const [first, , last] = rowsOf(items);
    expect(progressOf(first as ActivityRow, chat)).toEqual({ headline: 'Command unfinished: make', statuses: ['unfinished'] });
    expect(progressOf(last as ActivityRow, chat)).toEqual({ headline: 'ls', statuses: ['running'] });
    expect(liveLabel(last, { ...chat, requests: [{ id: 'r', itemID: 'b' } as ChatRequest] })).toBe('Working…');
  });

  // Antigravity reports no turn IDs, so only the message says that it joined the running turn.
  it.each([[true, 'Running make'], [undefined, 'Command unfinished: make']])('keeps a command running when a message is a steer: %s', (isSteer, headline) => {
    const bare = (id: string, row: string[]) => ({ ...item(id, row), turnID: undefined });
    const items = [bare('u', ['user', 'Go', 'done']), bare('c', ['command', 'make', 'open']), { ...bare('s', ['user', 'Lint too', 'done']), isSteer }];
    const chat = { items, requests: [], turnState: 'active' } as unknown as ChatSnapshot;
    expect(progressOf(rowsOf(items)[1] as ActivityRow, chat).headline).toBe(headline);
  });

  it('labels a step with its status', () => {
    expect(stepLabel(item('a', ['command', 'ls', 'done']), 'waiting')).toBe('Wants to run ls');
    expect(stepLabel(item('a', ['fileChange', 'A.swift\nB.swift', 'done']), 'declined')).toBe('Edit declined: A.swift, B.swift');
    expect(stepLabel(item('a', ['command', 'ls', 'done']))).toBe('ls');
  });
});
