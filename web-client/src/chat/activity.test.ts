import { describe, expect, it } from 'vitest';
import fixture from '../../../Tests/GrafttyProtocolTests/Fixtures/chat-activity-rows.json';
import { liveLabel, messageContent, rowsOf } from './activity';
import type { ChatItem, ChatSnapshot } from './transcript';

const itemsOf = (rows: string[][]): ChatItem[] => rows.map(([kind, text, turnID, detail], index) =>
  ({ id: String(index), kind: kind as ChatItem['kind'], text, turnID, detail, isComplete: true }));

// @spec WEB-15.1: While showing an agent's conversation, the web client shall fold consecutive work into one row with the Mac's summary, short paths, file changes with counts, and previewed files.
describe('the transcript rules shared with native Chat', () => {
  it.each(fixture.cases)('$name', ({ items, rows, summaries, steps, diffs = [], previews = [] }) => {
    const actual = rowsOf(itemsOf(items), fixture.worktreePath);
    const work = actual.flatMap((row) => (row.isActivity ? [row] : []));
    expect(actual.map((row) => row.items.map(({ kind }) => kind))).toEqual(rows);
    expect(work.map(({ summary }) => summary)).toEqual(summaries);
    if (steps) expect(work.flatMap((row) => row.steps.map(({ text }) => text))).toEqual(steps);
    expect(work.flatMap((row) => row.diffs.map(({ title, diff }) => [title, diff.additions, diff.deletions]))).toEqual(diffs);
    expect(work.flatMap((row) => row.previews.map(({ displayPath }) => displayPath))).toEqual(previews);
  });
  it.each(fixture.messages)('separates attachments from $text', ({ text, shown, attachments }) => {
    expect(messageContent(text)).toEqual({ text: shown, attachments });
  });
});

it('keeps unchanged rows while text streams, so only the last one renders again', () => {
  const items = itemsOf([['user', 'Go', 't'], ['command', 'ls', 't'], ['agent', 'Do', 't']]);
  const before = rowsOf(items);
  const after = rowsOf([items[0], items[1], { ...items[2], text: 'Done' }], undefined, before);
  expect(after.map((row, index) => row === before[index])).toEqual([true, true, false]);
});

it('keeps a brief message that shares a cloud file out of the work around it', () => {
  const items = itemsOf([['tool', 'Search', 't'], ['agent', 'Here is the chart.', 't'], ['tool', 'Publish', 't']]);
  expect(rowsOf(items)).toHaveLength(1);
  expect(rowsOf([items[0], { ...items[1], cloudPreviews: [{}] }, items[2]])).toHaveLength(3);
});

it('names the running step only in the newest work of a running turn', () => {
  const items = itemsOf([['command', 'swift test', 't'], ['reasoning', 'Hm', 't']]);
  const chat = (last: boolean, turnState: ChatSnapshot['turnState'] = 'active') => {
    const list = [{ ...items[0], isComplete: false }, { ...items[1], isComplete: last }];
    return liveLabel(rowsOf(list).at(-1), { items: list, turnState } as ChatSnapshot);
  };
  expect(chat(true)).toBe('swift test');
  expect(chat(false)).toBe('Thinking…');
  expect(chat(true, 'waitingOnRequest')).toBe('Working…');
});
