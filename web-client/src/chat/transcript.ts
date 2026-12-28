// The viewer's half of Sources/GrafttyProtocol/AgentChat.swift.
// Tests/GrafttyProtocolTests/Fixtures/agent-chat-wire.json pins both sides.

export interface ChatBinding { agentID: string; assignmentID: string; conversationID: string }
export interface ChatItem {
  id: string;
  turnID?: string;
  kind: 'user' | 'agent' | 'reasoning' | 'command' | 'fileChange' | 'tool' | 'notice';
  text: string;
  detail?: string;
  submissionID?: string;
  isComplete: boolean;
  /** Why a step did not succeed. Missing while it has no result, and after a success. */
  outcome?: 'declined' | 'failed' | 'interrupted';
  isSteer?: boolean;
  /** Files a cloud agent shared with this message. */
  cloudPreviews?: object[];
}
export interface ChatQuestion {
  id: string;
  text: string;
  header?: string;
  options: { label: string; description?: string }[];
  multiSelect: boolean;
  allowsText: boolean;
}
export type Approval = 'accept' | 'acceptForSession' | 'decline' | 'cancel';
export type Decision = Approval | Record<string, string[]>;
export interface ChatRequest {
  id: string;
  kind: 'commandApproval' | 'fileChangeApproval' | 'other';
  summary: string;
  detail?: string;
  canAnswerInChat: boolean;
  questions?: ChatQuestion[];
  decisions?: Decision[];
  /** The item that cannot run until this is answered. */
  itemID?: string;
}
export interface ChatCommand { name: string; description: string; argumentHint?: string; invocation: string }
export interface QueuedMessage { submissionID: string; text: string; createdAt: number }
export interface ChatSnapshot {
  binding: ChatBinding;
  items: ChatItem[];
  turnState: 'idle' | 'active' | 'waitingOnRequest';
  requests: ChatRequest[];
  commands: ChatCommand[];
  sequence: number;
  endedReason?: string;
  queuedMessages?: QueuedMessage[];
  supportsImages?: boolean;
  supportsDocuments?: boolean;
  /** The terminal's unsent text: empty when there is none, missing when the host cannot tell. */
  terminalDraft?: string;
}
export type ChatEvent =
  | { item: { _0: ChatItem } }
  | { textDelta: { itemID: string; turnID?: string; kind: ChatItem['kind']; delta: string } }
  | { turnState: { _0: ChatSnapshot['turnState'] } }
  | { requestOpened: { _0: ChatRequest } }
  | { requestResolved: { id: string } }
  | { commands: { _0: ChatCommand[] } }
  | { ended: { reason: string } }
  | { queuedMessages: { _0: QueuedMessage[] } }
  | { terminalDraft: { _0?: string } };
export interface ChatUpdate { sequence: number; event: ChatEvent }

export interface Submission {
  binding: ChatBinding;
  submissionID: string;
  text: string;
  mode?: 'steer' | 'queue';
  images?: string[];
  documents?: { name: string; data: string }[];
  /** The terminal text this message may replace. The host refuses the send if the terminal holds something else. */
  expectedDraft?: string;
}
export type SubmissionResult = { accepted: object } | { rejected: { _0: string } } | { uncertain: object };
export type ClientMessage =
  | { open: { worktreePath: string; agentID: string; features: string[] } }
  | { submit: { _0: Submission } }
  | { answer: { binding: ChatBinding; requestID: string; decision: Decision } }
  | { cancelQueued: { binding: ChatBinding; submissionID: string } }
  | { promoteQueued: { binding: ChatBinding; submissionID: string } }
  | { interrupt: { binding: ChatBinding } };
export type ServerMessage =
  | { snapshot: { _0: ChatSnapshot } }
  | { update: { _0: ChatUpdate } }
  | { submitted: { submissionID: string; result: SubmissionResult } }
  | { answered: { requestID: string; accepted: boolean } }
  | { queueUpdated: { submissionID: string; accepted: boolean } }
  | { interrupted: { accepted: boolean } }
  | { unavailable: { reason: string } };

