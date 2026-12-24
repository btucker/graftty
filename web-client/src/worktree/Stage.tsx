import { useRef } from 'react';
import { ChatPanel } from '../chat/ChatPanel';
import type { WorktreePanes } from '../paneTypes';
import { Icon, ProviderIcon } from '../theme/Icon';
import { ArrangeMenu } from './ArrangeMenu';
import { StageDrop, useInsertTarget } from './dropTargets';
import { isRemote } from './hosts';
import { PaneTile, ViewSwitch } from './PaneViews';
import { chatQuestion } from './QuestionBody';
import { ResizeHandle } from './ResizeHandle';
import type { Arrangement } from './useArrangement';
import { groupOf, moveTab, select, setRatio, stageGeometry, type Rect, type StageDivider, type StageGroup } from './workspaceLayout';

const percent = (fraction: number) => `${Number((fraction * 100).toFixed(4))}%`;

interface PaneProps {
  worktree: WorktreePanes; arrangement: Arrangement;
  chats: string[]; onChat: (session: string, on: boolean) => void; onClose: (session: string) => void;
}

/** The agents on show, side by side. */
export function Stage(props: PaneProps) {
  const root = useRef<HTMLDivElement>(null);
  const { panes, dividers } = stageGeometry(props.arrangement.layout);
  return (
    <div className="stage" ref={root}>
      {panes.map(({ group, ...rect }) => <StagePane key={group.id} {...props} group={group} rect={rect} />)}
      {dividers.map((divider) => (
        <Divider key={divider.path.join('.')} divider={divider}
                 extent={() => (divider.vertical ? root.current!.clientHeight * divider.height : root.current!.clientWidth * divider.width)}
                 onRatio={(ratio) => props.arrangement.change((draft) => setRatio(draft, divider.path, ratio))} />
      ))}
    </div>
  );
}

function Divider({ divider, extent, onRatio }: { divider: StageDivider; extent: () => number; onRatio: (ratio: number) => void }) {
  const { vertical, ratio, x, y, width, height } = divider;
  return (
    <ResizeHandle label="Resize panes" direction={vertical ? 'vertical' : 'horizontal'} value={ratio * 100} min={10} max={90} step={5}
                  pixels={() => extent() / 100} onChange={(value) => onRatio(value / 100)}
                  style={vertical
                    ? { left: percent(x), width: percent(width), top: percent(y + height * ratio) }
                    : { top: percent(y), height: percent(height), left: percent(x + width * ratio) }} />
  );
}

function StagePane({ worktree, arrangement, group, rect, chats, onChat, onClose }: PaneProps & { group: StageGroup; rect: Rect }) {
  const session = group.selected;
  const agent = arrangement.agentOf(session);
  const title = arrangement.titleOf(session);
  const focused = arrangement.focused === session;
  const showsChat = agent?.chatAvailable === true && chats.includes(session);
  const takeFocus = () => { if (!focused) arrangement.focus(session); };
  return (
    <section className="stage-pane" aria-label={title} data-focused={focused}
             style={{ left: percent(rect.x), top: percent(rect.y), width: percent(rect.width), height: percent(rect.height) }}>
      <div className="pane-bar">
        {group.sessions.length > 1 ? (
          <div className="tabs" role="tablist" aria-label="Agents in this pane">
            {group.sessions.map((tab) => <StageTab key={tab} arrangement={arrangement} session={tab} selected={tab === session} />)}
          </div>
        ) : <strong {...arrangement.dragSource(session)}>{agent ? <ProviderIcon provider={agent.provider} size={13} /> : null}{title}</strong>}
        {agent?.role ? <span className="pane-role">{agent.role}</span> : null}
        <span className="spacer" />
        {agent?.chatAvailable ? <ViewSwitch chat={showsChat} onChat={(on) => onChat(session, on)} /> : null}
        <ArrangeMenu key={session} arrangement={arrangement} session={session} />
        <button type="button" className="icon-button" aria-label={`Close ${title}`} onClick={() => onClose(session)}><Icon name="close" size={14} /></button>
      </div>
      <div className="pane-content">
        {agent && showsChat ? (
          <div className="pane-chat" onMouseDown={takeFocus} onFocus={takeFocus}>
            <ChatPanel key={agent.id} worktreePath={worktree.path} agentID={agent.id} conversationID={agent.chatConversationID} name={title}
                       canPreview={!isRemote(worktree)} onTerminal={() => onChat(session, false)} question={chatQuestion(worktree, session)} />
          </div>
        ) : <PaneTile session={session} focused={focused} onFocus={arrangement.focus} />}
        {arrangement.dragging ? <StageDrop arrangement={arrangement} pane={group.id} dragging={arrangement.dragging} /> : null}
      </div>
    </section>
  );
}

function StageTab({ arrangement, session, selected }: { arrangement: Arrangement; session: string; selected: boolean }) {
  const agent = arrangement.agentOf(session);
  const insert = useInsertTarget(arrangement, 'x', (moved, after) => arrangement.change((draft) => {
    const arrives = groupOf(draft, moved) !== groupOf(draft, session);
    moveTab(draft, moved, session, after);
    if (arrives) select(draft, moved);
  }));
  return (
    <button type="button" role="tab" aria-selected={selected} onClick={() => arrangement.focus(session)}
            {...arrangement.dragSource(session)} {...insert}>{agent ? <ProviderIcon provider={agent.provider} size={13} /> : null}{arrangement.titleOf(session)}</button>
  );
}
