import { describe, expect, it } from 'vitest';
import { agent, leaf, row } from '../testRows';
import type { AgentStop, AttentionRecap } from '../paneTypes';
import { markersOf, needsYou, noticesOf, queueActions, questionOf, routineStop, sectionsOf, statusOf, workspaceOf } from './status';

const recap = (extra: Partial<AttentionRecap> = {}): AttentionRecap => ({ title: 't', completed: 'Built it', next: '', ...extra });
const stop = (extra: Partial<AgentStop> = {}): AgentStop => ({ agentName: 'Claude', timestamp: 100, providerSessionKey: 'k', ...extra });
const asking = (name: string, timestamp = 100) =>
  row(name, { sidebar: { paneIDs: { [`s-${name}`]: 'slot' }, unseenAgentStop: stop({ timestamp, paneSlotID: 'slot', recap: recap({ need: 'Ship?' }) }) } });

describe('questionOf', () => {
  it('routes an answer to the pane whose slot stopped, with the exact occurrence the host expects', () => {
    const wt = row('a', {
      layout: { kind: 'split', direction: 'horizontal', ratio: 0.5, left: leaf('s1'), right: leaf('s2') },
      sidebar: { paneIDs: { s1: 'slot-1', s2: 'slot-2' }, unseenAgentStop: stop({ paneSlotID: 'slot-2', recap: recap({ need: 'Ship?' }) }) },
    });
    expect(questionOf(wt)).toMatchObject({
      text: 'Ship?', session: 's2', canAnswer: true,
      occurrence: { timestamp: 100, timestampExact: 100, text: 'Claude stopped', source: 'agentStop' },
    });
  });
  it('drops the question once that agent makes progress, but not when another agent does', () => {
    const wt = asking('a');
    expect(questionOf({ ...wt, sidebar: { ...wt.sidebar!, agentProgressTimes: { k: 101 } } })).toBeNull();
    expect(questionOf({ ...wt, sidebar: { ...wt.sidebar!, agentProgressTimes: { other: 101 } } })).not.toBeNull();
  });
  it('cannot answer once the asking pane has closed, or for a live provider prompt', () => {
    const wt = asking('a');
    expect(questionOf({ ...wt, layout: null })).toMatchObject({ canAnswer: false, session: null });
    const prompt = row('b', { layout: leaf('s1', { attentionText: 'Allow?', attentionSource: 'agentStop' }) });
    expect(questionOf(prompt)).toMatchObject({ text: 'Allow?', session: 's1', scope: 's1', canAnswer: false });
  });
  it('cannot answer an agent that stopped outside a Graftty pane, even when only one pane is open', () => {
    const wt = row('a', { sidebar: { unseenAgentStop: stop({ recap: recap({ need: 'Ship?' }) }) } });
    expect(questionOf(wt)).toMatchObject({ session: 's-a', scope: undefined, canAnswer: false });
  });
  it('shows a provider prompt that belongs to no pane', () => {
    const wt = row('a', { attentionText: 'Claude needs permission', attentionSource: 'agentStop', attentionTimestamp: 7 });
    expect(questionOf(wt)).toEqual({ text: 'Claude needs permission', options: [], files: [], session: null, scope: undefined, canAnswer: false, askedAt: 7,
      occurrence: { timestamp: 7, timestampExact: 7, text: 'Claude needs permission', source: 'agentStop' } });
    expect(needsYou([wt])).toEqual([wt]);
  });
});

describe('statusOf', () => {
  it('prefers a question, then a notice, then work, then the last summary', () => {
    expect(statusOf(asking('a'))).toEqual({ kind: 'question', text: 'Ship?' });
    expect(statusOf(row('a', { attentionText: 'Deployed', attentionSource: 'userNotify' }))).toEqual({ kind: 'notice', text: 'Deployed' });
    expect(statusOf(row('a', { layout: leaf('s1', { isBusy: true, title: 'claude' }) }))).toEqual({ kind: 'working', text: 'claude' });
    const seen = row('a', { sidebar: { brief: { title: 't', completed: 'Built it', next: '', decisions: [], updatedAt: 1, history: [] } } });
    expect(statusOf(seen)).toEqual({ kind: 'summary', text: 'Built it', unread: false });
    expect(statusOf(row('a'))).toEqual({ kind: 'none' });
  });
  it('does not call the pane that just stopped working', () => {
    const wt = row('a', { layout: leaf('s1', { isBusy: true }), sidebar: { paneIDs: { s1: 'x' }, unseenAgentStop: stop({ paneSlotID: 'x' }) } });
    expect(statusOf(wt)).toEqual({ kind: 'summary', text: 'Claude stopped', unread: true });
  });
});

