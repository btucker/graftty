import { describe, expect, it } from 'vitest';
import type { WorktreePanes } from '../paneTypes';
import { countsOf, withUnlisted } from './projects';

const leaf = (sessionName: string, isBusy: boolean) => ({ kind: 'leaf', sessionName, title: sessionName, attentionText: null, isBusy, attentionSource: null });
const row = (path: string, more: object = {}): WorktreePanes => ({
  path, displayName: path, repoDisplayName: 'app', displayBranch: path, state: 'running', isMainCheckout: false,
  prBadge: null, stats: null, attentionText: null, layout: leaf(path, false), ...more,
}) as WorktreePanes;
const stop = { agentName: 'Claude', timestamp: 10 };

describe('projects', () => {
  // @spec WEB-14.4: When counting a project's activity in the web client, the application shall count each worktree with a question, a notice or an unread finished turn once as waiting and each busy agent as working, and shall leave out worktrees set aside in Blocked or Archive.
  it('count waiting worktrees and busy agents', () => {
    const busy = { layout: { kind: 'split', direction: 'horizontal', ratio: 0.5, left: leaf('a', true), right: leaf('b', true) } };
    expect(countsOf([
      row('/quiet'),
      row('/busy', busy),
      row('/note', { attentionText: 'Look', attentionSource: 'notification' }),
      row('/done', { sidebar: { id: 'p:1', projectID: 'p', unseenAgentStop: stop } }),
      row('/set-aside', { ...busy, sidebar: { id: 'p:2', projectID: 'p', queue: { archived: {} }, unseenAgentStop: stop } }),
    ])).toEqual({ waiting: 2, working: 2 });
  });

  it('include a worktree whose project the host has not listed', () => {
    const listed = { id: 'm', name: 'app', initials: 'AP', colorIndex: 0, memberIDs: ['p'], isOnSeveralHosts: false };
    const known = row('/a', { sidebar: { id: 'p:1', projectID: 'p' } });
    expect(withUnlisted([listed], [known])).toEqual([listed]);
    expect(withUnlisted([listed], [known, row('/b', { repoDisplayName: 'new' })]).map((p) => p.name)).toEqual(['app', 'new']);
  });
});
