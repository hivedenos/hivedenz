import { Alert, Button, Checkbox, FileInput, Group, Modal, Progress, Stack, Table, Text } from '@mantine/core';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { useEffect, useRef, useState } from 'react';
import { useStorage } from './api';
import { bytes, ErrorNotice, QueryState } from './ui';

type ArchiveTarget = { kind: 'image_archive' } | { kind: 'container_archive'; container_id: string; path: string };
type UploadState = { phase: 'staging' | 'applying' | 'canceling' | 'done'; received: number; total: number };
type UploadWork = { controller: AbortController; id?: string };
const uploads = '/docker/uploads';
const upload = '/docker/uploads/{id}';
export const dockerImagesKey = ['docker', 'images'] as const;

export function DockerArchiveUpload({ target, onComplete, disabled }: { target: ArchiveTarget; onComplete: () => void; disabled?: boolean }) {
  const { client, request } = useStorage();
  const [opened, setOpened] = useState(false);
  const [archive, setArchive] = useState<File | null>(null);
  const [confirmed, setConfirmed] = useState(false);
  const [status, setStatus] = useState<UploadState>();
  const [error, setError] = useState<unknown>(null);
  const active = useRef<UploadWork | null>(null);
  const container = target.kind === 'container_archive';
  const maxBytes = (container ? 32 : 256) * 1024 * 1024;
  const busy = status != null && status.phase !== 'done';
  const title = container ? 'Upload archive' : 'Load image archive';

  useEffect(() => () => {
    const pending = active.current;
    if (!pending) return;
    pending.controller.abort();
    if (pending.id) void client.DELETE(upload, { params: { path: { id: pending.id } } }).catch(() => undefined);
  }, [client]);

  function open() {
    setArchive(null);
    setConfirmed(false);
    setStatus(undefined);
    setError(null);
    setOpened(true);
  }

  async function send() {
    if (!archive || archive.size === 0 || archive.size > maxBytes || container && !confirmed || active.current) return;
    const work: UploadWork = { controller: new AbortController() };
    active.current = work;
    const signal = work.controller.signal;
    setError(null);
    setStatus({ phase: 'staging', received: 0, total: archive.size });
    try {
      // Record the reservation before checking cancellation so it can always be released.
      const created = await request(client.POST(uploads, { body: { ...target, size_bytes: archive.size } }));
      work.id = created.id;
      signal.throwIfAborted();
      if (!Number.isSafeInteger(created.chunk_bytes_max) || created.chunk_bytes_max <= 0) throw new Error('The server reported an invalid upload limit.');
      for (let offset = 0; offset < archive.size;) {
        const chunk = archive.slice(offset, offset + created.chunk_bytes_max);
        const accepted = await request(client.PUT(upload, {
          params: { path: { id: created.id }, query: { offset } },
          headers: { 'Content-Type': 'application/octet-stream' },
          // OpenAPI describes the binary body as string; fetch sends the original Blob.
          body: chunk as unknown as string, bodySerializer: () => chunk, signal,
        }));
        if (accepted.received_bytes !== offset + chunk.size) throw new Error('The server reported an unexpected upload offset.');
        offset = accepted.received_bytes;
        setStatus({ phase: 'staging', received: offset, total: archive.size });
      }
      signal.throwIfAborted();
      setStatus({ phase: 'applying', received: archive.size, total: archive.size });
      await request(client.POST('/docker/uploads/{id}/complete', { params: { path: { id: created.id } }, signal }));
      setStatus({ phase: 'done', received: archive.size, total: archive.size });
      onComplete();
    } catch (failure) {
      if (work.id) {
        await client.DELETE(upload, { params: { path: { id: work.id } } }).catch(() => undefined);
      }
      setError(signal.aborted ? new Error('Transfer canceled. If Docker began applying the archive, inspect the result before retrying.') : failure);
      setStatus(undefined);
    } finally {
      active.current = null;
    }
  }

  return <>
    <Button variant="default" onClick={open} disabled={disabled}>{title}</Button>
    <Modal opened={opened} onClose={() => setOpened(false)} title={title}
      closeOnEscape={!busy} closeOnClickOutside={!busy} withCloseButton={!busy}>
      <Stack gap="sm">
        <Text size="sm">Choose an uncompressed tar archive up to {bytes(maxBytes)}.</Text>
        {container ? <Text size="sm">Docker extracts regular files and directories into <strong>{target.path}</strong>. Existing files with the same names may be replaced.</Text> :
          <Text size="sm">Load images and tags from a Docker image archive. This may replace existing tag references.</Text>}
        <FileInput label="Archive" accept=".tar,application/x-tar" value={archive} onChange={setArchive} disabled={busy}
          error={archive && (archive.size === 0 || archive.size > maxBytes) ? 'Choose a non-empty archive within the size limit.' : undefined} />
        {container && <Checkbox label="I understand matching files can be replaced" checked={confirmed} disabled={busy}
          onChange={event => setConfirmed(event.currentTarget.checked)} />}
        {status?.phase === 'staging' && <Stack gap={4}>
          <Text size="sm">{bytes(status.received)} of {bytes(status.total)} sent</Text>
          <Progress value={100 * status.received / status.total} aria-label="Archive bytes sent" />
        </Stack>}
        {status?.phase === 'applying' && <Text size="sm" role="status">Docker is applying the archive. Canceling cannot undo changes already made.</Text>}
        {status?.phase === 'canceling' && <Text size="sm" role="status">Canceling transfer…</Text>}
        {status?.phase === 'done' && <Alert color="teal" role="status">{container ? 'Archive extracted.' : 'Image archive loaded.'}</Alert>}
        <ErrorNotice error={error} />
        <Group justify="end">
          {busy ? <Button variant="default" disabled={status?.phase === 'canceling'} onClick={() => {
            active.current?.controller.abort();
            setStatus(current => current ? { ...current, phase: 'canceling' } : current);
          }}>Cancel transfer</Button> : <Button variant="default" onClick={() => setOpened(false)}>Close</Button>}
          {status?.phase !== 'done' && <Button onClick={() => void send()} disabled={busy || !archive || archive.size === 0 || archive.size > maxBytes || container && !confirmed}>{title}</Button>}
        </Group>
      </Stack>
    </Modal>
  </>;
}

