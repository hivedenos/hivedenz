import { Alert, Box, Button, Checkbox, Group, SegmentedControl, Stack, Text } from '@mantine/core';
import { useEffect, useRef, useState } from 'react';
import type { FitAddon, Ghostty, Terminal } from 'ghostty-web';
import { useStorage } from './api';
import { ErrorNotice } from './ui';

const inputChunk = 4096;
const inputLimit = 64 * 1024;
const eventLimit = 8192;
const reasons: Record<string, string> = {
  closed: 'Terminal closed.',
  idle: 'Terminal disconnected after being idle.',
  timeout: 'Terminal reached the session time limit.',
  'engine-error': 'Docker could not continue the terminal session.',
  eof: 'Docker closed the terminal without reporting an exit code.',
};

let emulator: Promise<{ Terminal: typeof Terminal; FitAddon: typeof FitAddon; ghostty: Ghostty }> | undefined;
function loadEmulator() {
  return emulator ??= Promise.all([import('ghostty-web'), import('ghostty-web/ghostty-vt.wasm?url')])
    .then(async ([library, wasm]) => ({ Terminal: library.Terminal, FitAddon: library.FitAddon, ghostty: await library.Ghostty.load(wasm.default) }))
    .catch((error: unknown) => { emulator = undefined; throw error; });
}

async function* terminalEvents(stream: ReadableStream<Uint8Array>) {
  const reader = stream.getReader();
  const decoder = new TextDecoder();
  let pending = '';
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) return;
      const chunk = pending + decoder.decode(value, { stream: true });
      let start = 0;
      for (let end = chunk.indexOf('\n\n'); end !== -1; end = chunk.indexOf('\n\n', start)) {
        if (end - start > eventLimit) throw new Error('The server sent an oversized terminal event.');
        const frame = chunk.slice(start, end);
        start = end + 2;
        if (frame.startsWith(':')) continue;
        const event = /^event: (ready|output|exit|end)\ndata: ([^\n]*)$/.exec(frame);
        if (!event) throw new Error('The server sent an invalid terminal event.');
        yield { name: event[1], data: event[2] };
      }
      pending = chunk.slice(start);
      if (pending.length > eventLimit) throw new Error('The server sent an oversized terminal event.');
    }
  } finally {
    try { await reader.cancel(); } catch { /* The connection may already have failed. */ }
    reader.releaseLock();
  }
}

