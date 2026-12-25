import {
  Alert, Badge, Button, Checkbox, Code, Group, List, Modal, NativeSelect, Paper,
  Select, Stack, Table, Text, TextInput, Title,
} from '@mantine/core';
import { useNetwork } from '@mantine/hooks';
import { skipToken, useMutation, useQuery, useQueryClient, type UseQueryResult } from '@tanstack/react-query';
import { type ReactNode, useEffect, useRef, useState } from 'react';
import { Link, useSearchParams } from 'react-router-dom';
import { ApiError, useStorage } from './api';
import type { components, operations } from './schema';
import { bytes, ErrorNotice, namePattern, QueryState } from './ui';

const loopKey = ['storage', 'loops'] as const;
const loopImagesKey = ['storage', 'loop-images'] as const;
const formatTargetsKey = ['storage', 'format-targets'] as const;
const formatSubmissionKey = ['storage', 'format-submission'] as const;
const formatIdPattern = /^[0-9a-f]{32}$/;
const previewLifetimeMs = 120_000;

function ReadState({ pending, error, fetchStatus, retry }: {
  pending: boolean;
  error: unknown;
  fetchStatus: 'fetching' | 'paused' | 'idle';
  retry: () => void;
}) {
  if (fetchStatus === 'paused') return <Alert color="yellow" title="Waiting for a connection" role="status">Reconnect to refresh live storage information.</Alert>;
  return <QueryState pending={pending} error={error} retry={retry} />;
}

function Details({ rows }: { rows: [string, ReactNode][] }) {
  return <Stack component="dl" gap="xs" m={0} style={{ overflowWrap: 'anywhere' }}>
    {rows.map(([label, value]) => <Group key={label} gap="xs" align="baseline">
      <Text component="dt" size="sm" c="dimmed" w={145}>{label}</Text>
      <Text component="dd" size="sm" m={0} style={{ flex: '1 1 11rem', minWidth: 0 }}>{value}</Text>
    </Group>)}
  </Stack>;
}

function mutationOutcomeUnknown(error: unknown) {
  return !(error instanceof ApiError) || error.status >= 500;
}

function accessLabel(readOnly: boolean) {
  return readOnly ? 'Read-only' : 'Read/write';
}

type LoopAttachment = components['schemas']['LoopAttachment'];
type LoopReview =
  | { kind: 'attach'; image: string; sizeBytes?: number; readOnly: boolean }
  | { kind: 'release'; attachment: LoopAttachment }
  | { kind: 'unmount_release'; attachment: LoopAttachment };

