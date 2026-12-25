import { useEffect, useRef, useState, type FormEvent } from 'react';
import { Alert, Badge, Button, Checkbox, Code, Divider, Group, NativeSelect, SimpleGrid, Stack, Table, Text, TextInput, Title } from '@mantine/core';
import { useMutation, useQuery, type UseQueryResult } from '@tanstack/react-query';
import type { RequestBodyOption } from 'openapi-fetch';
import { ApiError, useStorage } from './api';
import type { operations } from './schema';
import { bytes, ErrorNotice, namePattern, QueryState } from './ui';

type ResponseBody<T extends keyof operations> = operations[T]['responses'][Extract<200 | 201, keyof operations[T]['responses']>] extends
  { content: { 'application/json': infer R } } ? R : never;
type CandidateList = ResponseBody<'listSnapraidSetupCandidates'>;
type Candidate = CandidateList['items'][number];
type Preview = ResponseBody<'previewSnapraidSetup'>;
type Saved = ResponseBody<'applySnapraidSetup'>;
export type RegisteredDefinition = Saved['definition'];
type SetupRequest = RequestBodyOption<operations['previewSnapraidSetup']>['body'];
type Role = 'data' | 'parity' | 'content';
type Selection = { mount: string; ref: string; id: string; role: Role; data: string; parity: string; level: string; content: string };
type Review = { body: SetupRequest; preview: Preview; expires: number };

function defaultParityFile(level: string) {
  return level === '1' ? 'snapraid.parity' : `snapraid.${level}-parity`;
}

function suggestTargetId(mountPath: string, existing: Set<string>) {
  const segment = mountPath.split('/').filter(Boolean).pop() ?? 'target';
  const cleaned = segment.replace(/[^A-Za-z0-9_-]+/g, '-').replace(/^-+|-+$/g, '').slice(0, 58) || 'target';
  if (!existing.has(cleaned)) return cleaned;
  let suffix = 2;
  while (existing.has(`${cleaned}-${suffix}`)) suffix++;
  return `${cleaned}-${suffix}`;
}
type Submission = { body: SetupRequest } | { review: Review };

const candidateLabels: Record<Candidate['status'], string> = {
  eligible: 'Eligible',
  loop_backed: 'Loop-backed filesystem (not a physical disk)',
  unsupported_filesystem: 'Unsupported filesystem',
  protected_path: 'Protected system path',
  already_reserved: 'Already reserved',
  unverified: 'Physical disk could not be verified',
  read_only: 'Read-only mount',
};

const pathStyle = { whiteSpace: 'pre-wrap', overflowWrap: 'anywhere' } as const;

function useCandidates(enabled: boolean) {
  const { client, request } = useStorage();
  return useQuery({
    queryKey: ['storage', 'snapraid', 'setup-candidates'], enabled, retry: false, refetchOnWindowFocus: false, refetchOnReconnect: false,
    queryFn: ({ signal }) => request(client.GET('/storage/snapraid/setup-candidates', { signal })),
  });
}

function MountInventory({ query, selections, disabled, onToggle, onRefresh }: {
  query: UseQueryResult<CandidateList>; selections?: Selection[]; disabled?: boolean;
  onToggle?: (mount: Candidate) => void; onRefresh: () => void;
}) {
  return <Stack gap="sm">
    <Group justify="space-between" align="start">
      <Text size="sm" c="dimmed">Only verified, writable physical mounts are eligible. Loop devices cannot provide independent disk protection.</Text>
      <Button variant="default" onClick={onRefresh} disabled={disabled} loading={query.isFetching}>Refresh mounts</Button>
    </Group>
    <QueryState pending={query.isPending} error={query.error} />
    {query.data && (query.data.items.length ? <Table.ScrollContainer minWidth={620}><Table>
      <Table.Thead><Table.Tr>
        {onToggle && <Table.Th scope="col">Select</Table.Th>}
        {['Mount', 'Filesystem', 'Physical disk', 'Available / total', 'Eligibility'].map((column) => <Table.Th key={column} scope="col">{column}</Table.Th>)}
      </Table.Tr></Table.Thead>
      <Table.Tbody>{query.data.items.map((mount) => {
        const selected = selections?.find((item) => item.mount === mount.mount_path);
        const eligible = mount.status === 'eligible' && !!mount.mount_ref;
        return <Table.Tr key={mount.mount_path}>
          {onToggle && <Table.Td><Checkbox aria-label={`Select ${mount.mount_path}`} checked={!!selected}
            disabled={disabled || query.isFetching || (!selected && (!eligible || query.isError))} onChange={() => onToggle(mount)} /></Table.Td>}
          <Table.Td><Code style={pathStyle}>{mount.mount_path}</Code></Table.Td>
          <Table.Td>{mount.fs_type}</Table.Td><Table.Td>{mount.disk_id || 'Unavailable'}</Table.Td>
          <Table.Td style={{ fontVariantNumeric: 'tabular-nums' }}>{bytes(mount.available_bytes)} / {bytes(mount.total_bytes)}</Table.Td>
          <Table.Td><Badge size="sm" variant="light" color={eligible ? 'green' : 'gray'} style={{ height: 'auto', whiteSpace: 'normal' }}>
            {candidateLabels[eligible || mount.status !== 'eligible' ? mount.status : 'unverified']}
          </Badge></Table.Td>
        </Table.Tr>;
      })}</Table.Tbody>
    </Table></Table.ScrollContainer> : <Text size="sm">No mounted filesystems were reported.</Text>)}
  </Stack>;
}

