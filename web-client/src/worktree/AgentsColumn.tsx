import type { ReactNode } from 'react';
import { Menu, type MenuItem } from '../components/Menu';
import { paneLeaves, type AgentSession, type WorktreePanes } from '../paneTypes';
import { Icon, ProviderIcon } from '../theme/Icon';
import { ageOf, shownParent, stepsOf, treeOf, uncommittedChurn, linesOf, type CardStatus, type Step } from './agentCards';
import { ArrangeMenu } from './ArrangeMenu';
import { useInsertTarget } from './dropTargets';
import { isRemote } from './hosts';
import { ViewSwitch } from './PaneViews';
import { PurposePanel } from './PurposePanel';
import { NoticeList, QuestionBody } from './QuestionBody';
import { EarlierSteps, StepLine } from './Steps';
import { ResizeHandle } from './ResizeHandle';
import { agentName, isCompleted, noticesOf, PROVIDERS, questionOf } from './status';
import type { Arrangement } from './useArrangement';
import { COLUMN } from './useColumn';
import { useDetail } from './useDetail';
import { gallerySessions, groupOf, isOnStage, moveTile, stage } from './workspaceLayout';

export interface AgentsColumnProps {
  worktree: WorktreePanes;
  arrangement: Arrangement;
  chats: string[];
  onChat: (session: string, on: boolean) => void;
  onClose: (session: string) => void;
  /** Left out while no agent can start here. */
  onNewAgent?: (provider: string) => void;
  since: number | null;
  width: number;
  onWidth: (width: number) => void;
}

/** What the worktree is for, above a card for every agent in it. */
export function AgentsColumn(props: AgentsColumnProps) {
  const { arrangement, onNewAgent, since, width, onWidth } = props;
  const worktree = useDetail(props.worktree);
  const agents = worktree.agents ?? [];
  const working = gallerySessions(arrangement.layout).flatMap((session) => {
    const agent = arrangement.agentOf(session);
    const full = agent && agents.find(({ id }) => id === agent.id);
    return full && !isCompleted(full) ? [{ session, agent: full }] : [];
  });
  const sessions = working.map(({ session }) => session);
  const parentOf = (session: string) => {
    const parent = working.find((card) => card.session === session)?.agent.parentAgentID;
    return parent === undefined ? undefined : working.find(({ agent }) => agent.id === parent)?.session;
  };
  const tree = treeOf(sessions, parentOf);
  const parent = shownParent(sessions, parentOf);

  const requests = requestsOf(worktree);
  const finished = agents.filter(isCompleted);
  const hasCard = new Set([...sessions, ...finished.flatMap((agent) => agent.sessionName ?? [])]);
  const { question } = requests;
  const strayNotices = requests.notices.filter(({ session }) => session === null || !hasCard.has(session));
  const strayQuestion = question && (question.session === null || !hasCard.has(question.session)) ? question : null;
  const waits = (session?: string) => session !== undefined && requests.has(session);
  const toReview = finished.filter((agent) => waits(agent.sessionName));
  const folded = finished.filter((agent) => !waits(agent.sessionName));
  const waiting = sessions.filter(waits).length + toReview.length + (strayNotices.length > 0 || strayQuestion ? 1 : 0);

  const card = (agent: AgentSession, session: string | undefined, depth = 0, siblings: string[] = []) => (
    <AgentCard key={agent.id} {...props} worktree={worktree} agent={agent} session={session} depth={depth} siblings={siblings}
               request={session ? requests.of(session) : null} question={session ? requests.textOf(session) : undefined} />
  );
  return (
    <aside className="agents-column" aria-label="Agents" style={{ flexBasis: width }}>
      <ResizeHandle label="Resize agents" direction="horizontal" value={width} min={COLUMN.min} max={COLUMN.max} step={20} inverted
                    pixels={() => 1} onChange={onWidth} />
      <div className="agents-scroll">
        <PurposePanel worktree={worktree} leadShown={working.some(({ agent }) => agent.isPrimary)} since={since} />
        {strayNotices.length > 0 || strayQuestion ? (
          <div className="stray-requests">
            {strayQuestion ? <QuestionBody key={strayQuestion.askedAt} worktree={worktree} question={strayQuestion} /> : null}
            <NoticeList worktreeID={worktree.path} notices={strayNotices} />
          </div>
        ) : null}
        <h3 className="agents-heading">
          <span>{working.length > 0 ? `Agents · ${working.length}` : 'Agents'}</span>
          {waiting > 0 ? <span className="agents-waiting">{waiting} waiting on you</span> : null}
        </h3>
        {tree.map(({ id, depth }) => card(working.find(({ session }) => session === id)!.agent, id, depth,
          tree.map((entry) => entry.id).filter((other) => parent(other) === parent(id))))}
        {toReview.map((agent) => card(agent, agent.sessionName))}
        {onNewAgent ? <NewAgent worktree={worktree} onChoose={onNewAgent} /> : null}
        {folded.length > 0 ? (
          <details className="agents-finished">
            <summary>Finished · {folded.length}</summary>
            {folded.map((agent) => card(agent, agent.sessionName))}
          </details>
        ) : null}
      </div>
    </aside>
  );
}