export function DiskImages() {
  const { client, request } = useStorage();
  const { online } = useNetwork();
  const queryClient = useQueryClient();
  const [dialog, setDialog] = useState<'attach' | LoopReview | null>(null);
  const [image, setImage] = useState('');
  const [readOnly, setReadOnly] = useState(false);
  const [notice, setNotice] = useState<{ release: boolean; message: string } | null>(null);
  const loops = useQuery({
    queryKey: loopKey,
    queryFn: ({ signal }) => request(client.GET('/storage/loops', { signal })),
  });
  const loopImages = useQuery({
    queryKey: loopImagesKey,
    queryFn: ({ signal }) => request(client.GET('/storage/loop-images', { signal })),
  });
  const change = useMutation({
    mutationFn: async (review: LoopReview) => {
      if (review.kind === 'attach') {
        return {
          kind: 'attach' as const,
          attachment: await request(client.POST('/storage/loops', { body: { image: review.image, read_only: review.readOnly } })),
        };
      }
      if (review.kind === 'unmount_release') {
        for (const mount of review.attachment.mounts) {
          await request(client.DELETE('/storage/mounts/{name}', {
            params: { path: { name: mount.name }, query: { remove_persistent: false } },
          }));
        }
      }
      await request(client.DELETE('/storage/loops/{id}', { params: { path: { id: review.attachment.id } } }));
      return { kind: review.kind, attachment: review.attachment };
    },
    retry: false,
    networkMode: 'always',
    onSuccess: ({ kind, attachment }) => {
      setNotice(kind === 'attach'
        ? { release: false, message: `${attachment.image} attached at ${attachment.device_path} (${accessLabel(attachment.read_only).toLowerCase()}).` }
        : { release: true, message: `Release accepted for ${attachment.image} (detach_requested). The image was not deleted. Other open references can keep ${attachment.device_path} attached; final detachment is not confirmed.` });
      setDialog(null);
    },
    onSettled: async () => {
      await Promise.all([
        queryClient.invalidateQueries({ queryKey: loopKey }),
        queryClient.invalidateQueries({ queryKey: loopImagesKey }),
        queryClient.invalidateQueries({ queryKey: ['storage', 'mounts'] }),
        queryClient.invalidateQueries({ queryKey: ['storage', 'drives'] }),
        queryClient.invalidateQueries({ queryKey: ['storage', 'partitions'] }),
        queryClient.invalidateQueries({ queryKey: formatTargetsKey }),
      ]);
    },
  });
  const live = online && loops.isSuccess && loops.fetchStatus === 'idle';
  const imagesLive = online && loopImages.isSuccess && loopImages.fetchStatus === 'idle';
  const attachedNames = new Set(loops.data?.items.map((item) => item.image) ?? []);
  const imageSizes = new Map(loopImages.data?.items.map((item) => [item.name, item.size_bytes]) ?? []);
  const availableImages = (loopImages.data?.items ?? []).filter((item) => !item.attached && !attachedNames.has(item.name));
  const selectedEntry = availableImages.find((item) => item.name === image) ?? null;
  const uncertain = change.isError && mutationOutcomeUnknown(change.error);
  const noLongerListed = typeof dialog === 'object' && dialog !== null && (dialog.kind === 'release' || dialog.kind === 'unmount_release')
    && live && !loops.data?.items.some((item) => item.id === dialog.attachment.id);
  const busy = change.isPending;
  function open(next: typeof dialog) {
    change.reset();
    setNotice(null);
    setDialog(next);
  }
  function close() {
    if (!busy) setDialog(null);
  }

  return <Stack>
    {notice && <Alert color={notice.release ? 'blue' : 'green'} role="status">{notice.message}</Alert>}
    <Paper withBorder p="md">
      <Stack>
        <Group justify="space-between" align="start">
          <Stack gap={4}>
            <Title order={2} size="h4">Managed attachments</Title>
            <Text size="sm" c="dimmed">Only images attached by the current Hivedenz process are listed.</Text>
          </Stack>
          <Group gap="xs">
            <Button variant="default" onClick={() => { void loops.refetch(); void loopImages.refetch(); }} loading={loops.isFetching || loopImages.isFetching}>Refresh</Button>
            <Button onClick={() => { setImage(availableImages[0]?.name ?? ''); setReadOnly(false); open('attach'); }} disabled={!live || busy}>Attach existing image</Button>
          </Group>
        </Group>
        <ReadState pending={loops.isPending} error={loops.error} fetchStatus={online ? loops.fetchStatus : 'paused'} retry={() => void loops.refetch()} />
        {online && loops.isSuccess && loops.fetchStatus !== 'paused' && (loops.data.items.length ? <Table.ScrollContainer minWidth={560}>
          <Table withRowBorders={false} aria-label="Managed disk images">
            <Table.Thead><Table.Tr><Table.Th>Image</Table.Th><Table.Th>Size</Table.Th><Table.Th>Device</Table.Th><Table.Th>Access</Table.Th><Table.Th>Mounts</Table.Th><Table.Th>Action</Table.Th></Table.Tr></Table.Thead>
            <Table.Tbody>{loops.data.items.map((attachment) => {
              const size = imageSizes.get(attachment.image);
              const externalMounts = attachment.observed_mounts.filter((m) => m.owned_name === null);
              const hasMounts = attachment.mounts.length > 0 || externalMounts.length > 0;
              return <Table.Tr key={attachment.id}>
                <Table.Td><Text fw={600} size="sm" style={{ overflowWrap: 'anywhere' }}>{attachment.image}</Text></Table.Td>
                <Table.Td><Text size="sm" c={size === undefined ? 'dimmed' : undefined}>{size !== undefined ? bytes(size) : '—'}</Text></Table.Td>
                <Table.Td><Code>{attachment.device_path}</Code></Table.Td>
                <Table.Td>{accessLabel(attachment.read_only)}</Table.Td>
                <Table.Td>{hasMounts
                  ? <Stack gap={2}>
                      {attachment.mounts.map((m) => <Text size="xs" key={`managed-${m.name}`}><Code>{m.name}</Code> ({m.mount_path})</Text>)}
                      {externalMounts.map((m) => <Group gap={4} wrap="nowrap" key={`external-${m.mount_path}-${m.device}`}>
                        <Badge size="xs" variant="light" color="yellow">External</Badge>
                        <Text size="xs"><Code>{m.mount_path}</Code> ({m.device}, {m.fs_type})</Text>
                      </Group>)}
                    </Stack>
                  : <Text size="xs" c="dimmed">Not mounted</Text>}</Table.Td>
                <Table.Td>{attachment.mounts.length
                  ? <Button variant="light" color="orange" size="xs" disabled={!live || busy} onClick={() => open({ kind: 'unmount_release', attachment })} aria-label={`Unmount and release ${attachment.image}`}>Unmount &amp; release</Button>
                  : <Button variant="default" size="xs" disabled={!live || busy} onClick={() => open({ kind: 'release', attachment })} aria-label={`Review release of ${attachment.image}`}>Review release</Button>}</Table.Td>
              </Table.Tr>;
            })}</Table.Tbody>
          </Table>
        </Table.ScrollContainer> : <Text size="sm" c="dimmed">No managed attachments. Attach an existing image from the server’s configured image directory.</Text>)}
      </Stack>
    </Paper>
    <Paper withBorder p="md">
      <Stack>
        <Group justify="space-between" align="start">
          <Stack gap={4}>
            <Title order={2} size="h4">Available images</Title>
            <Text size="sm" c="dimmed">Unattached .img, .raw, and .iso files in the server’s configured image directory.</Text>
          </Stack>
          <Button variant="default" onClick={() => void loopImages.refetch()} loading={loopImages.isFetching}>Refresh images</Button>
        </Group>
        <ReadState pending={loopImages.isPending} error={loopImages.error} fetchStatus={online ? loopImages.fetchStatus : 'paused'} retry={() => void loopImages.refetch()} />
        {online && loopImages.isSuccess && loopImages.fetchStatus !== 'paused' && (availableImages.length ? <Table.ScrollContainer minWidth={400}>
          <Table withRowBorders={false} aria-label="Available disk images">
            <Table.Thead><Table.Tr><Table.Th>Image</Table.Th><Table.Th>Size</Table.Th><Table.Th>Action</Table.Th></Table.Tr></Table.Thead>
            <Table.Tbody>{availableImages.map((item) => <Table.Tr key={item.name}>
              <Table.Td><Text fw={600} size="sm" style={{ overflowWrap: 'anywhere' }}>{item.name}</Text></Table.Td>
              <Table.Td><Text size="sm">{exactBytes(item.size_bytes)}</Text></Table.Td>
              <Table.Td><Button size="xs" variant="light" disabled={!live || busy}
                onClick={() => { setImage(item.name); setReadOnly(false); open({ kind: 'attach', image: item.name, sizeBytes: item.size_bytes, readOnly: false }); }}
                aria-label={`Attach ${item.name}`}>Attach</Button></Table.Td>
            </Table.Tr>)}</Table.Tbody>
          </Table>
        </Table.ScrollContainer> : <Text size="sm" c="dimmed">
          {loopImages.data.items.length > 0
            ? 'All discovered images in the configured directory are currently attached.'
            : 'No .img, .raw, or .iso images found in the server’s configured image directory.'}
        </Text>)}
      </Stack>
    </Paper>
    <Modal opened={dialog !== null} onClose={close} closeOnClickOutside={false} closeOnEscape={!busy} withCloseButton={!busy}
      title={dialog === 'attach' ? 'Attach an existing image' : dialog?.kind === 'unmount_release' ? 'Unmount and release attachment' : dialog?.kind === 'release' ? 'Review attachment release' : 'Review image attachment'}>
      {dialog === 'attach' ? <form onSubmit={(event) => { event.preventDefault(); if (selectedEntry && live && imagesLive) setDialog({ kind: 'attach', image: selectedEntry.name, sizeBytes: selectedEntry.size_bytes, readOnly }); }}>
        <Stack>
          <ReadState pending={loopImages.isPending} error={loopImages.error} fetchStatus={online ? loopImages.fetchStatus : 'paused'} retry={() => void loopImages.refetch()} />
          {imagesLive && (availableImages.length > 0 ? <>
            <Select label="Image" placeholder="Select an unattached image"
              description="Showing unattached .img, .raw, and .iso images in the server’s configured image directory."
              searchable nothingFoundMessage="No matching unattached image" allowDeselect={false} data-autofocus required
              data={availableImages.map((item) => ({ value: item.name, label: `${item.name} (${bytes(item.size_bytes)})` }))}
              value={selectedEntry?.name ?? null} onChange={(value) => setImage(value ?? '')} />
            <NativeSelect label="Attachment access" value={readOnly ? 'ro' : 'rw'} onChange={(event) => setReadOnly(event.currentTarget.value === 'ro')}
              data={[{ value: 'ro', label: 'Read-only' }, { value: 'rw', label: 'Read/write' }]} />
            <Group justify="end"><Button variant="default" onClick={close}>Cancel</Button><Button type="submit" disabled={!selectedEntry || !live}>Review attachment</Button></Group>
          </> : <>
            <Alert color="blue" title="No unattached images available">
              {loopImages.data.items.length > 0
                ? 'All discovered images in the configured directory are already attached.'
                : 'No .img, .raw, or .iso files were found in the server’s configured image directory.'}
            </Alert>
            <Group justify="end">
              <Button variant="default" onClick={() => void loopImages.refetch()} loading={loopImages.isFetching}>Refresh</Button>
              <Button onClick={close}>Close</Button>
            </Group>
          </>)}
        </Stack>
      </form> : dialog && <Stack>
        {dialog.kind === 'attach' ? <>
          <Details rows={[
            [ 'Image', <Code>{dialog.image}</Code> ],
            ...(dialog.sizeBytes !== undefined ? [[ 'Size', exactBytes(dialog.sizeBytes) ] as [string, ReactNode]] : []),
            [ 'Access', accessLabel(dialog.readOnly) ],
            [ 'Lifetime', 'Current Hivedenz process only' ],
          ]} />
          <Text size="sm">This attaches an existing regular image without creating, truncating or formatting it. {dialog.readOnly ? 'The attachment cannot write to the image.' : 'Writes through the loop device can modify the image.'}</Text>
        </> : (() => {
          const externalMounts = dialog.attachment.observed_mounts.filter((m) => m.owned_name === null);
          return <>
            <Details rows={[
              [ 'Image', <Code>{dialog.attachment.image}</Code> ],
              [ 'Observed device', <Code>{dialog.attachment.device_path}</Code> ],
              [ 'Attachment ID', <Code>{dialog.attachment.id}</Code> ],
              [ 'Access', accessLabel(dialog.attachment.read_only) ],
              ...(dialog.attachment.mounts.length ? [[ 'Mounted as', <Stack gap={2}>{dialog.attachment.mounts.map((m) => <Code key={m.name}>{m.name} ({m.mount_path})</Code>)}</Stack> ] as [string, ReactNode]] : []),
              ...(externalMounts.length ? [[ 'External mounts', <Stack gap={2}>{externalMounts.map((m) => <Text size="xs" key={`${m.mount_path}-${m.device}`}><Code>{m.mount_path}</Code> ({m.device}, {m.fs_type})</Text>)}</Stack> ] as [string, ReactNode]] : []),
            ]} />
            <Alert color="yellow" title="Release does not delete the image">
              {dialog.kind === 'unmount_release'
                ? 'This will unmount the listed Hivedenz filesystem(s) first and then request loop release. Busy mounts are never forced.'
                : externalMounts.length
                  ? 'External mounts are active on this loop device or its partitions. Hivedenz will not unmount external mounts; unmount them outside Hivedenz or the kernel may keep the loop device attached.'
                  : 'Unmount any Hivedenz-managed filesystem using this attachment first. Releasing it uses its unique ID, not the reusable loop number. An accepted release does not prove that the kernel has detached the device.'}
            </Alert>
          </>;
        })()}
        {dialog.kind !== 'attach' && noLongerListed && <Alert color="yellow" role="status">This attachment is no longer listed. Refresh the inventory before choosing another attachment.</Alert>}
        <ErrorNotice error={change.error} />
        {uncertain && <Alert color="yellow" title="Check the attachment list">The request may have taken effect. Close this review and check the refreshed list before making another request.</Alert>}
        {change.error instanceof ApiError && change.error.code === 'loop_mounted' && <Button component={Link} to="/mounts" variant="light">Open mounts</Button>}
        <Group justify="end">
          <Button variant="default" data-autofocus disabled={busy} onClick={dialog.kind === 'attach' && !uncertain ? () => { change.reset(); setDialog('attach'); } : close}>{dialog.kind === 'attach' && !uncertain ? 'Back' : 'Close'}</Button>
          <Button color={dialog.kind === 'attach' ? undefined : 'orange'} loading={busy} disabled={!live || noLongerListed || uncertain}
            onClick={() => { if (live && !busy && !noLongerListed && !uncertain) change.mutate(dialog); }}>{dialog.kind === 'attach' ? 'Attach image' : dialog.kind === 'unmount_release' ? 'Unmount & release' : 'Request release'}</Button>
        </Group>
      </Stack>}
    </Modal>
  </Stack>;
}

