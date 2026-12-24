import type { MenuItem } from '../components/Menu';
import { paneLeaves, type AgentSession, type WorktreePanes } from '../paneTypes';
import { ProviderIcon } from '../theme/Icon';
import { ArrangeMenu } from './ArrangeMenu';
import { useInsertTarget } from './dropTargets';
import { agentName, isCompleted, questionOf } from './status';
import type { Arrangement } from './useArrangement';
import { gallerySessions, groupOf, isOnStage, moveTile, stage } from './workspaceLayout';

export const PROVIDERS: Record<string, string> = { claude: 'Claude', codex: 'Codex', antigravity: 'Antigravity' };

/** The worktree's agents in tile order, then the finished ones, open or not. */
export function galleryAgents(worktree: WorktreePanes, { layout, agentOf }: Arrangement) {
  return {
    working: gallerySessions(layout).filter((session) => { const agent = agentOf(session); return agent !== undefined && !isCompleted(agent); }),
    finished: (worktree.agents ?? []).filter(isCompleted),
  };
}

/** A card for every agent, on stage or off. */
export function Gallery({ worktree, arrangement }: { worktree: WorktreePanes; arrangement: Arrangement }) {
  const { working, finished } = galleryAgents(worktree, arrangement);
  const leaves = paneLeaves(worktree.layout);
  const busy = new Set(leaves.filter((leaf) => leaf.isBusy).map((leaf) => leaf.sessionName));
  const asking = questionOf(worktree);
  // `questionOf` names one request for the sidebar, but several agents can be waiting at once.
  const prompts = new Map(leaves.filter((leaf) => leaf.attentionSource === 'agentStop' && !leaf.isBusy)
    .map((leaf) => [leaf.sessionName, leaf.attentionText]));
  const beside = (session: string, index: number, after: boolean, title: string): MenuItem[] => (working[index] === undefined ? [] : [
    { title, run: () => arrangement.change((draft) => moveTile(draft, session, working[index], after)) },
  ]);
  return (
    <aside className="gallery" aria-label="Agents">
      {working.map((session, index) => {
        const agent = arrangement.agentOf(session)!;
        const question = asking?.session === session ? asking.text : prompts.get(session);
        const status = question ? 'asking' : busy.has(session) ? 'working' : undefined;
        return (
          <Tile key={session} arrangement={arrangement} session={session} status={status}
                items={[...beside(session, index - 1, false, 'Move up'), ...beside(session, index + 1, true, 'Move down')]}>
            <span className="agent-name">{agentName(agent)}</span>
            <Runner agent={agent} />
            {question ? <span className="agent-state">asking you</span> : null}
            <small>{question ?? agent.nowSummary ?? agent.role ?? PROVIDERS[agent.provider] ?? agent.provider}</small>
          </Tile>
        );
      })}
      {finished.length > 0 ? (
        <details>
          <summary>Finished <small>{finished.length}</small></summary>
          {finished.map((agent) => <FinishedTile key={agent.id} arrangement={arrangement} agent={agent} />)}
        </details>
      ) : null}
    </aside>
  );
}

/** A finished agent can go on stage until its pane closes. */
function FinishedTile({ arrangement, agent }: { arrangement: Arrangement; agent: AgentSession }) {
  const session = agent.sessionName;
  const card = (
    <>
      <span className="agent-name">{agentName(agent)}</span>
      <Runner agent={agent} />
      <small>{agent.result ?? agent.nowSummary ?? 'Finished'}</small>
    </>
  );
  return session && groupOf(arrangement.layout, session)
    ? <Tile arrangement={arrangement} session={session} finished>{card}</Tile>
    : <div className="agent-tile" data-finished>{card}</div>;
}

/** Which provider runs the agent. The card shows it above the name. */
function Runner({ agent }: { agent: AgentSession }) {
  return (
    <span className="agent-runner">
      <ProviderIcon provider={agent.provider} size={11} />{PROVIDERS[agent.provider] ?? agent.provider}{agent.isPrimary ? ' · lead' : ''}
    </span>
  );
}

function Tile({ arrangement, session, items, finished, status, children }: {
  arrangement: Arrangement; session: string; items?: MenuItem[]; finished?: boolean; status?: 'asking' | 'working'; children: React.ReactNode;
}) {
  const { layout, change } = arrangement;
  const insert = useInsertTarget(arrangement, 'y', (moved, after) => change((draft) => moveTile(draft, moved, session, after)));
  return (
    <div className="agent-tile" data-finished={finished} data-status={status} data-staged={isOnStage(layout, session)} {...arrangement.dragSource(session)} {...insert}>
      <button type="button" aria-pressed={isOnStage(layout, session)} onClick={() => change((draft) => stage(draft, session))}>{children}</button>
      <ArrangeMenu arrangement={arrangement} session={session} items={items} />
    </div>
  );
}