export function SnapraidMountInventory() {
  const query = useCandidates(true);
  return <MountInventory query={query} onRefresh={() => void query.refetch()} />;
}

function ReviewedTargets({ preview }: { preview: Preview }) {
  return <Table.ScrollContainer minWidth={760}><Table>
    <Table.Thead><Table.Tr>{['Target', 'Mount and identity', 'Data path', 'Parity path', 'Content copy', 'Capacity'].map((column) => <Table.Th key={column} scope="col">{column}</Table.Th>)}</Table.Tr></Table.Thead>
    <Table.Tbody>{preview.targets.map((target) => <Table.Tr key={target.id}>
      <Table.Th scope="row"><Code>{target.id}</Code></Table.Th>
      <Table.Td><Stack gap={4}>
        <Code style={pathStyle}>{target.mount_path}</Code>
        <Text size="xs">Disk: <Code style={pathStyle}>{target.disk_id}</Code></Text>
        <Text size="xs">UUID: <Code style={pathStyle}>{target.uuid}</Code></Text>
      </Stack></Table.Td>
      <Table.Td>{target.data ? <Code style={pathStyle}>{target.data}</Code> : 'None'}</Table.Td>
      <Table.Td>{target.parity ? <Stack gap={4}><Text size="xs">Level {target.parity_level}</Text><Code style={pathStyle}>{target.parity}</Code></Stack> : 'None'}</Table.Td>
      <Table.Td>{target.content ? <Code style={pathStyle}>{target.content}</Code> : 'None'}</Table.Td>
      <Table.Td style={{ fontVariantNumeric: 'tabular-nums' }}><Stack gap={4}>
        <Text size="xs">{bytes(target.total_bytes)} total</Text>
        <Text size="xs">{bytes(target.used_bytes)} used</Text>
        <Text size="xs">{bytes(target.available_bytes)} available</Text>
      </Stack></Table.Td>
    </Table.Tr>)}</Table.Tbody>
  </Table></Table.ScrollContainer>;
}

