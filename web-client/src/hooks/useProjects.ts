import type { WebProject } from '../worktree/projects';
import { usePolledJSON } from './usePolledJSON';

const parse = (json: unknown) => json as WebProject[];
const NONE: WebProject[] = [];

export function useProjects(pollMs = 5000): WebProject[] {
  const state = usePolledJSON('/projects', parse, pollMs);
  return state.kind === 'ready' ? state.value : NONE;
}
