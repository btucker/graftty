import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import prompts from '../../../Tests/GrafttyProtocolTests/Fixtures/chat-user-prompts.json';
import wire from '../../../Tests/GrafttyProtocolTests/Fixtures/agent-chat-wire.json';
import { ChatPanel } from './ChatPanel';
import { drafts } from './drafts';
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

const panel = (conversationID = 'C') =>
  <ChatPanel worktreePath="/repo/wt" agentID="claude-1" conversationID={conversationID} name="Builder" />;

async function open(message = snapshot()) {
  render(panel());
  await waitFor(() => expect(FakeSocket.all).toHaveLength(1));
  const socket = FakeSocket.all[0];
  act(() => socket.onopen?.());
  socket.receive(message);
  return socket;
}

let resized: () => void = () => {};
beforeEach(() => {
  FakeSocket.all = [];
  drafts.clear();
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

  it('stays at the end when the space for the conversation shrinks', async () => {
    await open(snapshot({ items: [{ id: 'i', kind: 'agent', text: 'Done', isComplete: true }] }));
    const scroller = screen.getByText('Done').closest('.chat-scroll')!;
    Object.defineProperty(scroller, 'scrollHeight', { value: 900 });
    resized();
    expect(scroller.scrollTop).toBe(900);
  });

  // @spec WEB-10.12: When a chat message holds text that the person did not write, the web client shall leave out Graftty's own instructions and Why requests, and shall fold another agent's note under that agent's name.
  it('shows as the person’s words only what the person wrote', async () => {
    const user = (id: string, text: string) => ({ id, turnID: id, kind: 'user' as const, text, isComplete: true });
    const reply = (turnID: string, text: string) => ({ id: `${turnID}-reply`, turnID, kind: 'agent' as const, text, isComplete: true });
    await open(snapshot({ items: [
      ...prompts.map(({ text }, index) => user(`p${index}`, text)),
      user('why', prompts.find((prompt) => prompt.parts.length === 0)!.text), reply('why', 'Because.'),
      user('next', 'Go on.'), reply('next', 'Done.'),
    ] }));
    const own = [...document.querySelectorAll('.chat-user')].map((bubble) => bubble.textContent);
    expect(own).toEqual([...prompts.flatMap(({ parts }) => parts.filter((part) => part.from === undefined).map((part) => part.text)), 'Go on.']);
    const notes = [...document.querySelectorAll('.chat-peer')].map((note) => [note.querySelector('summary')?.textContent, note.querySelector('p')?.textContent]);
    expect(notes).toEqual(prompts.flatMap(({ parts }) => parts.filter((part) => part.from !== undefined).map((part) => [`${part.from} sent a note`, part.text])));
    expect(screen.queryByText('Because.')).toBeNull();
    expect(screen.getByText('Done.')).toBeTruthy();
  });

  it('streams text into the transcript', async () => {
    const socket = await open();
    socket.receive(update(2, { textDelta: { itemID: 'x', kind: 'agent', delta: 'Hel' } }));
    socket.receive(update(3, { textDelta: { itemID: 'x', kind: 'agent', delta: 'lo' } }));
    expect(screen.getByText('Hello')).toBeTruthy();
  });

  const approval: ChatRequest = { id: 'r1', kind: 'commandApproval', summary: 'Run ls', canAnswerInChat: true, decisions: ['accept'] };
  const composer = () => screen.getByRole('textbox', { name: 'Message Builder' }) as HTMLTextAreaElement;
  const lastSubmission = (socket: FakeSocket) =>
    (socket.sent.at(-1) as { submit: { _0: { submissionID: string; text: string; images?: string[] } } }).submit._0;
  const accept = (socket: FakeSocket) =>
    socket.receive({ submitted: { submissionID: lastSubmission(socket).submissionID, result: { accepted: {} } } });

  it('offers a request again when the host refuses the answer or the connection drops before it replies', async () => {
    const socket = await open(snapshot({ requests: [approval], turnState: 'waitingOnRequest' }));
    const allow = () => screen.getByRole('button', { name: 'Allow' }) as HTMLButtonElement;
    fireEvent.click(allow());
    expect(allow().disabled).toBe(true);
    socket.receive({ answered: { requestID: 'r1', accepted: false } });
    expect((await screen.findByRole('alert')).textContent).toContain('already answered');
    expect(allow().disabled).toBe(false);

    fireEvent.click(allow());
    act(() => socket.close());
    await waitFor(() => expect(FakeSocket.all).toHaveLength(2), { timeout: 2000 });
    act(() => FakeSocket.all[1].onopen?.());
    FakeSocket.all[1].receive(snapshot({ requests: [approval], turnState: 'waitingOnRequest' }));
    expect(allow().disabled).toBe(false);
  });

  it('says so when the host refuses to stop a turn or to change the queue', async () => {
    const socket = await open(snapshot({ turnState: 'active', queuedMessages: [{ submissionID: 'q', text: 'Later', createdAt: 1 }] }));
    fireEvent.click(screen.getByRole('button', { name: 'Stop' }));
    socket.receive({ interrupted: { accepted: false } });
    expect((await screen.findByRole('alert')).textContent).toContain('could not stop');
    fireEvent.click(screen.getByRole('button', { name: 'Remove' }));
    socket.receive({ queueUpdated: { submissionID: 'q', accepted: false } });
    await waitFor(() => expect(screen.getByRole('alert').textContent).toContain('could not be removed'));
  });

  it('keeps what was typed while the agent took the last message', async () => {
    const socket = await open();
    fireEvent.change(composer(), { target: { value: 'First' } });
    fireEvent.click(screen.getByRole('button', { name: 'Send' }));
    fireEvent.change(composer(), { target: { value: 'Second' } });
    accept(socket);
    await waitFor(() => expect((screen.getByRole('button', { name: 'Send' }) as HTMLButtonElement).disabled).toBe(false));
    expect(composer().value).toBe('Second');
  });

  it('keeps an unsent draft while Chat is closed', async () => {
    await open();
    fireEvent.change(composer(), { target: { value: 'Half a thought' } });
    cleanup();
    FakeSocket.all = [];
    await open();
    expect(composer().value).toBe('Half a thought');
  });

  it('keeps the conversation and tries again when the agent is briefly unavailable', async () => {
    const socket = await open(snapshot({ items: [{ id: 'i', kind: 'agent', text: 'Done', isComplete: true }] }));
    act(() => socket.close());
    await waitFor(() => expect(FakeSocket.all).toHaveLength(2), { timeout: 2000 });
    FakeSocket.all[1].receive({ unavailable: { reason: 'Not connected' } });
    expect(screen.getByText('Done')).toBeTruthy();
    expect(screen.getByRole('status').textContent).toBe('Not connected Reconnecting…');
    await waitFor(() => expect(FakeSocket.all).toHaveLength(3), { timeout: 3000 });
  });

  it('offers to try again when the conversation cannot be opened', async () => {
    await open({ unavailable: { reason: 'Not connected' } });
    expect(screen.getByText('Not connected')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
    await waitFor(() => expect(FakeSocket.all).toHaveLength(2));
  });

  it('follows the agent to a new conversation', async () => {
    const view = render(panel());
    await waitFor(() => expect(FakeSocket.all).toHaveLength(1));
    FakeSocket.all[0].receive(snapshot({ endedReason: 'The agent switched conversations.' }));
    expect(screen.queryByRole('textbox')).toBeNull();
    view.rerender(panel('D'));
    await waitFor(() => expect(FakeSocket.all).toHaveLength(2));
    FakeSocket.all[1].receive(snapshot());
    expect(composer()).toBeTruthy();
  });

  it('reconnects at once when the page is shown again', async () => {
    const socket = await open();
    // A suspended page can lose its socket without a close event.
    socket.readyState = 3;
    fireEvent(document, new Event('visibilitychange'));
    await waitFor(() => expect(FakeSocket.all).toHaveLength(2), { timeout: 300 });
  });

  describe('pasted images', () => {
    let pixels = 'AAAA';
    beforeEach(() => {
      pixels = 'AAAA';
      vi.stubGlobal('createImageBitmap', vi.fn(async (file: File) => {
        if (file.name === 'broken') throw new Error('decode');
        return { width: 6000, height: 3000, close() {} };
      }));
      vi.spyOn(HTMLCanvasElement.prototype, 'getContext').mockReturnValue({ drawImage() {} } as never);
      vi.spyOn(HTMLCanvasElement.prototype, 'toDataURL').mockImplementation(() => `data:image/png;base64,${pixels}`);
    });
    afterEach(() => vi.restoreAllMocks());
    const paste = (...names: string[]) => fireEvent.paste(composer(), {
      clipboardData: { files: names.map((name) => new File(['x'], name, { type: 'image/jpeg' })) },
    });
    const thumbnails = () => screen.queryAllByRole('button', { name: /Remove image/ });

    it('sends them as PNG, the only format the host takes, and keeps both of two quick pastes', async () => {
      const socket = await open(snapshot({ supportsImages: true }));
      paste('a');
      paste('b');
      await waitFor(() => expect(thumbnails()).toHaveLength(2));
      fireEvent.click(screen.getByRole('button', { name: 'Send' }));
      expect(lastSubmission(socket).images).toEqual(['AAAA', 'AAAA']);
      accept(socket);
      await waitFor(() => expect(thumbnails()).toHaveLength(0));
    });

    it('refuses more than the host takes in one message', async () => {
      await open(snapshot({ supportsImages: true }));
      paste(...'123456789');
      expect((await screen.findByRole('alert')).textContent).toBe('Attach up to 8 images.');
      pixels = 'A'.repeat(3.6 * 1024 * 1024);
      paste('large');
      await waitFor(() => expect(screen.getByRole('alert').textContent).toBe('Images must total 2.5 MB or less.'));
      expect(thumbnails()).toHaveLength(0);
    });

    it('checks the limit again when a refused message comes back beside newer images', async () => {
      const socket = await open(snapshot({ supportsImages: true }));
      const send = () => fireEvent.click(screen.getByRole('button', { name: 'Send' }));
      paste(...'12345');
      await waitFor(() => expect(thumbnails()).toHaveLength(5));
      send();
      paste(...'6789');
      await waitFor(() => expect(thumbnails()).toHaveLength(4));
      socket.receive({ submitted: { submissionID: lastSubmission(socket).submissionID, result: { rejected: { _0: 'busy' } } } });
      await waitFor(() => expect(thumbnails()).toHaveLength(9));
      const sent = socket.sent.length;
      send();
      expect(screen.getByRole('alert').textContent).toBe('Attach up to 8 images.');
      expect(socket.sent).toHaveLength(sent);
    });

    it('says when an image cannot be read', async () => {
      await open(snapshot({ supportsImages: true }));
      paste('broken');
      expect((await screen.findByRole('alert')).textContent).toContain('could not be read');
    });
  });
});
