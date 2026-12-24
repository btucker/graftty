import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import wire from '../../../Tests/GrafttyProtocolTests/Fixtures/agent-chat-wire.json';
import { ChatPanel } from './ChatPanel';
import type { ChatEvent, ChatRequest, ChatSnapshot, ClientMessage, ServerMessage } from './transcript';

class FakeSocket {
  static OPEN = 1;
  static all: FakeSocket[] = [];
  readyState = 1;
  sent: ClientMessage[] = [];
  onopen?: () => void;
  onmessage?: (event: { data: string }) => void;
  onclose?: () => void;
  constructor(readonly url: string, readonly protocols: string[]) { FakeSocket.all.push(this); }
  send(data: string) { this.sent.push(JSON.parse(data) as ClientMessage); }
  close() { this.readyState = 3; this.onclose?.(); }
  receive(message: ServerMessage) { act(() => this.onmessage?.({ data: JSON.stringify(message) })); }
}
const binding = { agentID: 'claude-1', assignmentID: 'A', conversationID: 'C' };
const snapshot = (extra: Partial<ChatSnapshot> = {}): ServerMessage =>
  ({ snapshot: { _0: { binding, items: [], turnState: 'idle', requests: [], commands: [], sequence: 1, ...extra } } });
const update = (sequence: number, event: ChatEvent): ServerMessage => ({ update: { _0: { sequence, event } } });

async function open(message = snapshot()) {
  render(<ChatPanel worktreePath="/repo/wt" agentID="claude-1" name="Builder" />);
  await waitFor(() => expect(FakeSocket.all).toHaveLength(1));
  const socket = FakeSocket.all[0];
  act(() => socket.onopen?.());
  socket.receive(message);
  return socket;
}

let resized: () => void = () => {};
beforeEach(() => {
  FakeSocket.all = [];
  vi.stubGlobal('ResizeObserver', class {
    constructor(callback: () => void) { resized = callback; }
    observe() {}
    disconnect() {}
  });
  vi.stubGlobal('WebSocket', FakeSocket);
  vi.stubGlobal('fetch', vi.fn(async () => new Response('token')));
});
afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

