import { preferences } from '../preferences';
import { useEffect, useState } from 'react';
import { worktreeCommand, type TeamProvider } from '../host';
import { Icon, ProviderIcon } from '../theme/Icon';
import { PROVIDERS } from './status';
import { AGENTS, type AgentChoice } from './newWorktree';

const lastModelKey = (provider: string) => `graftty.lastModel.${provider}`;
const CUSTOM = 'custom:';

function lastModel(provider: string): string | null {
  try { return preferences().getItem(lastModelKey(provider)); } catch { return null; }
}

/** The agent, and then its model, in the capsules the Mac's sheet uses. */
export function AgentPicker({ choice, model, defaultAgent, target, disabled, onChange }: {
  choice: AgentChoice; model: string; defaultAgent?: string; target: string; disabled: boolean;
  onChange: (choice: AgentChoice, model: string) => void;
}) {
  const provider = choice === 'shell' ? null : choice || defaultAgent;
  return (
    <>
      <span className="agent-capsule" data-shell={choice === 'shell'}>
        {provider ? <ProviderIcon provider={provider} size={12} /> : <Icon name={choice === 'shell' ? 'terminal' : 'sparkle'} size={12} />}
        <select aria-label="Agent" value={choice} disabled={disabled} onChange={(event) => onChange(event.target.value as AgentChoice, '')}>
          <option value="">{defaultAgent ? `${PROVIDERS[defaultAgent] ?? defaultAgent} (default)` : 'Default agent'}</option>
          {AGENTS.map((agent) => <option key={agent} value={agent}>{PROVIDERS[agent]}</option>)}
          <option value="shell">Shell only</option>
        </select>
        <Icon name="down" size={10} />
      </span>
      {provider ? (
        <ModelPicker key={`${provider}:${target}`} provider={provider as TeamProvider} model={model} target={target} disabled={disabled}
                     // A model belongs to the provider that offered it, even if the host's default changes.
                     onChange={(next) => onChange(next ? provider as TeamProvider : choice, next)} />
      ) : null}
    </>
  );
}

function ModelPicker({ provider, model, target, disabled, onChange }: {
  provider: TeamProvider; model: string; target: string; disabled: boolean; onChange: (model: string) => void;
}) {
  const [models, setModels] = useState<string[]>();
  const [custom, setCustom] = useState(false);
  const [last] = useState(() => lastModel(provider));
  useEffect(() => {
    let current = true;
    worktreeCommand({ type: 'agent_models', provider, target }).then((reply) => reply.agentModels ?? [], () => [])
      .then((found) => { if (current) setModels(found); });
    return () => { current = false; };
  }, [provider, target]);
  const choose = (next: string) => {
    onChange(next);
    try {
      if (next) preferences().setItem(lastModelKey(provider), next);
      else preferences().removeItem(lastModelKey(provider));
    } catch { /* Private browsing: the choice lasts for this form. */ }
  };
  if (custom) {
    return <input className="model-id" type="text" aria-label="Model ID" placeholder="Model ID" value={model} autoFocus disabled={disabled}
                  autoComplete="off" autoCorrect="off" autoCapitalize="off" spellCheck={false}
                  onChange={(event) => choose(event.target.value.trim())} onBlur={() => { if (!model) setCustom(false); }} />;
  }
  const offered = (models ?? []).filter((id) => id !== last);
  const unlisted = model && model !== last && !offered.includes(model);
  return (
    <span className="model-choice">
      <select aria-label="Model" value={model} disabled={disabled} onChange={(event) => {
        if (event.target.value === CUSTOM) setCustom(true);
        else choose(event.target.value);
      }}>
        <option value="">Provider default</option>
        <option value={CUSTOM}>Custom model ID…</option>
        {unlisted ? <option value={model}>{model}</option> : null}
        {last ? <optgroup label={`Last selected for ${PROVIDERS[provider] ?? provider}`}><option value={last}>{last}</option></optgroup> : null}
        {offered.length > 0 ? <optgroup label="Available models">{offered.map((id) => <option key={id} value={id}>{id}</option>)}</optgroup>
          : <option disabled>{!models ? 'Loading models…' : 'Model list unavailable'}</option>}
      </select>
      <Icon name="down" size={10} />
    </span>
  );
}