function replaceLast<T>(list: T[], matches: (value: T) => boolean, change: (value: T) => T): T[] | null {
  const index = list.findLastIndex(matches);
  return index < 0 ? null : list.with(index, change(list[index]));
}

/** Folds one update in, with `AgentChatTranscript.apply`'s rules. */
export function applyUpdate(chat: ChatSnapshot, { sequence, event }: ChatUpdate): ChatSnapshot {
  // History and live updates overlap after attaching.
  if (sequence <= chat.sequence) return chat;
  const next = { ...chat, sequence };
  if ('item' in event) {
    const item = event.item._0;
    // A start notice can arrive after its completed item, which is newer.
    next.items = replaceLast(chat.items, (row) => row.id === item.id, (row) => (row.isComplete && !item.isComplete ? row : item))
      ?? [...chat.items, item];
  } else if ('textDelta' in event) {
    const { itemID, turnID, kind, delta } = event.textDelta;
    next.items = replaceLast(chat.items, (row) => row.id === itemID, (row) => (row.isComplete ? row : { ...row, text: row.text + delta }))
      ?? [...chat.items, { id: itemID, turnID, kind, text: delta, isComplete: false }];
  } else if ('turnState' in event) {
    next.turnState = event.turnState._0;
  } else if ('requestOpened' in event) {
    const request = event.requestOpened._0;
    next.requests = replaceLast(chat.requests, (row) => row.id === request.id, () => request) ?? [...chat.requests, request];
  } else if ('requestResolved' in event) {
    next.requests = chat.requests.filter((row) => row.id !== event.requestResolved.id);
  } else if ('commands' in event) {
    next.commands = event.commands._0;
  } else if ('queuedMessages' in event) {
    next.queuedMessages = event.queuedMessages._0;
  } else if ('terminalDraft' in event) {
    next.terminalDraft = event.terminalDraft._0;
  } else if ('ended' in event) {
    Object.assign(next, { endedReason: event.ended.reason, requests: [], turnState: 'idle', queuedMessages: undefined });
  }
  return next;
}

const REJECTIONS: Record<string, string> = {
  busy: 'The agent is busy. Try again when the turn finishes.',
  ended: 'This conversation has ended.',
  staleBinding: 'This tab now holds a different conversation. Reopen Chat.',
  notController: 'Another device is controlling this agent.',
  draftChanged: 'The terminal draft changed. Review and send again.',
};

export const UNCERTAIN = 'The Mac could not confirm that the message arrived. Check the conversation before sending it again.';
export const UNAVAILABLE = 'The agent cannot take messages right now.';

/** Why a message was not sent, or null when it was. */
export function submissionProblem(result: SubmissionResult): string | null {
  if ('accepted' in result) return null;
  if ('rejected' in result) return REJECTIONS[result.rejected._0] ?? UNAVAILABLE;
  return UNCERTAIN;
}

/** Claude reads Chat through its terminal's input box, which explains most messages it cannot take. */
export function claudeProblem(problem: string, text: string): string {
  if (problem !== UNAVAILABLE) return problem;
  return /^\s*[/!]/.test(text) ? 'Slash commands and shell mode work only in the terminal.'
    : 'The terminal holds text that Chat cannot read. Clear it there, then send again.';
}

/** Commands matching a draft that is still just `/name`, prefix matches first. */
export function slashMatches(draft: string, commands: ChatCommand[]): ChatCommand[] {
  if (!/^\/\S*$/.test(draft)) return [];
  const query = draft.slice(1).toLowerCase();
  const starts = commands.filter((command) => command.name.toLowerCase().startsWith(query));
  return [...starts, ...commands.filter((command) => !starts.includes(command) && command.name.toLowerCase().includes(query))];
}
