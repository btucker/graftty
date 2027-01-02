# Approve Mac prompts from GrafttyMobile

Status: waiting for approval

## Why

Some agent requests stop at an approval prompt on the Mac. When you are away
from it, the prompt expires after 60 seconds and the agent is stuck. You should
be able to answer from your phone, even a few minutes late.

PR #1274 already removes the prompt for creating worktrees on paired hosts.
This covers the prompts that remain.

## What you see

When a request needs approval, the Mac shows its prompt as it does today. Your
paired iPhone and iPad show a card at the same time, in Needs You:

    Approve agent launch?                     Studio Mac
    From: graftty / fix-login
    Launch Claude in "other-project" with prompt "..."
    [ ] Remember until Graftty quits
    [ Deny ]                      [ Approve with Face ID ]

- A notification announces the card. Tapping it opens the card.
- The first answer wins. It closes the Mac prompt and the cards elsewhere.
- Approve asks for Face ID, Touch ID or the device passcode every time, even if
  the app is already unlocked. Deny does not.
- The card shows the whole request, including a long agent prompt. The
  notification shows a shortened version.
- "Remember" appears only where the Mac offers it, with the same default.

## Late answers

The command still gives up after about a minute. The card stays for 15 minutes
from the first request.

- **Approve after the command gave up:** the same request goes through once if
  the agent runs it again before those 15 minutes end.
- **Deny:** the card closes. Running the command again asks again.
- **Run again while the card is open:** it uses the same card, with no second
  notification and no extra time.
- The refusal tells the agent that approval may still arrive, and to run the
  same command again within 15 minutes.

"The same request" means the same worktree, the same text you were shown, and
the same target. If the target pane or agent has been replaced, the approval no
longer applies. This matters for typing into a pane, because pane numbers can
move to a different pane.

Two kinds of request can be approved only while the command is waiting:

- Requests from outside a Graftty pane, because Graftty cannot tell whether a
  retry comes from the same place.
- Extra compute, because the command runs on this Mac when nobody answers.

## Who can approve

Only an iPhone or iPad paired directly with that Mac and allowed to manage its
worktrees. Paired Macs, runners and the web client can neither see nor answer
these cards. The Mac checks this for every read and every answer.

The Mac trusts the phone's report that Face ID succeeded. That is acceptable
because a paired phone can already type into this Mac's terminals.

## Goals and limits

- All remaining prompts work from the phone, including file copies and adding
  runners.
- Nothing is approved without an explicit answer from a person.
- Pending cards and late approvals stay in memory. Quitting Graftty or choosing
  to forget approvals clears them.
- Not included: answering from Apple Watch, the web client, another Mac, or
  directly from the notification without opening the app.
- Notifications while the phone app is closed need push sign-in on both
  devices. Without it, the card appears when you open the app.
- Older phone apps keep working and do not show cards. They may show a generic
  notification.

## Approaches

1. **Keep the card for 15 minutes and honor a late approval once (chosen).**
   It works when you are away. The Mac must remember pending requests and
   recognize a retry.
2. **Wait about 100 seconds.** Simpler, but easy to miss. Waiting longer is not
   useful because Claude Code stops commands after two minutes by default.
3. **Reuse agent questions.** Needs You already has answer buttons, but an
   answer there is typed into the agent's pane. An agent could then fake an
   approval card, and the answer would prove nothing to the Mac.

## How it fits together

- **Approval list on the Mac.** One in-memory list owns each request from
  waiting, to approved late, to used, denied or expired. The Mac prompt and the
  phone both answer through it. Every current prompt already goes through
  `SocketRequestRouter.requestHostConfirmation`, so that is where it connects.
- **Mac prompt.** It must close when the phone answers, including the system
  Touch ID dialog used when no window is available.
- **Phone connection.** Add list and answer requests to the existing
  authenticated worktree-management channel. The live worktree update carries
  only an optional signal that the list changed, so request text never reaches
  devices that cannot approve.
- **Notification.** Use the existing encrypted push with a new event kind. Skip
  it if the request is answered before sending.

## My calls

- While the Mac prompt is open, a second request is refused at once today. It
  will still be refused, but it also gets a card, so you can approve it from the
  phone and the agent can retry.
- At most 10 cards are open per Mac. Further requests get only the Mac prompt.
- The Mac does not get its own list of late cards. Running the command again
  shows the Mac prompt again.

## Testing

- **Mac:** first answer wins; late approval works once; expiry; changed text,
  worktree or target is refused; pane renumbering; quitting and forgetting;
  other device kinds are refused.
- **Compatibility:** old phone with new Mac, and new phone with old Mac.
- **Phone:** card, Face ID failure, late card, expired card and notification
  routing, run in the iOS test job because local macOS tests skip that code.
- **By hand:** one approval from a real phone with the app closed.

## Delivery

One PR, separate from #1274 and built on top of it. It needs new versions of both
the Mac and phone apps.
