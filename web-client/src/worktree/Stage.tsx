import { useRef } from 'react';
import { ChatPanel } from '../chat/ChatPanel';
import { paneLeaves, type WorktreePanes } from '../paneTypes';
import { Icon } from '../theme/Icon';
import { ArrangeMenu } from './ArrangeMenu';
import { StageDrop } from './dropTargets';
import { isRemote } from './hosts';
import { PaneTile } from './PaneViews';
import { chatQuestion } from './QuestionBody';
import { questionOf } from './status';
import { ResizeHandle } from './ResizeHandle';
import type { Arrangement } from './useArrangement';
import { removePane, setRatio, stageGeometry, type Rect, type StageDivider, type StageGroup } from './workspaceLayout';

const percent = (fraction: number) => `${Number((fraction * 100).toFixed(4))}%`;

interface PaneProps {
  worktree: WorktreePanes; arrangement: Arrangement;
  chats: string[]; onChat: (session: string, on: boolean) => void;
  onClose: (session: string) => void;
}

/** The agents on show, side by side. */
export function Stage(props: PaneProps) {
  const root = useRef<HTMLDivElement>(null);
  const { panes, dividers } = stageGeometry(props.arrangement.layout);
  return (
    <div className="stage" ref={root}>
      {panes.map(({ group, ...rect }) => <StagePane key={group.id} {...props} group={group} rect={rect} split={panes.length > 1} />)}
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

function StagePane({ worktree, arrangement, group, rect, split, chats, onChat, onClose }: PaneProps & { group: StageGroup; rect: Rect; split: boolean }) {
  const session = group.selected;
  const agent = arrangement.agentOf(session);
  const title = arrangement.titleOf(session);
  const focused = arrangement.focused === session;
  const showsChat = agent?.chatAvailable === true && chats.includes(session);
  const leaf = paneLeaves(worktree.layout).find(({ sessionName }) => sessionName === session);
  const status = leaf?.isBusy ? 'working' : leaf?.attentionSource === 'agentStop' || questionOf(worktree)?.session === session ? 'asking' : null;
  const takeFocus = () => { if (!focused) arrangement.focus(session); };
  return (
    <section className="stage-pane" aria-label={title} data-focused={focused}
             style={{ left: percent(rect.x), top: percent(rect.y), width: percent(rect.width), height: percent(rect.height) }}>
      {/* A pane on its own needs no name: its card is the marked one. */}
      {split ? (
        <div className="pane-header">
          {agent && status ? <span className="dot" data-kind={status} /> : null}
          <strong {...arrangement.dragSource(session)}>{title}</strong>
          <ArrangeMenu key={session} arrangement={arrangement} session={session}
                       items={agent ? [] : [{ title: 'Close terminal', danger: true, run: () => onClose(session) }]} />
          <button type="button" className="icon-button" aria-label={`Remove ${title} from stage`} title="Remove from stage"
                  onClick={() => arrangement.change((draft) => removePane(draft, group.id))}><Icon name="close" size={12} /></button>
        </div>
      ) : null}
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
