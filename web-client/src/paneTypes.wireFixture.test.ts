import { describe, it, expect } from 'vitest';
import releasedRows from '../../Tests/GrafttyProtocolTests/Fixtures/worktree-panes-v1.json';
import webRows from '../../Tests/GrafttyProtocolTests/Fixtures/worktree-panes-web.json';
import enumCaseRows from '../../Tests/GrafttyProtocolTests/Fixtures/worktree-panes-enum-cases.json';
import {
  parseWorktreePanes, type AgentSession, type AgentStop, type AttentionOption, type AttentionRecap, type Checkpoint, type CloudAgent, type ForgeEvent, type PaneLeaf,
  type PaneSplit, type PRBadge, type PurposeChange, type SidebarMetadata, type WorktreeBrief, type WorktreeOrigin, type WorktreePanes, type WorktreePort,
  type WorktreeHistory, type WorktreeWireStats,
} from './paneTypes';

// Two host encodings of `[WorktreePanes]`, both pinned by Swift tests to the
// current encoder:
// - worktree-panes-v1.json (WorktreePanesWireFixtureTests): every top-level
//   CodingKey and every optional part populated.
// - worktree-panes-enum-cases.json (WorktreePanesEnumCasesFixtureTests): every
//   raw value of every enum mirrored here; a new Swift case cannot compile
//   until it is in that file.
// Reading both ties the hand-written TypeScript mirror to the same bytes.
const FIXTURES: Record<string, unknown[]> = {
  'worktree-panes-v1': releasedRows,
  'worktree-panes-enum-cases': enumCaseRows,
};

// The fields the mirror must produce for each shape. Pinned separately from
// what the parser returns, so a parser that stops returning a field fails.
const MIRRORED_KEYS = {
  row: ['path', 'displayName', 'repoDisplayName', 'displayBranch', 'state', 'isMainCheckout',
    'prBadge', 'stats', 'attentionText', 'layout'] satisfies (keyof WorktreePanes)[],
  prBadge: ['number', 'state', 'checks', 'mergeable', 'url'] satisfies (keyof PRBadge)[],
  stats: ['ahead', 'behind', 'hasUncommittedChanges', 'baseRef'] satisfies (keyof WorktreeWireStats)[],
  split: ['kind', 'direction', 'ratio', 'left', 'right'] satisfies (keyof PaneSplit)[],
  leaf: ['kind', 'sessionName', 'title', 'attentionText', 'isBusy', 'attentionSource'] satisfies (keyof PaneLeaf)[],
};
type Shape = keyof typeof MIRRORED_KEYS;

// The only flag the host omits when false (`if isBusy { encode(true, ...) }`).
const OMITTED_WHEN_FALSE = new Set(['isBusy']);

// Optional values the parser copies without reshaping. Their types are pinned
// by worktree-panes-web.json below.
const COPIED = new Set(['repositoryID', 'attentionSource', 'attentionTimestamp', 'sidebar', 'agents', 'ports', 'installedAgents', 'origin', 'cloud',
  'insertions', 'deletions', 'uncommittedInsertions', 'uncommittedDeletions', 'branchInsertions', 'branchDeletions']);
const isCopied = (shape: Shape, key: string) => COPIED.has(key) && !(MIRRORED_KEYS[shape] as string[]).includes(key);

function shapeOf(key: string, value: object): Shape {
  return ('kind' in value ? String(value.kind) : key) as Shape;
}

// Every value the parser produced must equal the wire value at the same path.
// The parsers coerce defensively (unknown enums, missing strings, missing
// booleans), so a retyped field or an enum value the mirror rejects surfaces
// as a default or null that this walk rejects. Null passes only where the wire
// has null or nothing, and false only for a flag the host omits when false.
// A renamed field leaves the old key absent from every wire object, so
// `onWire` records, per `<shape>.<key>`, whether a fixture ever carried a
// value for that mirrored field.
function expectSameAsWire(
  parsed: object, wire: unknown, path: string, shape: Shape, onWire: Map<string, boolean>,
): void {
  expect(wire, path).toBeTypeOf('object');
  expect(wire, path).not.toBeNull();
  expect(Object.keys(parsed).filter((key) => !isCopied(shape, key)).sort(), `${path} keys`).toEqual([...MIRRORED_KEYS[shape]].sort());
  const w = wire as Record<string, unknown>;
  for (const [key, value] of Object.entries(parsed)) {
    const at = `${path}.${key}`;
    if (isCopied(shape, key)) {
      expect(value, at).toEqual(w[key]);
      continue;
    }
    const field = `${shape}.${key}`;
    onWire.set(field, onWire.get(field) === true || w[key] != null);
    if (value === null) {
      expect(w[key] ?? null, at).toBeNull();
    } else if (value === false && w[key] === undefined && OMITTED_WHEN_FALSE.has(key)) {
      // Omitted by the host; the parser's false is the encoded value.
    } else if (typeof value === 'object') {
      expectSameAsWire(value, w[key], at, shapeOf(key, value), onWire);
    } else {
      expect(value, at).toBe(w[key]);
    }
  }
}

function walk(name: string, onWire: Map<string, boolean>): void {
  const fixture = FIXTURES[name];
  parseWorktreePanes(fixture).forEach((row, i) => expectSameAsWire(row, fixture[i], `${name}[${i}]`, 'row', onWire));
}