type FormatTarget = components['schemas']['FormatTarget'];
type FormatPreview = operations['previewFormat']['responses'][200]['content']['application/json'];
type RecoveryContext = NonNullable<operations['previewFormat']['requestBody']['content']['application/json']['snapraid_recovery']>;
type TrackedFormat = { target: FormatTarget } & (
  { state: 'submitting' } |
  { state: 'accepted'; id: string; inspected?: boolean } |
  { state: 'uncertain'; error: unknown; inspected?: boolean }
);

const reasons: Record<string, string> = {
  metadata_unavailable: 'Required device or safety information is unavailable',
  unsupported_target: 'This device type cannot be formatted',
  unsupported_geometry: 'Unsupported device size or sector geometry',
  missing_disk_id: 'No stable parent-disk ID',
  ambiguous_disk_id: 'The parent-disk ID is not unique',
  disk_not_allowed: 'The parent disk is not on the formatting allowlist',
  protected_device: 'The device is protected or reserved',
  read_only: 'The device is read-only',
  busy: 'The device is in use',
  has_partitions: 'The whole disk already contains partitions',
};

function useFormatJob(id: string | null) {
  const { client, request } = useStorage();
  return useQuery({
    queryKey: ['storage', 'format-jobs', id],
    queryFn: id ? ({ signal }) => request(client.GET('/storage/format-jobs/{id}', { params: { path: { id } }, signal })) : skipToken,
    retry: false,
    refetchInterval: (query) => query.state.status === 'success' && !terminalJob(query.state.data) ? 1500 : false,
  });
}

