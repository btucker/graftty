// Tells a person's words from the text Graftty adds to an agent's input, as native Chat does in
// Sources/GrafttyCommandUI/AgentChat/AgentChatPresentation.swift.
// Tests/GrafttyProtocolTests/Fixtures/chat-user-prompts.json pins both sides.
import type { ChatItem } from './transcript';

/** `ChatNotice`: an automated message. `detail` is what follows its first line. */
export interface Notice { kind: 'graftty' | 'forge' | 'task'; source: string; detail?: string; status?: string }

/** `from` names the agent that wrote the text and `notice` the automated source; without them, the person did. */
export interface PromptPart { from?: string; notice?: Notice; text: string }

/** `ManagedAgentPrompt.footer`, with the image markers that can follow it. */
const FOOTER = /\n\nManaged agent [^,\n]+, assignment [0-9A-F-]{36}\. You are (?:the primary|an ongoing|an additional) agent [\s\S]*?(?:when needed|inside this session)\.((?:\n\[image\])*)$/i;
/** `AgentChatWhy.invocation`. */
const WHY = /^Use the \$graftty-why skill for request [0-9A-F-]{36}\. /i;
/** A fenced example is the person's own text, so it matches first and is left alone. */
const ENVELOPE = /^[\t ]*(```+|~~~+)[^\n]*\n[\s\S]*?\n[\t ]*\1[\t ]*$|^[\t ]*<(graftty-(?:peer|system|forge)-message|task-notification)(\s[^>]*)?>([\s\S]*?)<\/\2>/gm;

const unescape = (text: string) => text.replace(/&quot;/g, '"').replace(/&apos;/g, "'").replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&');

function attribute(header: string, name: string): string {
  return unescape(new RegExp(`\\s${name}\\s*=\\s*"([^"]*)"`).exec(header)?.[1] ?? '');
}

/** An agent's own name, or its worktree's when the name is a generated one. */
function sender(address: string): string {
  // Only a path is an address. A session outside Graftty has a title, which can hold any character.
  if (address && !address.startsWith('/')) return address;
  const [worktree, name] = address.split('#', 2);
  if (name && !/^(codex|claude|antigravity)-[0-9a-f]+$/.test(name)) return name;
  return worktree.split('/').filter(Boolean).at(-1) ?? 'Agent';
}

const field = (name: string, text: string) => new RegExp(`<${name}>([\\s\\S]*?)</${name}>`).exec(text)?.[1].trim();

const FORGES: Record<string, string> = { github: 'GitHub', gitlab: 'GitLab' };

function noticePart(kind: Notice['kind'], source: string, message: string, status?: string): PromptPart {
  const [, text, rest] = /^([^\n]*)\n*([\s\S]*)$/.exec(message.trim())!;
  return { notice: { kind, source, ...(rest ? { detail: rest.trim() } : {}), ...(status ? { status } : {}) }, text };
}

function automated(name: string, header: string, body: string): PromptPart {
  if (name === 'graftty-system-message') return noticePart('graftty', 'Graftty', body);
  if (name === 'graftty-forge-message') {
    const provider = attribute(header, 'provider');
    return noticePart('forge', FORGES[provider] ?? (provider ? provider[0].toUpperCase() + provider.slice(1) : 'Repository'), body);
  }
  // A result can quote any tag, so look for the other fields before it.
  const [fields] = body.split('<result>', 1);
  const summary = field('summary', fields);
  if (!summary) return noticePart('task', 'Background task', `Update\n${body}`);
  const result = /<result>([\s\S]*)<\/result>/.exec(body)?.[1].trim();
  // A subagent's report can arrive as its own message. The result then only points the model to it.
  const report = result?.startsWith("This agent's report was delivered to you as a message") ? undefined : result;
  const lines = [summary.replace(/^Background command /, ''), field('event', fields), report];
  return noticePart('task', 'Background task', unescape(lines.filter((line) => line !== undefined).join('\n')), field('status', fields));
}

export function promptParts(text: string): PromptPart[] {
  if (WHY.test(text)) return [];
  const prompt = text.replace(FOOTER, '$1');
  if (!/<graftty-|<task-notification/.test(prompt)) return [{ text: prompt }];
  const parts: PromptPart[] = [];
  let cursor = 0;
  const own = (end?: number) => {
    const words = prompt.slice(cursor, end).trim();
    if (words) parts.push({ text: words });
  };
  for (const match of prompt.matchAll(ENVELOPE)) {
    const [whole, , name, header = '', body] = match;
    if (!name) continue;
    own(match.index);
    cursor = match.index + whole.length;
    if (name !== 'graftty-peer-message') {
      const part = automated(name, header, body);
      if (part.text) parts.push(part);
      continue;
    }
    const note = (attribute(header, 'graftty-history-encoding') === 'xml-v1' ? unescape(body) : body).trim();
    if (note) parts.push({ from: sender(attribute(header, 'agent')), text: note });
  }
  own();
  return parts;
}

/** Leaves out the turns that answer a "Why?" asked on another device, which shows them in their own panel. */
export function visibleItems(items: ChatItem[]): ChatItem[] {
  let turn: string | undefined;
  let why = false;
  return items.filter((item) => {
    if (item.kind === 'user') {
      // A message from an agent or a task that joins a hidden turn does not end it.
      if (why && item.isSteer && promptParts(item.text).every((part) => part.from !== undefined || part.notice)) return true;
      turn = item.turnID ?? item.id;
      why = WHY.test(item.text);
    } else if (item.turnID) {
      if (item.turnID !== turn) why = false;
      turn = item.turnID;
    }
    return !why || item.kind === 'notice';
  });
}
