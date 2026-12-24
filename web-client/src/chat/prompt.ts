// Tells a person's words from the text Graftty adds to an agent's input, as native Chat does in
// Sources/GrafttyCommandUI/AgentChat/AgentChatPresentation.swift.
// Tests/GrafttyProtocolTests/Fixtures/chat-user-prompts.json pins both sides.
import type { ChatItem } from './transcript';

/** `from` names the agent that wrote the text; without it, the person did. */
export interface PromptPart { from?: string; text: string }

/** `ManagedAgentPrompt.footer`, with the image markers that can follow it. */
const FOOTER = /\n\nManaged agent [^,\n]+, assignment [0-9A-F-]{36}\. You are (?:the primary|an ongoing|an additional) agent [\s\S]*?(?:when needed|inside this session)\.((?:\n\[image\])*)$/i;
/** `AgentChatWhy.invocation`. */
const WHY = /^Use the \$graftty-why skill for request [0-9A-F-]{36}\. /i;
/** A fenced example is the person's own text, so it matches first and is left alone. */
const ENVELOPE = /^[\t ]*(```+|~~~+)[^\n]*\n[\s\S]*?\n[\t ]*\1[\t ]*$|^[\t ]*<(graftty-(?:peer|system|forge)-message)(\s[^>]*)?>([\s\S]*?)<\/\2>/gm;

const unescape = (text: string) => text.replace(/&quot;/g, '"').replace(/&apos;/g, "'").replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&');

function attribute(header: string, name: string): string {
  return unescape(new RegExp(`\\s${name}\\s*=\\s*"([^"]*)"`).exec(header)?.[1] ?? '');
}

/** An agent's own name, or its worktree's when the name is a generated one. */
function sender(address: string): string {
  const [worktree, name] = address.split('#', 2);
  if (name && !/^(codex|claude|antigravity)-[0-9a-f]+$/.test(name)) return name;
  return worktree.split('/').filter(Boolean).at(-1) ?? 'Agent';
}

export function promptParts(text: string): PromptPart[] {
  if (WHY.test(text)) return [];
  const prompt = text.replace(FOOTER, '$1');
  if (!prompt.includes('<graftty-peer-message')) return [{ text: prompt }];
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
    if (name !== 'graftty-peer-message') continue;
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
      turn = item.turnID ?? item.id;
      why = WHY.test(item.text);
    } else if (item.turnID) {
      if (item.turnID !== turn) why = false;
      turn = item.turnID;
    }
    return !why || item.kind === 'notice';
  });
}