type FormatJob = operations['getFormatJob']['responses'][200]['content']['application/json'];
function terminalJob(job: FormatJob | undefined) {
  return job?.state === 'succeeded' || job?.state === 'failed';
}

function needsInspection(status: UseQueryResult<FormatJob>) {
  return status.isError || (status.data?.state === 'failed' && status.data.failure?.target_may_have_changed !== false);
}

function exactBytes(value: number) {
  return Number.isSafeInteger(value) ? `${bytes(value)} (${value.toLocaleString()} bytes)` : bytes(value);
}

function InspectTarget({ inspected, onInspect }: { inspected: boolean; onInspect: () => void }) {
  return <Alert color="yellow" title="Inspect before another format">
    <Stack gap="xs">
      <Text size="sm">The target may contain partial writes. On the host, verify the exact device, its filesystem signatures and its partition table. Check the daemon log and confirm no format job is still active. Hivedenz does not replay a write after restart.</Text>
      {inspected ? <Text size="sm" fw={600}>Inspection acknowledged. Any further format requires a fresh preview.</Text>
        : <Group><Button variant="default" onClick={onInspect}>I inspected the target and verified no job is active</Button></Group>}
    </Stack>
  </Alert>;
}

function JobStatus({ id, status, target, inspected, onInspect, link }: {
  id: string;
  status: UseQueryResult<FormatJob>;
  target?: FormatTarget;
  inspected: boolean;
  onInspect: () => void;
  link?: string;
}) {
  const lost = status.error instanceof ApiError && status.error.status === 404;
  const job = status.isSuccess ? status.data : undefined;
  const state = job?.state;
  const stateLabel = state === 'queued' ? 'Queued' : state === 'running' ? 'Running' : state === 'succeeded' ? 'Succeeded' : 'Failed';
  return <Paper p="md" withBorder data-testid="format-job-status">
    <Stack>
      <Group justify="space-between">
        <Group>
          <Title order={2} size="h4">Format job</Title>
          {state && <Badge variant="light" color={state === 'failed' ? 'red' : state === 'succeeded' ? 'green' : 'blue'}>{stateLabel}</Badge>}
        </Group>
        <Group gap="xs">
          {link && <Button component={Link} to={link} variant="default">Open job link</Button>}
          <Button variant="default" loading={status.isFetching} onClick={() => void status.refetch()}>Check status</Button>
        </Group>
      </Group>
      <Details rows={[[ 'Job ID', <Code>{id}</Code> ], ...(target ? [[ 'Target', <Code>{target.device_path}</Code> ] as [string, ReactNode]] : [])]} />
      {target && !terminalJob(job) && <Text size="sm" role="status">Format request accepted. Completion has not been confirmed.</Text>}
      {lost ? <Alert color="yellow" title="Job status is no longer available" role="status">The job ID is unknown or its status was discarded. This does not tell you whether the format ran or completed.</Alert>
        : <ReadState pending={status.isPending} error={status.error} fetchStatus={status.fetchStatus} retry={() => void status.refetch()} />}
      {job && <div role="status">
        {job.state === 'queued' && <Text size="sm">The server has queued this job. Formatting is not yet complete.</Text>}
        {job.state === 'running' && <Text size="sm">Formatting is in progress. Do not mount the target or stop the daemon.</Text>}
        {job.state === 'succeeded' && <Stack gap="xs">
          <Text size="sm">ext4 was created successfully. The filesystem was not mounted automatically.</Text>
          <Details rows={[[ 'Filesystem UUID', job.uuid ? <Code>{job.uuid}</Code> : 'Not reported' ], [ 'Filesystem size', job.size_bytes == null ? 'Not reported' : exactBytes(job.size_bytes) ]]} />
          <Group><Button component={Link} to="/mounts" variant="light">Open mounts</Button></Group>
        </Stack>}
        {job.state === 'failed' && <Text size="sm">Format failed{job.failure?.code ? <>: <Code>{job.failure.code}</Code></> : '.'}{job.failure?.target_may_have_changed === false && ' The server reports that the job did not change the target.'}</Text>}
      </div>}
      {needsInspection(status) && <InspectTarget inspected={inspected} onInspect={onInspect} />}
    </Stack>
  </Paper>;
}

