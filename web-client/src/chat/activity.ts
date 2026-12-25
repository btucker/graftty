// How Chat condenses an agent's work into rows, as native Chat does in
// Sources/GrafttyCommandUI/AgentChat/AgentChatPresentation.swift and Sources/GrafttyProtocol/AgentChatDiff.swift.
// Tests/GrafttyProtocolTests/Fixtures/chat-activity-rows.json pins both sides.
import type { ChatItem, ChatSnapshot } from './transcript';

export type DiffLineKind = 'header' | 'hunk' | 'addition' | 'deletion' | 'context';
export interface Diff { lines: { kind: DiffLineKind; text: string }[]; additions: number; deletions: number }
export interface FileDiff { id: string; title: string; diff: Diff; raw: string }
export interface PreviewFileName { id: string; filename: string; displayPath: string }
/** `steps` are the items as shown: short paths, and repeated reads folded together. */
export interface ActivityRow {
  id: string; isActivity: true; items: ChatItem[]; steps: ChatItem[]; summary: string; diffs: FileDiff[]; previews: PreviewFileName[];
}
export type Row = ActivityRow | { id: string; isActivity: false; items: [ChatItem] };

const isWork = ({ kind }: ChatItem) => kind === 'command' || kind === 'tool' || kind === 'fileChange' || kind === 'reasoning';
const basename = (path: string) => path.replace(/\/+$/, '').split('/').at(-1) ?? '';
const lines = (text: string) => text.split('\n').map((line) => line.trim()).filter(Boolean);
const MAX_NARRATION_BYTES = 180;

/** `previous` lets unchanged groups keep their identity, so streaming renders only the last one again. */
export function rowsOf(items: ChatItem[], worktreePath?: string, previous: Row[] = []): Row[] {
  const known = new Map(previous.map((row) => [row.id, row]));
  const rows: Row[] = [];
  let group: ChatItem[] = [];
  const keep = (row: ChatItem[], make: () => Row) => {
    const old = known.get(row[0].id);
    rows.push(old && old.items.length === row.length && old.items.every((item, index) => item === row[index]) ? old : make());
  };
  const flush = () => {
    if (group.length === 0) return;
    const work = group;
    group = [];
    keep(work, () => activityRow(work, worktreePath));
  };
  items.forEach((item, index) => {
    if (group.length > 0 && group.at(-1)!.turnID !== item.turnID) flush();
    const next = items[index + 1];
    // A brief remark joins the work around it once more work shows that it was narration.
    const narration = item.kind === 'agent' && !item.cloudPreviews && item.isComplete && group.length > 0 && !item.text.includes('\n')
      && new TextEncoder().encode(item.text).length <= MAX_NARRATION_BYTES
      && next !== undefined && next.turnID === item.turnID && isWork(next);
    if (isWork(item) || narration) { group.push(item); return; }
    flush();
    keep([item], () => ({ id: item.id, isActivity: false, items: [item] }));
  });
  flush();
  return rows;
}

function activityRow(items: ChatItem[], worktreePath?: string): ActivityRow {
  const steps = displaySteps(items, worktreePath);
  return { id: items[0].id, isActivity: true, items, steps, summary: summaryOf(steps), diffs: diffsOf(steps), previews: previewsOf(items, worktreePath) };
}

const filePath = (raw: string) => {
  if (!raw.startsWith('file://')) return raw;
  try { return decodeURIComponent(new URL(raw).pathname); } catch { return raw; }
};

export function displayPath(raw: string, root?: string): string {
  const path = filePath(raw);
  if (!root) return path;
  const prefix = root.endsWith('/') ? root : `${root}/`;
  if (path.startsWith(prefix)) return path.slice(prefix.length);
  // The conversation can come from another host with a different home folder.
  const home = /^\/(?:Users|home)\/[^/]+\//.exec(prefix)?.[0];
  return home && path.startsWith(home) ? `~/${path.slice(home.length)}` : path;
}

