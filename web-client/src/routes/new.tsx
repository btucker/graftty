import { hostFetch } from '../browserApproval';
import { useCallback, useEffect, useLayoutEffect, useRef, useState, type FormEvent } from 'react';
import { useLocation, useNavigate, Link } from '@tanstack/react-router';
import { attachmentsProblem, draftDocument, pngImage, type DraftDocument, type DraftImage } from '../chat/attachments';
import { postToHost, worktreeCommand, type RepositoryBranch, type RepositoryDetails } from '../host';
import { sanitizeWorktreeName, trimForSubmit } from '../sanitizeWorktreeName';
import { Icon } from '../theme/Icon';
import { AgentPicker } from '../worktree/AgentPicker';
import { BranchPicker } from '../worktree/BranchPicker';
import { canCreate, optionsSummary, startingAgent, type AgentChoice, type BranchMode } from '../worktree/newWorktree';

interface RepoInfo {
  path: string;
  displayName: string;
  defaultBranchStatus?: { branchName: string; remoteRef: string; behindCount: number } | null;
}

type ReposState = { kind: 'loading' } | { kind: 'error'; message: string } | { kind: 'ready'; repos: RepoInfo[] };

/** The host refuses more than this with a new worktree: `maximumPromptImageBytes`. */
const MAX_ATTACHED_BYTES = 2.5 * 1024 * 1024;

interface Attached { images: DraftImage[]; documents: DraftDocument[] }
const NOTHING: Attached = { images: [], documents: [] };

const messageOf = (error: unknown) => (error instanceof Error ? error.message : String(error));

export function NewWorktreePage() {
  const { repoPath } = useLocation().state;
  const [state, setState] = useState<ReposState>({ kind: 'loading' });
  useEffect(() => {
    let current = true;
    void (async () => {
      try {
        const response = await hostFetch('/repos', { credentials: 'same-origin' });
        if (!response.ok) throw new Error(`Could not list projects (${response.status})`);
        const repos = (await response.json()) as RepoInfo[];
        if (current) setState({ kind: 'ready', repos });
      } catch (error) {
        if (current) setState({ kind: 'error', message: messageOf(error) });
      }
    })();
    return () => { current = false; };
  }, []);

  if (state.kind === 'ready' && state.repos.length > 0) return <NewWorktreeForm repos={state.repos} asked={repoPath} />;
  return (
    <div className="new-worktree">
      <h1>Add Worktree</h1>
      {state.kind === 'loading' ? <p className="caption">Loading…</p>
        : <p className="caption">{state.kind === 'error' ? state.message : 'No repositories tracked. Open one in Graftty first.'}</p>}
      <div className="button-row"><Link className="button" to="/">← Back to sessions</Link></div>
    </div>
  );
}

