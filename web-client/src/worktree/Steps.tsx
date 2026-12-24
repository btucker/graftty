import { useState } from 'react';
import { createPortal } from 'react-dom';
import { ageOf, compact, linesOf, meterOf, type Step } from './agentCards';

const STATES: Partial<Record<Step['kind'], string>> = { working: 'working', asking: 'asking you' };
const CHECKS = { failure: 'checks failed', pending: 'CI running' };
/** Earlier steps a card shows before the rest are asked for. The newest is the card's own line. */
const EARLIER = 2;

/** One step: its mark, what was done, and when or how much. */
export function StepLine({ step, most, current = false }: { step: Step; most: number; current?: boolean }) {
  const lines = linesOf(step);
  const state = STATES[step.kind] ?? (step.checks ? CHECKS[step.checks] : undefined);
  const age = step.at === undefined ? null : ageOf(step.at);
  // A step with only an age shows it at the end of its line.
  const alone = !state && lines === 0 && !step.forge;
  const meter = lines > 0 ? meterOf(step, most) : null;
  return (
    <span className="step" data-kind={step.kind} data-checks={step.checks} data-current={current}>
      <span className="step-mark" aria-hidden="true" />
      <span className="step-text">
        <span className="step-title">{step.title}</span>
        {alone ? null : (
          <span className="step-meta">
            {state ? <b>{state}</b> : age}
            {meter ? (
              <>
                <span className="step-meter" aria-hidden="true">
                  <i style={{ width: `${meter.fill * meter.added * 100}%` }} /><i style={{ width: `${meter.fill * (1 - meter.added) * 100}%` }} />
                </span>
                <Lines insertions={step.insertions ?? 0} deletions={step.deletions ?? 0} />{step.live ? ' live' : null}
              </>
            ) : step.forge}
          </span>
        )}
      </span>
      {alone && age ? <span className="step-age">{age}</span> : null}
    </span>
  );
}

export function Lines({ insertions, deletions }: { insertions: number; deletions: number }) {
  return (
    <span className="lines" role="img" aria-label={`${insertions} insertions, ${deletions} deletions`}>
      <span>+{compact(insertions)}</span> <span>-{compact(deletions)}</span>
    </span>
  );
}

/** The steps before the current one, newest first. Pointing at one shows all of it beside the column. */
export function EarlierSteps({ steps, onSelect }: { steps: Step[]; onSelect: () => void }) {
  const [all, setAll] = useState(false);
  const [open, setOpen] = useState<{ step: Step; right: number; top: number } | null>(null);
  const most = Math.max(...steps.map(linesOf));
  const past = steps.slice(0, -1).reverse();
  const hidden = all ? 0 : Math.max(0, past.length - EARLIER);
  const shown = past.slice(0, past.length - hidden);
  // A line that goes away under the pointer reports no mouseleave.
  if (open && !shown.some(({ id }) => id === open.step.id)) setOpen(null);
  if (past.length === 0) return null;
  return (
    <div className="steps">
      {shown.map((step) => (
        <button key={step.id} type="button" onClick={onSelect} onMouseLeave={() => setOpen(null)}
                onMouseEnter={(event) => {
                  const card = event.currentTarget.closest('.agent-card')?.getBoundingClientRect();
                  if (card) setOpen({ step, right: window.innerWidth - card.left + 10, top: event.currentTarget.getBoundingClientRect().top - 8 });
                }}>
          <StepLine step={step} most={most} />
        </button>
      ))}
      {hidden > 0 || all && past.length > EARLIER
        ? <button type="button" className="steps-more" onClick={() => setAll(!all)}>{all ? 'Show fewer' : `+ ${hidden} earlier`}</button> : null}
      {/* Outside the column, which would cut it off. */}
      {open ? createPortal(
        <div className="step-popout" role="tooltip" style={{ right: open.right, top: open.top }}>
          <StepLine step={open.step} most={most} current />
          {open.step.detail && open.step.detail !== open.step.title ? <p>{open.step.detail}</p> : null}
        </div>, document.body) : null}
    </div>
  );
}
