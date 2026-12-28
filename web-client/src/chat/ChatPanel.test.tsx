import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import type { PromptPart } from './prompt';
import promptFixture from '../../../Tests/GrafttyProtocolTests/Fixtures/chat-user-prompts.json';
import wire from '../../../Tests/GrafttyProtocolTests/Fixtures/agent-chat-wire.json';
import { messageContent } from './activity';
import { ChatPanel } from './ChatPanel';
import { drafts } from './drafts';
import type { ChatEvent, ChatRequest, ChatSnapshot, ClientMessage, ServerMessage } from './transcript';

const prompts = promptFixture as { text: string; parts: PromptPart[] }[];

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

type PanelProps = Partial<Parameters<typeof ChatPanel>[0]>;
const panel = (conversationID = 'C', props: PanelProps = {}) =>
  <ChatPanel worktreePath="/repo/wt" agentID="claude-1" conversationID={conversationID} name="Builder" {...props} />;

async function open(message = snapshot(), props: PanelProps = {}) {
  render(panel('C', props));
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
  const observers = new Set<() => void>();
  resized = () => observers.forEach((callback) => callback());
  vi.stubGlobal('ResizeObserver', class {
    constructor(readonly callback: () => void) { observers.add(callback); }
    observe() {}
    disconnect() { observers.delete(this.callback); }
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
    const socket = await open(snapshot({ queuedMessages: [] }));
    const field = screen.getByRole('textbox', { name: 'Message Builder' }) as HTMLTextAreaElement;
    const send = async (result: { accepted: object } | { rejected: { _0: string } }) => {
      fireEvent.keyDown(field, { key: 'Enter' });
      const last = socket.sent.at(-1) as { submit: { _0: { submissionID: string; text: string; mode?: string } } };
      expect(last.submit._0).toMatchObject({ binding, text: 'Hi' });
      expect(last.submit._0.mode).toBe('steer');
      socket.receive({ submitted: { submissionID: last.submit._0.submissionID, result } });
    };
    fireEvent.change(field, { target: { value: 'Hi' } });
    await send({ rejected: { _0: 'draftChanged' } });
    expect((await screen.findByRole('alert')).textContent).toContain('terminal draft changed');
    expect(field.value).toBe('Hi');
    await send({ accepted: {} });
    await waitFor(() => expect(field.value).toBe(''));
  });

  // @spec WEB-10.7: While an agent is working, the web chat composer shall send a message into the current turn by default, offer to queue it with a button or Option-Return, and offer to stop the turn with a button or Escape.
  it('sends into the turn, queues and stops while the agent works', async () => {
    const socket = await open(snapshot({ turnState: 'active', queuedMessages: [] }));
    fireEvent.change(composer(), { target: { value: 'Now' } });
    fireEvent.keyDown(composer(), { key: 'Enter' });
    expect(socket.sent.at(-1)).toMatchObject({ submit: { _0: { mode: 'steer', text: 'Now' } } });
    accept(socket);
    await waitFor(() => expect((screen.getByRole('button', { name: 'Send now' }) as HTMLButtonElement).disabled).toBe(true));
    for (const queue of [() => fireEvent.keyDown(composer(), { key: 'Enter', altKey: true }), () => fireEvent.click(screen.getByRole('button', { name: 'Queue' }))]) {
      fireEvent.change(composer(), { target: { value: 'Next' } });
      await waitFor(() => expect((screen.getByRole('button', { name: 'Queue' }) as HTMLButtonElement).disabled).toBe(false));
      queue();
      expect(socket.sent.at(-1)).toMatchObject({ submit: { _0: { mode: 'queue', text: 'Next' } } });
      accept(socket);
      await waitFor(() => expect(composer().value).toBe(''));
    }
    fireEvent.keyDown(composer(), { key: 'Escape' });
    expect(socket.sent.at(-1)).toEqual({ interrupt: { binding } });
    expect((screen.getByRole('button', { name: 'Stop' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('only queues while a request is open, because the terminal would take the text as its answer', async () => {
    const socket = await open(snapshot({ turnState: 'waitingOnRequest', queuedMessages: [], requests: [approval] }));
    fireEvent.change(composer(), { target: { value: 'Next' } });
    fireEvent.keyDown(composer(), { key: 'Enter' });
    expect(socket.sent).toHaveLength(1);
    fireEvent.click(screen.getByRole('button', { name: 'Queue' }));
    expect(socket.sent.at(-1)).toMatchObject({ submit: { _0: { mode: 'queue' } } });
  });

  // @spec WEB-10.6: While an agent waits for an approval or an answer in web chat, the application shall offer only the decisions the host accepts, and shall offer to open the terminal for a request it cannot answer.
  it('offers the decisions a request allows and answers questions', async () => {
    const requests: ChatRequest[] = [
      { id: 'r1', kind: 'commandApproval', summary: 'Run ls', canAnswerInChat: true, decisions: ['accept', 'decline'] },
      { id: 'r3', kind: 'other', summary: 'Pick a theme', canAnswerInChat: false },
      { id: 'r2', kind: 'other', summary: 'Which?', canAnswerInChat: false,
        questions: [{ id: 'q1', text: 'Which?', options: [{ label: 'Yes' }, { label: 'No' }], multiSelect: false, allowsText: true }] },
    ];
    const onTerminal = vi.fn();
    const socket = await open(snapshot({ requests, turnState: 'waitingOnRequest' }), { onTerminal });
    expect(screen.queryByRole('button', { name: 'Approve for session' })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Answer in Terminal' }));
    expect(onTerminal).toHaveBeenCalledOnce();
    fireEvent.click(screen.getByRole('button', { name: 'Approve' }));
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

  // @spec WEB-15.9: When the conversation shows a message whose delivery the host could not confirm, web chat shall withdraw the warning, and shall clear the message from the composer unless the person has changed it.
  it('takes an uncertain message back out of the composer once the conversation shows that it arrived', async () => {
    const socket = await open(snapshot({ queuedMessages: [], terminalDraft: '' }));
    const field = screen.getByRole('textbox', { name: 'Message Builder' }) as HTMLTextAreaElement;
    const uncertain = async (text: string) => {
      fireEvent.change(field, { target: { value: text } });
      fireEvent.keyDown(field, { key: 'Enter' });
      const { submissionID } = (socket.sent.at(-1) as { submit: { _0: { submissionID: string } } }).submit._0;
      socket.receive({ submitted: { submissionID, result: { uncertain: {} } } });
      await screen.findByRole('alert');
      expect(field.value).toBe(text);
      return submissionID;
    };
    const arrived = (sequence: number, submissionID: string, text: string) => socket.receive(update(sequence,
      { item: { _0: { id: `row-${sequence}`, kind: 'user', text, submissionID, isComplete: true } } }));

    arrived(2, await uncertain('Run it'), 'Run it');
    await waitFor(() => expect(field.value).toBe(''));
    expect(screen.queryByRole('alert')).toBeNull();

    // What the person has changed since is theirs to keep.
    const id = await uncertain('Run it');
    fireEvent.change(field, { target: { value: 'Run it twice' } });
    arrived(3, id, 'Run it');
    await waitFor(() => expect(screen.queryByRole('alert')).toBeNull());
    expect(field.value).toBe('Run it twice');
  });

  it('keeps what the person added around an uncertain message once it arrives', async () => {
    const socket = await open(snapshot({ queuedMessages: [], terminalDraft: '', supportsDocuments: true }));
    const field = screen.getByRole('textbox', { name: 'Message Builder' }) as HTMLTextAreaElement;
    const sendIt = () => {
      fireEvent.change(field, { target: { value: 'Run it' } });
      fireEvent.keyDown(field, { key: 'Enter' });
      return (socket.sent.at(-1) as { submit: { _0: { submissionID: string } } }).submit._0.submissionID;
    };
    const uncertain = async (submissionID: string) => {
      socket.receive({ submitted: { submissionID, result: { uncertain: {} } } });
      await screen.findByRole('alert');
    };
    const arrived = async (sequence: number, submissionID: string) => {
      socket.receive(update(sequence, { item: { _0: { id: `row-${sequence}`, kind: 'user', text: 'Run it', submissionID, isComplete: true } } }));
      await waitFor(() => expect(screen.queryByRole('alert')).toBeNull());
    };

    // Typed while the send was still on its way.
    const first = sendIt();
    fireEvent.change(field, { target: { value: 'Then this' } });
    await uncertain(first);
    expect(field.value).toBe('Run it\n\nThen this');
    await arrived(2, first);
    expect(field.value).toBe('Then this');

    // Attached after the warning.
    const second = sendIt();
    await uncertain(second);
    fireEvent.change(document.querySelector('input[type=file]')!, { target: { files: [new File(['log'], 'build.log')] } });
    await screen.findByRole('button', { name: 'Remove build.log' });
    await arrived(3, second);
    expect(field.value).toBe('');
    expect(screen.getByRole('button', { name: 'Remove build.log' })).toBeTruthy();

    // A newer problem is not the warning that the message settles.
    const third = sendIt();
    await uncertain(third);
    fireEvent.change(document.querySelector('input[type=file]')!, { target: { files: [new File([], 'empty.log')] } });
    await waitFor(() => expect(screen.getByRole('alert').textContent).toBe('That file is empty.'));
    socket.receive(update(4, { item: { _0: { id: 'row-4', kind: 'user', text: 'Run it', submissionID: third, isComplete: true } } }));
    await waitFor(() => expect(field.value).toBe(''));
    expect(screen.getByRole('alert').textContent).toBe('That file is empty.');
  });

  // @spec WEB-15.10: If Claude cannot take a message from web chat, then the application shall keep the message in the composer and say whether it is a terminal command or whether the terminal holds text that Chat cannot read.
  it('says why Claude cannot take a command or a message while its terminal holds unreadable text', async () => {
    const socket = await open();
    const field = screen.getByRole('textbox', { name: 'Message Builder' }) as HTMLTextAreaElement;
    const refuse = (text: string) => {
      fireEvent.change(field, { target: { value: text } });
      fireEvent.keyDown(field, { key: 'Enter' });
      const { submissionID } = (socket.sent.at(-1) as { submit: { _0: { submissionID: string } } }).submit._0;
      socket.receive({ submitted: { submissionID, result: { rejected: { _0: 'unavailable' } } } });
    };
    refuse('/cost');
    expect((await screen.findByRole('alert')).textContent).toBe('Slash commands and shell mode work only in the terminal.');
    refuse('Hello');
    await waitFor(() => expect(screen.getByRole('alert').textContent).toBe('The terminal holds text that Chat cannot read. Clear it there, then send again.'));
    expect(field.value).toBe('Hello');
  });

  it('stays at the end when the space for the conversation shrinks', async () => {
    await open(snapshot({ items: [{ id: 'i', kind: 'agent', text: 'Done', isComplete: true }] }));
    const scroller = screen.getByText('Done').closest('.chat-scroll')!;
    Object.defineProperty(scroller, 'scrollHeight', { value: 900, configurable: true });
    resized();
    expect(scroller.scrollTop).toBe(900);
  });

  // @spec WEB-10.12: When a chat message holds text that the person did not write, the web client shall leave out Graftty's own instructions and Why requests, shall fold another agent's note under that agent's name, and shall show a Graftty, forge or background task message as a quiet line with its source, which expands when there is more text.
  it('shows as the person’s words only what the person wrote', async () => {
    const user = (id: string, text: string) => ({ id, turnID: id, kind: 'user' as const, text, isComplete: true });
    const reply = (turnID: string, text: string) => ({ id: `${turnID}-reply`, turnID, kind: 'agent' as const, text, isComplete: true });
    await open(snapshot({ items: [
      ...prompts.map(({ text }, index) => user(`p${index}`, text)),
      user('why', prompts.find((prompt) => prompt.parts.length === 0)!.text), reply('why', 'Because.'),
      user('next', 'Go on.'), reply('next', 'Done.'),
    ] }));
    const own = [...document.querySelectorAll('.chat-user')].map((bubble) => bubble.textContent);
    expect(own).toEqual([...prompts.flatMap(({ parts }) => parts.filter((part) => part.from === undefined && !part.notice).map((part) => messageContent(part.text).text)), 'Go on.']);
    const notes = [...document.querySelectorAll('.chat-peer')].map((note) => [note.querySelector('summary')?.textContent, note.querySelector('p')?.textContent]);
    expect(notes).toEqual(prompts.flatMap(({ parts }) => parts.filter((part) => part.from !== undefined).map((part) => [`${part.from} sent a note`, part.text])));
    const lines = [...document.querySelectorAll('.chat-automated')].map((line) => ({
      source: line.querySelector('.chat-source')?.textContent, text: line.querySelector('.chat-headline')?.textContent, detail: line.querySelector('p')?.textContent,
    }));
    expect(lines).toEqual(prompts.flatMap(({ parts }) => parts.flatMap(({ notice, text }) => (notice ? [{ source: notice.source, text, detail: notice.detail }] : []))));
    expect(screen.queryByText('Because.')).toBeNull();
    expect(screen.getByText('Done.')).toBeTruthy();
  });

  it('keeps a Why turn hidden when a background task reports during it', async () => {
    const item = (id: string, kind: 'user' | 'agent', text: string, isSteer?: boolean) => ({ id, turnID: 'why', kind, text, isComplete: true, isSteer });
    await open(snapshot({ items: [
      item('why', 'user', prompts.find((prompt) => prompt.parts.length === 0)!.text),
      item('task', 'user', '<task-notification>\n<summary>Tests passed</summary>\n</task-notification>', true),
      item('answer', 'agent', 'Because.'),
    ] }));
    expect(screen.getByText('Tests passed')).toBeTruthy();
    expect(screen.queryByText('Because.')).toBeNull();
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
    const allow = () => screen.getByRole('button', { name: 'Approve' }) as HTMLButtonElement;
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

  // @spec WEB-15.2: When an agent asks questions in web chat, the application shall show each one's heading, choices and whether several may be chosen, let the person change or withdraw a choice, and keep unsent answers while the terminal is shown.
  it('keeps a half-finished answer while the terminal is shown', async () => {
    const questions = [
      { id: 'a', text: 'Which?', header: 'Theme', options: [{ label: 'One' }, { label: 'Two' }], multiSelect: true, allowsText: false },
      { id: 'b', text: 'Why?', options: [{ label: 'Speed' }], multiSelect: false, allowsText: true },
    ];
    const asking = snapshot({ turnState: 'waitingOnRequest', requests: [{ id: 'kept', kind: 'other', summary: '', canAnswerInChat: false, questions }] });
    const choice = (name: string) => screen.getByRole('button', { name });
    const pressed = (name: string) => choice(name).getAttribute('aria-pressed') === 'true';
    await open(asking);
    expect(screen.getByText('Theme')).toBeTruthy();
    expect(screen.getAllByText('Select all that apply')).toHaveLength(1);
    fireEvent.click(choice('Two'));
    fireEvent.click(choice('One'));
    fireEvent.click(choice('Speed'));
    fireEvent.click(choice('Speed'));
    expect(pressed('Speed')).toBe(false);
    cleanup();
    FakeSocket.all = [];
    const socket = await open(asking);
    expect([pressed('One'), pressed('Two')]).toEqual([true, true]);
    fireEvent.change(screen.getByRole('textbox', { name: 'Your answer to: Why?' }), { target: { value: 'Less code' } });
    fireEvent.click(choice('Send answer'));
    expect(socket.sent.at(-1)).toMatchObject({ answer: { requestID: 'kept', decision: { a: ['One', 'Two'], b: ['Less code'] } } });
    expect(screen.getByText('Sending…')).toBeTruthy();
    socket.receive({ answered: { requestID: 'kept', accepted: true } });
    expect(await screen.findByText('Sent')).toBeTruthy();
  });

  it('offers the terminal when the agent waits for something the host did not describe', async () => {
    await open(snapshot({ turnState: 'waitingOnRequest' }), { onTerminal: () => {} });
    expect(screen.getByText('Agent needs an answer')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Answer in Terminal' })).toBeTruthy();
  });

  // @spec WEB-15.3: When an agent stops with a question, its web chat shall show the question and its choices while the agent is idle and its terminal holds no unsent text.
  it('shows a stopped agent’s question only while a reply can be typed for it', async () => {
    const socket = await open(snapshot(), { question: <p>Ship it?</p> });
    expect(screen.queryByText('Ship it?')).toBeNull();
    socket.receive(update(2, { terminalDraft: { _0: '' } }));
    expect(screen.getByText('Ship it?')).toBeTruthy();
    socket.receive(update(3, { terminalDraft: { _0: 'half' } }));
    expect(screen.queryByText('Ship it?')).toBeNull();
  });

  // @spec WEB-15.4: While an agent's terminal holds unsent text, an untouched web chat composer shall show that text, and when it changes after the person edited the composer, the application shall show it and replace it only when the person chooses to.
  it('follows the terminal’s unsent text and replaces it only on request', async () => {
    const socket = await open(snapshot({ terminalDraft: 'hal', queuedMessages: [] }));
    expect(composer().value).toBe('hal');
    socket.receive(update(2, { terminalDraft: { _0: 'half' } }));
    expect(composer().value).toBe('half');
    fireEvent.change(composer(), { target: { value: 'Mine' } });
    socket.receive(update(3, { terminalDraft: { _0: 'other' } }));
    expect(composer().value).toBe('Mine');
    expect(screen.getByText('The terminal holds “other”.')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Replace it when I send' }));
    fireEvent.click(screen.getByRole('button', { name: 'Send' }));
    expect(lastSubmission(socket)).toMatchObject({ text: 'Mine', expectedDraft: 'other' });
    accept(socket);
    await waitFor(() => expect(composer().value).toBe(''));
    // The sent text leaves the terminal a moment later and must not come back here.
    socket.receive(update(4, { terminalDraft: { _0: '' } }));
    expect(composer().value).toBe('');
    socket.receive(update(5, { terminalDraft: { _0: 'new' } }));
    expect(composer().value).toBe('new');
  });

  it('keeps what the person typed when they take the terminal’s text', async () => {
    const socket = await open(snapshot({ terminalDraft: 'hal', queuedMessages: [] }));
    fireEvent.change(composer(), { target: { value: 'Mine' } });
    socket.receive(update(2, { terminalDraft: { _0: 'other' } }));
    fireEvent.click(screen.getByRole('button', { name: 'Edit it here' }));
    expect(composer().value).toBe('other\n\nMine');
    fireEvent.click(screen.getByRole('button', { name: 'Send' }));
    expect(lastSubmission(socket)).toMatchObject({ expectedDraft: 'other' });
  });

  it('does not repeat text that the terminal and the composer both hold', async () => {
    const socket = await open(snapshot({ terminalDraft: '', queuedMessages: [] }));
    fireEvent.change(composer(), { target: { value: 'Same' } });
    socket.receive(update(2, { terminalDraft: { _0: 'Same' } }));
    fireEvent.click(screen.getByRole('button', { name: 'Edit it here' }));
    expect(composer().value).toBe('Same');
  });

  it('offers the rest of a long message once a narrower pane cuts it', async () => {
    await open(snapshot({ items: [{ id: 'i', kind: 'user', text: 'Words '.repeat(80), isComplete: true }] }));
    expect(screen.queryByRole('button', { name: 'Show more' })).toBeNull();
    Object.defineProperty(document.querySelector('.chat-words')!, 'scrollHeight', { value: 400 });
    act(() => resized());
    expect(screen.getByRole('button', { name: 'Show more' })).toBeTruthy();
  });

  // @spec WEB-15.5: When the person edits a queued message in web chat, or presses Up in an empty composer, the application shall take the message out of the queue and put its text in the composer.
  it('moves a queued message back to the composer', async () => {
    const queuedMessages = [{ submissionID: 'q1', text: 'First', createdAt: 1 }, { submissionID: 'q2', text: 'Last', createdAt: 2 }];
    const socket = await open(snapshot({ turnState: 'active', queuedMessages }));
    fireEvent.keyDown(composer(), { key: 'ArrowUp' });
    expect(socket.sent.at(-1)).toEqual({ cancelQueued: { binding, submissionID: 'q2' } });
    fireEvent.change(composer(), { target: { value: 'typed' } });
    socket.receive({ queueUpdated: { submissionID: 'q2', accepted: true } });
    await waitFor(() => expect(composer().value).toBe('Last\n\ntyped'));
  });

  it('changes the queue one step at a time, so a message taken back is not lost', async () => {
    const socket = await open(snapshot({ turnState: 'active', queuedMessages: [{ submissionID: 'q1', text: 'First', createdAt: 1 }] }));
    fireEvent.click(screen.getByRole('button', { name: 'Edit' }));
    const sent = socket.sent.length;
    fireEvent.click(screen.getAllByRole('button', { name: 'Send now' })[0]);
    fireEvent.click(screen.getByRole('button', { name: 'Remove' }));
    expect(socket.sent).toHaveLength(sent);
    socket.receive({ queueUpdated: { submissionID: 'q1', accepted: true } });
    await waitFor(() => expect(composer().value).toBe('First'));
    expect((screen.getByRole('button', { name: 'Remove' }) as HTMLButtonElement).disabled).toBe(false);
  });

  // @spec WEB-15.6: While the person types a slash command in web chat, the application shall list matching commands with their arguments, move through them with the arrow keys, choose with Return or Tab, and close the list with Escape.
  it('chooses a command with the keyboard or from the list of all commands', async () => {
    const commands = ['compact', 'context'].map((name) => ({ name, description: `Do ${name}`, argumentHint: '[x]', invocation: `/${name}` }));
    await open(snapshot({ commands }));
    fireEvent.change(composer(), { target: { value: '/co' } });
    expect(screen.getAllByText('[x]')).toHaveLength(2);
    fireEvent.keyDown(composer(), { key: 'ArrowDown' });
    fireEvent.keyDown(composer(), { key: 'Enter' });
    expect(composer().value).toBe('/context ');
    fireEvent.change(composer(), { target: { value: '/co' } });
    fireEvent.keyDown(composer(), { key: 'Escape' });
    expect(screen.queryByRole('listbox')).toBeNull();
    fireEvent.change(composer(), { target: { value: '' } });
    fireEvent.click(screen.getByRole('button', { name: 'Commands' }));
    fireEvent.click(screen.getByRole('option', { name: /compact/ }));
    expect(composer().value).toBe('/compact ');
  });

  it('closes the list of all commands with Escape instead of stopping the turn', async () => {
    const commands = [{ name: 'compact', description: 'Do compact', invocation: '/compact' }];
    const socket = await open(snapshot({ commands, turnState: 'active', queuedMessages: [{ submissionID: 'q', text: 'Later', createdAt: 1 }] }));
    const browse = () => fireEvent.click(screen.getByRole('button', { name: 'Commands' }));
    browse();
    fireEvent.keyDown(composer(), { key: 'ArrowUp' });
    fireEvent.keyDown(composer(), { key: 'Escape' });
    expect(screen.queryByRole('listbox')).toBeNull();
    expect(socket.sent).toHaveLength(1);
    fireEvent.change(composer(), { target: { value: 'Now' } });
    browse();
    fireEvent.keyDown(composer(), { key: 'Enter' });
    expect(screen.queryByRole('listbox')).toBeNull();
  });

  it('scrolls the command list only when the highlighted command changes', async () => {
    const scrollIntoView = vi.fn();
    Element.prototype.scrollIntoView = scrollIntoView;
    try {
      const commands = ['compact', 'context'].map((name) => ({ name, description: '', invocation: `/${name}` }));
      const socket = await open(snapshot({ commands, turnState: 'active', queuedMessages: [] }));
      fireEvent.change(composer(), { target: { value: '/co' } });
      expect(scrollIntoView).toHaveBeenCalled();
      scrollIntoView.mockClear();
      socket.receive(update(2, { textDelta: { itemID: 'x', kind: 'agent', delta: 'Hel' } }));
      expect(scrollIntoView).not.toHaveBeenCalled();
      fireEvent.keyDown(composer(), { key: 'ArrowDown' });
      expect(scrollIntoView).toHaveBeenCalledOnce();
    } finally {
      Reflect.deleteProperty(Element.prototype, 'scrollIntoView');
    }
  });

  it('opens work, its output and its diff on request', async () => {
    const output = Array.from({ length: 12 }, (_, index) => `line ${index + 1}`).join('\n');
    await open(snapshot({ items: [
      { id: 'c', turnID: 't', kind: 'command', text: 'cat /repo/wt/a.txt', detail: output, isComplete: true },
      { id: 'e', turnID: 't', kind: 'fileChange', text: '/repo/wt/a.txt', detail: '-old\n+new', isComplete: true },
    ] }));
    expect(screen.queryByText('cat a.txt')).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Edited a.txt, ran 1 command' }));
    fireEvent.click(screen.getByRole('button', { name: 'cat a.txt' }));
    expect(screen.getByText('cat /repo/wt/a.txt')).toBeTruthy();
    expect(screen.queryByText(/line 4\b/)).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Full output (12 lines)' }));
    expect(screen.getByText(/line 4\b/)).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'a.txt, 1 added, 1 removed' }));
    expect(screen.getByText('+new').dataset.kind).toBe('addition');
  });

  // @spec WEB-15.7: While the person reads earlier messages in web chat, new text shall not move the page, and the application shall offer to go to the latest message.
  it('offers the latest message after scrolling up', async () => {
    const reply = { id: 'i', kind: 'agent' as const, text: 'Done', isComplete: true };
    const socket = await open(snapshot({ items: [reply] }));
    const scroller = screen.getByText('Done').closest('.chat-scroll')!;
    Object.defineProperty(scroller, 'scrollHeight', { value: 900, configurable: true });
    socket.receive(update(2, { item: { _0: { ...reply, text: 'Done.' } } }));
    expect(scroller.scrollTop).toBe(900);
    // The page grew or the footer took space: nobody scrolled up.
    Object.defineProperty(scroller, 'scrollHeight', { value: 1000 });
    fireEvent.scroll(scroller);
    expect(screen.queryByRole('button', { name: '↓ Latest' })).toBeNull();
    scroller.scrollTop = 100;
    fireEvent.scroll(scroller);
    socket.receive(update(3, { item: { _0: { ...reply, id: 'j', text: 'More' } } }));
    expect(scroller.scrollTop).toBe(100);
    fireEvent.click(screen.getByRole('button', { name: '↓ Latest' }));
    expect(scroller.scrollTop).toBe(1000);
    expect(screen.queryByRole('button', { name: '↓ Latest' })).toBeNull();
  });

  // @spec WEB-15.8: When an agent's reply holds a callout, code or a path on its own host, the web client shall style the callout, colour the code, and show the path as text rather than as a link the browser cannot open.
  it('formats a finished reply', async () => {
    const text = '> [!WARNING]\n> Careful\n\n```swift\nlet a = 1\n```\n\n[file](/repo/wt/a.swift) [site](https://example.org)';
    await open(snapshot({ items: [{ id: 'i', kind: 'agent', text, isComplete: true }] }));
    expect(screen.getByText('Careful').closest('blockquote')!.dataset.kind).toBe('warning');
    expect(screen.getByText('let').className).toContain('hljs-keyword');
    expect(screen.queryByRole('link', { name: 'file' })).toBeNull();
    expect(screen.getByRole('link', { name: 'site' })).toBeTruthy();
  });

  it('links to a web picture, because this page may not load one', async () => {
    const text = '![Chart](https://example.org/chart.png) [![Badge](https://example.org/badge.svg)](https://example.org/build)';
    await open(snapshot({ items: [{ id: 'i', kind: 'agent', text, isComplete: true }] }));
    expect(document.querySelector('.chat-agent img')).toBeNull();
    expect(screen.getAllByRole('link').map((link) => [link.textContent, link.getAttribute('href')]))
      .toEqual([['Chart', 'https://example.org/chart.png'], ['Badge', 'https://example.org/build']]);
  });

  it('cuts a document name to the 255 bytes the host accepts, and keeps its extension', async () => {
    await open(snapshot({ supportsDocuments: true, queuedMessages: [] }));
    fireEvent.paste(composer(), { clipboardData: { files: [new File(['abc'], `${'題'.repeat(120)}.pdf`, { type: 'application/pdf' })] } });
    const label = (await screen.findByRole('button', { name: /^Remove / })).getAttribute('aria-label')!;
    expect(label).toMatch(/題\.pdf$/);
    expect(new TextEncoder().encode(label.slice('Remove '.length)).length).toBeLessThanOrEqual(255);
  });

  it('refuses a file over the limit without reading it', async () => {
    await open(snapshot({ supportsDocuments: true, queuedMessages: [] }));
    const read = vi.spyOn(FileReader.prototype, 'readAsDataURL');
    const film = new File(['x'], 'film.mov', { type: 'video/quicktime' });
    Object.defineProperty(film, 'size', { value: 2 ** 31 });
    fireEvent.paste(composer(), { clipboardData: { files: [film] } });
    expect((await screen.findByRole('alert')).textContent).toBe('Attachments must total 4 MB or less.');
    expect(read).not.toHaveBeenCalled();
    read.mockRestore();
  });

  it('attaches documents under a name the host accepts', async () => {
    const socket = await open(snapshot({ supportsDocuments: true, queuedMessages: [] }));
    fireEvent.paste(composer(), { clipboardData: { files: [new File(['abc'], 'a:b.txt', { type: 'text/plain' })] } });
    expect(await screen.findByRole('button', { name: 'Remove a-b.txt' })).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Send' }));
    expect(lastSubmission(socket)).toMatchObject({ text: '', documents: [{ name: 'a-b.txt', data: 'YWJj' }] });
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

    it('waits for an attachment before it sends the message', async () => {
      const socket = await open(snapshot({ supportsImages: true }));
      fireEvent.change(composer(), { target: { value: 'Look' } });
      paste('a');
      const sent = socket.sent.length;
      fireEvent.keyDown(composer(), { key: 'Enter' });
      expect(socket.sent).toHaveLength(sent);
      expect(composer().value).toBe('Look');
      await waitFor(() => expect(thumbnails()).toHaveLength(1));
      fireEvent.keyDown(composer(), { key: 'Enter' });
      expect(lastSubmission(socket)).toMatchObject({ text: 'Look', images: ['AAAA'] });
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

    it('attaches a picture the browser cannot redraw as a file, where the agent takes files', async () => {
      await open(snapshot({ supportsImages: true, supportsDocuments: true }));
      paste('a', 'broken');
      expect(await screen.findByRole('button', { name: 'Remove broken' })).toBeTruthy();
      expect(thumbnails()).toHaveLength(1);
    });

    it('says when an image cannot be read', async () => {
      await open(snapshot({ supportsImages: true }));
      paste('broken');
      expect((await screen.findByRole('alert')).textContent).toContain('could not be read');
    });
  });
});