export default function ContainerTerminal({ id, running }: { id: string; running: boolean }) {
  const { client, request } = useStorage();
  const viewport = useRef<HTMLDivElement>(null);
  const display = useRef<Terminal | null>(null);
  const active = useRef<{ stop: () => void } | null>(null);
  const [busy, setBusy] = useState(false);
  const [status, setStatus] = useState('');
  const [failure, setFailure] = useState<unknown>(null);
  const [mode, setMode] = useState<'exec' | 'attach'>('exec');
  const [sendInput, setSendInput] = useState(false);

  useEffect(() => () => {
    active.current?.stop();
    active.current = null;
    display.current?.dispose();
    display.current = null;
  }, []);

  async function start() {
    if (!running || active.current || !viewport.current) return;
    const host = viewport.current;
    const controller = new AbortController();
    const signal = controller.signal;
    const path = { id, session: '' };
    let inputListener: { dispose: () => void } | undefined;
    let resizeObserver: ResizeObserver | undefined;
    let stopped = false;
    const session = { stop };
    active.current = session;
    setBusy(true);
    setFailure(null);
    setStatus('Loading terminal…');

    function stop() {
      if (stopped) return;
      stopped = true;
      inputListener?.dispose();
      resizeObserver?.disconnect();
      controller.abort();
      if (path.session) {
        // The stream also owns cleanup, including if this request is lost during navigation.
        void client.DELETE('/docker/containers/{id}/terminal/{session}', { params: { path }, keepalive: true }).catch(() => undefined);
      }
    }

    try {
      const { Terminal, FitAddon, ghostty } = await loadEmulator();
      if (signal.aborted) return;
      display.current?.dispose();
      const terminal = new Terminal({ ghostty, fontSize: 14, scrollback: 1000 });
      display.current = terminal;
      const fit = new FitAddon();
      terminal.loadAddon(fit);
      // The pinned renderer installs anonymous DOM listeners on the element it opens.
      const surface = document.createElement('div');
      surface.style.height = '100%';
      surface.style.position = 'relative';
      host.replaceChildren(surface);
      terminal.open(surface);
      fit.fit();
      const dimensions = () => ({ rows: Math.min(terminal.rows, 1000), columns: Math.min(terminal.cols, 1000) });
      const initial = dimensions();
      let sent = initial;
      let desired = initial;
      let inputSize = 0;
      let input: Uint8Array | undefined;
      let sending = false;
      const encoder = new TextEncoder();

      async function flush() {
        if (sending || !path.session || signal.aborted) return;
        sending = true;
        try {
          while (!signal.aborted) {
            if (sent.rows !== desired.rows || sent.columns !== desired.columns) {
              sent = desired;
              await request(client.POST('/docker/containers/{id}/terminal/{session}/resize', {
                params: { path }, body: sent, signal,
              }));
            } else if (input && inputSize) {
              const size = Math.min(inputSize, inputChunk);
              const data = btoa(String.fromCharCode(...input.subarray(0, size)));
              input.copyWithin(0, size, inputSize);
              inputSize -= size;
              await request(client.POST('/docker/containers/{id}/terminal/{session}/input', {
                params: { path }, body: { data }, signal,
              }));
            } else {
              break;
            }
          }
        } catch (error) {
          if (!signal.aborted) {
            setFailure(error);
            setStatus('Terminal disconnected.');
            stop();
          }
        } finally {
          sending = false;
        }
      }

      if (mode === 'exec' || sendInput) inputListener = terminal.onData(data => {
        if (signal.aborted || !path.session || !data) return;
        input ??= new Uint8Array(inputLimit);
        const { read, written } = encoder.encodeInto(data, input.subarray(inputSize));
        if (read !== data.length) {
          setFailure(new Error('Terminal input exceeded the pending input limit.'));
          setStatus('Terminal disconnected.');
          stop();
          return;
        }
        inputSize += written;
        void flush();
      });
      resizeObserver = new ResizeObserver(() => {
        if (signal.aborted) return;
        fit.fit();
        if (mode === 'exec') {
          desired = dimensions();
          void flush();
        }
      });
      resizeObserver.observe(host);
      setStatus('Connecting to Docker…');
      const stream = await request(client.POST('/docker/containers/{id}/terminal', {
        params: { path: { id } },
        body: mode === 'attach' ? { mode: 'attach' as const, stdin: sendInput } : { mode: 'exec' as const, ...initial },
        parseAs: 'stream', signal,
      }));
      if (!stream) throw new Error('The server did not return a terminal stream.');
      for await (const event of terminalEvents(stream)) {
        if (signal.aborted) return;
        if (event.name === 'ready') {
          if (path.session || !/^[0-9a-f]{32}$/.test(event.data)) throw new Error('Invalid terminal session ID.');
          path.session = event.data;
          setStatus(mode === 'attach' ? (sendInput ? 'Attached with input enabled.' : 'Attached · read-only') : 'Shell connected.');
          if (mode === 'exec' || sendInput) terminal.focus();
          void flush();
        } else if (event.name === 'output') {
          if (!path.session) throw new Error('Terminal output arrived before the session started.');
          terminal.write(Uint8Array.from(atob(event.data), byte => byte.charCodeAt(0)));
        } else if (event.name === 'exit') {
          if (!/^-?\d+$/.test(event.data)) throw new Error('The server sent an invalid exit code.');
          setStatus(`Process exited with code ${event.data}.`);
          path.session = '';
          return;
        } else if (event.name === 'end') {
          setStatus(reasons[event.data] ?? 'Terminal disconnected.');
          path.session = '';
          return;
        }
      }
      if (!signal.aborted) setStatus(mode === 'attach' ? 'Main-process connection ended.' : 'Shell disconnected without an exit code.');
    } catch (error) {
      if (!signal.aborted) {
        setFailure(error);
        setStatus('Terminal unavailable.');
      }
    } finally {
      stop();
      if (active.current === session) {
        active.current = null;
        setBusy(false);
      }
    }
  }

  return <Stack gap="sm" miw={0}>
    {!running && !busy && <Alert color="orange">Start the container before opening a terminal.</Alert>}
    <Group><SegmentedControl aria-label="Terminal mode" value={mode} disabled={busy}
      onChange={value => {
        setMode(value === 'attach' ? 'attach' : 'exec');
        setSendInput(false);
        setFailure(null);
        setStatus('');
        display.current?.dispose();
        display.current = null;
        viewport.current?.replaceChildren();
      }} data={[{ value: 'exec', label: 'Shell' }, { value: 'attach', label: 'Main process' }]} /></Group>
    {mode === 'attach' && <Stack gap="xs">
      <Text size="sm" c="dimmed">Attach to the running main process without starting a shell. Disconnecting does not stop the container.</Text>
      <Checkbox label="Send input to the main process" checked={sendInput} disabled={busy}
        onChange={event => setSendInput(event.currentTarget.checked)} />
    </Stack>}
    <Group>
      {busy ? <Button variant="default" onClick={() => { active.current?.stop(); setStatus('Terminal disconnected.'); }}>Disconnect</Button>
        : <Button disabled={!running} onClick={() => void start()}>{mode === 'attach' ? 'Attach' : 'Start shell'}</Button>}
      <Text size="sm" c="dimmed" role="status">{status}</Text>
    </Group>
    <ErrorNotice error={failure} />
    <Box ref={viewport} role="region" aria-label="Container terminal" h="clamp(16rem, 55vh, 36rem)" bg="dark.9"
      onClickCapture={event => {
        // Ghostty opens OSC 8 destinations on modified clicks; container output is untrusted.
        if (event.ctrlKey || event.metaKey) event.stopPropagation();
      }} style={{ overflow: 'hidden' }} />
  </Stack>;
}
