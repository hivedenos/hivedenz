import { Anchor, Button, Code, Group, ScrollArea, Stack, Table, Text, VisuallyHidden } from '@mantine/core';
import { useQuery } from '@tanstack/react-query';
import { File, FileQuestion, Folder, Link2 } from 'lucide-react';
import { useEffect, useRef, useState } from 'react';
import { useStorage } from './api';
import { bytes, ErrorNotice } from './ui';

const files = '/docker/containers/{id}/files';
const kinds = { file: 'File', directory: 'Directory', symlink: 'Symbolic link', hardlink: 'Hard link', special: 'Special file', unknown: 'Unknown' };

function EntryIcon({ kind }: { kind: keyof typeof kinds }) {
  const props = { size: 16, strokeWidth: 1.75, 'aria-hidden': true as const, style: { flexShrink: 0 } };
  switch (kind) {
    case 'directory': return <Folder {...props} />;
    case 'file': return <File {...props} />;
    case 'symlink':
    case 'hardlink': return <Link2 {...props} />;
    case 'special':
    case 'unknown': return <FileQuestion {...props} />;
  }
}

export default function ContainerFiles({ id }: { id: string }) {
  const { client, request } = useStorage();
  const [parts, setParts] = useState<string[]>([]);
  const [downloadError, setDownloadError] = useState<unknown>(null);
  const [downloading, setDownloading] = useState(false);
  const active = useRef<AbortController | null>(null);
  const path = '/' + parts.join('/');
  const listing = useQuery({
    queryKey: ['docker', 'files', id, path],
    queryFn: ({ signal }) => request(client.GET(files, { params: { path: { id }, query: { path } }, signal })),
    gcTime: 0,
    retry: false,
    refetchOnWindowFocus: false,
  });
  useEffect(() => () => {
    active.current?.abort();
    active.current = null;
  }, []);

  function navigate(next: string[]) {
    active.current?.abort();
    active.current = null;
    setDownloading(false);
    setDownloadError(null);
    setParts(next);
  }

  async function download(name?: string) {
    if (active.current) return;
    const controller = new AbortController();
    active.current = controller;
    setDownloading(true);
    setDownloadError(null);
    try {
      const target = name == null ? path : '/' + [...parts, name].join('/');
      const options = { params: { path: { id }, query: { path: target } }, parseAs: 'blob' as const, signal: controller.signal };
      const blob = await request(name == null
        ? client.GET('/docker/containers/{id}/files/archive', options)
        : client.GET('/docker/containers/{id}/files/content', options));
      if (controller.signal.aborted) return;
      if (!blob) throw new Error('The server did not return the download.');
      const url = URL.createObjectURL(blob);
      const link = document.createElement('a');
      link.href = url;
      link.download = name ?? (parts.length ? `${parts.at(-1)}.tar` : 'container-files.tar');
      link.click();
      window.setTimeout(() => URL.revokeObjectURL(url), 1000);
    } catch (error) {
      if (!controller.signal.aborted) setDownloadError(error);
    } finally {
      if (active.current === controller) {
        active.current = null;
        setDownloading(false);
      }
    }
  }

  return <Stack gap="sm">
    <Group justify="space-between">
      <Group gap="xs" component="nav" aria-label="Container filesystem path">
        {parts.length ? <Anchor component="button" type="button" onClick={() => navigate([])}>Root</Anchor> : <Code aria-current="page">/</Code>}
        {parts.map((part, index) => <Group key={index} gap="xs" wrap="nowrap" miw={0}>
          <Text c="dimmed" aria-hidden="true">/</Text>
          {index === parts.length - 1 ? <Code aria-current="page" style={{ overflowWrap: 'anywhere' }}>{part}</Code>
            : <Anchor component="button" type="button" onClick={() => navigate(parts.slice(0, index + 1))} style={{ overflowWrap: 'anywhere' }}>{part}</Anchor>}
        </Group>)}
      </Group>
      <Button variant="default" disabled={downloading || listing.isPending} onClick={() => void download()}>Download archive</Button>
    </Group>
    <Text size="sm" c="dimmed">Read-only. Files can contain secrets, including data from container mounts.</Text>
    <ErrorNotice error={downloadError} />
    {downloading && <Text size="sm" role="status">Preparing download…</Text>}
    {listing.isPending && <Text size="sm" role="status">Reading directory…</Text>}
    {listing.error && <Group align="start"><ErrorNotice error={listing.error} /><Button variant="default" onClick={() => void listing.refetch()}>Try again</Button></Group>}
    {listing.data?.items.length === 0 && <Text c="dimmed">This directory is empty.</Text>}
    {!!listing.data?.items.length && <ScrollArea>
      <Table aria-label="Container directory contents">
        <Table.Thead><Table.Tr><Table.Th>Name</Table.Th><Table.Th>Kind</Table.Th><Table.Th>Size</Table.Th><Table.Th><VisuallyHidden>Actions</VisuallyHidden></Table.Th></Table.Tr></Table.Thead>
        <Table.Tbody>{listing.data.items.map((entry, index) => <Table.Tr key={index}>
          <Table.Td style={{ overflowWrap: 'anywhere' }}>
            <Group gap="xs" wrap="nowrap">
              <EntryIcon kind={entry.kind} />
              {entry.kind === 'directory' || entry.kind === 'unknown'
                ? <Anchor component="button" type="button" ta="left" onClick={() => navigate([...parts, entry.name])}>{entry.name}</Anchor>
                : entry.name}
            </Group>
          </Table.Td>
          <Table.Td>{kinds[entry.kind]}</Table.Td>
          <Table.Td>{entry.size_bytes == null ? '—' : bytes(entry.size_bytes)}</Table.Td>
          <Table.Td>{(entry.kind === 'file' || entry.kind === 'unknown') && <Button variant="subtle" size="compact-sm" disabled={downloading}
            aria-label={`Download ${entry.name}`} onClick={() => void download(entry.name)}>Download</Button>}</Table.Td>
        </Table.Tr>)}</Table.Tbody>
      </Table>
    </ScrollArea>}
  </Stack>;
}