describe('parseWorktreePanes against the host wire fixtures', () => {
  for (const [name, fixture] of Object.entries(FIXTURES)) {
    it(`keeps every row of ${name}`, () => {
      expect(parseWorktreePanes(fixture)).toHaveLength(fixture.length);
    });

    it(`reads every mirrored field of ${name} exactly as the host encoded it`, () => {
      walk(name, new Map());
    });
  }

  it('finds a wire value for every mirrored field of every shape', () => {
    const onWire = new Map<string, boolean>();
    for (const name of Object.keys(FIXTURES)) walk(name, onWire);
    expect([...onWire].filter(([, seen]) => !seen).map(([field]) => field)).toEqual([]);
    const expected = Object.entries(MIRRORED_KEYS).flatMap(([shape, keys]) => keys.map((key) => `${shape}.${key}`));
    expect([...onWire.keys()].sort()).toEqual(expected.sort());
  });
});

// Swift round-trips this file (WebClientWireFixtureTests), so a key it lacks
// is a key the host does not send.
describe('worktree-panes-web', () => {
  const [row, remote, cloudAgent] = parseWorktreePanes(webRows);

  it('carries every field the web client reads', () => {
    const { sidebar, agents, ports } = row;
    const stop = sidebar!.unseenAgentStop!;
    const shapes: [object, string[]][] = [
      [row, ['repositoryID', 'attentionSource', 'attentionTimestamp', 'sidebar', 'agents', 'ports', 'installedAgents'] satisfies (keyof WorktreePanes)[]],
      [sidebar!, ['id', 'projectID', 'paneIDs', 'attentionTimestamps', 'unseenAgentStop', 'unreadAgentNotices', 'lastAgentStop', 'brief',
        'agentProgressTimes', 'emoji', 'drawingRevision', 'emojiChosenByUser', 'queue', 'isPinned', 'activityTime', 'pinnedRank', 'history'] satisfies (keyof SidebarMetadata)[]],
      [stop, ['agentName', 'timestamp', 'recap', 'paneTitle', 'paneSlotID', 'providerSessionKey', 'questionPreviewID'] satisfies (keyof AgentStop)[]],
      [stop.recap!, ['title', 'context', 'completed', 'next', 'need', 'catchUp', 'options', 'files'] satisfies (keyof AttentionRecap)[]],
      [stop.recap!.options![0], ['label', 'cost', 'suggested'] satisfies (keyof AttentionOption)[]],
      [sidebar!.unreadAgentNotices![0].recap!, ['notice'] satisfies (keyof AttentionRecap)[]],
      [sidebar!.brief!, ['title', 'context', 'completed', 'next', 'decisions', 'updatedAt', 'history', 'purposeChanges'] satisfies (keyof WorktreeBrief)[]],
      [sidebar!.brief!.purposeChanges![0], ['title', 'timestamp'] satisfies (keyof PurposeChange)[]],
      [sidebar!.history!, ['inputs', 'responses', 'forgeEvents'] satisfies (keyof WorktreeHistory)[]],
      [sidebar!.history!.inputs![0], ['id', 'timestamp', 'text', 'source']],
      [sidebar!.history!.responses![0], ['id', 'timestamp', 'text']],
      [sidebar!.history!.forgeEvents![0], ['id', 'kind', 'timestamp', 'number', 'title', 'commit', 'checks'] satisfies (keyof ForgeEvent)[]],
      [row.stats!, ['insertions', 'deletions', 'uncommittedInsertions', 'uncommittedDeletions', 'branchInsertions', 'branchDeletions'] satisfies (keyof WorktreeWireStats)[]],
      [sidebar!.brief!.history[0], ['id', 'timestamp', 'title', 'completed', 'decisions'] satisfies (keyof Checkpoint)[]],
      [agents![0], ['id', 'name', 'provider', 'status', 'sessionName', 'completionID', 'result', 'chatAvailable', 'chatConversationID', 'role',
        'suggestedName', 'nowSummary', 'isPrimary', 'launched', 'requestedModel', 'parentAgentID', 'startedBy', 'finishedAt', 'nowUpdatedAt',
        'milestones', 'launchSource', 'revisions'] satisfies (keyof AgentSession)[]],
      [agents![0].milestones![0], ['agentID', 'insertions', 'deletions'] satisfies (keyof Checkpoint)[]],
      [agents![0].launchSource!, ['launcherName', 'launcherWorktreeName', 'viaChain']],
      [agents![0].revisions![0], ['id', 'timestamp', 'kind', 'subject', 'now', 'was']],
      [remote, ['origin'] satisfies (keyof WorktreePanes)[]],
      [remote.origin!, ['deviceID', 'deviceLabel', 'relayDepth'] satisfies (keyof WorktreeOrigin)[]],
      [remote.sidebar!, ['detailRevision'] satisfies (keyof SidebarMetadata)[]],
      [cloudAgent.cloud!, ['provider', 'phase', 'nextRun', 'isPaused', 'problem', 'isUnavailable'] satisfies (keyof CloudAgent)[]],
      [ports![0], ['host', 'port', 'processName', 'scope'] satisfies (keyof WorktreePort)[]],
    ];
    for (const [value, keys] of shapes) expect(Object.keys(value)).toEqual(expect.arrayContaining(keys));
    expect(row.layout).toMatchObject({ attentionTimestamp: 700000001 });
  });
});
