import { readFileSync } from 'node:fs';
import { act, cleanup, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest';
import { TerminalPane } from './TerminalPane';

const ghosttyMock = vi.hoisted(() => {
  const instances: any[] = [];

  class MockTerminal {
    cols: number;
    rows: number;
    viewportY = 0;
    buffer = { active: { type: 'normal' } };
    renderer = { getMetrics: vi.fn(() => ({ width: 8, height: 16 })) };
    dataHandler: ((data: string) => void) | null = null;
    resizeHandler: ((size: { cols: number; rows: number }) => void) | null = null;
    scrollbackLength = 0;
    nextScrollbackDelta = 0;
    open = vi.fn();
    focus = vi.fn();
    dispose = vi.fn();
    write = vi.fn(() => {
      this.scrollbackLength += this.nextScrollbackDelta;
      this.nextScrollbackDelta = 0;
    });
    scrollToLine = vi.fn((line: number) => {
      this.viewportY = line;
    });
    scrollLines = vi.fn();
    registerLinkProvider = vi.fn();

    constructor(options: { cols: number; rows: number }) {
      this.cols = options.cols;
      this.rows = options.rows;
      instances.push(this);
    }

    resize(cols: number, rows: number) {
      this.cols = cols;
      this.rows = rows;
      this.resizeHandler?.({ cols, rows });
    }

    onData(handler: (data: string) => void) {
      this.dataHandler = handler;
    }

    onResize(handler: (size: { cols: number; rows: number }) => void) {
      this.resizeHandler = handler;
    }

    getScrollbackLength() {
      return this.scrollbackLength;
    }
  }

  function TerminalConstructor(this: unknown, options: { cols: number; rows: number }) {
    return new MockTerminal(options);
  }

  return {
    load: vi.fn(async (): Promise<object> => ({})),
    Terminal: vi.fn(TerminalConstructor),
    instances,
  };
});

vi.mock('ghostty-web', () => ({
  Ghostty: { load: ghosttyMock.load },
  Terminal: ghosttyMock.Terminal,
}));

const wsToken = 'test-websocket-credential';

class MockWebSocket {
  static CONNECTING = 0;
  static OPEN = 1;
  static CLOSING = 2;
  static CLOSED = 3;
  static instances: MockWebSocket[] = [];

  readyState = MockWebSocket.CONNECTING;
  binaryType = '';
  sent: unknown[] = [];
  onopen: (() => void) | null = null;
  onmessage: ((event: { data: unknown }) => void) | null = null;
  onclose: (() => void) | null = null;
  onerror: (() => void) | null = null;

  constructor(readonly url: string, readonly protocols?: string[]) {
    MockWebSocket.instances.push(this);
  }

  send(data: unknown) {
    this.sent.push(data);
  }

  open() {
    this.readyState = MockWebSocket.OPEN;
    this.onopen?.();
  }

  receive(data: unknown) {
    this.onmessage?.({ data });
  }

  close() {
    this.readyState = MockWebSocket.CLOSED;
    this.onclose?.();
  }
}

class MockResizeObserver {
  constructor(readonly callback: ResizeObserverCallback) {}
  observe = vi.fn();
  disconnect = vi.fn();
}

interface MockVisualViewport extends EventTarget {
  width: number;
  height: number;
}

let hostSize = { width: 800, height: 400 };
let visualViewport: MockVisualViewport | undefined;

beforeEach(() => {
  hostSize = { width: 800, height: 400 };
  ghosttyMock.instances.length = 0;
  ghosttyMock.load.mockClear();
  ghosttyMock.Terminal.mockClear();
  MockWebSocket.instances.length = 0;
  vi.stubGlobal('WebSocket', MockWebSocket);
  vi.stubGlobal('fetch', vi.fn(async () => ({ ok: true, text: async () => wsToken })));
  vi.stubGlobal('ResizeObserver', MockResizeObserver);
  Object.defineProperty(Element.prototype, 'clientWidth', {
    configurable: true,
    get() { return hostSize.width; },
  });
  Object.defineProperty(Element.prototype, 'clientHeight', {
    configurable: true,
    get() { return hostSize.height; },
  });
  visualViewport = undefined;
  Object.defineProperty(window, 'visualViewport', {
    configurable: true,
    value: undefined,
  });
  window.history.pushState({}, '', '/');
});

afterEach(() => {
  cleanup();
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

async function renderReady(sessionName = 'demo session') {
  render(<TerminalPane sessionName={sessionName} />);
  await waitFor(() => {
    expect(ghosttyMock.instances.length).toBe(1);
    expect(ghosttyMock.instances[0].dataHandler).toBeTruthy();
    expect(ghosttyMock.instances[0].resizeHandler).toBeTruthy();
  });
  return {
    term: ghosttyMock.instances[0],
    ws: MockWebSocket.instances[0],
    host: document.querySelector('.term-host') as HTMLDivElement,
  };
}

function makeArrayBuffer(bytes: number[]) {
  return new window.Uint8Array(bytes).buffer;
}

function makeTouchEvent(type: string, y: number, touches = 1) {
  const event = new Event(type, { bubbles: true, cancelable: true });
  Object.defineProperty(event, 'touches', {
    value: touches === 1 ? [{ clientY: y }] : [],
  });
  return event;
}

function installVisualViewport(width: number, height: number) {
  visualViewport = Object.assign(new EventTarget(), { width, height });
  Object.defineProperty(window, 'visualViewport', {
    configurable: true,
    value: visualViewport,
  });
  return visualViewport;
}

function textFrames(ws: MockWebSocket) {
  return ws.sent
    .filter((payload): payload is string => typeof payload === 'string')
    .map((payload) => JSON.parse(payload));
}

function ownershipFrame(
  ownerClientID: string | null,
  ownerKind: string | null,
  cols = 150,
  rows = 50,
  epoch = 2,
  revision = 0,
) {
  return JSON.stringify({
    type: 'ownership',
    snapshot: {
      sessionName: 'demo session',
      ownerClientID,
      ownerKind,
      grid: { cols, rows },
      epoch,
      revision,
      ownerless: ownerClientID == null,
    },
  });
}

// @spec WEB-5.11: While the terminal initializes, the web client shall buffer incoming PTY output from the current socket within a fixed limit and replay it in order when the terminal is ready.
test('delayed terminal init replays buffered output and publishes the fitted owner grid', async () => {
  let resolveInit: ((ghostty: object) => void) | undefined;
  ghosttyMock.load.mockImplementationOnce(() => new Promise<object>((resolve) => {
    resolveInit = resolve;
  }));
  hostSize = { width: 800, height: 400 };

  render(<TerminalPane sessionName="demo session" />);
  await waitFor(() => expect(MockWebSocket.instances.length).toBe(1));
  const first = MockWebSocket.instances[0];
  expect(ghosttyMock.load).toHaveBeenCalledTimes(1);

  vi.useFakeTimers();
  await act(async () => {
    first.open();
    first.receive(makeArrayBuffer([0]));
    first.receive(new ArrayBuffer(1024 * 1024 + 1));
    first.close();
    vi.advanceTimersByTime(10_000);
  });
  vi.useRealTimers();
  const ws = MockWebSocket.instances[1];
  await act(async () => ws.open());
  const hello = textFrames(ws)[0];
  expect(hello).toMatchObject({ type: 'hello', cols: 80, rows: 24 });

  ws.receive(makeArrayBuffer([65, 66]));
  ws.receive(makeArrayBuffer([67]));
  ws.receive(new ArrayBuffer(1024 * 1024 + 1));

  await act(async () => resolveInit?.({}));
  await waitFor(() => {
    expect(ghosttyMock.instances.length).toBe(1);
    expect(ghosttyMock.instances[0].resizeHandler).toBeTruthy();
  });
  expect(ghosttyMock.instances[0].write.mock.calls.map(([data]: [Uint8Array]) => Array.from(data)))
    .toEqual([[65, 66], [67]]);
  ws.sent.length = 0;

  await act(async () => ws.receive(ownershipFrame(hello.clientID, 'web', 80, 24, 5)));

  expect(textFrames(ws)).toEqual([
    { type: 'ownerResize', clientID: hello.clientID, epoch: 5, cols: 100, rows: 25 },
  ]);
});

// @spec WEB-5.1: The bundled client shall render a single terminal (ghostty-web, a WASM build of libghostty — the same VT parser as the native app pane) that attaches to the session indicated by the `/session/<name>` URL path. If a client arrives at the root path `/` with a `?session=<name>` query parameter, the client shall redirect to `/session/<name>` (backward compatibility). Sharing a parser with the native pane is what keeps escape-sequence behavior (cursor movement, SGR state, OSC 8 hyperlinks, scrollback) identical across clients.
test('terminal pane constructs ghostty-web and connects to the encoded session websocket', async () => {
  const { term, ws } = await renderReady('demo session');

  expect(ghosttyMock.Terminal).toHaveBeenCalledWith(expect.objectContaining({
    cols: 80,
    rows: 24,
    scrollback: 10000,
  }));
  expect(term.open).toHaveBeenCalledWith(document.querySelector('.term-host'));
  expect(ws.url).toBe('ws://localhost:3000/ws?session=demo%20session');
  expect(ws.protocols).toEqual(['graftty', `graftty-auth.${wsToken}`]);
  expect(ws.binaryType).toBe('arraybuffer');
});

// @spec WEB-5.15: When the web client opens a terminal, the application shall give it a Ghostty instance of its own, so that text from a terminal that closed earlier cannot appear in its unwritten cells.
test('each terminal has its own Ghostty instance', async () => {
  render(<><TerminalPane sessionName="one" /><TerminalPane sessionName="two" /></>);
  await waitFor(() => expect(ghosttyMock.instances).toHaveLength(2));
  const [one, two] = ghosttyMock.Terminal.mock.calls.map(([options]) => (options as { ghostty?: object }).ghostty);
  expect(one).toBeTruthy();
  expect(two).toBeTruthy();
  expect(one).not.toBe(two);
});

// @spec WEB-5.2: The client shall send terminal data events as binary WebSocket frames.
test('terminal data events are sent as encoded bytes on the open websocket', async () => {
  const { term, ws } = await renderReady();

  await act(async () => ws.open());
  const clientID = textFrames(ws)[0].clientID;
  await act(async () => ws.receive(ownershipFrame(clientID, 'web')));
  term.dataHandler?.('ls\n');

  const payload = ws.sent.at(-1);
  expect(ArrayBuffer.isView(payload)).toBe(true);
  expect(Array.from(payload as Uint8Array)).toEqual([108, 115, 10]);
});

// @spec WEB-5.3: The client shall enter owner-aware WebSocket sessions by sending a `hello` control frame on open with a fresh display client ID, kind `.web`, role `.interactive`, visibility, and the current terminal grid. Terminal resize events shall be sent as `ownerResize(clientID, epoch, cols, rows)` only after an ownership snapshot confirms this client as display owner; follower resizes shall update local presentation without resizing the remote PTY.
test('websocket open sends hello with a fresh web client id and current grid', async () => {
  hostSize = { width: 1200, height: 800 };
  const { ws } = await renderReady();

  await act(async () => ws.open());
  const hello = textFrames(ws)[0];

  expect(hello).toMatchObject({
    type: 'hello',
    kind: 'web',
    role: 'interactive',
    visible: true,
    cols: 150,
    rows: 50,
  });
  expect(hello.clientID).toMatch(/^web-/);
});

test('reconnects use a fresh browser client id per websocket connection', async () => {
  const { ws } = await renderReady();
  vi.useFakeTimers();

  await act(async () => ws.open());
  const firstClientID = textFrames(ws)[0].clientID;

  await act(async () => {
    ws.close();
    vi.advanceTimersByTime(10_000);
  });
  expect(MockWebSocket.instances.length).toBe(2);
  const secondWs = MockWebSocket.instances[1];

  await act(async () => secondWs.open());

  expect(textFrames(secondWs)[0].clientID).toMatch(/^web-/);
  expect(textFrames(secondWs)[0].clientID).not.toBe(firstClientID);
});

test('foregrounding replaces an unfinished credential request', async () => {
  const fetchMock = vi.mocked(fetch);
  let finishFirstRequest: (response: Response) => void = () => {};
  fetchMock.mockImplementationOnce(() => new Promise(resolve => { finishFirstRequest = resolve; }));

  render(<TerminalPane sessionName="demo" />);
  expect(MockWebSocket.instances).toHaveLength(0);
  const firstSignal = fetchMock.mock.calls[0][1]?.signal;
  await act(async () => document.dispatchEvent(new Event('visibilitychange')));
  expect(firstSignal?.aborted).toBe(true);
  expect(MockWebSocket.instances).toHaveLength(1);
  expect(MockWebSocket.instances[0].protocols).toEqual(['graftty', `graftty-auth.${wsToken}`]);

  await act(async () => finishFirstRequest(new Response('superseded-credential')));
  expect(MockWebSocket.instances).toHaveLength(1);
});

// @spec WEB-5.12: When a WebSocket reconnects, the web client shall accept ownership snapshots relative to the new connection.
test('reconnect accepts an ownership epoch lower than the previous socket', async () => {
  const { term, ws } = await renderReady();
  vi.useFakeTimers();
  await act(async () => {
    ws.open();
    ws.receive(ownershipFrame('other-owner', 'mac', 150, 50, 20));
    ws.close();
    vi.advanceTimersByTime(10_000);
  });
  const next = MockWebSocket.instances[1];
  await act(async () => {
    next.open();
    next.receive(ownershipFrame(textFrames(next)[0].clientID, 'web', 100, 25, 1));
  });
  term.dataHandler?.('x');
  const payload = next.sent.at(-1);
  expect(ArrayBuffer.isView(payload)).toBe(true);
  expect(Array.from(payload as Uint8Array)).toEqual([120]);
});

test('superseded websocket callbacks cannot clear or overwrite the active owner connection', async () => {
  const { term, ws } = await renderReady();
  vi.useFakeTimers();

  await act(async () => ws.open());
  await act(async () => {
    ws.close();
    vi.advanceTimersByTime(10_000);
  });

  const activeWs = MockWebSocket.instances[1];
  await act(async () => activeWs.open());
  const activeClientID = textFrames(activeWs)[0].clientID;
  await act(async () => activeWs.receive(ownershipFrame(activeClientID, 'web')));
  activeWs.sent.length = 0;
  ws.sent.length = 0;

  await act(async () => {
    ws.onopen?.();
    ws.receive(ownershipFrame('stale-owner', 'web'));
    ws.onclose?.();
  });
  term.dataHandler?.('ok');

  expect(ws.sent).toEqual([]);
  const payload = activeWs.sent.at(-1);
  expect(ArrayBuffer.isView(payload)).toBe(true);
  expect(Array.from(payload as Uint8Array)).toEqual([111, 107]);
  expect(screen.queryByRole('button', { name: /take control/i })).toBeNull();
});

test('owner terminal resize sends ownerResize with the active client id and epoch', async () => {
  const { term, ws } = await renderReady();

  await act(async () => ws.open());
  const clientID = textFrames(ws)[0].clientID;
  await act(async () => ws.receive(ownershipFrame(clientID, 'web', 150, 50, 7)));
  ws.sent.length = 0;

  term.resizeHandler?.({ cols: 101, rows: 31 });

  expect(textFrames(ws)).toEqual([
    { type: 'ownerResize', clientID, epoch: 7, cols: 101, rows: 31 },
  ]);
});

// @spec WEB-5.9: The client shall ignore an ownership snapshot whose epoch is older than the latest applied snapshot, so a reordered broadcast cannot revert the owner/grid the client already advanced past.
test('ignores an out-of-order lower-epoch ownership snapshot', async () => {
  const { term, ws } = await renderReady();

  await act(async () => ws.open());
  const clientID = textFrames(ws)[0].clientID;
  // Become owner at epoch 7.
  await act(async () => ws.receive(ownershipFrame(clientID, 'web', 150, 50, 7)));
  ws.sent.length = 0;

  // A reordered, older-epoch broadcast names a different owner.
  await act(async () => ws.receive(ownershipFrame('other-client', 'web', 150, 50, 5)));

  // The stale frame was dropped — this client is still owner, so its keystroke is forwarded.
  term.dataHandler?.('ok');
  const payload = ws.sent.at(-1);
  expect(ArrayBuffer.isView(payload)).toBe(true);
  expect(Array.from(payload as Uint8Array)).toEqual([111, 107]);
  expect(screen.queryByRole('button', { name: /take control/i })).toBeNull();
});

// @spec WEB-5.10: The client shall ignore a same-epoch ownership snapshot whose revision is lower than the latest applied, so a reordered same-epoch owner resize cannot roll the owner/grid back to a stale state. A same-epoch snapshot with an equal or higher revision is still applied.
test('ignores a same-epoch lower-revision ownership snapshot', async () => {
  const { term, ws } = await renderReady();

  await act(async () => ws.open());
  const clientID = textFrames(ws)[0].clientID;
  // Become owner at epoch 7, revision 10.
  await act(async () => ws.receive(ownershipFrame(clientID, 'web', 150, 50, 7, 10)));
  ws.sent.length = 0;

  // A reordered SAME-epoch broadcast with a LOWER revision names a different owner.
  await act(async () => ws.receive(ownershipFrame('other-client', 'web', 150, 50, 7, 8)));

  // The stale frame was dropped — this client is still owner, so its keystroke is forwarded.
  term.dataHandler?.('ok');
  const payload = ws.sent.at(-1);
  expect(ArrayBuffer.isView(payload)).toBe(true);
  expect(Array.from(payload as Uint8Array)).toEqual([111, 107]);
  expect(screen.queryByRole('button', { name: /take control/i })).toBeNull();
});

test('follower terminal resize changes local presentation without sending ownerResize', async () => {
  const { term, ws } = await renderReady();

  await act(async () => ws.open());
  await act(async () => ws.receive(ownershipFrame('other-client', 'web')));
  ws.sent.length = 0;

  term.resizeHandler?.({ cols: 101, rows: 31 });

  expect(ws.sent).toEqual([]);
});

test('follower terminal data claims ownership and flushes after confirmation', async () => {
  const { term, ws } = await renderReady();

  await act(async () => ws.open());
  const clientID = textFrames(ws)[0].clientID;
  await act(async () => ws.receive(ownershipFrame('other-client', 'web')));
  ws.sent.length = 0;

  term.dataHandler?.('ls\n');

  expect(textFrames(ws)).toEqual([
    { type: 'takeControl', clientID, kind: 'web', cols: 100, rows: 25 },
  ]);
  expect(ws.sent.some((payload) => ArrayBuffer.isView(payload))).toBe(false);

  await act(async () => ws.receive(ownershipFrame(clientID, 'web', 100, 25, 3)));

  const payload = ws.sent.at(-1);
  expect(ArrayBuffer.isView(payload)).toBe(true);
  expect(Array.from(payload as Uint8Array)).toEqual([108, 115, 10]);
});

// @spec WEB-5.13: When input arrives before the first ownership snapshot, the web client shall queue the input and await the snapshot before requesting a takeover, then allow a new attempt after a competing ownership change.
test('typing can request control again after another owner supersedes an early takeover', async () => {
  const { term, ws } = await renderReady();
  await act(async () => ws.open());
  const clientID = textFrames(ws)[0].clientID;
  term.dataHandler?.('old');
  expect(textFrames(ws).map((frame) => frame.type)).toEqual(['hello']);
  await act(async () => {
    ws.receive(ownershipFrame('mac-a', 'mac', 100, 25, 2));
    ws.receive(ownershipFrame('mac-b', 'mac', 100, 25, 3));
  });
  term.dataHandler?.('new');
  expect(textFrames(ws).filter((frame) => frame.type === 'takeControl')).toHaveLength(2);
  await act(async () => ws.receive(ownershipFrame(clientID, 'web', 100, 25, 4)));
  expect(ws.sent.filter((frame) => ArrayBuffer.isView(frame))).toEqual([new TextEncoder().encode('new')]);
});

test('take control button sends takeover with active client id and current grid', async () => {
  const { term, ws } = await renderReady();

  await act(async () => ws.open());
  const clientID = textFrames(ws)[0].clientID;
  await act(async () => ws.receive(ownershipFrame(null, null)));
  term.resize(132, 44);
  ws.sent.length = 0;

  await act(async () => {
    screen.getByRole('button', { name: /take control/i }).click();
  });

  expect(textFrames(ws)).toEqual([
    { type: 'takeControl', clientID, kind: 'web', cols: 132, rows: 44 },
  ]);
});

test('ownership snapshots toggle take-control UI and input behavior', async () => {
  const { term, ws } = await renderReady();

  await act(async () => ws.open());
  const clientID = textFrames(ws)[0].clientID;

  await act(async () => ws.receive(ownershipFrame('other-client', 'web')));
  expect(screen.getByRole('button', { name: /take control/i })).toBeTruthy();
  ws.sent.length = 0;
  term.dataHandler?.('claim');
  expect(textFrames(ws)).toEqual([
    { type: 'takeControl', clientID, kind: 'web', cols: 100, rows: 25 },
  ]);

  await act(async () => ws.receive(ownershipFrame(clientID, 'web')));
  expect(screen.queryByRole('button', { name: /take control/i })).toBeNull();
  term.dataHandler?.('ok');

  const payload = ws.sent.at(-1);
  expect(ArrayBuffer.isView(payload)).toBe(true);
  expect(Array.from(payload as Uint8Array)).toEqual([111, 107]);
});

// @spec WEB-5.5: The client shall size the terminal grid to fill the host element using the renderer's font metrics (`cols = floor(host.clientWidth / metrics.width)`, `rows = floor(host.clientHeight / metrics.height)`) and shall not reserve any horizontal pixels for a native scrollbar, so the canvas occupies the full viewport width and the PTY column count matches the visible grid. Rationale: ghostty-web's bundled `FitAddon` unconditionally subtracts 15 px from available width for a DOM scrollbar (`proposeDimensions()` in `ghostty-web.js`), but Ghostty renders its scrollback scrollbar as a canvas overlay — using `FitAddon` leaves a ~15 px gap on the right edge and narrows wrapping (e.g., 148 cols instead of 150 on a 1200 px viewport with 8 px cells).
test('terminal fit uses full host dimensions and renderer metrics', async () => {
  hostSize = { width: 1200, height: 800 };
  const { term } = await renderReady();

  expect(term.cols).toBe(150);
  expect(term.rows).toBe(50);
});

// @spec WEB-5.7: On mobile browsers the client shall (a) translate a single-finger vertical drag on the terminal host into `term.scrollLines(-deltaLines)` so scrollback is reachable without a hardware wheel (ghostty-web's built-in scrolling is wheel-only and mobile browsers do not synthesize wheel events from single-finger drag); and (b) size the terminal host to `window.visualViewport.{width,height}` (fallback `window.innerWidth/Height`), updating on `visualViewport` `resize` and `scroll` events, so when the software keyboard opens the host shrinks to the remaining visible area and the existing ResizeObserver refits `(cols, rows)` — keeping the cursor row above the keyboard rather than occluded beneath it. Taps shorter than one character-cell of movement shall still reach the terminal's own focus handler (which shows the mobile keyboard); multi-touch gestures (pinch, two-finger pan) shall pass through untouched. The terminal host shall declare `touch-action: none` and `overscroll-behavior: none` so the browser doesn't interpret the drag as page-scroll/pan/zoom or rubber-band the viewport before our handler sees the event.
test('terminal host follows visual viewport and maps touch drag to scrollback', async () => {
  const vv = installVisualViewport(390, 640);
  const { term, host } = await renderReady();

  expect(host.style.width).toBe('390px');
  expect(host.style.height).toBe('640px');

  vv.width = 320;
  vv.height = 300;
  vv.dispatchEvent(new Event('resize'));
  expect(host.style.width).toBe('320px');
  expect(host.style.height).toBe('300px');

  host.dispatchEvent(makeTouchEvent('touchstart', 100));
  host.dispatchEvent(makeTouchEvent('touchmove', 105));
  expect(term.scrollLines).not.toHaveBeenCalled();
  host.dispatchEvent(makeTouchEvent('touchmove', 132));
  expect(term.scrollLines).toHaveBeenCalledWith(-2);

  host.dispatchEvent(makeTouchEvent('touchstart', 200, 2));
  host.dispatchEvent(makeTouchEvent('touchmove', 240, 2));
  expect(term.scrollLines).toHaveBeenCalledTimes(1);
});

// @spec WEB-14.8: When the person taps a link in a web terminal on a touch screen, the application shall open it in a new tab without opening the keyboard, and any other tap shall still focus the terminal.
test('a tap opens the link under it and other touches do not', async () => {
  const { term, host } = await renderReady();
  const text = 'go https://a.test/b now'.padEnd(80);
  term.buffer.active = {
    type: 'normal', length: 24,
    getLine: (y: number) => ({ length: 80, isWrapped: false, getCell: (x: number) => ({ getCodepoint: () => (y === 2 ? text.charCodeAt(x) : 0) }) }),
  };
  const canvas = host.appendChild(document.createElement('canvas'));
  const focus = vi.fn();
  canvas.addEventListener('touchend', focus);
  const openWindow = vi.spyOn(window, 'open').mockReturnValue(null);
  const touch = (type: string, x: number, y: number) => {
    const event = new Event(type, { bubbles: true, cancelable: true });
    const points = [{ clientX: x, clientY: y }];
    Object.assign(event, { touches: type === 'touchend' ? [] : points, changedTouches: points });
    canvas.dispatchEvent(event);
    return event;
  };
  try {
    touch('touchstart', 60, 40);
    expect(touch('touchend', 62, 41).defaultPrevented).toBe(true);
    expect(openWindow.mock.calls).toEqual([['https://a.test/b', '_blank', 'noopener,noreferrer']]);
    expect(focus).not.toHaveBeenCalled();

    touch('touchstart', 4, 40);
    touch('touchend', 4, 40);
    expect(focus).toHaveBeenCalledTimes(1);

    touch('touchstart', 60, 40);
    touch('touchmove', 60, 90);
    touch('touchmove', 60, 40);
    touch('touchend', 60, 40);
    expect(openWindow).toHaveBeenCalledTimes(1);
  } finally {
    openWindow.mockRestore();
  }
});

test('terminal host CSS disables browser touch panning and overscroll', async () => {
  const css = readFileSync('src/styles.css', 'utf8');

  expect(css).toMatch(/\.term-host\s*{[^}]*touch-action:\s*none;/s);
  expect(css).toMatch(/\.term-host\s*{[^}]*overscroll-behavior:\s*none;/s);
});

// @spec WEB-5.8: While the user is viewing scrollback on the normal screen (i.e., `term.viewportY > 0`), incoming PTY output shall not move the viewport: the client shall capture `viewportY` and scrollback length immediately before each `term.write()` call and, after the write, re-apply `viewportY` shifted by the number of lines that scrolled into scrollback so the viewport stays pinned to the same absolute content rather than the same offset-from-bottom. While the alternate screen is active on either side of the write, the viewport shall be left at the library-default bottom position. Rationale: ghostty-web's `Terminal.writeInternal` unconditionally calls `scrollToBottom()` whenever `viewportY !== 0` at write time, so without this wrapper the viewport snaps to the newest output on every WebSocket data frame — making wheel/touch scrollback unusable on any session that is actively producing output. Pinning to absolute content (not offset) is what lets the user read older lines while the shell continues to print.
test('incoming output pins normal-screen scrollback but not alternate screen', async () => {
  const { term, ws } = await renderReady();
  term.viewportY = 12;
  term.scrollbackLength = 40;
  term.nextScrollbackDelta = 3;

  await act(async () => ws.receive(makeArrayBuffer([65])));

  expect(term.write).toHaveBeenCalledWith(expect.any(Uint8Array));
  expect(term.scrollToLine).toHaveBeenCalledWith(15);

  term.scrollToLine.mockClear();
  term.viewportY = 7;
  term.scrollbackLength = 50;
  term.nextScrollbackDelta = 4;
  term.buffer.active.type = 'alternate';

  await act(async () => ws.receive(makeArrayBuffer([66])));

  expect(term.scrollToLine).not.toHaveBeenCalled();
});

// @spec WEB-5.14: When the server reports that a session ended, the web client shall retain the ended status and stop reconnecting to that session.
test('session end survives socket close and tab foregrounding', async () => {
  const { term, ws } = await renderReady();
  vi.useFakeTimers();

  await act(async () => {
    ws.open();
    ws.receive(JSON.stringify({ type: 'sessionEnded', message: 'done' }));
    ws.close();
    document.dispatchEvent(new Event('visibilitychange'));
    vi.advanceTimersByTime(10_000);
  });

  expect(screen.getByText('done')).toBeTruthy();
  expect(MockWebSocket.instances).toHaveLength(1);
  expect(term.write).not.toHaveBeenCalled();
});

// @spec WEB-9.5: When role is preview, the client shall send hello with role:preview and shall not send takeControl or ownerResize frames, even after receiving an ownership snapshot naming another owner.
describe('preview role', () => {
  test('sends a preview-role hello and never a takeControl or ownerResize frame', async () => {
    render(<TerminalPane sessionName="s1" role="preview" fit="container" autoFocus={false} />);
    await waitFor(() => expect(MockWebSocket.instances.length).toBe(1));
    const ws = MockWebSocket.instances[0];
    await act(async () => ws.open());

    const hello = textFrames(ws).find((m) => m.type === 'hello');
    expect(hello).toBeDefined();
    expect(hello!.role).toBe('preview');

    // Wait for the terminal to finish initializing so dataHandler is wired up.
    await waitFor(() => {
      expect(ghosttyMock.instances.length).toBe(1);
      expect(ghosttyMock.instances[0].dataHandler).toBeTruthy();
    });
    const term = ghosttyMock.instances[0];

    // Even after a simulated ownership snapshot naming another (mac) owner, no claim is sent.
    await act(async () => ws.receive(JSON.stringify({
      type: 'ownership',
      snapshot: {
        sessionName: 's1',
        ownerClientID: 'mac-1',
        ownerKind: 'mac',
        grid: { cols: 80, rows: 24 },
        epoch: 1,
        ownerless: false,
      },
    })));

    expect(textFrames(ws).some((m) => m.type === 'takeControl' || m.type === 'ownerResize')).toBe(false);

    // Keystroke input on a preview pane must be a no-op — no binary frame sent.
    ws.sent.length = 0;
    term.dataHandler?.('k');
    expect(ws.sent.some((payload) => ArrayBuffer.isView(payload))).toBe(false);
  });
});
