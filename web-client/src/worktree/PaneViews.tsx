import { TerminalPane } from '../components/TerminalPane';

export function PaneTile({ session, focused, onFocus }: { session: string; focused: boolean; onFocus: (session: string) => void }) {
  return (
    <div className="pane-tile" data-focused={focused} onMouseDown={() => onFocus(session)}>
      <TerminalPane key={session} sessionName={session} role="interactive" fit="container" autoFocus={focused} />
    </div>
  );
}

export function ViewSwitch({ chat, onChat }: { chat: boolean; onChat: (on: boolean) => void }) {
  return (
    <div className="switch" role="group" aria-label="View">
      <button type="button" aria-pressed={!chat} onClick={() => onChat(false)}>Terminal</button>
      <button type="button" aria-pressed={chat} onClick={() => onChat(true)}>Chat</button>
    </div>
  );
}