function JobLookup({ id, onLookup }: { id: string; onLookup: (id: string | null) => void }) {
  const [input, setInput] = useState(id);
  const valid = formatIdPattern.test(input.trim());
  return <Paper p="md" withBorder component="form" onSubmit={(event) => { event.preventDefault(); if (valid) onLookup(input.trim()); }}>
    <Stack gap="xs">
      <Title order={2} size="h4">Look up a format job</Title>
      <Text size="sm" c="dimmed">The server keeps job status in memory and only supports lookup by ID.</Text>
      <TextInput label="Format job ID" value={input} onChange={(event) => setInput(event.currentTarget.value)} maxLength={32}
        error={input && !valid ? 'Enter the 32-character job ID from the accepted request.' : undefined} />
      <Group gap="xs">
        <Button type="submit" variant="default" disabled={!valid}>Look up job</Button>
        {id && <Button variant="subtle" onClick={() => onLookup(null)}>Clear lookup</Button>}
      </Group>
    </Stack>
  </Paper>;
}

export function FormatStorage() {
  const [params, setParams] = useSearchParams();
  const arrayId = params.get('array');
  const changeId = params.get('change');
  const lookup = params.get('job');
  return <FormatWorkflow key={JSON.stringify([arrayId, changeId])} arrayId={arrayId} changeId={changeId} lookup={lookup}
    onLookup={(id) => {
      const next = new URLSearchParams(params);
      if (id) next.set('job', id);
      else next.delete('job');
      setParams(next);
    }} />;
}