export function DockerImages() {
  const { client, request } = useStorage();
  const cache = useQueryClient();
  const images = useQuery({
    queryKey: dockerImagesKey,
    queryFn: ({ signal }) => request(client.GET('/docker/images', { signal })),
  });
  return <Stack>
    <Group justify="space-between">
      <Text size="sm" c="dimmed">Images stored on this Docker host.</Text>
      <DockerArchiveUpload target={{ kind: 'image_archive' }} disabled={images.isError || images.isPending}
        onComplete={() => void cache.invalidateQueries({ queryKey: dockerImagesKey })} />
    </Group>
    <QueryState error={images.error} pending={images.isPending} retry={() => void images.refetch()} />
    {images.data?.items.length === 0 && <Text c="dimmed">No images on this host.</Text>}
    {!!images.data?.items.length && <Table aria-label="Docker images">
      <Table.Thead><Table.Tr><Table.Th>Tags or image ID</Table.Th><Table.Th>Size</Table.Th></Table.Tr></Table.Thead>
      <Table.Tbody>{images.data.items.map((image, index) => <Table.Tr key={image.Id ?? index}>
        <Table.Td>{image.RepoTags?.filter(tag => tag !== '<none>:<none>').join(', ') || image.Id || 'Untagged image'}</Table.Td>
        <Table.Td>{bytes(image.Size)}</Table.Td>
      </Table.Tr>)}</Table.Tbody>
    </Table>}
  </Stack>;
}