/** What waits for the person, by the pane it came from. */
function requestsOf(worktree: WorktreePanes) {
  const question = questionOf(worktree);
  const notices = noticesOf(worktree);
  // `questionOf` names one request for the sidebar, but several agents can wait at once.
  const prompts = new Map(paneLeaves(worktree.layout).filter((leaf) => leaf.attentionSource === 'agentStop' && !leaf.isBusy && leaf.attentionText)
    .map((leaf) => [leaf.sessionName, leaf.attentionText!]));
  const textOf = (session: string) => (question?.session === session ? question.text : prompts.get(session));
  const noticesFrom = (session: string) => notices.filter((notice) => notice.session === session);
  const has = (session: string) => textOf(session) !== undefined || noticesFrom(session).length > 0;
  const of = (session: string): ReactNode => (!has(session) ? null : (
    <>
      {question?.session === session
        ? <QuestionBody key={question.askedAt} worktree={worktree} question={question} />
        : textOf(session) ? <p className="card-question">{textOf(session)}</p> : null}
      <NoticeList worktreeID={worktree.path} notices={noticesFrom(session)} />
    </>
  ));
  return { question, notices, textOf, has, of };
}

function AgentCard({ worktree, arrangement, chats, onChat, onClose, agent, session, depth, siblings, request, question }: AgentsColumnProps & {
  agent: AgentSession; session: string | undefined; depth: number; siblings: string[]; request: ReactNode; question: string | undefined;
}) {
  const { layout, change } = arrangement;
  // A finished agent can go on stage until its pane closes.
  const placed = session !== undefined && groupOf(layout, session) !== undefined;
  const staged = placed && isOnStage(layout, session);
  const leaf = paneLeaves(worktree.layout).find(({ sessionName }) => sessionName === session);
  const done = isCompleted(agent);
  const status: CardStatus = done ? 'finished' : question !== undefined ? 'asking' : leaf?.isBusy ? 'working' : 'idle';
  const brief = worktree.sidebar?.brief;
  const steps = stepsOf(agent, status, { brief, checkpoints: brief?.history ?? [], history: worktree.sidebar?.history,
    uncommitted: uncommittedChurn(worktree.stats), question });
  const name = placed ? arrangement.titleOf(session) : agentName(agent);
  const insert = useInsertTarget(arrangement, (moved, after) => change((draft) => moveTile(draft, moved, session!, after)));
  // Cards keep their place under the agent that started them.
  const accepts = arrangement.dragging !== null && arrangement.dragging !== session && siblings.includes(arrangement.dragging);
  const place = siblings.indexOf(session ?? '');
  const beside = (index: number, after: boolean, title: string): MenuItem[] => (place < 0 || siblings[index] === undefined ? []
    : [{ title, run: () => change((draft) => moveTile(draft, session!, siblings[index], after)) }]);
  const starter = depth === 0 ? agent.startedBy : undefined;
  const text = (
    <>
      {/* The name comes first for screen readers, and below its provider on screen. */}
      <span className="agent-name">{name}</span>
      <span className="agent-runner">
        <ProviderIcon provider={agent.provider} size={11} />{PROVIDERS[agent.provider] ?? agent.provider}{agent.isPrimary ? ' · lead' : ''}
      </span>
      {status === 'asking' ? <span className="agent-state" data-kind="asking">asking you</span> : null}
      {done ? <span className="agent-state">{finishedLabel(agent)}</span> : null}
      <Summary agent={agent} steps={steps} done={done} />
      {agent.requestedModel ? <small>Requested model {agent.requestedModel}</small> : null}
      {starter ? <small>Started by {starter}</small> : null}
    </>
  );
  const show = () => { if (session) change((draft) => stage(draft, session)); };
  const hasChat = placed && !done && agent.chatAvailable === true;
  return (
    <article className="agent-card" aria-label={name} data-finished={done} data-staged={staged} style={{ marginLeft: depth * 12 }}
             data-status={status === 'asking' || status === 'working' ? status : undefined} data-switch={hasChat}
             {...(accepts ? insert : {})}>
      {/* The request stays out of it: a drag would take the mouse from someone selecting text there. */}
      <div {...(placed ? arrangement.dragSource(session) : {})}>
        {placed ? <button type="button" className="agent-main" aria-pressed={staged} title={agent.role} onClick={show}>{text}</button>
          : <div className="agent-main">{text}</div>}
        {placed ? (
          <div className="agent-controls">
            <ArrangeMenu arrangement={arrangement} session={session} items={[...beside(place - 1, false, 'Move up'), ...beside(place + 1, true, 'Move down'),
              { title: 'Close agent', danger: true, run: () => onClose(session) }]} />
            {hasChat ? <ViewSwitch chat={chats.includes(session)} onChat={(on) => onChat(session, on)} /> : null}
          </div>
        ) : null}
        {staged && !done ? <EarlierSteps steps={steps} onSelect={show} /> : null}
      </div>
      {request ? <div className="agent-request">{request}</div> : null}
    </article>
  );
}