function FormatWorkflow({ arrayId, changeId, lookup, onLookup }: {
  arrayId: string | null;
  changeId: string | null;
  lookup: string | null;
  onLookup: (id: string | null) => void;
}) {
  const { client, request } = useStorage();
  const { online } = useNetwork();
  const queryClient = useQueryClient();
  const [targetId, setTargetId] = useState('');
  const [eraseConfirmed, setEraseConfirmed] = useState(false);
  const [expiredAt, setExpiredAt] = useState<number | null>(null);
  const [inspectedLookup, setInspectedLookup] = useState<string | null>(null);
  const submittedToken = useRef<string | null>(null);
  const wantsRecovery = arrayId !== null || changeId !== null;
  const recovery: RecoveryContext | null = arrayId && namePattern.test(arrayId) && changeId && formatIdPattern.test(changeId)
    ? { array_id: arrayId, change_id: changeId } : null;
  const lookupId = lookup && formatIdPattern.test(lookup) ? lookup : null;
  const targets = useQuery({
    queryKey: formatTargetsKey,
    queryFn: ({ signal }) => request(client.GET('/storage/format-targets', { signal })),
  });
  const recoveryChange = useQuery({
    queryKey: ['storage', 'format-recovery-change', recovery?.change_id],
    queryFn: recovery ? ({ signal }) => request(client.GET('/storage/snapraid/changes/{change_id}', { params: { path: { change_id: recovery.change_id } }, signal })) : skipToken,
  });
  const recoveryTargets = useQuery({
    queryKey: ['storage', 'format-recovery-targets'],
    queryFn: recovery ? ({ signal }) => request(client.GET('/storage/snapraid/targets', { signal })) : skipToken,
  });
  const tracked = useQuery<TrackedFormat | null>({ queryKey: formatSubmissionKey, queryFn: skipToken, gcTime: Infinity }).data;
  const trackedId = tracked?.state === 'accepted' ? tracked.id : null;
  const trackedStatus = useFormatJob(trackedId);
  const lookupStatus = useFormatJob(lookupId === trackedId ? null : lookupId);
  const trackedJobState = trackedStatus.data?.state;
  useEffect(() => {
    if (trackedJobState === 'succeeded' || trackedJobState === 'failed') {
      void queryClient.invalidateQueries({ queryKey: formatTargetsKey });
      void queryClient.invalidateQueries({ queryKey: ['storage', 'format-recovery-change'] });
    }
  }, [queryClient, trackedJobState]);

  const preview = useMutation({
    mutationFn: async (id: string) => {
      // The response has no issued-at timestamp; limit the UI to at most two minutes from request start.
      const expiresAt = Date.now() + previewLifetimeMs;
      const value = await request(client.POST('/storage/format-previews', { body: {
        target_id: id, fs_type: 'ext4', ...(recovery && { snapraid_recovery: recovery }),
      } }));
      if (recovery && !value.preserved_uuid) throw new Error('The server did not confirm a preserved UUID. No format was submitted.');
      return { value, expiresAt };
    },
    retry: false,
    networkMode: 'always',
  });
  const submit = useMutation({
    mutationFn: (confirmationToken: string) => request(client.POST('/storage/format-jobs', { body: { confirmation_token: confirmationToken, erase_confirmed: true } })),
    retry: false,
    networkMode: 'always',
    onSuccess: ({ id }) => {
      queryClient.setQueryData<TrackedFormat>(formatSubmissionKey, (job) => job && { target: job.target, state: 'accepted', id });
    },
    onError: (error) => {
      queryClient.setQueryData<TrackedFormat | null>(formatSubmissionKey, (job) => job && mutationOutcomeUnknown(error)
        ? { target: job.target, state: 'uncertain', error } : null);
      if (error instanceof ApiError && error.code === 'format_target_changed') void queryClient.invalidateQueries({ queryKey: formatTargetsKey });
    },
  });
  const reviewed = preview.data;
  const expiry = reviewed?.expiresAt;
  const expired = expiry != null && expiry === expiredAt;
  useEffect(() => {
    if (expiry == null) return;
    const timer = window.setTimeout(() => setExpiredAt(expiry), Math.max(0, expiry - Date.now()));
    return () => window.clearTimeout(timer);
  }, [expiry]);

  const change = recoveryChange.data;
  const recoveryCurrent = Boolean(recovery && recoveryChange.isSuccess && change?.id === recovery.array_id
    && change.change_id === recovery.change_id && change.stage === 'needs_replacement' && change.managed);
  const replacement = recoveryCurrent && recoveryTargets.isSuccess
    ? recoveryTargets.data.items.find((item) => item.id === change?.replacement_target_id) : undefined;
  const liveTargets = online && targets.isSuccess && targets.fetchStatus !== 'paused';
  const candidates = liveTargets ? targets.data.items : [];
  const selected = candidates.find((candidate) => candidate.id === targetId);
  const previewable = (candidate: FormatTarget) => wantsRecovery
    ? Boolean(replacement && candidate.disk_id === replacement.disk_id && (candidate.eligible || candidate.reason === 'protected_device'))
    : candidate.eligible;
  const waitingOnTracked = tracked?.state === 'submitting' || (tracked?.state === 'uncertain' && !tracked.inspected)
    || (tracked?.state === 'accepted' && (needsInspection(trackedStatus) ? !tracked.inspected : !terminalJob(trackedStatus.data)));
  const waitingOnLookup = lookupId !== null && lookupId !== trackedId
    && (needsInspection(lookupStatus) ? inspectedLookup !== lookupId : !terminalJob(lookupStatus.data));
  const blocked = waitingOnTracked || waitingOnLookup;
  const canPreview = Boolean(selected && previewable(selected) && !blocked && !targets.isFetching);
  const selectedChanged = targetId !== '' && !selected && liveTargets;

  function resetPreview() {
    preview.reset();
    submit.reset();
    setEraseConfirmed(false);
  }
  function requestPreview() {
    if (!canPreview || preview.isPending || !selected) return;
    resetPreview();
    preview.mutate(selected.id);
  }
  function acknowledgeTrackedInspection() {
    queryClient.setQueryData<TrackedFormat | null>(formatSubmissionKey, (job) => job && job.state !== 'submitting' ? { ...job, inspected: true } : job);
    void targets.refetch();
  }
  function startFormat() {
    if (!reviewed || !eraseConfirmed || blocked || expired || Date.now() >= reviewed.expiresAt || !canPreview) return;
    const token = reviewed.value.confirmation_token;
    if (submittedToken.current === token) return;
    submittedToken.current = token;
    queryClient.setQueryData<TrackedFormat>(formatSubmissionKey, { target: reviewed.value.target, state: 'submitting' });
    resetPreview();
    submit.mutate(token);
  }

  const jobLink = trackedId ? `?${new URLSearchParams({ ...(recovery ? { array: recovery.array_id, change: recovery.change_id } : {}), job: trackedId })}` : undefined;
  return <Stack>
    {tracked?.state === 'submitting' && <Alert color="blue" title="Submitting format request" role="status">Waiting for the server to accept the confirmed format.</Alert>}
    {tracked?.state === 'uncertain' && <>
      <Alert color="yellow" title="Format acceptance could not be verified">No job ID was received for <Code>{tracked.target.device_path}</Code>. Do not send the same request again.</Alert>
      <ErrorNotice error={tracked.error} />
      <InspectTarget inspected={Boolean(tracked.inspected)} onInspect={acknowledgeTrackedInspection} />
    </>}
    {tracked?.state === 'accepted' && <JobStatus id={tracked.id} status={trackedStatus} target={tracked.target}
      inspected={Boolean(tracked.inspected)} onInspect={acknowledgeTrackedInspection} link={lookupId === tracked.id ? undefined : jobLink} />}
    {lookupId && lookupId !== trackedId && <JobStatus id={lookupId} status={lookupStatus} inspected={inspectedLookup === lookupId}
      onInspect={() => { setInspectedLookup(lookupId); void targets.refetch(); }} />}
    {wantsRecovery && <Paper p="md" withBorder>
      <Stack gap="xs">
        <Group justify="space-between">
          <Title order={2} size="h4">SnapRAID replacement</Title>
          <Group gap="xs">
            <Button component={Link} to="/protection" variant="light">Open Protection</Button>
            <Button component={Link} to="/format" variant="default">Leave recovery</Button>
          </Group>
        </Group>
        {recovery ? <>
          <Text size="sm">Array <Code>{recovery.array_id}</Code>, change <Code>{recovery.change_id}</Code>. Keep the old disk disconnected and other writers stopped.</Text>
          <ReadState pending={recoveryChange.isPending} error={recoveryChange.error} fetchStatus={recoveryChange.fetchStatus} retry={() => void recoveryChange.refetch()} />
          <ReadState pending={recoveryTargets.isPending} error={recoveryTargets.error} fetchStatus={recoveryTargets.fetchStatus} retry={() => void recoveryTargets.refetch()} />
          {recoveryChange.isSuccess && !recoveryCurrent && (change?.id === recovery.array_id && change.stage === 'needs_mount'
            ? <Alert color="blue" title="Replacement is ready for mounting">Review the next steps in Protection. Mount the replacement at the original location before continuing recovery.</Alert>
            : <Alert color="yellow" title="Replacement provisioning is not available">The requested change does not belong to this array or is no longer waiting for a replacement. Review its current stage in Protection.</Alert>)}
          {recoveryCurrent && recoveryTargets.isSuccess && (replacement ? <Details rows={[[ 'Approved target', <Code>{replacement.id}</Code> ], [ 'Approved disk ID', <Code>{replacement.disk_id}</Code> ]]} />
            : <Alert color="yellow" title="Approved target unavailable">The configured replacement target was not found. Check the array change and server configuration.</Alert>)}
        </> : <Alert color="red" role="alert" title="Incomplete or invalid recovery link">Open Format storage from the SnapRAID change in Protection. Regular formatting is blocked while this recovery link is open.</Alert>}
      </Stack>
    </Paper>}
    <Paper withBorder p="md">
      <Stack>
        <Group justify="space-between" align="start">
          <Stack gap={4}>
            <Title order={2} size="h4">ext4 candidates</Title>
            <Text size="sm" c="dimmed">Eligibility is advisory. The server verifies the selected target again before a write.</Text>
          </Stack>
          <Button variant="default" loading={targets.isFetching} disabled={preview.isPending} onClick={() => {
            resetPreview();
            void targets.refetch();
            if (recovery) { void recoveryChange.refetch(); void recoveryTargets.refetch(); }
          }}>Refresh candidates</Button>
        </Group>
        <ReadState pending={targets.isPending} error={targets.error} fetchStatus={online ? targets.fetchStatus : 'paused'} retry={() => void targets.refetch()} />
        {liveTargets && (candidates.length ? <Table.ScrollContainer minWidth={540}>
          <Table withRowBorders={false} aria-label="Format candidates">
            <Table.Thead><Table.Tr><Table.Th>Target</Table.Th><Table.Th>Size</Table.Th><Table.Th>Eligibility</Table.Th></Table.Tr></Table.Thead>
            <Table.Tbody>{candidates.map((candidate) => <Table.Tr key={candidate.id}>
              <Table.Td><Code>{candidate.device_path}</Code><Text size="xs" c="dimmed">{candidate.kind === 'disk' ? 'Whole disk' : `Partition ${candidate.partition_number ?? ''}`}{candidate.disk_id ? ` · ${candidate.disk_id}` : ''}</Text></Table.Td>
              <Table.Td>{bytes(candidate.size_bytes)}</Table.Td>
              <Table.Td>{candidate.eligible ? <Badge variant="light" color="green">Eligible</Badge> : <Text size="sm">{candidate.reason ? reasons[candidate.reason] ?? candidate.reason : 'Not eligible'}</Text>}
                {wantsRecovery && previewable(candidate) && <Text size="xs" c="dimmed">Matches the approved disk ID; recovery preview must verify this target.</Text>}</Table.Td>
            </Table.Tr>)}</Table.Tbody>
          </Table>
        </Table.ScrollContainer> : <Text size="sm" c="dimmed">The server reports no format candidates.</Text>)}
        {liveTargets && candidates.length > 0 && <form onSubmit={(event) => { event.preventDefault(); requestPreview(); }}>
          <Stack gap="sm">
            <NativeSelect label="Format target" description="Filesystem: ext4. The preview will identify the exact device and scope of erasure."
              value={selected ? targetId : ''} onChange={(event) => { setTargetId(event.currentTarget.value); resetPreview(); }}
              disabled={preview.isPending || blocked} data={[
                { value: '', label: 'Select a disk or partition' },
                ...candidates.map((candidate) => ({ value: candidate.id, label: `${candidate.device_path} (${candidate.kind}, ${bytes(candidate.size_bytes)})`, disabled: !previewable(candidate) })),
              ]} />
            {!candidates.some(previewable) && <Text size="sm" c="dimmed">{wantsRecovery ? 'No listed target can be previewed for this recovery context.' : 'No listed target is currently eligible for formatting.'}</Text>}
            {selectedChanged && <Alert color="yellow" role="status">The previously selected device is no longer listed. Select a current candidate.</Alert>}
            {blocked && <Text size="sm" c="dimmed">Wait for a final job state or inspect the target before requesting another preview.</Text>}
            <Group><Button type="submit" disabled={!canPreview} loading={preview.isPending}>Generate read-only preview</Button></Group>
          </Stack>
        </form>}
        <ErrorNotice error={preview.error} />
        {submit.isError && tracked?.state !== 'uncertain' && <Stack gap="xs"><ErrorNotice error={submit.error} /><Text size="sm">Generate a fresh preview before trying again.</Text></Stack>}
      </Stack>
    </Paper>
    {reviewed && <FormatReview preview={reviewed.value} expiresAt={reviewed.expiresAt} expired={expired} confirmed={eraseConfirmed}
      onConfirmChange={setEraseConfirmed} onCancel={resetPreview} onSubmit={startFormat} disabled={blocked || !canPreview} />}
    {lookup && !lookupId && <Alert color="yellow" role="status">The job ID in this link is invalid. Look up a job using its 32-character ID.</Alert>}
    <JobLookup key={lookup ?? ''} id={lookup ?? ''} onLookup={onLookup} />
  </Stack>;
}

