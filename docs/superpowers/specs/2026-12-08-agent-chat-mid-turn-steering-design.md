# Messages during an active Chat turn

On Mac, iPhone and iPad, an active turn leaves the composer available. Send now delivers a follow-up immediately when the provider supports it. The transcript gives it the same appearance as any other user message. Stop interrupts the active turn without closing the conversation.

## Queue behavior

Option-Return queues the draft on the host. A list above the composer appears only when there are queued messages. Each entry offers Send now, Edit and Remove. Up Arrow in an empty composer recalls the most recent queued message for editing. Escape in an empty composer requests an interrupt.

The host owns the queue for the current agent assignment. Each message has a submission ID so a reconnect can reconcile its result without resubmitting it. When the provider becomes idle, the host sends the oldest queued message first. If the provider rejects it, the message stays available for a manual retry.

## Attachments and reconnects

The host advertises support for mid-turn messages, images and documents independently. The viewer sends image bytes and named documents with the draft. The host validates the submission and stages the files under private, unique paths. Codex receives native image inputs. Document references and terminal-backed image references use paths on the agent’s host.

The viewer holds the transcript and draft during a temporary disconnect. A matching session token lets the host replay missed events. A new session requires a full snapshot. During recovery the composer accepts edits and waits for a live connection before it sends.

Behavioral coverage lives in the generated requirements AGENT-6.252, AGENT-6.253, AGENT-6.269, AGENT-6.271 through AGENT-6.278, and AGENT-6.281 through AGENT-6.285.