describe('sections', () => {
  it('orders Needs you newest first and leaves out blocked worktrees', () => {
    const blocked = asking('c', 300);
    blocked.sidebar!.queue = { blocked: { _0: { id: 'b' } } };
    expect(needsYou([asking('a', 100), blocked, asking('b', 200)]).map((wt) => wt.displayName)).toEqual(['b', 'a']);
  });
  it('places each worktree once', () => {
    const sections = sectionsOf([
      row('pin', { sidebar: { isPinned: true, pinnedRank: 'b' } }), row('main', { isMainCheckout: true }),
      row('busy', { layout: leaf('s', { isBusy: true }) }), row('old', { sidebar: { activityTime: 1 } }), row('new', { sidebar: { activityTime: 2 } }),
      row('stuck', { sidebar: { queue: { blocked: { _0: { id: 'b' } } } } }), row('done', { sidebar: { queue: { archived: {} } } }),
      row('gone', { state: 'stale', layout: null }),
    ]);
    const names = Object.fromEntries(Object.entries(sections).map(([key, rows]) => [key, rows.map((wt: { displayName: string }) => wt.displayName)]));
    expect(names).toEqual({ pinned: ['main', 'pin'], working: ['busy'], recent: ['new', 'old'], blocked: ['stuck'], archived: ['done', 'gone'] });
  });
  it('offers the queue changes that fit the current queue', () => {
    expect(queueActions(row('a')).map((item) => item.title)).toEqual(['Mark blocked', 'Archive']);
    expect(queueActions(row('a', { sidebar: { queue: { blocked: { _0: { id: 'b' } } } } }))[0].action).toEqual({ unblock: { id: 'b' } });
    expect(queueActions(row('a', { sidebar: { queue: { archived: {} } } }))).toEqual([{ title: 'Restore', action: { restore: {} } }]);
  });
});

it('treats only a stop without a question or notice as routine', () => {
  expect(routineStop(row('a', { sidebar: { unseenAgentStop: stop({ recap: recap() }) } }))).not.toBeNull();
  expect(routineStop(asking('a'))).toBeNull();
  expect(routineStop(row('a', { sidebar: { unseenAgentStop: stop({ recap: recap({ notice: 'Ready' }) }) } }))).toBeNull();
});

it('scopes pane notices to their pane and worktree notices to the worktree', () => {
  const wt = row('a', { attentionText: 'Preview', attentionSource: 'userNotify', layout: leaf('s1', { attentionText: 'Done', attentionSource: 'userNotify' }) });
  expect(noticesOf(wt).map((notice) => [notice.text, notice.scope])).toEqual([['Preview', undefined], ['Done', 's1']]);
});

it('does not ask for the person when a shell command finishes, but still has its marker to clear', () => {
  const wt = row('a', { layout: leaf('s1', { attentionText: '✓', attentionSource: 'commandFinished' }) });
  expect(noticesOf(wt)).toEqual([]);
  expect(needsYou([wt])).toEqual([]);
  expect(markersOf(wt).map((marker) => [marker.text, marker.scope])).toEqual([['✓', 's1']]);
});

it('separates live agents, finished agents and shells', () => {
  const wt = row('a', {
    layout: { kind: 'split', direction: 'vertical', ratio: 0.5, left: leaf('s-one'), right: leaf('zsh') },
    agents: [agent('one'), agent('done', { completionID: 'c' }), agent('elsewhere')],
  });
  const { staged, finished, shells } = workspaceOf(wt);
  expect([staged.map((a) => a.id), finished.map((a) => a.id), shells.map((l) => l.sessionName)]).toEqual([['one'], ['done'], ['zsh']]);
});