function FormatReview({ preview, expiresAt, expired, confirmed, onConfirmChange, onCancel, onSubmit, disabled }: {
  preview: FormatPreview;
  expiresAt: number;
  expired: boolean;
  confirmed: boolean;
  onConfirmChange: (confirmed: boolean) => void;
  onCancel: () => void;
  onSubmit: () => void;
  disabled: boolean;
}) {
  const target = preview.target;
  const rows: [string, ReactNode][] = [
    ['Exact target', <Code>{target.device_path}</Code>],
    ['Scope', target.kind === 'disk' ? 'Whole disk' : 'Partition only'],
    ['Parent disk', <Code>{`/dev/${target.parent_name}`}</Code>],
    ['Stable disk ID', <Code>{target.disk_id ?? 'Not reported'}</Code>],
    ['Model', target.model ?? 'Not reported'],
    ['Serial', target.serial ?? 'Not reported'],
    ['WWN', target.wwn ?? 'Not reported'],
    ['Exact target size', exactBytes(target.size_bytes)],
  ];
  if (target.kind === 'partition') {
    rows.push(['Partition number', target.partition_number ?? 'Not reported'], ['Start offset', target.start_bytes == null ? 'Not reported' : exactBytes(target.start_bytes)]);
  }
  rows.push(['New filesystem', preview.fs_type]);
  if (preview.preserved_uuid) rows.push(['Preserved UUID', <Code>{preview.preserved_uuid}</Code>]);
  return <Paper withBorder p="md" data-testid="format-preview">
    <Stack>
      <Title order={2} size="h4">Read-only preview</Title>
      <Details rows={rows} />
      <Alert title="Verify the target before erasing" color="yellow">
        {preview.warning} Formatting is not secure erase and does not mount the filesystem.
        {target.kind === 'partition' && ' The partition table and sibling partitions are not erased by this operation.'}
      </Alert>
      {expired ? <Alert title="Preview expired" color="yellow" role="status">Generate a fresh preview and confirm again.</Alert>
        : <Text size="sm" c="dimmed">Single-use confirmation. Valid for up to 2 minutes, until <time dateTime={new Date(expiresAt).toISOString()}>{new Date(expiresAt).toLocaleTimeString()}</time>.</Text>}
      <Checkbox label={`I confirm that formatting will erase the existing data on ${target.device_path}.`} checked={confirmed} disabled={expired || disabled}
        onChange={(event) => onConfirmChange(event.currentTarget.checked)} />
      <Group justify="end">
        <Button variant="default" onClick={onCancel}>Discard preview</Button>
        <Button color="red" onClick={onSubmit} disabled={!confirmed || expired || disabled}>Erase and format as ext4</Button>
      </Group>
    </Stack>
  </Paper>;
}