const PATHS = /(?<![\p{L}\p{N}_/:])(?:file:\/\/)?\/[^\s"'`|;<>]+/gu;
const shortPaths = (text: string, root?: string) => text.replace(PATHS, (path) => displayPath(path, root));

function displaySteps(items: ChatItem[], root?: string): ChatItem[] {
  const steps: ChatItem[] = [];
  const reads = new Map<string, { index: number; count: number }>();
  for (const item of items) {
    let { text } = item;
    if (item.kind === 'tool' && text.startsWith('Read: ')) {
      const source = filePath(text.slice(6));
      text = `Read ${displayPath(source, root)}`;
      const key = root && !source.startsWith('/') && !source.includes('://') ? `${root.replace(/\/$/, '')}/${source}` : source;
      const read = reads.get(key);
      if (item.isComplete && read) {
        read.count += 1;
        const step = steps[read.index];
        steps[read.index] = { ...step, text: `${text} ×${read.count}`, detail: [step.detail, item.detail].filter(Boolean).join('\n\n') || undefined };
        continue;
      }
      if (item.isComplete) reads.set(key, { index: steps.length, count: 1 });
    } else if (item.kind === 'fileChange') {
      text = text.split('\n').map((line) => displayPath(line, root)).join('\n');
    }
    steps.push(isWork(item) && item.kind !== 'reasoning' ? { ...item, text: shortPaths(text, root) } : item);
  }
  return steps;
}

const changedFiles = (text: string) => lines(text).filter((line) => line !== 'Changed files');

/** One line that states only what the agent reported. */
function summaryOf(steps: ChatItem[]): string {
  const files = new Map<string, string>();
  let unnamedFiles = false;
  const commands: string[] = [];
  const tools: string[] = [];
  const reads: string[] = [];
  for (const { kind, text } of steps) {
    const first = lines(text)[0] ?? '';
    if (kind === 'fileChange') {
      const paths = changedFiles(text).map((path) => path.replace(/^(?:\.\/)+/, '').replace(/(?<=.)\/+$/, ''))
        .filter((path) => path && !['/', '.', '..'].includes(path) && !['.', '..'].includes(basename(path)));
      if (paths.length === 0) unnamedFiles = true;
      for (const path of paths) if (!files.has(path)) files.set(path, basename(path));
    } else if (kind === 'command') {
      if (!/^graftty\s+context\s+(?:show|update)(?:\s|$)/.test(first)) commands.push(first);
    } else if (kind === 'tool') {
      if (!text.startsWith('Read ')) tools.push(first);
      else if (basename(text.slice(5).split(' ×')[0]) !== 'SKILL.md') reads.push(text.slice(5));
    }
  }
  const parts: string[] = [];
  if (unnamedFiles) parts.push('edited files');
  else if (files.size === 1) parts.push(`edited ${[...files.values()][0]}`);
  else if (files.size > 1) parts.push(`edited ${files.size} files`);
  if (reads.length > 0) parts.push(reads.length === 1 ? `read ${reads[0]}` : `read ${reads.length} files`);
  if (commands.length === 1) parts.push(parts.length === 0 && tools.length === 0 && commands[0] ? `ran ${commands[0]}` : 'ran 1 command');
  else if (commands.length > 1) parts.push(`ran ${commands.length} commands`);
  if (tools.length === 1) {
    if (parts.length === 0 && tools[0]) return tools[0];
    parts.push('used 1 tool');
  } else if (tools.length > 1) parts.push(`used ${tools.length} tools`);
  if (parts.length === 0) return 'Work details';
  const joined = parts.join(', ');
  return joined[0].toUpperCase() + joined.slice(1);
}

export function parseDiff(source: string): Diff {
  const diff: Diff = { lines: [], additions: 0, deletions: 0 };
  let inHunk = false;
  for (const text of source.split('\n')) {
    let kind: DiffLineKind = 'context';
    if (/^(?:diff |index |--- (?:a\/|\/dev\/null)|\+\+\+ (?:b\/|\/dev\/null))/.test(text) || (!inHunk && /^(?:---|\+\+\+) /.test(text))) kind = 'header';
    else if (text.startsWith('@@')) kind = 'hunk';
    else if (text.startsWith('+')) { kind = 'addition'; diff.additions += 1; }
    else if (text.startsWith('-')) { kind = 'deletion'; diff.deletions += 1; }
    if (kind !== 'header' && kind !== 'context') inHunk = true;
    diff.lines.push({ kind, text });
  }
  return diff;
}

/** Tells a real diff from an error or prose that happens to hold a line starting with a hyphen. */
export function isDiff({ lines: all, additions, deletions }: Diff): boolean {
  return additions + deletions > 0 && (all.some(({ kind }) => kind === 'header' || kind === 'hunk')
    || all.every(({ kind, text }) => kind !== 'context' || text === '' || text === '…' || /^[ \\]/.test(text)));
}

function diffsOf(steps: ChatItem[]): FileDiff[] {
  return steps.flatMap((step) => {
    if (step.kind !== 'fileChange' || !step.detail) return [];
    const diff = parseDiff(step.detail);
    if (!isDiff(diff)) return [];
    const paths = changedFiles(step.text);
    const title = paths.length > 1 ? `${paths[0]} +${paths.length - 1} more` : paths[0] ?? 'Edited files';
    return [{ id: step.id, title, diff, raw: step.detail }];
  });
}

function previewsOf(items: ChatItem[], root?: string): PreviewFileName[] {
  const previews = new Map<string, PreviewFileName>();
  for (const item of items) {
    if (item.kind !== 'command') continue;
    for (const raw of previewTargets(item.text)) {
      const path = displayPath(raw, root);
      if (!previews.has(path)) previews.set(path, { id: `${item.id}:${path}`, filename: basename(path) || path, displayPath: path });
    }
  }
  return [...previews.values()];
}

const OPTIONS_WITH_VALUES = ['--width', '--pad', '--pane', '--worktree'];

/** The files named in `graftty preview` and `graftty image` commands. */
export function previewTargets(command: string): string[] {
  let tokens = shellTokens(command);
  if (tokens.length >= 3 && /^(?:ba|z)?sh$/.test(basename(tokens[0])) && /^-(?:c|lc|cl)$/.test(tokens[1])) tokens = shellTokens(tokens[2]);
  const targets: string[] = [];
  for (let index = 0; index + 1 < tokens.length; index += 1) {
    if (basename(tokens[index]) !== 'graftty' || !['preview', 'image'].includes(tokens[index + 1])) continue;
    index += 2;
    for (; index < tokens.length && !['&&', ';', '||', '|'].includes(tokens[index]); index += 1) {
      const token = tokens[index];
      if (/^(?:\d*[<>]|&>)/.test(token)) { if (/^[12]?>$|^>>$|^<$/.test(token)) index += 1; }
      else if (token.startsWith('-')) { if (OPTIONS_WITH_VALUES.includes(token)) index += 1; }
      else targets.push(token);
    }
  }
  return targets;
}

function shellTokens(text: string): string[] {
  const tokens: string[] = [];
  let current = '';
  let quote: string | null = null;
  const end = () => { if (current) tokens.push(current); current = ''; };
  for (let index = 0; index < text.length; index += 1) {
    const char = text[index];
    if (char === '\\' && quote !== "'") { index += 1; current += text[index] ?? ''; }
    else if (quote) { if (char === quote) quote = null; else current += char; }
    else if (char === "'" || char === '"') quote = char;
    else if (/\s/.test(char)) end();
    else if (char === ';') { end(); tokens.push(';'); }
    else if (char === '&' && text[index + 1] === '&') { end(); tokens.push('&&'); index += 1; }
    else if (char === '|') { end(); if (text[index + 1] === '|') { tokens.push('||'); index += 1; } else tokens.push('|'); }
    else current += char;
  }
  end();
  return tokens;
}

/** A cancelled turn can leave unfinished steps in history, so only the newest work of a running turn counts as current. */
export function currentStep(row: Row | undefined, chat: ChatSnapshot): ChatItem | null {
  if (!row?.isActivity || chat.turnState !== 'active' || chat.endedReason || row.items.at(-1)?.id !== chat.items.at(-1)?.id) return null;
  const item = row.items.findLast(({ isComplete }) => !isComplete);
  return item ? row.steps.find(({ id }) => id === item.id) ?? item : null;
}

export function liveLabel(row: Row | undefined, chat: ChatSnapshot): string {
  const step = currentStep(row, chat);
  if (step) return step.kind === 'reasoning' ? 'Thinking…' : lines(step.text)[0] ?? 'Working…';
  const last = row?.items.at(-1);
  return last?.kind === 'agent' && !last.isComplete ? 'Writing…' : 'Working…';
}

/** Takes image markers and the image list Graftty adds out of a person's message. `attachments` holds their labels. */
export function messageContent(message: string): { text: string; attachments: string[] } {
  const attachments: string[] = [];
  const kept: string[] = [];
  const all = message.split('\n');
  for (let index = 0; index < all.length; index += 1) {
    const line = all[index].trim();
    if (line === '[image]') { attachments.push('Image'); continue; }
    if (line !== 'Read the attached images:' && line !== 'Read the following attached images before working on this task:') { kept.push(all[index]); continue; }
    for (let path; (path = /^(?:- )?((?:\/|~\/|file:\/\/).*)$/.exec(all[index + 1]?.trim() ?? '')?.[1]); index += 1) {
      attachments.push(basename(filePath(path)) || 'Attached image');
    }
  }
  return { text: kept.join('\n').trim(), attachments };
}
