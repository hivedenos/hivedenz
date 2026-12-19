const maxEventChars = 4096;

export type LogChannel = 'stdout' | 'stderr';

export async function readLogStream(stream: ReadableStream<Uint8Array>, append: (channel: LogChannel, text: string) => void) {
  const reader = stream.getReader();
  const events = new TextDecoder();
  const output = { stdout: new TextDecoder(), stderr: new TextDecoder() };
  let pending = '';
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      const chunk = pending + events.decode(value, { stream: true });
      let start = 0;
      for (let end = chunk.indexOf('\n\n'); end !== -1; end = chunk.indexOf('\n\n', start)) {
        if (end - start > maxEventChars) throw new Error('The server sent an oversized log event.');
        const lines = chunk.slice(start, end).match(/^event: (stdout|stderr|end)\ndata: ([^\n]*)$/);
        if (!lines) throw new Error('The server sent an invalid log event.');
        const [, channel, data] = lines;
        if (channel === 'end') {
          for (const key of ['stdout', 'stderr'] as const) append(key, output[key].decode());
          switch (data) {
            case 'eof': return 'Docker ended the live log stream.';
            case 'limit': return 'Live logs reached the 2 MiB session limit.';
            case 'not-found': throw new Error('This container is no longer available.');
            case 'engine-error': throw new Error('Docker could not continue the log stream.');
            default: throw new Error('The server sent an invalid log stream ending.');
          }
        }
        if (channel !== 'stdout' && channel !== 'stderr') throw new Error('Unknown log channel.');
        const bytes = Uint8Array.from(atob(data), byte => byte.charCodeAt(0));
        append(channel, output[channel].decode(bytes, { stream: true }));
        start = end + 2;
      }
      pending = chunk.slice(start);
      if (pending.length > maxEventChars) throw new Error('The server sent an oversized log event.');
    }
    return 'Live logs disconnected or reached the 60-second session limit.';
  } finally {
    try { await reader.cancel(); } catch { /* The connection may already have failed. */ }
    reader.releaseLock();
  }
}