const finishedLabel = ({ finishedAt }: AgentSession) => {
  const age = finishedAt === undefined ? null : ageOf(finishedAt);
  return age === null ? 'finished' : age === 'now' ? 'finished just now' : `finished ${age} ago`;
};

/** The one thing the card says: the current step, or what a finished agent left. */
function Summary({ agent, steps, done }: { agent: AgentSession; steps: Step[]; done: boolean }) {
  const current = steps.at(-1);
  if (current) return <StepLine step={current} most={Math.max(...steps.map(linesOf))} current />;
  const text = (done ? agent.result?.trim() : undefined) || agent.role;
  return <small className="agent-summary">{text || (done ? 'Finished' : 'Nothing reported yet')}</small>;
}

function NewAgent({ worktree, onChoose }: { worktree: WorktreePanes; onChoose: (provider: string) => void }) {
  // Another Mac's worktree has an alias here in place of its folder.
  const name = isRemote(worktree) ? worktree.displayName : worktree.path.split('/').filter(Boolean).at(-1);
  return (
    <div className="agent-new">
      <Menu label="New agent" items={(worktree.installedAgents ?? []).map((provider) => (
        { title: PROVIDERS[provider] ?? provider, icon: <ProviderIcon provider={provider} />, run: () => onChoose(provider) }))}>
        <Icon name="plus" size={14} /><span>Add agent to {name}</span>
      </Menu>
    </div>
  );
}