export function SnapraidSetup({ id, open, busy, mutationKey, onClose, onSaved, onRefresh }: {
  id: string; open: boolean; busy: boolean; mutationKey: readonly unknown[];
  onClose: () => void; onSaved: (definition: RegisteredDefinition) => void; onRefresh: () => void;
}) {
  const { client, request } = useStorage();
  const query = useCandidates(open);
  const [selections, setSelections] = useState<Selection[]>([]);
  const [review, setReview] = useState<Review | null>(null);
  const [approved, setApproved] = useState(false);
  const [notice, setNotice] = useState('');
  const pending = useRef(false);
  const titleRef = useRef<HTMLHeadingElement>(null);
  const reviewTitleRef = useRef<HTMLHeadingElement>(null);
  const mutation = useMutation({
    mutationKey, retry: false, networkMode: 'always',
    mutationFn: async (submission: Submission) => {
      if ('review' in submission) {
        const { body, preview, expires } = submission.review;
        if (Date.now() >= expires) throw new Error('The review expired. Request and review a new preview.');
        const saved = await request(client.POST('/storage/snapraid/setup', {
          body, params: { header: { 'X-Confirmation-Token': preview.confirmation_token } },
        }));
        return { kind: 'saved' as const, saved };
      }
      const started = Date.now();
      const preview = await request(client.POST('/storage/snapraid/setup-previews', { body: submission.body }));
      if (preview.id !== id) throw new Error('The server returned a preview for a different slot.');
      return { kind: 'preview' as const, next: { body: submission.body, preview, expires: started + preview.expires_in_seconds * 1000 } };
    },
    onSuccess: (result) => {
      if (result.kind === 'preview') { setReview(result.next); return; }
      setSelections([]);
      onSaved(result.saved.definition);
    },
    onError: (error, submission) => {
      const apply = 'review' in submission;
      if (apply || (error instanceof ApiError && error.status === 409)) {
        setNotice(apply && (!(error instanceof ApiError) || error.status >= 500) ?
          'Registration was not confirmed. Inspect reserved targets and refresh the mount inventory before continuing. Nothing was replayed.' :
          'Refresh the mount inventory if it changed, then request and review a new preview. Nothing was replayed.');
      }
    },
    onSettled: () => { pending.current = false; },
  });
  useEffect(() => {
    if (open) titleRef.current?.focus();
  }, [open]);
  useEffect(() => {
    if (!review) return;
    reviewTitleRef.current?.focus();
    const timeout = window.setTimeout(() => {
      setReview(null);
      setApproved(false);
      setNotice('The review expired. Request and review a new preview.');
    }, Math.max(0, review.expires - Date.now()));
    return () => window.clearTimeout(timeout);
  }, [review]);

  const blocked = busy || mutation.isPending;
  const clearReview = () => { setReview(null); setApproved(false); };
  const submit = (submission: Submission) => {
    if (pending.current || blocked) return;
    pending.current = true;
    clearReview();
    setNotice('');
    mutation.mutate(submission);
  };
  if (!open) return null;

  const currentMounts = new Map(query.data?.items.map((mount) => [mount.mount_path, mount]));
  const mountChanged = (item: Selection) => {
    const current = currentMounts.get(item.mount);
    return current?.status !== 'eligible' || current.mount_ref !== item.ref;
  };
  const clearDraftNotices = () => { setNotice(''); mutation.reset(); };
  const update = (mount: string, patch: Partial<Selection>) => {
    setSelections((items) => items.map((item) => item.mount === mount ? { ...item, ...patch } : item));
    clearDraftNotices();
  };
  const previewSetup = (event: FormEvent) => {
    event.preventDefault();
    if (blocked || query.isFetching || query.isError || selections.some(mountChanged)) return;
    const ids = selections.map((item) => item.id.trim());
    if (ids.some((target) => !namePattern.test(target)) || new Set(ids).size !== ids.length) {
      setNotice('Give each target a distinct ID containing only letters, digits, underscores or hyphens (1–64 characters).');
      return;
    }
    if (!selections.length || selections.some((item) => !(item.data.trim() || item.parity.trim() || item.content.trim()))) {
      setNotice('Select at least one mount and enter a path for at least one role on each selected mount.');
      return;
    }
    submit({ body: { id, targets: selections.map((item, index) => {
      return {
        id: ids[index], mount_path: item.mount, mount_ref: item.ref,
        ...(item.data.trim() && { data: item.data }),
        ...(item.parity.trim() && { parity: { level: Number(item.level), path: item.parity } }),
        ...(item.content.trim() && { content: item.content }),
      };
    }) } });
  };

  return <Stack gap="md">
    <Title ref={titleRef} tabIndex={-1} order={3} size="h5">Register targets for <Code>{id}</Code></Title>
    <Text size="sm" c="dimmed">Registration reserves whole physical disks and prepares a topology for this slot. Creating the array configuration and running sync are separate steps.</Text>
    {notice && <Alert color="yellow" role="alert">{notice}</Alert>}
    {mutation.error && <>
      <ErrorNotice error={mutation.error} />
      {mutation.error instanceof ApiError && mutation.error.code === 'snapraid_target_mismatch' && (
        <Alert color="yellow" title="How to resolve target mismatch">
          <Text size="sm">Check the following before retrying:</Text>
          <Text size="sm">• If you mounted or formatted a disk after opening this page, click <strong>Refresh mounts</strong>.</Text>
          <Text size="sm">• Ensure the <strong>Parity disk</strong> has at least as much free space as the used space on your largest <strong>Data disk</strong>.</Text>
          <Text size="sm">• Ensure any <strong>Data directory</strong> path is not an existing file, and no <strong>Parity</strong> or <strong>Content</strong> file already exists at that path.</Text>
        </Alert>
      )}
    </>}
    {mutation.isPending && <Text size="sm" role="status">{mutation.variables && 'review' in mutation.variables ? 'Saving reviewed targets…' : 'Validating mount identities and paths…'}</Text>}
    {review ? <Stack gap="sm">
      <Title ref={reviewTitleRef} tabIndex={-1} order={4} size="h6">Review server-resolved paths</Title>
      <ReviewedTargets preview={review.preview} />
      <Text size="sm">Content copies: {review.preview.definition.content.map((target) => <Code key={target} mr="xs">{target}</Code>)}</Text>
      <Text size="sm" c="dimmed">Saving replaces the data, parity and content sections of the topology draft with these targets. File rules and engine options stay as entered.</Text>
      <Text size="sm" c="dimmed">Confirmation expires at {new Date(review.expires).toLocaleTimeString()}.</Text>
      <Checkbox label="I reviewed the paths, physical disks, capacity and content placement." checked={approved}
        onChange={(event) => setApproved(event.currentTarget.checked)} disabled={blocked} />
      <Group>
        <Button disabled={!approved || blocked} onClick={() => submit({ review })}>Confirm target registration</Button>
        <Button variant="default" disabled={blocked} onClick={clearReview}>Back to target paths</Button>
      </Group>
    </Stack> : <>
      <MountInventory query={query} selections={selections} disabled={blocked} onRefresh={onRefresh} onToggle={(mount) => {
        setSelections((items) => {
          if (items.some((item) => item.mount === mount.mount_path)) return items.filter((item) => item.mount !== mount.mount_path);
          if (mount.status !== 'eligible' || !mount.mount_ref) return items;
          const existing = new Set(items.map((entry) => entry.id.trim()).filter(Boolean));
          const id = suggestTargetId(mount.mount_path, existing);
          const role: Role = items.length >= 1 && !items.some((entry) => entry.role === 'parity') ? 'parity' : 'data';
          return [...items, {
            mount: mount.mount_path,
            ref: mount.mount_ref,
            id,
            role,
            data: role === 'data' ? 'files' : '',
            parity: role === 'parity' ? defaultParityFile('1') : '',
            level: '1',
            content: 'snapraid.content',
          }];
        });
        clearDraftNotices();
      }} />
      <form onSubmit={previewSetup}><Stack gap="md">
        {!!selections.length && <Text size="sm" c="dimmed">Defaults are prefilled for a standard array: one parity disk, one or more data disks, and a content copy on each disk. Paths are relative to each mount without a leading slash.</Text>}
        {selections.map((item) => <Stack key={item.mount} gap="xs">
          <Divider />
          <Group justify="space-between"><Text fw={600}><Code style={pathStyle}>{item.mount}</Code></Text>
            <Button type="button" variant="subtle" disabled={blocked} onClick={() => {
              setSelections((items) => items.filter((entry) => entry.mount !== item.mount));
              clearDraftNotices();
            }}>Remove target</Button>
          </Group>
          {query.data && mountChanged(item) && <Alert color="yellow" role="alert">This mount is no longer eligible or its identity changed. Remove it and select the current mount before previewing.</Alert>}
          <SimpleGrid cols={{ base: 1, sm: 2 }} spacing="sm">
            <TextInput label="Target ID" description="Short unique name for this disk (e.g. disk1, parity1)." placeholder="disk1"
              value={item.id} onChange={(event) => update(item.mount, { id: event.currentTarget.value })} disabled={blocked} required />
            <NativeSelect label="Disk role" description="Each disk is either data or parity, not both."
              data={[
                { value: 'data', label: 'Data disk' },
                { value: 'parity', label: 'Parity disk' },
                { value: 'content', label: 'Content-only disk' },
              ]}
              value={item.role}
              onChange={(event) => {
                const role = event.currentTarget.value as Role;
                update(item.mount, {
                  role,
                  data: role === 'data' ? (item.data || 'files') : '',
                  parity: role === 'parity' ? (item.parity || defaultParityFile(item.level)) : '',
                  content: item.content || 'snapraid.content',
                });
              }}
              disabled={blocked} />
            {item.role === 'data' && (
              <TextInput label="Data directory" description="Folder on this mount to protect (relative path, no leading /; created automatically if missing)."
                placeholder="files" value={item.data} onChange={(event) => update(item.mount, { data: event.currentTarget.value })} disabled={blocked} required />
            )}
            {item.role === 'parity' && <>
              <TextInput label="Parity file" description="Parity file path on this mount (relative path, no leading /)."
                placeholder={defaultParityFile(item.level)} value={item.parity} onChange={(event) => update(item.mount, { parity: event.currentTarget.value })} disabled={blocked} required />
              <NativeSelect label="Parity level" description="Use 1 for single parity, 2 for dual parity, etc."
                data={['1', '2', '3', '4', '5', '6']} value={item.level}
                onChange={(event) => {
                  const level = event.currentTarget.value;
                  const wasDefault = item.parity === defaultParityFile(item.level);
                  update(item.mount, { level, ...(wasDefault ? { parity: defaultParityFile(level) } : {}) });
                }}
                disabled={blocked} />
            </>}
            <TextInput label="Content file" description="Metadata copy path. Keep at least one more copy than parity levels, on separate disks."
              placeholder="snapraid.content" value={item.content} onChange={(event) => update(item.mount, { content: event.currentTarget.value })} disabled={blocked} />
          </SimpleGrid>
        </Stack>)}
        <Group>
          <Button type="submit" disabled={blocked || query.isFetching || query.isError || !selections.length || selections.some(mountChanged)}>Preview registration</Button>
          <Button type="button" variant="default" disabled={blocked} onClick={() => { clearDraftNotices(); onClose(); }}>Back to topology</Button>
        </Group>
      </Stack></form>
    </>}
  </Stack>;
}
