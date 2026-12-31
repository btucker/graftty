// Worktree paths and session names must not outlive a temporary browser visit.
// Private Web clients retain their normal preferences.
const temporary = new Map<string, string>();
const memory = {
  getItem: (key: string) => temporary.get(key) ?? null,
  setItem: (key: string, value: string) => { temporary.set(key, value); },
  removeItem: (key: string) => { temporary.delete(key); },
};
export const needsApproval = !!document.querySelector('meta[name="browser-approval"]');
export const preferences = () => needsApproval ? memory : localStorage;