function CapabilitySection({ title, children }: { title: string; children: ReactNode }) {
  return <Paper withBorder p="md"><Stack gap="sm"><Title order={2} size="h4">{title}</Title>{children}</Stack></Paper>;
}

function availability(value: boolean, no = 'No') {
  return value ? <Badge color="green" variant="light">Yes</Badge> : <Badge color="gray" variant="light">{no}</Badge>;
}

export function Capabilities() {
  const { client, request } = useStorage();
  const { online } = useNetwork();
  const capabilities = useQuery({
    queryKey: ['storage', 'filesystem-types'],
    queryFn: ({ signal }) => request(client.GET('/storage/filesystem-types', { signal })),
  });
  const data = online && capabilities.isSuccess && capabilities.fetchStatus !== 'paused' ? capabilities.data : null;
  return <Stack>
    <Group justify="space-between">
      <Text size="sm" c="dimmed" maw="65ch">Kernel support, mount policy and formatter enablement are separate checks.</Text>
      <Button variant="default" loading={capabilities.isFetching} onClick={() => void capabilities.refetch()}>Refresh capabilities</Button>
    </Group>
    <ReadState pending={capabilities.isPending} error={capabilities.error} fetchStatus={online ? capabilities.fetchStatus : 'paused'} retry={() => void capabilities.refetch()} />
    {data && <>
      <CapabilitySection title="Kernel filesystem inventory">
        <Text size="sm" c="dimmed">Registered filesystem types from the server’s kernel. This is not a list of allowed mount or format operations.</Text>
        {data.items.length ? <Table.ScrollContainer minWidth={320}>
          <Table withRowBorders={false} aria-label="Kernel filesystem inventory">
            <Table.Thead><Table.Tr><Table.Th>Filesystem</Table.Th><Table.Th>Requires a block device</Table.Th></Table.Tr></Table.Thead>
            <Table.Tbody>{data.items.map((item) => <Table.Tr key={item.name}><Table.Td><Code>{item.name}</Code></Table.Td><Table.Td>{item.requires_device ? 'Yes' : 'No'}</Table.Td></Table.Tr>)}</Table.Tbody>
          </Table>
        </Table.ScrollContainer> : <Text size="sm">The kernel inventory is empty.</Text>}
      </CapabilitySection>
      <CapabilitySection title="Mount allowlist">
        <Text size="sm" c="dimmed">Filesystem types the administrator permits Hivedenz to mount.</Text>
        {data.mount_allowlist.length ? <Group gap="xs">{data.mount_allowlist.map((name, index) => <Code key={`${name}-${index}`}>{name}</Code>)}</Group>
          : <Text size="sm">No filesystem types are allowed for mounting.</Text>}
      </CapabilitySection>
      <CapabilitySection title="Formatters">
        {data.formatters.length ? data.formatters.map((formatter) => <Stack key={formatter.name} gap="xs">
          <Title order={3} size="h5">{formatter.name}</Title>
          <Details rows={[[ 'Supported targets', formatter.supported_targets.join(', ') || 'None' ], [ 'Enabled targets', formatter.enabled_targets.join(', ') || 'None (disabled)' ]]} />
        </Stack>) : <Text size="sm">The server reports no formatters.</Text>}
        <Text size="sm" c="dimmed">An enabled formatter still requires an eligible target and a separate erase confirmation.</Text>
        <Group><Button component={Link} to="/format" variant="light">Open format storage</Button></Group>
      </CapabilitySection>
      <CapabilitySection title="mergerfs prerequisites">
        <Details rows={[[ 'Mounted branches allowed', availability(data.mergerfs.mounted_branches_allowed) ],
          [ 'Configured branches allowed', availability(data.mergerfs.allowed) ], [ 'Branches configured', availability(data.mergerfs.configured) ],
          [ 'Helper available', availability(data.mergerfs.helper_available) ], [ 'FUSE accessible', availability(data.mergerfs.fuse_available) ]]} />
        <Text size="sm" c="dimmed">These checks report current policy and prerequisites. They do not guarantee that a directory pool can be mounted.</Text>
      </CapabilitySection>
      <CapabilitySection title="SnapRAID integration">
        <Details rows={[[ 'Configured', availability(data.snapraid.configured) ]]} />
        <Text size="sm" c="dimmed">SnapRAID provides separate parity protection. It is not a filesystem or a formatter.</Text>
        {data.snapraid.instances.length ? <List spacing="xs" size="sm">{data.snapraid.instances.map((instance) => <List.Item key={instance.id}>
          <Code>{instance.id}</Code>{' '}{instance.reachable ? 'Reachable' : 'Unreachable'}{instance.stale && ' (stale observation)'}
          {instance.reachable && (instance.compatible ? ', compatible' : ', incompatible')}{instance.health && `, ${instance.health}`}
          {instance.recovery_enabled ? ', recovery enabled' : ', recovery disabled'}
          {instance.error && <Text size="xs" c="dimmed">{instance.error}</Text>}
        </List.Item>)}</List> : <Text size="sm">No SnapRAID instances are reported.</Text>}
        <Group><Button component={Link} to="/protection" variant="light">Open Protection</Button></Group>
      </CapabilitySection>
    </>}
  </Stack>;
}