/** The Mac's `AddWorktreeSheet`: the task first, with names and branches folded away. */
function NewWorktreeForm({ repos, asked }: { repos: RepoInfo[]; asked?: string }) {
  const navigate = useNavigate();
  const named = repos.find(({ path }) => path === asked);
  const [repo, setRepo] = useState(named ?? repos[0]);
  const [details, setDetails] = useState<RepositoryDetails[]>();
  const [name, setName] = useState('');
  const [mode, setMode] = useState<BranchMode>('new');
  const [newBranch, setNewBranch] = useState('');
  const [picked, setPicked] = useState<RepositoryBranch | null>(null);
  const [branchFollowsName, setBranchFollowsName] = useState(true);
  const [nameFollowsBranch, setNameFollowsBranch] = useState(true);
  const [chosenAgent, setChosenAgent] = useState<AgentChoice | null>(null);
  const [model, setModel] = useState('');
  const [task, setTask] = useState('');
  const [{ images, documents }, setAttached] = useState<Attached>(NOTHING);
  const [reading, setReading] = useState(0);
  const [busy, setBusy] = useState<'creating' | 'pulling' | null>(null);
  const [settledBehind, setSettledBehind] = useState<string[]>([]);
  const [toggled, setToggled] = useState<boolean | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const picker = useRef<HTMLInputElement>(null);
  /** The newest list, for files that finish reading before the next render. */
  const attached = useRef(NOTHING);
  const keep = (next: Attached) => { attached.current = next; setAttached(next); };
  const formOpen = useRef(true);

  const cancel = useCallback(() => { void navigate({ to: '/' }); }, [navigate]);
  // A layout effect listens before the form is painted, so no Escape is missed.
  useLayoutEffect(() => {
    formOpen.current = true;
    const onKey = (event: KeyboardEvent) => { if (event.key === 'Escape' && !event.isComposing) cancel(); };
    window.addEventListener('keydown', onKey);
    return () => { formOpen.current = false; window.removeEventListener('keydown', onKey); };
  }, [cancel]);
  useEffect(() => {
    let current = true;
    // The form works without these; only the lists of branches and agents need them.
    worktreeCommand({ type: 'list_repositories' }).then((reply) => reply.repositories ?? [], () => [])
      .then((found) => { if (current) setDetails(found); });
    return () => { current = false; };
  }, []);

  const detail = details?.find(({ id }) => id === repo.path);
  const agent = chosenAgent ?? startingAgent(detail?.defaultAgentProvider, detail?.installedAgents);
  const launches = agent !== 'shell';
  const branch = mode === 'new' ? newBranch : picked?.name ?? '';
  const behind = mode === 'new' && !settledBehind.includes(repo.path) && (repo.defaultBranchStatus?.behindCount ?? 0) > 0
    ? repo.defaultBranchStatus! : null;
  const optionsOpen = toggled ?? (!launches || behind !== null || (repos.length > 1 && !named));
  const ready = busy === null && reading === 0 && canCreate({ name, mode, branch });

  const changeName = (raw: string) => {
    const next = sanitizeWorktreeName(raw);
    setName(next);
    if (mode === 'new' && branchFollowsName) setNewBranch(next);
    // A name the person typed stays; one that a branch gave, or none, takes the next branch's.
    setNameFollowsBranch(next === '' || (mode === 'existing' && picked !== null && next === sanitizeWorktreeName(picked.name)));
  };
  const changeNewBranch = (raw: string) => {
    const next = sanitizeWorktreeName(raw);
    setNewBranch(next);
    if (next !== name) setBranchFollowsName(false);
  };
  const pick = (next: RepositoryBranch | null) => {
    setPicked(next);
    if (next && nameFollowsBranch) setName(sanitizeWorktreeName(next.name));
  };
  const attach = async (files: File[]) => {
    if (files.length === 0) return;
    setProblem(null);
    setReading((count) => count + 1);
    const pictures = files.filter((file) => file.type.startsWith('image/'));
    const added = await Promise.all([
      Promise.all(pictures.map(pngImage)), Promise.all(files.filter((file) => !pictures.includes(file)).map(draftDocument)),
    ]).catch(() => null);
    setReading((count) => count - 1);
    if (!added) { setProblem('That file could not be read.'); return; }
    // More files can arrive while these are being read.
    const all = { images: [...attached.current.images, ...added[0]], documents: [...attached.current.documents, ...added[1]] };
    const size = [...all.images, ...all.documents].reduce((sum, file) => sum + file.size, 0);
    const tooMuch = attachmentsProblem(all.images, all.documents) ?? (size > MAX_ATTACHED_BYTES ? 'Attachments must total 2.5 MB or less.' : null);
    if (tooMuch) setProblem(tooMuch);
    else keep(all);
  };

  const create = async () => {
    setProblem(null);
    setBusy('creating');
    try {
      const response = await postToHost('/worktrees', {
        repoPath: repo.path,
        worktreeName: trimForSubmit(name),
        branchName: mode === 'new' ? trimForSubmit(branch) : branch,
        ...(mode === 'existing' ? { existing: true } : {}),
        agent: {
          ...(launches ? {} : { launchAgent: false }),
          ...(launches && agent ? { provider: agent } : {}),
          ...(launches && model ? { model } : {}),
          taskDescription: task,
          ...(images.length > 0 ? { promptImages: images.map(({ data }) => data) } : {}),
          ...(documents.length > 0 ? { promptFiles: documents.map(({ name: file, data }) => ({ name: file, data })) } : {}),
        },
      });
      const created = (await response.json()) as { sessionName: string; worktreePath: string };
      // The host can finish after the person has already left the form.
      if (!formOpen.current) return;
      const hasTask = task.trim() !== '' || images.length + documents.length > 0;
      void navigate(launches && hasTask
        ? { to: '/', state: { backgroundPath: created.worktreePath } }
        : { to: '/session/$name', params: { name: created.sessionName }, state: { openedPath: created.worktreePath } });
    } catch (error) {
      setProblem(messageOf(error));
      setBusy(null);
    }
  };
  const settleBehind = () => setSettledBehind([...settledBehind, repo.path]);
  const pull = async () => {
    setProblem(null);
    setBusy('pulling');
    try {
      await postToHost('/repos/default-branch/pull', { repoPath: repo.path });
      settleBehind();
    } catch (error) {
      setProblem(messageOf(error));
    }
    setBusy(null);
  };
  const submit = (event: FormEvent) => {
    event.preventDefault();
    if (ready && !behind) void create();
  };

  return (
    <form className="new-worktree" onSubmit={submit}
          onDragOver={(event) => { if (event.dataTransfer.types.includes('Files')) event.preventDefault(); }}
          onDrop={(event) => {
            const files = [...event.dataTransfer.files];
            if (files.length === 0) return;
            event.preventDefault();
            if (launches && !busy) void attach(files);
          }}>
      <h1>Add Worktree to {repo.displayName}</h1>
      <div className="prompt">
        {images.length + documents.length > 0 ? (
          <div className="prompt-files">
            {images.map((image, index) => (
              <button key={index} type="button" aria-label={`Remove image ${index + 1}`} disabled={busy !== null}
                      onClick={() => keep({ images: images.filter((other) => other !== image), documents })}><img src={image.url} alt="" /></button>
            ))}
            {documents.map((document, index) => (
              <button key={index} type="button" aria-label={`Remove ${document.name}`} disabled={busy !== null}
                      onClick={() => keep({ images, documents: documents.filter((other) => other !== document) })}><span>{document.name}</span><Icon name="close" size={10} /></button>
            ))}
          </div>
        ) : null}
        <textarea aria-label="What do you want to do?" placeholder={launches ? 'What do you want to do?' : 'No agent message (shell only)'} rows={5}
                  value={task} autoFocus={!optionsOpen} disabled={busy !== null || !launches} onChange={(event) => setTask(event.target.value)}
                  onPaste={(event) => {
                    const files = [...event.clipboardData.files];
                    if (files.length === 0) return;
                    event.preventDefault();
                    void attach(files);
                  }}
                  onKeyDown={(event) => {
                    if (event.key !== 'Enter' || !(event.metaKey || event.ctrlKey) || event.nativeEvent.isComposing) return;
                    event.preventDefault();
                    event.currentTarget.form?.requestSubmit();
                  }} />
        <div className="prompt-bar">
          <button type="button" className="icon-button" aria-label="Attach files" title="Attach files" disabled={busy !== null || !launches}
                  onClick={() => picker.current?.click()}><Icon name="plus" /></button>
          <input ref={picker} type="file" multiple hidden onChange={(event) => {
            const files = [...event.target.files ?? []];
            event.target.value = '';
            void attach(files);
          }} />
          <span className="spacer" />
          <AgentPicker choice={agent} model={model} defaultAgent={detail?.defaultAgentProvider} target={repo.path} disabled={busy !== null}
                       onChange={(next, nextModel) => {
                         if ((next === 'shell') === launches) setToggled(null);
                         setChosenAgent(next);
                         setModel(nextModel);
                       }} />
        </div>
      </div>
      <p className="caption">{launches ? 'Graftty names the worktree from your task, unless you enter a name under Worktree options.'
        : 'Opens a plain terminal without launching an agent.'}</p>

      <section className="options">
        <button type="button" aria-label="Worktree options" aria-expanded={optionsOpen} onClick={() => setToggled(!optionsOpen)}>
          <Icon name={optionsOpen ? 'down' : 'right'} size={11} />
          <b>Worktree options</b>
          <span>{optionsSummary({ project: repos.length > 1 ? repo.displayName : undefined, name, mode, branch })}</span>
        </button>
        {optionsOpen ? (
          <div className="options-grid">
            {repos.length > 1 ? (
              <>
                <label htmlFor="new-project">Project</label>
                <select id="new-project" value={repo.path} disabled={busy !== null} onChange={(event) => {
                  setRepo(repos.find(({ path }) => path === event.target.value)!);
                  setPicked(null);
                  setModel('');
                }}>{repos.map(({ path, displayName }) => <option key={path} value={path}>{displayName}</option>)}</select>
              </>
            ) : null}
            <label htmlFor="new-name">Worktree name</label>
            <input id="new-name" type="text" value={name} placeholder="Automatic if blank" autoComplete="off" autoCorrect="off" autoCapitalize="off"
                   spellCheck={false} disabled={busy !== null} onChange={(event) => changeName(event.target.value)} />
            <label htmlFor={mode === 'new' ? 'new-branch' : undefined}>Branch</label>
            <div>
              <div className="segments" role="radiogroup" aria-label="Branch type">
                {([['new', 'New branch'], ['existing', 'Existing branch']] as const).map(([value, title]) => (
                  <label key={value}><input type="radio" name="branch-mode" checked={mode === value} disabled={busy !== null}
                                            onChange={() => {
                                              setMode(value);
                                              if (value === 'new' && branchFollowsName) setNewBranch(name);
                                            }} /><span>{title}</span></label>
                ))}
              </div>
              {mode === 'new'
                ? <input id="new-branch" type="text" value={newBranch} placeholder="feature-xyz" autoComplete="off" autoCorrect="off" autoCapitalize="off"
                         spellCheck={false} disabled={busy !== null} onChange={(event) => changeNewBranch(event.target.value)} />
                : <BranchPicker key={repo.path} branches={details && (detail?.branches ?? [])} selected={picked} onSelect={pick} />}
            </div>
          </div>
        ) : null}
      </section>

      {behind ? (
        <div className="behind">
          {behind.branchName} is {behind.behindCount} {behind.behindCount === 1 ? 'commit' : 'commits'} behind {behind.remoteRef}.
          <div className="button-row">
            <button type="button" disabled={busy !== null} onClick={() => void pull()}>{busy === 'pulling' ? 'Pulling…' : 'Pull First'}</button>
            <button type="button" disabled={!ready} onClick={() => { settleBehind(); void create(); }}>Create Anyway</button>
          </div>
        </div>
      ) : null}
      {problem ? <div className="form-problem" role="alert">{problem}</div> : null}
      <div className="button-row">
        {launches ? <small className="submit-hint">⌘↩ to create</small> : null}
        <span className="spacer" />
        <button type="button" onClick={cancel}>Cancel</button>
        <button type="submit" data-primary disabled={!ready || behind !== null}>{busy === 'creating' ? 'Creating…' : 'Create'}</button>
      </div>
    </form>
  );
}