describe('ChatPanel', () => {
  it('opens the conversation with the credential and the wire the host expects', async () => {
    const socket = await open();
    expect(new URL(socket.url).pathname).toBe('/ws/chat');
    expect(socket.protocols).toEqual(['graftty', 'graftty-auth.token']);
    expect(socket.sent).toEqual([wire.client[0]]);
  });

  it('sends on Return, keeps the draft when refused, and clears it when accepted', async () => {
    const socket = await open();
    const field = screen.getByRole('textbox', { name: 'Message Builder' }) as HTMLTextAreaElement;
    const send = async (result: { accepted: object } | { rejected: { _0: string } }) => {
      fireEvent.keyDown(field, { key: 'Enter' });
      const last = socket.sent.at(-1) as { submit: { _0: { submissionID: string; text: string; mode?: string } } };
      expect(last.submit._0).toMatchObject({ binding, text: 'Hi' });
      expect(last.submit._0.mode).toBeUndefined();
      socket.receive({ submitted: { submissionID: last.submit._0.submissionID, result } });
    };
    fireEvent.change(field, { target: { value: 'Hi' } });
    await send({ rejected: { _0: 'draftChanged' } });
    expect((await screen.findByRole('alert')).textContent).toContain('unsent text');
    expect(field.value).toBe('Hi');
    await send({ accepted: {} });
    await waitFor(() => expect(field.value).toBe(''));
  });

  // @spec WEB-10.7: While an agent is working, the web chat composer shall queue a sent message by default, offer to send it into the current turn, and offer to stop the turn.
  it('queues, steers and stops while the agent works', async () => {
    const socket = await open(snapshot({ turnState: 'active' }));
    const field = screen.getByRole('textbox', { name: 'Message Builder' });
    fireEvent.change(field, { target: { value: 'Next' } });
    fireEvent.click(screen.getByRole('button', { name: 'Queue' }));
    const queued = socket.sent.at(-1) as { submit: { _0: { mode: string; submissionID: string } } };
    expect(queued.submit._0.mode).toBe('queue');
    socket.receive({ submitted: { submissionID: queued.submit._0.submissionID, result: { accepted: {} } } });
    await waitFor(() => expect((field as HTMLTextAreaElement).value).toBe(''));
    fireEvent.change(field, { target: { value: 'Now' } });
    fireEvent.click(screen.getByRole('button', { name: 'Send now' }));
    expect(socket.sent.at(-1)).toMatchObject({ submit: { _0: { mode: 'steer', text: 'Now' } } });
    fireEvent.click(screen.getByRole('button', { name: 'Stop' }));
    expect(socket.sent.at(-1)).toEqual({ interrupt: { binding } });
  });

  // @spec WEB-10.6: While an agent waits for an approval or an answer in web chat, the application shall offer only the decisions the host accepts, and shall direct requests it cannot answer to the terminal.
  it('offers the decisions a request allows and answers questions', async () => {
    const requests: ChatRequest[] = [
      { id: 'r1', kind: 'commandApproval', summary: 'Run ls', canAnswerInChat: true, decisions: ['accept', 'decline'] },
      { id: 'r3', kind: 'other', summary: 'Pick a theme', canAnswerInChat: false },
      { id: 'r2', kind: 'other', summary: 'Which?', canAnswerInChat: false,
        questions: [{ id: 'q1', text: 'Which?', options: [{ label: 'Yes' }, { label: 'No' }], multiSelect: false, allowsText: true }] },
    ];
    const socket = await open(snapshot({ requests, turnState: 'waitingOnRequest' }));
    expect(screen.queryByRole('button', { name: 'Allow for this session' })).toBeNull();
    expect(screen.getByText('Answer this in the terminal.')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Allow' }));
    expect(socket.sent.at(-1)).toEqual(wire.client[2]);
    const submit = screen.getByRole('button', { name: 'Send answer' }) as HTMLButtonElement;
    expect(submit.disabled).toBe(true);
    fireEvent.click(screen.getByRole('button', { name: 'Yes' }));
    fireEvent.click(submit);
    expect(socket.sent.at(-1)).toEqual(wire.client[3]);
  });

  it('keeps the conversation on screen while reconnecting and reports an uncertain send', async () => {
    const socket = await open(snapshot({ items: [{ id: 'i', kind: 'agent', text: '**Done**', isComplete: true }] }));
    fireEvent.change(screen.getByRole('textbox', { name: 'Message Builder' }), { target: { value: 'Hi' } });
    fireEvent.click(screen.getByRole('button', { name: 'Send' }));
    act(() => socket.close());
    expect(screen.getByText('Done').tagName).toBe('STRONG');
    expect(screen.getByText('Reconnecting…')).toBeTruthy();
    expect((await screen.findByRole('alert')).textContent).toContain('could not confirm');
    await waitFor(() => expect(FakeSocket.all).toHaveLength(2), { timeout: 2000 });
  });

  it('keeps an unsent message while another tab or view is shown', async () => {
    const field = () => screen.getByRole('textbox', { name: 'Message Builder' }) as HTMLTextAreaElement;
    const reopen = async () => { cleanup(); FakeSocket.all = []; return open(); };
    await open();
    fireEvent.change(field(), { target: { value: 'half a thought' } });
    await reopen();
    expect(field().value).toBe('half a thought');
    // One that is on its way must not come back as if it were unsent.
    fireEvent.click(screen.getByRole('button', { name: 'Send' }));
    await reopen();
    expect(field().value).toBe('');
  });

  it('stays at the end when the space for the conversation shrinks', async () => {
    await open(snapshot({ items: [{ id: 'i', kind: 'agent', text: 'Done', isComplete: true }] }));
    const scroller = screen.getByText('Done').closest('.chat-scroll')!;
    Object.defineProperty(scroller, 'scrollHeight', { value: 900 });
    resized();
    expect(scroller.scrollTop).toBe(900);
  });

  it('streams text into the transcript', async () => {
    const socket = await open();
    socket.receive(update(2, { textDelta: { itemID: 'x', kind: 'agent', delta: 'Hel' } }));
    socket.receive(update(3, { textDelta: { itemID: 'x', kind: 'agent', delta: 'lo' } }));
    expect(screen.getByText('Hello')).toBeTruthy();
  });
});
