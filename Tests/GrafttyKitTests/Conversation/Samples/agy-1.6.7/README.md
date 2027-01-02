Antigravity 1.6.7 (`agy`) wrote these in throwaway sessions. Each line is one message of `StreamAgentStateUpdates`.
IDs, paths and times were replaced, and fields that Chat does not use were left out. So were most of the messages
that only repeat a growing text.

- `approval`: a declined command, a declined file change with a reason, and two turns that the user stopped.
- `plan`: a plan that is changed and then approved, a subagent and a background command.
- `question`: two questions in one, a message for after the turn, and a background command that the user stops.
- `queue`: messages that the agent gets while it works.
- `subagent`: what a subagent does in its own conversation. It asks before a command, and nobody answers.
- `rejoin`: a conversation that existed before the connection, with messages that waited since a stop.
