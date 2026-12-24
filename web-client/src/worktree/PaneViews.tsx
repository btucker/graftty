import { useContext } from 'react';
import { TerminalPane } from '../components/TerminalPane';
import { SheetContext } from '../layout/SheetContext';
import { Icon } from '../theme/Icon';

export function PaneTile({ session, focused, onFocus }: { session: string; focused: boolean; onFocus: (session: string) => void }) {
  const isCovered = useContext(SheetContext);
  return (
    <div className="pane-tile" data-focused={focused} onMouseDown={() => onFocus(session)}>
      <TerminalPane key={session} sessionName={session} role="interactive" fit="container" autoFocus={focused && !isCovered} />
    </div>
  );
}

export function ViewSwitch({ chat, onChat }: { chat: boolean; onChat: (on: boolean) => void }) {
  return (
    <div className="switch" role="group" aria-label="View">
      <button type="button" aria-label="Chat" title="Chat" aria-pressed={chat} onClick={() => onChat(true)}><Icon name="chat" size={14} /></button>
      <button type="button" aria-label="Terminal" title="Terminal" aria-pressed={!chat} onClick={() => onChat(false)}><Icon name="terminal" size={14} /></button>
    </div>
  );
}
