import {
  Alert, Badge, Button, Checkbox, Code, Divider, Group, Modal, NavLink, Paper, Radio,
  ScrollArea, SegmentedControl, Select, SimpleGrid, Stack, Table, Text, TextInput, ThemeIcon, Title,
} from '@mantine/core';
import { useMutation, useQuery } from '@tanstack/react-query';
import { Fragment, useEffect, useMemo, useRef, useState, type ReactNode } from 'react';
import { Link, useSearchParams } from 'react-router-dom';
import { CheckCircle2, Eye, FolderOpen, HardDrive, Plug, Search, ShieldCheck, Unplug } from 'lucide-react';
import { pseudoFilesystems } from './alerts';
import { ApiError, useStorage } from './api';
import type { components, operations } from './schema';
import {
  isEmptyLoopDevice, mountedDevicePaths, useDrives, useFilesystemTypes, useMounted, usePartitions, useStorageWrite,
  type MountQuery, type ObservedMount,
} from './storage-queries';
import { bytes, ErrorNotice, namePattern, QueryState } from './ui';
import { PrepareDriveWizard } from './wizard';

type Schemas = components['schemas'];
type PartitionRequest = operations['previewPartitionEdit']['requestBody']['content']['application/json'];
type PartitionPreview = operations['previewPartitionEdit']['responses'][200]['content']['application/json'];
type MountRequest = Schemas['BlockMountRequest'];
type ExternalTarget = NonNullable<operations['listMountedFilesystems']['responses'][200]['content']['application/json']['external_targets']>[number];
type ExternalAction =
  | { kind: 'mount'; target: ExternalTarget; revision: string }
  | { kind: 'unmount'; mount: ObservedMount; id: number };
type PoolRequest = Schemas['MergerfsMountRequest'] | Schemas['MergerfsMountedPoolRequest'];
type PoolPatch = operations['updateMergerfsMount']['requestBody']['content']['application/json'];
type Branches = Schemas['MergerfsBranchesInput'];
type BranchMode = Schemas['MergerfsBranchMode'];
type CreatePolicy = Schemas['MergerfsCreatePolicy'];

const previewLifetimeMs = 120_000;
const maxIntegerText = '9,007,199,254,740,991';
const nameHint = 'Use 1–64 ASCII letters, digits, hyphens, or underscores.';
const integerFormat = new Intl.NumberFormat();
const dataText = { overflowWrap: 'anywhere', fontVariantNumeric: 'tabular-nums' } as const;
const tableStyle = { fontVariantNumeric: 'tabular-nums' } as const;

function exactInteger(value: number | bigint) {
  return typeof value === 'bigint' || Number.isSafeInteger(value)
    ? integerFormat.format(value)
    : 'Too large to display exactly';
}

function positiveInteger(value: string) {
  if (!/^\d+$/.test(value)) return null;
  const number = Number(value);
  return Number.isSafeInteger(number) && number > 0 ? number : null;
}


function Details({ rows }: { rows: readonly (readonly [string, ReactNode])[] }) {
  return (
    <dl style={{ display: 'grid', gridTemplateColumns: 'minmax(7rem, 1fr) minmax(0, 2fr)', gap: '0.5rem 1rem', margin: 0 }}>
      {rows.map(([term, value]) => (
        <Fragment key={term}>
          <Text component="dt" size="sm" c="dimmed">{term}</Text>
          <Text component="dd" size="sm" m={0} style={dataText}>{value}</Text>
        </Fragment>
      ))}
    </dl>
  );
}

function Memberships({ source }: { source: { snapraid_info?: Schemas['SnapraidMemberships']; snapraid_info_error?: string | null } }) {
  return (
    <Stack gap="xs">
      <Text fw={600} size="sm">SnapRAID membership</Text>
      {source.snapraid_info_error && <Text size="sm" c="var(--desktop-warning-text)">Resolution failed: {source.snapraid_info_error}</Text>}
      {source.snapraid_info?.length ? (
        <Stack component="ul" gap="xs" my={0} pl="lg">
          {source.snapraid_info.map((item, index) => (
            <Text component="li" size="sm" key={`${item.array_id}-${item.target_id}-${item.role}-${item.branch}-${index}`} style={dataText}>
              {[item.array_id, item.logical_name ?? item.target_id, item.role, item.relationship, item.branch, item.health].filter(Boolean).join(' · ')}
              {item.resolution_error && <> (resolution error: {item.resolution_error})</>}
            </Text>
          ))}
        </Stack>
      ) : !source.snapraid_info_error ? <Text size="sm" c="dimmed">No matching membership reported.</Text> : null}
      <Text size="sm" c="dimmed">A reservation is not proof of parity coverage. A matching branch does not protect the entire pool.</Text>
    </Stack>
  );
}

function ChangeError({ error, inspect }: { error: unknown; inspect: string }) {
  return (
    <Stack gap="xs">
      <ErrorNotice error={error} />
      <Text size="sm">{inspect} before making another request. Changes are never retried automatically.</Text>
    </Stack>
  );
}

function Dialog({ title, busy, close, children }: { title: string; busy?: boolean; close: () => void; children: ReactNode }) {
  return (
    <Modal opened title={title} onClose={close} withCloseButton={!busy} closeOnEscape={!busy} closeOnClickOutside={false}
      closeButtonProps={{ 'aria-label': `Close ${title.toLowerCase()}` }} size="lg" scrollAreaComponent={ScrollArea.Autosize}>
      <Stack gap="md">{children}</Stack>
    </Modal>
  );
}

function ReviewActions({ back, confirm, label, busy, disabled, danger }: {
  back: () => void; confirm: () => void; label: string; busy?: boolean; disabled?: boolean; danger?: boolean;
}) {
  return (
    <Group justify="flex-end">
      <Button variant="default" onClick={back} disabled={busy}>Back</Button>
      <Button color={danger ? 'red' : undefined} onClick={confirm} loading={busy} disabled={disabled}>{label}</Button>
    </Group>
  );
}

type DiskSegment =
  | { kind: 'partition'; key: string; partition: Schemas['Partition']; start: number; size: number }
  | { kind: 'free'; key: string; start: number; size: number };

const minFreeGapBytes = 1024 * 1024;

function buildDiskSegments(driveSize: number, drivePartitions: Schemas['Partition'][]): DiskSegment[] {
  const sorted = drivePartitions.slice().sort((a, b) => a.start_bytes - b.start_bytes);
  const segments: DiskSegment[] = [];
  let cursor = minFreeGapBytes;
  for (const partition of sorted) {
    if (partition.start_bytes - cursor >= minFreeGapBytes) {
      segments.push({ kind: 'free', key: `free:${cursor}`, start: cursor, size: partition.start_bytes - cursor });
    }
    segments.push({ kind: 'partition', key: `part:${partition.name}`, partition, start: partition.start_bytes, size: partition.size_bytes });
    cursor = Math.max(cursor, partition.start_bytes + partition.size_bytes);
  }
  if (driveSize - cursor >= minFreeGapBytes) {
    segments.push({ kind: 'free', key: `free:${cursor}`, start: cursor, size: driveSize - cursor });
  }
  return segments;
}

function driveBadges(drive: Schemas['Drive'], drivePartitions: Schemas['Partition'][], mounts: ObservedMount[]) {
  const badges: { label: string; color: string }[] = [];
  const mounted = mounts.some(m => m.device === drive.device_path || drivePartitions.some(p => p.device_path === m.device));
  if (mounted) badges.push({ label: 'Mounted', color: 'teal' });
  const roles = new Set<string>();
  for (const info of drive.snapraid_info ?? []) if (info.role) roles.add(info.role);
  for (const part of drivePartitions) for (const info of part.snapraid_info ?? []) if (info.role) roles.add(info.role);
  if (roles.has('parity')) badges.push({ label: 'Parity', color: 'blue' });
  if (roles.has('data')) badges.push({ label: 'Data', color: 'indigo' });
  if (roles.has('content')) badges.push({ label: 'Content', color: 'cyan' });
  if (roles.has('reserved')) badges.push({ label: 'Reserved', color: 'orange' });
  if (!mounted && roles.size === 0 && !drive.read_only) badges.push({ label: 'Unassigned', color: 'gray' });
  return badges;
}

export function Drives() {
  const [params, setParams] = useSearchParams();
  const [search, setSearch] = useState('');
  const [selected, setSelected] = useState<string | undefined>(() => params.get('disk') ?? undefined);
  const [selectedSegmentKey, setSelectedSegmentKey] = useState<string>();
  const [draft, setDraft] = useState<PartitionDraft>();
  const [wizardDisk, setWizardDisk] = useState<string | null>(null);
  const drives = useDrives(true);
  const partitions = usePartitions(true);
  const mounts = useMounted();

  const term = search.trim().toLowerCase();
  const visible = drives.data?.items.filter((drive) => (
    drive.device_path.toLowerCase().includes(term) || drive.name.toLowerCase().includes(term)
  ));
  const drive = visible?.find((item) => item.name === selected) ?? visible?.[0];
  const allPartitions = partitions.data?.items ?? [];
  const allMounts = mounts.data?.items ?? [];
  const drivePartitions = drive ? allPartitions.filter(item => item.parent_name === drive.name) : [];
  const segments = drive ? buildDiskSegments(drive.size_bytes, drivePartitions) : [];
  const activeSegment = segments.find(seg => seg.key === selectedSegmentKey) ?? segments[0];
  const activeMounts = activeSegment?.kind === 'partition'
    ? allMounts.filter(m => m.device === activeSegment.partition.device_path)
    : [];

  return (
    <Stack>
      <Group justify="space-between" align="end">
        <TextInput type="search" label="Find a drive" placeholder="Search by name or device path" value={search}
          onChange={(event) => setSearch(event.currentTarget.value)} leftSection={<Search size={16} aria-hidden="true" />} />
        <Button onClick={() => setWizardDisk(drive?.name ?? '')}>Prepare drive…</Button>
      </Group>
      <QueryState pending={drives.isPending} error={drives.error} retry={() => void drives.refetch()} />
      {visible && <SimpleGrid cols={{ base: 1, md: 2 }}>
        <Paper withBorder>
          <Text size="sm" fw={600} px="md" py="sm" role="status">{visible.length} {visible.length === 1 ? 'drive' : 'drives'} shown</Text>
          {visible.map((item) => {
            const itemPartitions = allPartitions.filter(part => part.parent_name === item.name);
            const badges = driveBadges(item, itemPartitions, allMounts);
            return (
              <NavLink key={item.name} component="button" type="button" active={item.name === drive?.name}
                aria-pressed={item.name === drive?.name} onClick={() => {
                  setSelected(item.name);
                  setSelectedSegmentKey(undefined);
                  if (params.has('disk')) setParams({ disk: item.name }, { replace: true });
                }}
                leftSection={<HardDrive size={19} aria-hidden="true" />}
                label={<Group gap={6} wrap="wrap">
                  <Text span size="sm" fw={600}>{item.name}</Text>
                  {badges.map(b => <Badge key={b.label} size="xs" variant="light" color={b.color}>{b.label}</Badge>)}
                </Group>}
                description={item.device_path}
                rightSection={<Text size="sm" style={tableStyle}>{bytes(item.size_bytes)}</Text>} />
            );
          })}
          {visible.length === 0 && <Text c="dimmed" size="sm" p="md">{term ? 'No drives match your search.' : 'The server reported no drives.'}</Text>}
        </Paper>
        {drive && <Paper withBorder p="md" component="aside" aria-label="Selected drive details">
          <Stack gap="md">
            <Group justify="space-between" wrap="wrap">
              <Group gap="sm"><HardDrive size={30} aria-hidden="true" /><Title order={2} size="h3">{drive.name}</Title></Group>
              <Group gap={6}>
                {driveBadges(drive, drivePartitions, allMounts).map(b => (
                  <Badge key={b.label} size="sm" variant="light" color={b.color}>{b.label}</Badge>
                ))}
              </Group>
            </Group>
            <Details rows={[
              ['Device', <Code>{drive.device_path}</Code>], ['Size', bytes(drive.size_bytes)],
              ['Device access', drive.read_only ? 'Read-only' : 'Writable'], ['Removable', drive.removable ? 'Yes' : 'No'],
            ]} />

            <Stack gap="xs">
              <Group justify="space-between">
                <Text size="sm" fw={600}>Disk layout</Text>
                <Text size="xs" c="dimmed">{drivePartitions.length} {drivePartitions.length === 1 ? 'partition' : 'partitions'}</Text>
              </Group>
              {segments.length > 0 ? (
                <div className="disk-bar" role="group" aria-label={`Partition layout for ${drive.name}`}>
                  {segments.map(seg => {
                    const ratio = drive.size_bytes > 0 ? (seg.size / drive.size_bytes) * 100 : 0;
                    const isMounted = seg.kind === 'partition' && allMounts.some(m => m.device === seg.partition.device_path);
                    const label = seg.kind === 'partition' ? seg.partition.name : 'Free';
                    return (
                      <button key={seg.key} type="button"
                        className={`disk-segment${seg.kind === 'free' ? ' free' : isMounted ? ' mounted' : ''}`}
                        style={{ flexGrow: Math.max(1, Math.round(ratio * 10)) }}
                        aria-pressed={activeSegment?.key === seg.key}
                        onClick={() => setSelectedSegmentKey(seg.key)}
                        title={`${label} · ${bytes(seg.size)}`}>
                        <span style={{ fontWeight: 600 }}>{label}</span>
                        <span>{bytes(seg.size)}</span>
                      </button>
                    );
                  })}
                </div>
              ) : <Text size="sm" c="dimmed">No partitions or allocatable space reported.</Text>}

              {activeSegment?.kind === 'partition' && (
                <Paper withBorder p="sm" radius="md" bg="var(--desktop-surface)">
                  <Stack gap="xs">
                    <Group justify="space-between">
                      <Text size="sm" fw={600}>Partition {activeSegment.partition.name}</Text>
                      <Badge size="xs" variant="light" color={activeMounts.length > 0 ? 'teal' : 'gray'}>
                        {activeMounts.length > 0 ? `Mounted (${activeMounts[0].fs_type})` : 'Not mounted'}
                      </Badge>
                    </Group>
                    <Details rows={[
                      ['Device', <Code>{activeSegment.partition.device_path}</Code>],
                      ['Size', bytes(activeSegment.partition.size_bytes)],
                      ...(activeMounts.length > 0 ? [['Mount path', <Code>{activeMounts.map(m => m.mount_path).join(', ')}</Code>] as const] : []),
                      ['Access', activeSegment.partition.read_only ? 'Read-only' : 'Writable'],
                    ]} />
                    <Group gap="xs">
                      <Button size="xs" component={Link} to={`/mounts?device=${encodeURIComponent(activeSegment.partition.name)}`}>Mount…</Button>
                      <Button size="xs" variant="default" component={Link} to="/format">Format…</Button>
                      <Button size="xs" variant="subtle" color="red" onClick={() => setDraft({ operation: 'delete', partition: activeSegment.partition })}>Delete…</Button>
                    </Group>
                    <details>
                      <summary style={{ fontSize: '0.8rem' }}>Technical details</summary>
                      <Stack gap="xs" mt="xs">
                        <Details rows={[
                          ['Partition #', exactInteger(activeSegment.partition.partition_number)],
                          ['Start (bytes)', exactInteger(activeSegment.partition.start_bytes)],
                          ['Exact size', `${exactInteger(activeSegment.partition.size_bytes)} bytes`],
                        ]} />
                        <Memberships source={activeSegment.partition} />
                      </Stack>
                    </details>
                  </Stack>
                </Paper>
              )}

              {activeSegment?.kind === 'free' && (
                <Paper withBorder p="sm" radius="md" bg="var(--desktop-surface)">
                  <Stack gap="xs">
                    <Text size="sm" fw={600}>Unallocated space</Text>
                    <Text size="sm" c="dimmed">{bytes(activeSegment.size)} available starting at {exactInteger(activeSegment.start)} bytes.</Text>
                    <Group gap="xs">
                      <Button size="xs" disabled={drive.read_only}
                        onClick={() => setDraft({ operation: 'create', disk: drive.name, start: String(activeSegment.start), size: String(activeSegment.size) })}>
                        Create partition…
                      </Button>
                    </Group>
                  </Stack>
                </Paper>
              )}
            </Stack>

            <details>
              <summary style={{ fontSize: '0.85rem' }}>Drive SnapRAID &amp; whole-disk actions</summary>
              <Stack gap="sm" mt="xs">
                <Memberships source={drive} />
                <Group>
                  <Button size="xs" variant="default" component={Link} to={`/partitions?disk=${encodeURIComponent(drive.name)}`}>Partition table view</Button>
                  <Button size="xs" variant="default" component={Link} to={`/mounts?device=${encodeURIComponent(drive.name)}`}>Mount whole drive…</Button>
                </Group>
              </Stack>
            </details>
          </Stack>
        </Paper>}
      </SimpleGrid>}
      {draft && <PartitionDialog draft={draft} close={() => setDraft(undefined)} />}
      {wizardDisk !== null && <PrepareDriveWizard initialDisk={wizardDisk || undefined} close={() => setWizardDisk(null)} />}
    </Stack>
  );
}

type PartitionDraft =
  | { operation: 'create'; disk: string; start?: string; size?: string }
  | { operation: 'delete'; partition: Schemas['Partition'] };

export function Partitions() {
  const [params, setParams] = useSearchParams();
  const disk = params.get('disk') ?? '';
  const [snapraid, setSnapraid] = useState(false);
  const [draft, setDraft] = useState<PartitionDraft>();
  const partitions = usePartitions(snapraid);
  const visible = partitions.data?.items.filter((item) => !disk || item.parent_name === disk);

  return (
    <Stack>
      <Group justify="space-between">
        <Group>
          {disk && <><Badge variant="light">Disk: {disk}</Badge><Button variant="subtle" onClick={() => setParams({})}>Show all disks</Button></>}
          <Checkbox label="Include SnapRAID membership" checked={snapraid} onChange={(event) => setSnapraid(event.currentTarget.checked)} />
        </Group>
        <Button onClick={() => setDraft({ operation: 'create', disk })}>Create partition…</Button>
      </Group>
      <Alert color="yellow" title="Check the whole disk before editing">
        This snapshot includes partitions that may be mounted or in use. A busy, protected, read-only, or persistently configured sibling can block edits to the whole disk.
      </Alert>
      <QueryState pending={partitions.isPending} error={partitions.error} retry={() => void partitions.refetch()} />
      {visible?.length ? (
        <Table.ScrollContainer minWidth={700}>
          <Table aria-label="Partition inventory" verticalSpacing="sm" style={tableStyle}>
            <Table.Thead><Table.Tr>
              <Table.Th>Parent / device</Table.Th><Table.Th ta="right">Number</Table.Th><Table.Th ta="right">Size</Table.Th>
              <Table.Th ta="right">Start (bytes)</Table.Th><Table.Th>Access</Table.Th><Table.Th>Actions</Table.Th>
            </Table.Tr></Table.Thead>
            <Table.Tbody>{visible.map((item) => (
              <Fragment key={item.name}>
                <Table.Tr>
                  <Table.Td><Text size="sm" c="dimmed">{item.parent_name}</Text><Code>{item.device_path}</Code></Table.Td>
                  <Table.Td ta="right">{item.partition_number}</Table.Td>
                  <Table.Td ta="right">{bytes(item.size_bytes)}
                    {Number.isSafeInteger(item.size_bytes) && <Text size="xs" c="dimmed">{exactInteger(item.size_bytes)} bytes</Text>}
                  </Table.Td>
                  <Table.Td ta="right">{exactInteger(item.start_bytes)}</Table.Td>
                  <Table.Td>{item.read_only ? 'Read-only' : 'Writable'}</Table.Td>
                  <Table.Td><Group gap="xs">
                    <Button size="xs" variant="default" component={Link} to={`/mounts?device=${encodeURIComponent(item.name)}`} aria-label={`Mount ${item.device_path}`}>Mount…</Button>
                    <Button size="xs" variant="subtle" color="red" onClick={() => setDraft({ operation: 'delete', partition: item })} aria-label={`Delete ${item.device_path}`}>Delete…</Button>
                  </Group></Table.Td>
                </Table.Tr>
                {snapraid && <Table.Tr><Table.Td colSpan={6}><Memberships source={item} /></Table.Td></Table.Tr>}
              </Fragment>
            ))}</Table.Tbody>
          </Table>
        </Table.ScrollContainer>
      ) : visible && <Text size="sm" c="dimmed">{disk ? `No partitions reported on ${disk}.` : 'The server reported no partitions.'}</Text>}
      {draft && <PartitionDialog draft={draft} close={() => setDraft(undefined)} />}
    </Stack>
  );
}

function PartitionDialog({ draft, close }: { draft: PartitionDraft; close: () => void }) {
  const { client, request } = useStorage();
  const creating = draft.operation === 'create';
  const drives = useDrives(false, creating);
  const [disk, setDisk] = useState<string | null>(creating ? draft.disk || null : null);
  const [start, setStart] = useState(creating && draft.start ? draft.start : '');
  const [size, setSize] = useState(creating && draft.size ? draft.size : '');
  const preview = useMutation({
    retry: false,
    networkMode: 'always',
    gcTime: 0,
    mutationFn: async (body: PartitionRequest) => {
      // The server issues the token after the request begins. Use a conservative local deadline.
      const expiresAt = performance.now() + previewLifetimeMs;
      const response = await request(client.POST('/storage/partition-previews', { body }));
      return { response, expiresAt };
    },
  });
  const apply = useStorageWrite(async (review: PartitionPreview) => {
    const header = { 'X-Confirmation-Token': review.confirmation_token };
    if (creating) return request(client.POST('/storage/partitions', { params: { header } }));
    return request(client.DELETE('/storage/partitions/{name}', { params: { header, path: { name: draft.partition.name } } }));
  });
  const numericStart = positiveInteger(start);
  const numericSize = positiveInteger(size);
  const createDisk = drives.data?.items.find((item) => item.name === disk && !item.read_only);
  const body: PartitionRequest | null = draft.operation === 'delete'
    ? { operation: 'delete', disk_name: draft.partition.parent_name, partition_name: draft.partition.name }
    : createDisk && numericStart !== null && numericSize !== null
      ? { operation: 'create', disk_name: createDisk.name, start_bytes: numericStart, size_bytes: numericSize } : null;

  return (
    <Dialog title={creating ? 'Create a partition' : 'Delete a partition'} busy={preview.isPending || apply.isPending} close={close}>
      {apply.isSuccess ? (
        <Alert color="green" title={creating ? 'Partition created' : 'Partition removed'}>
          {creating ? 'Linux reloaded the new partition table. No filesystem was created.' : 'Linux reloaded the partition table. The partition entry was removed, but its data was not wiped.'}
        </Alert>
      ) : apply.isError ? <ChangeError error={apply.error} inspect="Inspect the on-disk table and the partition inventory" />
        : preview.data ? <PartitionReview key={preview.data.response.confirmation_token} {...preview.data} back={preview.reset}
          apply={apply.mutate} busy={apply.isPending} /> : (
          <>
            {creating ? (
              <>
                <QueryState pending={drives.isPending} error={drives.error} retry={() => void drives.refetch()} />
                <Select label="Parent disk" searchable data={drives.data?.items.map((item) => ({
                  value: item.name, label: item.device_path, disabled: item.read_only,
                })) ?? []} value={disk} onChange={setDisk} disabled={preview.isPending} />
                <SimpleGrid cols={{ base: 1, sm: 2 }}>
                  <TextInput label="Start offset (bytes)" inputMode="numeric" value={start} onChange={(event) => setStart(event.currentTarget.value)}
                    error={start && numericStart === null ? 'Enter a positive whole number in range.' : undefined} disabled={preview.isPending} />
                  <TextInput label="Length (bytes)" inputMode="numeric" value={size} onChange={(event) => setSize(event.currentTarget.value)}
                    error={size && numericSize === null ? 'Enter a positive whole number in range.' : undefined} disabled={preview.isPending} />
                </SimpleGrid>
                <Text size="sm" c="dimmed">Use exact bytes up to {maxIntegerText} per field. Linux validates alignment and overlap. A blank disk will receive a GPT.</Text>
              </>
            ) : <Text>Preview removal of <Code>{draft.partition.device_path}</Code> from <Code>{draft.partition.parent_name}</Code>.</Text>}
            {preview.isError && <ErrorNotice error={preview.error} />}
            <Group justify="flex-end">
              <Button variant="default" onClick={close} disabled={preview.isPending}>Cancel</Button>
              <Button disabled={!body} loading={preview.isPending} onClick={() => { if (body) preview.mutate(body); }}>Preview {creating ? 'creation' : 'deletion'}</Button>
            </Group>
          </>
        )}
    </Dialog>
  );
}

function PartitionReview({ response, expiresAt, apply, back, busy }: {
  response: PartitionPreview; expiresAt: number; apply: (preview: PartitionPreview) => void; back: () => void; busy: boolean;
}) {
  const [confirmed, setConfirmed] = useState(false);
  const remaining = () => Math.max(0, Math.ceil((expiresAt - performance.now()) / 1000));
  const [seconds, setSeconds] = useState(remaining);
  const sent = useRef(false);
  useEffect(() => {
    const update = () => {
      const left = Math.max(0, Math.ceil((expiresAt - performance.now()) / 1000));
      setSeconds(left);
      if (!left) window.clearInterval(timer);
    };
    const timer = window.setInterval(update, 1000);
    return () => window.clearInterval(timer);
  }, [expiresAt]);

  const { target } = response;
  const exact = Number.isSafeInteger(target.start_bytes) && Number.isSafeInteger(target.size_bytes);
  const label = response.operation === 'create' ? 'Create partition' : 'Delete partition';
  return (
    <>
      <Title order={3} size="h4">Review the GPT change</Title>
      <Details rows={[
        ['Operation', label], ['Disk', <Code>{target.disk_name}</Code>], ['Disk identity', <Code>{target.disk_id}</Code>],
        ['Disk size', bytes(target.disk_size_bytes)], ['Partition', response.partition_name ?? `Number ${target.partition_number}`],
        ['Start (bytes, inclusive)', exactInteger(target.start_bytes)],
        ['End (bytes, inclusive)', exact ? exactInteger(BigInt(target.start_bytes) + BigInt(target.size_bytes) - 1n) : 'Cannot verify exact range'],
        ['Length (bytes)', exactInteger(target.size_bytes)],
      ]} />
      <Alert color="yellow">{response.warning}</Alert>
      {!exact && <Alert color="red">The browser cannot represent this range exactly. Confirmation is disabled.</Alert>}
      <Text size="sm" c="dimmed">{seconds ? `Single-use preview expires in ${seconds} seconds (120 seconds maximum).` : 'This preview has expired. Go back and request a new one.'}</Text>
      <Checkbox label="I verified the disk and exact byte range." checked={confirmed} disabled={!seconds || !exact || busy}
        onChange={(event) => setConfirmed(event.currentTarget.checked)} />
      <ReviewActions back={back} label={label} danger busy={busy} disabled={!confirmed || !seconds || !exact} confirm={() => {
        if (!confirmed || !exact || sent.current || !remaining()) return;
        sent.current = true;
        apply(response);
      }} />
    </>
  );
}

function keyForMount(mount: ObservedMount) {
  return JSON.stringify([mount.mount_path, mount.fs_type, mount.device]);
}

function externalUnmountId(mount: ObservedMount) {
  const id = mount.mount_id;
  return !mount.owned_name && mount.external_unmount && typeof id === 'number' && Number.isSafeInteger(id) && id > 0 ? id : null;
}

function MountTable({ items, pools, inspect, onUnmount, onExternalUnmount, externalDisabled }: {
  items: ObservedMount[];
  pools?: boolean;
  inspect: (mount: ObservedMount) => void;
  onUnmount?: (name: string) => void;
  onExternalUnmount?: (action: Extract<ExternalAction, { kind: 'unmount' }>) => void;
  externalDisabled?: boolean;
}) {
  if (!items.length) return <Text c="dimmed" size="sm">{pools ? 'No mounted mergerfs pools were reported.' : 'No mounted filesystems were reported.'}</Text>;
  const occurrences = new Map<string, number>();
  return (
    <Table.ScrollContainer minWidth={580}>
      <Table aria-label={pools ? 'Mounted directory pools' : 'Mounted filesystems'} verticalSpacing="sm" style={tableStyle}>
        <Table.Thead><Table.Tr><Table.Th>Location</Table.Th><Table.Th>Filesystem / source</Table.Th><Table.Th ta="right">Available</Table.Th><Table.Th>Action</Table.Th></Table.Tr></Table.Thead>
        <Table.Tbody>{items.map((mount) => {
          const key = keyForMount(mount);
          const occurrence = (occurrences.get(key) ?? 0) + 1;
          occurrences.set(key, occurrence);
          const id = onExternalUnmount ? externalUnmountId(mount) : null;
          const name = mount.owned_name;
          return (
            <Table.Tr key={`${key}:${occurrence}`}>
              <Table.Td>
                <Code style={dataText}>{mount.mount_path}</Code>
                <Group gap={5} mt={4}>
                  {name ? <ShieldCheck size={13} aria-hidden /> : <HardDrive size={13} aria-hidden />}
                  <Text size="xs" c="dimmed">
                    {name ? <>Managed by Hivedenz: <Code>{name}</Code></> : id === null && onExternalUnmount ? 'External · Inspect only' : 'External'}
                  </Text>
                </Group>
              </Table.Td>
              <Table.Td>{mount.fs_type}<Text size="xs" c="dimmed" style={dataText}>{mount.device}</Text></Table.Td>
              <Table.Td ta="right">{mount.capacity ? bytes(mount.capacity.available_bytes) : 'Unavailable'}
                {mount.capacity && <Text size="xs" c="dimmed">{bytes(mount.capacity.total_bytes)} total</Text>}
              </Table.Td>
              <Table.Td>
                <Group gap="xs" wrap="nowrap">
                  <Button variant="default" size="xs" leftSection={<Eye size={14} aria-hidden />} onClick={() => inspect(mount)} aria-label={`Inspect ${mount.mount_path}`}>Inspect</Button>
                  {name && onUnmount && (
                    <Button variant="light" color="orange" size="xs" leftSection={<Unplug size={14} aria-hidden />} onClick={() => onUnmount(name)} aria-label={`Unmount ${name}`}>Unmount</Button>
                  )}
                  {id !== null && onExternalUnmount && (
                    <Button variant="light" color="orange" size="xs" leftSection={<Unplug size={14} aria-hidden />} disabled={externalDisabled}
                      onClick={() => onExternalUnmount({ kind: 'unmount', mount, id })} aria-label={`Unmount external filesystem at ${mount.mount_path}`}>Unmount</Button>
                  )}
                </Group>
              </Table.Td>
            </Table.Tr>
          );
        })}</Table.Tbody>
      </Table>
    </Table.ScrollContainer>
  );
}

const probeLabels: Partial<Record<string, readonly [keyof MountQuery, string]>> = {
  xfs: ['include_xfs_geometry', 'XFS geometry'],
  btrfs: ['include_btrfs_info', 'Btrfs information'],
  'fuse.mergerfs': ['include_mergerfs_info', 'mergerfs live configuration'],
};

function MountInspection({ mount, close }: { mount: ObservedMount; close: () => void }) {
  const [probe, setProbe] = useState(false);
  const [snapraid, setSnapraid] = useState(false);
  const probeKind = probeLabels[mount.fs_type];
  const options: MountQuery = {};
  if (probe && probeKind) options[probeKind[0]] = true;
  if (snapraid) options.include_snapraid_info = true;
  const enabled = probe || snapraid;
  const query = useMounted(options, enabled);
  const observed = enabled ? query.data?.items.filter((item) => keyForMount(item) === keyForMount(mount)) : undefined;
  const details = observed?.length === 1 ? observed[0] : undefined;
  const { capacity } = details ?? mount;
  const capacityError = (details ?? mount).capacity_error;

  return (
    <Dialog title="Filesystem inspection" close={close}>
      <Details rows={[
        ['Location', <Code>{mount.mount_path}</Code>], ['Filesystem', mount.fs_type],
        ['Kernel source', <Code>{mount.device}</Code>],
        ['Capacity', capacity
          ? `${bytes(capacity.available_bytes)} available / ${bytes(capacity.total_bytes)} total (${bytes(capacity.free_bytes)} free)`
          : capacityError === 'capacity_overflow' ? 'Unavailable: capacity exceeds the supported range' : 'Unavailable: capacity could not be read'],
        ['Ownership', mount.owned_name ? <>Managed by Hivedenz (<Code>{mount.owned_name}</Code>)</> : 'External'],
        ...(!mount.owned_name && mount.external_unmount != null
          ? [['Unmount', externalUnmountId(mount) !== null ? 'Available from the mounted list' : 'Not available for this mount'] as const] : []),
      ]} />
      {probeKind && <Checkbox label={`Include ${probeKind[1]}`} checked={probe} onChange={(event) => setProbe(event.currentTarget.checked)} />}
      <Checkbox label="Include SnapRAID membership" checked={snapraid} onChange={(event) => setSnapraid(event.currentTarget.checked)} />
      {enabled && <QueryState pending={query.isPending} error={query.error} retry={() => void query.refetch()} />}
      {observed && !details && <Alert color="yellow">The mount could not be identified unambiguously in the new snapshot. Refresh the inventory and inspect it again.</Alert>}
      {details && probe && <FilesystemProbe mount={details} />}
      {details && snapraid && <Memberships source={details} />}
    </Dialog>
  );
}

function FilesystemProbe({ mount }: { mount: ObservedMount }) {
  const xfs = mount.xfs_geometry;
  const btrfs = mount.btrfs_info;
  if (xfs) return <Details rows={[
    ['XFS UUID', <Code>{xfs.uuid}</Code>], ['Block size', bytes(xfs.block_size_bytes)],
    ['Data blocks', exactInteger(xfs.data_blocks)], ['Allocation groups', exactInteger(xfs.allocation_groups)],
    ['Sector size', bytes(xfs.sector_size_bytes)],
  ]} />;
  if (btrfs) return <Stack gap="xs">
    <Details rows={[
      ['Btrfs UUID', <Code>{btrfs.uuid}</Code>], ['Kernel device count', exactInteger(btrfs.device_count)],
      ['Sector size', bytes(btrfs.sector_size_bytes)], ['Node size', bytes(btrfs.node_size_bytes)],
      ['Subvolume ID', exactInteger(btrfs.subvolume_id)],
    ]} />
    <Text size="sm" c="dimmed">Capacity is shared across subvolumes. The device count does not report device health.</Text>
  </Stack>;
  if (mount.mergerfs_info) return <PoolDetails info={mount.mergerfs_info} />;
  const error = mount.xfs_geometry_error ?? mount.btrfs_info_error ?? mount.mergerfs_info_error;
  return <Alert color="yellow" title="Optional probe unavailable">
    {error ? `The server reported ${error}.` : 'The server returned no details for this observation.'} Capacity is reported separately.
  </Alert>;
}

const externalTargetStatus: Record<ExternalTarget['status'], string> = {
  mounted: 'Already mounted',
  occupied: 'Contains a mounted filesystem',
  protected: 'Protected by the daemon',
  missing_entry: 'No matching fstab entry',
  missing_directory: 'Mount directory does not exist',
  source_unavailable: 'Block device unavailable',
  unsupported: 'fstab entry or filesystem not supported',
  unavailable: 'Could not verify this target',
  ready: 'Available to mount',
};

function ExternalMountTargets({ targets, disabled, review }: {
  targets: ExternalTarget[];
  disabled: boolean;
  review: (action: Extract<ExternalAction, { kind: 'mount' }>) => void;
}) {
  const unmounted = targets.filter((target) => target.status !== 'mounted');
  return (
    <Paper withBorder p="md" radius="md" component="section" aria-labelledby="external-targets-title">
      <Stack gap="sm">
        <Group align="flex-start" gap="sm" wrap="nowrap">
          <ThemeIcon size="lg" variant="light" radius="md"><FolderOpen size={19} aria-hidden /></ThemeIcon>
          <div>
            <Title id="external-targets-title" order={2} size="h5">External mount points</Title>
            <Text size="sm" c="dimmed">Mount a device using its existing host fstab entry.</Text>
          </div>
        </Group>
        {unmounted.length ? (
          <Table.ScrollContainer minWidth={500}>
            <Table aria-label="External mount points" verticalSpacing="xs">
              <Table.Thead>
                <Table.Tr><Table.Th>Mount path</Table.Th><Table.Th>Source</Table.Th><Table.Th>Action</Table.Th></Table.Tr>
              </Table.Thead>
              <Table.Tbody>{unmounted.map((target) => {
                const revision = target.revision;
                const available = target.status === 'ready' && !!revision;
                return (
                  <Table.Tr key={target.mount_path}>
                    <Table.Td>
                      <Code style={dataText}>{target.mount_path}</Code>
                      {available ? <div><Badge size="xs" variant="light" color="teal" tt="none" mt={4}>Available to mount</Badge></div>
                        : <Text size="xs" c="dimmed" mt={4}>{externalTargetStatus[target.status === 'ready' ? 'unavailable' : target.status]}</Text>}
                    </Table.Td>
                    <Table.Td>
                      {target.source && <Code style={dataText}>{target.source}</Code>}
                      {target.fs_type && <Text size="xs" c="dimmed" mt={4}>{target.fs_type}{target.read_only == null ? '' : target.read_only ? ' · Read-only' : ' · Read and write'}</Text>}
                      {!target.source && !target.fs_type && <Text size="sm" c="dimmed">Unavailable</Text>}
                    </Table.Td>
                    <Table.Td>
                      {available && (
                        <Button variant="light" size="xs" leftSection={<Plug size={14} aria-hidden />} disabled={disabled}
                          aria-label={`Mount external filesystem at ${target.mount_path}`}
                          onClick={() => review({ kind: 'mount', target, revision })}>Mount</Button>
                      )}
                    </Table.Td>
                  </Table.Tr>
                );
              })}</Table.Tbody>
            </Table>
          </Table.ScrollContainer>
        ) : (
          <Text size="sm" c="dimmed">{targets.length
            ? 'All approved external targets are already mounted.'
            : <>No external targets are configured. Add an existing fstab mount path to <Code>external_fstab_mounts</Code> on the daemon.</>}</Text>
        )}
      </Stack>
    </Paper>
  );
}

function externalPath(action: ExternalAction) {
  return action.kind === 'mount' ? action.target.mount_path : action.mount.mount_path;
}

function ExternalMountReview({ action, current, checking, close, complete }: {
  action: ExternalAction;
  current: boolean;
  checking: boolean;
  close: () => void;
  complete: () => void;
}) {
  const { client, request } = useStorage();
  const mounting = action.kind === 'mount';
  const label = mounting ? 'Mount external filesystem' : 'Unmount external filesystem';
  const mutation = useStorageWrite((selection: ExternalAction) => selection.kind === 'mount'
    ? request(client.POST('/storage/external-mounts', {
      body: { mount_path: externalPath(selection), revision: selection.revision },
    }))
    : request(client.POST('/storage/external-mounts/unmount', {
      body: { mount_path: externalPath(selection), mount_id: selection.id },
    })));
  const source = mounting ? action.target.source : action.mount.device;
  const filesystem = mounting ? action.target.fs_type : action.mount.fs_type;
  const ActionIcon = mounting ? Plug : Unplug;
  return (
    <Dialog title={label} busy={mutation.isPending} close={close}>
      <Details rows={[
        ['Mount path', <Code>{externalPath(action)}</Code>],
        ['Source', source ? <Code>{source}</Code> : 'Unavailable'],
        ['Filesystem', filesystem ?? 'Unavailable'],
        ...(mounting && action.target.read_only != null
          ? [['Access', action.target.read_only ? 'Read-only' : 'Read and write'] as const] : []),
      ]} />
      <Text size="sm">
        {mounting
          ? <>Hivedenz will use the daemon’s current fstab settings for this device. The filesystem will remain external.</>
          : <>Close any files and stop any services using this path before unmounting. Busy filesystems are never forced.</>}
      </Text>
      <Text size="sm" c="dimmed">The mount directory and fstab entry will stay in place.</Text>
      {mutation.isError ? <ChangeError error={mutation.error} inspect="Close this review and refresh the mount list" />
        : !current && !checking && !mutation.isPending
          ? <Alert color="orange" role="status">The daemon could not confirm this target. Close this review, refresh the list, and select it again.</Alert> : null}
      <Group justify="flex-end">
        <Button data-autofocus variant="default" disabled={mutation.isPending} onClick={close}>{mutation.isError ? 'Close' : 'Cancel'}</Button>
        {!mutation.isError && <Button color={mounting ? undefined : 'orange'} leftSection={<ActionIcon size={16} aria-hidden />}
          loading={mutation.isPending} disabled={!current || checking}
          onClick={() => mutation.mutate(action, { onSuccess: complete })}>{label}</Button>}
      </Group>
    </Dialog>
  );
}

export function Mounts() {
  const [params, setParams] = useSearchParams();
  const device = params.get('device');
  const [dialog, setDialog] = useState<'mount' | 'unmount'>();
  const [unmountName, setUnmountName] = useState('');
  const [inspection, setInspection] = useState<ObservedMount>();
  const [externalAction, setExternalAction] = useState<ExternalAction>();
  const [completed, setCompleted] = useState<ExternalAction>();
  const [filter, setFilter] = useState('');
  const [manageable, setManageable] = useState(false);
  const mounts = useMounted({ include_external_mounts: true });
  const targets = mounts.data?.external_targets;
  const items = mounts.data?.items;
  const term = filter.trim().toLowerCase();
  const visible = items && (term || manageable ? items.filter((mount) =>
    (!manageable || !!mount.owned_name || externalUnmountId(mount) !== null) &&
    (!term || [mount.mount_path, mount.device, mount.fs_type, mount.owned_name].some((value) => value?.toLowerCase().includes(term))),
  ) : items);
  const externalDisabled = mounts.isFetching || mounts.isError;
  const externalCurrent = externalAction?.kind === 'mount'
    ? targets?.some((target) => target.mount_path === externalAction.target.mount_path && target.status === 'ready' && target.revision === externalAction.revision)
    : externalAction && items?.some((mount) => mount.mount_path === externalAction.mount.mount_path && externalUnmountId(mount) === externalAction.id);
  const closeMount = () => {
    setDialog(undefined);
    if (device) setParams({}, { replace: true });
  };
  return (
    <Stack>
      <Group justify="flex-end">
        <Button variant="default" leftSection={<Unplug size={16} aria-hidden />} onClick={() => { setUnmountName(''); setDialog('unmount'); }}>Unmount by name…</Button>
        <Button leftSection={<Plug size={16} aria-hidden />} onClick={() => setDialog('mount')}>Mount device…</Button>
      </Group>
      <QueryState pending={mounts.isPending} error={mounts.error} retry={() => void mounts.refetch()} />
      {completed && (
        <Alert role="status" color="green" icon={<CheckCircle2 size={18} aria-hidden />} withCloseButton closeButtonLabel="Dismiss mount confirmation"
          onClose={() => setCompleted(undefined)} title={completed.kind === 'mount' ? 'External filesystem mounted' : 'External filesystem unmounted'}>
          <Code>{externalPath(completed)}</Code>
        </Alert>
      )}
      {targets ? <ExternalMountTargets targets={targets} disabled={externalDisabled} review={setExternalAction} />
        : mounts.data && <Text size="sm" c="dimmed">External mount controls require a daemon that reports external mount points.</Text>}
      {items && visible && (
        <Stack component="section" aria-labelledby="mounted-filesystems-title" gap="sm">
          <Group justify="space-between" align="flex-start">
            <div>
              <Title id="mounted-filesystems-title" order={2} size="h5">Mounted filesystems</Title>
              <Text c="dimmed" size="sm" aria-live="polite">{visible.length === items.length
                ? `${items.length} ${items.length === 1 ? 'mount' : 'mounts'}`
                : `${visible.length} of ${items.length} mounts`}</Text>
            </div>
            <Group gap="sm">
              <Checkbox label="Can unmount" checked={manageable} onChange={(event) => setManageable(event.currentTarget.checked)} />
              <TextInput aria-label="Search mounts" placeholder="Search mounts" leftSection={<Search size={16} aria-hidden />}
                value={filter} onChange={(event) => setFilter(event.currentTarget.value)} />
            </Group>
          </Group>
          {items.length > 0 && !visible.length
            ? <Text size="sm" c="dimmed">No mounts match these filters. <Button variant="subtle" size="compact-sm" onClick={() => { setFilter(''); setManageable(false); }}>Clear filters</Button></Text>
            : <MountTable items={visible} inspect={setInspection} onUnmount={(name) => { setUnmountName(name); setDialog('unmount'); }}
                onExternalUnmount={targets ? setExternalAction : undefined} externalDisabled={externalDisabled} />}
        </Stack>
      )}
      {externalAction && (
        <ExternalMountReview action={externalAction} current={!!externalCurrent && !mounts.isError} checking={mounts.isFetching}
          close={() => setExternalAction(undefined)} complete={() => { setCompleted(externalAction); setExternalAction(undefined); }} />
      )}
      {inspection && <MountInspection mount={inspection} close={() => setInspection(undefined)} />}
      {dialog === 'mount' || device ? <MountDialog key={device ?? ''} initialDevice={device} close={closeMount} /> : null}
      {dialog === 'unmount' && <UnmountDialog initialName={unmountName} close={() => setDialog(undefined)} />}
    </Stack>
  );
}

function MountDialog({ initialDevice, close }: { initialDevice: string | null; close: () => void }) {
  const { client, request } = useStorage();
  const drives = useDrives();
  const partitions = usePartitions();
  const mounts = useMounted({ include_external_mounts: true });
  const types = useFilesystemTypes();
  const [device, setDevice] = useState(initialDevice);
  const [fs, setFs] = useState<string | null>(null);
  const [name, setName] = useState('');
  const [readOnly, setReadOnly] = useState(false);
  const [persistent, setPersistent] = useState(false);
  const [subvolume, setSubvolume] = useState('');
  const [review, setReview] = useState<{ body: MountRequest; path: string; image?: string }>();
  const partition = partitions.data?.items.find((item) => item.name === device);
  const source = partition ?? drives.data?.items.find((item) => item.name === device);
  const mountedPaths = useMemo(() => mountedDevicePaths(mounts.data?.items), [mounts.data?.items]);
  const mountsReady = mounts.isSuccess && !mounts.isFetching;
  const sourceMounted = !!source && mountedPaths.has(source.device_path);
  const emptyLoop = !!source && isEmptyLoopDevice(source);
  const canMount = mountsReady && !sourceMounted && !emptyLoop;
  const deviceOptions = [
    { group: 'Whole devices', items: [] as { value: string; label: string }[] },
    { group: 'Partitions', items: [] as { value: string; label: string }[] },
  ];
  if (mountsReady) {
    for (const [index, inventory] of [drives.data, partitions.data].entries()) {
      for (const item of inventory?.items ?? []) {
        if (namePattern.test(item.name) && !isEmptyLoopDevice(item) && !mountedPaths.has(item.device_path)) {
          deviceOptions[index].items.push({ value: item.name, label: item.device_path });
        }
      }
    }
  }
  const loopName = source ? partition?.parent_name ?? source.name : '';
  const isLoop = /^loop\d+$/.test(loopName);
  const loops = useQuery({
    queryKey: ['storage', 'loops'], enabled: isLoop,
    queryFn: ({ signal }) => request(client.GET('/storage/loops', { signal })),
  });
  const loop = isLoop ? loops.data?.items.find((item) => item.device_name === loopName) : undefined;
  const loopDisabled = loops.error instanceof ApiError && loops.error.code === 'loop_disabled';
  const canPersist = !isLoop || (!loop && (loopDisabled || Boolean(loops.data && !loops.isError)));
  const mustReadOnly = Boolean(source?.read_only || loop?.read_only);
  const allowlist = types.data?.mount_allowlist.filter((type) => type !== 'mergerfs');
  const subvolumeId = fs === 'btrfs' && subvolume ? positiveInteger(subvolume) : undefined;
  const body: MountRequest | null = canMount && source && namePattern.test(source.name) && fs && allowlist?.includes(fs) && namePattern.test(name) && subvolumeId !== null
    ? { device_name: source.name, name, fs_type: fs, read_only: readOnly || mustReadOnly,
      persistent: persistent && canPersist, ...(subvolumeId !== undefined && { subvolume_id: subvolumeId }) } : null;
  const mutation = useStorageWrite((payload: MountRequest) => request(client.POST('/storage/mounts', { body: payload })));

  return (
    <Dialog title="Mount a filesystem" busy={mutation.isPending} close={close}>
      {mutation.data ? <MountSuccess data={mutation.data} />
        : mutation.isError ? (
            <>
              <ChangeError error={mutation.error} inspect="Inspect the mount inventory and any saved startup entry" />
              <Group justify="flex-end">
                <Button variant="default" onClick={() => { mutation.reset(); setReview(undefined); }}>Back to mount options</Button>
              </Group>
            </>
          )
          : review ? (
            <>
              <Title order={3} size="h4">Check the mount request</Title>
              <Details rows={[
                ['Device', <Code>{review.path}</Code>],
                ...(review.image ? [['Observed loop image', <Code>{review.image}</Code>] as const] : []),
                ['Mount name', <Code>{review.body.name}</Code>], ['Filesystem', review.body.fs_type],
                ['Access', review.body.read_only ? 'Read-only' : 'Read and write'],
                ...(review.body.fs_type === 'btrfs' ? [['Btrfs subvolume', review.body.subvolume_id === undefined ? 'On-disk default' : exactInteger(review.body.subvolume_id)] as const] : []),
                ['After restart', review.body.persistent ? 'Request a persistent fstab entry' : 'Do not add a startup entry'],
              ]} />
              {review.image && <Text size="sm" c="dimmed">Loop device numbers can be reused. Verify the attachment before confirming.</Text>}
              {review.body.read_only && review.body.fs_type === 'xfs' && <Alert color="yellow">Read-only XFS can still replay its journal.</Alert>}
              {review.body.read_only && review.body.fs_type === 'btrfs' && <Text size="sm" c="dimmed">Read-only Btrfs skips log replay. Pending changes may not be visible.</Text>}
              <Alert color="yellow">Mounting and saving the startup entry are separate operations. Existing matching entries may be retained. Inspect runtime and fstab state before retrying any failure.</Alert>
              <QueryState pending={mounts.isFetching && !mutation.isPending} error={mounts.error} retry={() => void mounts.refetch()} />
              {sourceMounted && <Alert color="yellow">This device is now mounted. Go back to select another device.</Alert>}
              {emptyLoop && <Alert color="yellow">This loop device has no usable capacity. Attach an image in Disk Images before mounting it.</Alert>}
              <ReviewActions back={() => setReview(undefined)} confirm={() => mutation.mutate(review.body)}
                label="Mount filesystem" busy={mutation.isPending} disabled={!canMount || !source} />
            </>
          ) : (
            <>
              <QueryState pending={drives.isPending} error={drives.error} retry={() => void drives.refetch()} />
              <QueryState pending={partitions.isPending} error={partitions.error} retry={() => void partitions.refetch()} />
              <QueryState pending={mounts.isFetching} error={mounts.error} retry={() => void mounts.refetch()} />
              <QueryState pending={types.isPending} error={types.error} retry={() => void types.refetch()} />
              <Select label="Device or partition" placeholder="Select an unmounted device" searchable
                value={canMount ? device : null} disabled={!mountsReady}
                nothingFoundMessage="No matching unmounted devices"
                onChange={(value) => { setDevice(value); setPersistent(false); }} data={deviceOptions}
                error={sourceMounted ? 'This device is already mounted.'
                  : emptyLoop ? 'This loop device has no usable capacity. Attach an image in Disk Images.'
                  : device && drives.isSuccess && partitions.isSuccess && !source ? 'This device is no longer listed.' : undefined} />
              <TextInput label="Mount name" description={`A folder under the configured mount root. ${nameHint}`} value={name} maxLength={64}
                error={name && !namePattern.test(name) ? nameHint : undefined} onChange={(event) => setName(event.currentTarget.value)} />
              <Select label="Filesystem type" description="Only types allowed by the server are listed. The device must already have this filesystem."
                data={allowlist ?? []} value={fs} onChange={setFs} />
              {types.data && !allowlist?.length && <Alert color="yellow">The daemon does not allow any block filesystems to be mounted.</Alert>}
              <Stack gap={6}>
                <Text size="sm" fw={600}>Access mode</Text>
                <SegmentedControl value={readOnly || mustReadOnly ? 'ro' : 'rw'}
                  onChange={(value) => { if (!mustReadOnly) setReadOnly(value === 'ro'); }}
                  data={[
                    { value: 'ro', label: 'Read-only' },
                    { value: 'rw', label: 'Read & write', disabled: mustReadOnly },
                  ]} />
              </Stack>
              <Checkbox label="Mount automatically after restart" checked={persistent && canPersist} disabled={!canPersist}
                onChange={(event) => setPersistent(event.currentTarget.checked)} />
              {fs === 'xfs' && (readOnly || mustReadOnly) && <Text size="sm" c="dimmed">Read-only XFS can still replay its journal.</Text>}
              {fs === 'btrfs' && <Text size="sm" c="dimmed">Only verified standalone Btrfs filesystems can be mounted. Read-only mounts skip log replay.</Text>}
              {loop && <Text size="sm">Managed loop image: <Code>{loop.image}</Code>. Managed loops and their partitions cannot be persisted.</Text>}
              {isLoop && !loop && loops.isPending && <Text size="sm" c="dimmed">Checking whether the loop is managed…</Text>}
              {isLoop && !loopDisabled && loops.isError && <>
                <ErrorNotice error={loops.error} />
                <Text size="sm">Persistence is unavailable while the loop attachment cannot be verified.</Text>
              </>}
              {(fs === 'btrfs' || canPersist) && (
                <details>
                  <summary style={{ fontSize: '0.85rem' }}>Advanced options</summary>
                  <Stack gap="xs" mt="xs">
                    {fs === 'btrfs' && <TextInput label="Btrfs subvolume ID" inputMode="numeric" value={subvolume}
                      description={`Leave empty for the on-disk default, or enter 5 for the top level. Exact IDs up to ${maxIntegerText}.`}
                      error={subvolumeId === null ? 'Enter a positive whole number in range.' : undefined} onChange={(event) => setSubvolume(event.currentTarget.value)} />}
                    {canPersist && <Text size="xs" c="dimmed">A saved fstab entry uses the current device name, which can change after reboot.</Text>}
                  </Stack>
                </details>
              )}
              <Group justify="flex-end"><Button variant="default" onClick={close}>Cancel</Button>
                <Button disabled={!body} onClick={() => {
                  if (body && source) setReview({ body, path: source.device_path, image: loop?.image });
                }}>Review mount</Button>
              </Group>
            </>
          )}
    </Dialog>
  );
}

function MountSuccess({ data }: { data: operations['mountDevice']['responses'][201]['content']['application/json'] }) {
  return (
    <>
      <Alert color="green" title="Filesystem mounted"><Code>{data.mount_path}</Code></Alert>
      <Details rows={[
        ['Access', data.read_only ? 'Read-only' : 'Read and write'], ['After restart', data.persistent ? 'Saved in fstab' : 'No startup entry'],
      ]} />
      {data.persistent && <Text size="sm" c="dimmed">On systemd hosts, reload the systemd manager configuration after changing fstab.</Text>}
      {'mergerfs_info' in data && <PoolDetails info={data.mergerfs_info} />}
    </>
  );
}

function UnmountDialog({ initialName = '', close }: { initialName?: string; close: () => void }) {
  const { client, request } = useStorage();
  const [name, setName] = useState(initialName);
  const [remove, setRemove] = useState(false);
  const [review, setReview] = useState(false);
  const mutation = useStorageWrite((params: { name: string; remove: boolean }) => request(client.DELETE('/storage/mounts/{name}', {
    params: { path: { name: params.name }, query: { remove_persistent: params.remove } },
  })));
  return (
    <Dialog title="Unmount a filesystem" busy={mutation.isPending} close={close}>
      {mutation.isSuccess ? <Alert color="green" title="Unmount complete">The daemon reports the target unmounted or already absent.
        {remove && ' Inspect fstab to confirm the saved entry. On systemd hosts, reload the manager configuration after changing fstab.'}</Alert>
        : mutation.isError ? <ChangeError error={mutation.error} inspect="Inspect the mounted filesystem and its fstab entry" />
          : review ? (
            <>
              <Details rows={[
                ['Hivedenz mount name', <Code>{name}</Code>], ['Startup entry', remove ? 'Remove, if present and authorized' : 'Keep unchanged'],
              ]} />
              <Alert color="yellow">The daemon checks ownership and dependencies. Busy mounts are never forced. Pool branches and SnapRAID reservations can block unmounting; unmounting a pool leaves its branches mounted.</Alert>
              <ReviewActions back={() => setReview(false)} confirm={() => mutation.mutate({ name, remove })} label="Unmount filesystem" busy={mutation.isPending} />
            </>
          ) : (
            <>
              <TextInput label="Hivedenz mount name" description="Enter the name originally given to Hivedenz, not a path or a device name." value={name} maxLength={64}
                error={name && !namePattern.test(name) ? nameHint : undefined} onChange={(event) => setName(event.currentTarget.value)} />
              <Checkbox label="Remove the saved startup entry" checked={remove} onChange={(event) => setRemove(event.currentTarget.checked)} />
              <Group justify="flex-end"><Button variant="default" onClick={close}>Cancel</Button>
                <Button disabled={!namePattern.test(name)} onClick={() => setReview(true)}>Review unmount</Button>
              </Group>
            </>
          )}
    </Dialog>
  );
}

const modes: { value: BranchMode; label: string }[] = [
  { value: 'RW', label: 'RW — read and write' }, { value: 'RO', label: 'RO — read-only' },
  { value: 'NC', label: 'NC — no new files' },
];
const policies: { value: CreatePolicy; label: string }[] = [
  { value: 'ff', label: 'ff — first found' }, { value: 'mfs', label: 'mfs — most free space' },
  { value: 'epmfs', label: 'epmfs — most free space among existing paths' },
  { value: 'pfrd', label: 'pfrd — weighted by percentage free' }, { value: 'rand', label: 'rand — random' },
  { value: 'lfs', label: 'lfs — least free space' },
];

type DraftBranch = { key: number; id: string; mode: BranchMode };
type MountedBranch = Schemas['MergerfsMountedPoolRequest']['mounted_branches'][number];
type BranchCandidate = { value: string; label: string; path: string; readOnly: boolean };

function poolBranches(draft: DraftBranch[]): Branches | null {
  const ids = new Set<string>();
  for (const { id } of draft) {
    if (!namePattern.test(id) || ids.has(id)) return null;
    ids.add(id);
  }
  return draft.map(({ id, mode }) => ({ id, mode }));
}

function BranchEditor({ branches, setBranches, candidates }: {
  branches: DraftBranch[];
  setBranches: (branches: DraftBranch[]) => void;
  candidates?: BranchCandidate[];
}) {
  function update(index: number, patch: Partial<Pick<DraftBranch, 'id' | 'mode'>>) {
    setBranches(branches.map((item, i) => i === index ? { ...item, ...patch } : item));
  }
  function move(index: number, direction: -1 | 1) {
    const ordered = branches.slice();
    [ordered[index], ordered[index + direction]] = [ordered[index + direction], ordered[index]];
    setBranches(ordered);
  }
  return (
    <Stack gap="sm">
      <Text fw={600} size="sm">Ordered branches</Text>
      <Text size="sm" c="dimmed">{candidates
        ? 'Select the mounted filesystems in the order mergerfs should see them.'
        : 'Enter branch IDs provided by the administrator. Paths are not accepted here.'}</Text>
      {branches.map(({ key, id, mode }, index) => (
        <Paper withBorder p="sm" key={key}>
          <Stack gap="xs">
            <SimpleGrid cols={{ base: 1, sm: 2 }}>
              {candidates ? <Select label={`Branch ${index + 1} filesystem`} placeholder="Choose a mounted filesystem…" searchable
                data={candidates.filter((option) => !branches.some((other) => other.key !== key && other.id === option.value))}
                value={id || null}
                error={id && !candidates.some((option) => option.value === id) ? 'This mount changed. Select it again.' : undefined}
                onChange={(value) => {
                  const selected = candidates.find((option) => option.value === value);
                  update(index, { id: value ?? '', mode: selected?.readOnly ? 'RO' : mode });
                }} />
                : <TextInput label={`Branch ${index + 1} ID`} maxLength={64} value={id} onChange={(event) => update(index, { id: event.currentTarget.value })}
                  error={id && !namePattern.test(id) ? nameHint : id && branches.some((other) => other.key !== key && other.id === id) ? 'Use each branch ID only once.' : undefined} />}
              <Select label={`Branch ${index + 1} mode`}
                data={candidates?.some((option) => option.value === id && option.readOnly) ? modes.filter((option) => option.value === 'RO') : modes}
                value={mode} allowDeselect={false}
                onChange={(value) => { const selection = modes.find((option) => option.value === value); if (selection) update(index, { mode: selection.value }); }} />
            </SimpleGrid>
            <Group gap="xs">
              <Button size="xs" variant="default" disabled={index === 0} onClick={() => move(index, -1)} aria-label={`Move branch ${index + 1} up`}>Move up</Button>
              <Button size="xs" variant="default" disabled={index === branches.length - 1} onClick={() => move(index, 1)} aria-label={`Move branch ${index + 1} down`}>Move down</Button>
              <Button size="xs" variant="subtle" color="red" disabled={branches.length === 1} aria-label={`Remove branch ${index + 1}`}
                onClick={() => setBranches(branches.filter((other) => other.key !== key))}>Remove</Button>
            </Group>
          </Stack>
        </Paper>
      ))}
      <Group><Button variant="default" disabled={branches.length >= Math.min(16, candidates?.length ?? 16)} onClick={() => {
        const key = branches.reduce((max, branch) => Math.max(max, branch.key), 0) + 1;
        setBranches([...branches, { key, id: '', mode: 'RW' }]);
      }}>Add branch</Button>
        <Text size="sm" c="dimmed">Up to 16 distinct branches.</Text></Group>
    </Stack>
  );
}

function PoolDetails({ info }: { info: Schemas['MergerfsInfo'] }) {
  return (
    <Stack gap="xs">
      <Details rows={[
        ['Live create policy', <Code>{info.create_policy}</Code>],
      ]} />
      <Text fw={600} size="sm">Live branch order</Text>
      <Stack component="ol" gap="xs" my={0} pl="lg">
        {info.branches.map(({ path, mode, min_free_space: minFree }, index) => (
          <Text component="li" size="sm" style={dataText} key={`${path}:${index}`}>
            <Code>{path}</Code> ({mode}{minFree ? `, minimum free space: ${minFree}` : ''})
          </Text>
        ))}
      </Stack>
      <Text size="sm" c="dimmed">These resolved paths are for inspection. Use configured IDs when editing branches.</Text>
    </Stack>
  );
}

export function Pools() {
  const [dialog, setDialog] = useState<'create' | 'change'>();
  const [mountDialog, setMountDialog] = useState<'mount' | 'unmount'>();
  const [showSystem, setShowSystem] = useState(false);
  const [inspection, setInspection] = useState<ObservedMount>();
  const types = useFilesystemTypes();
  const mounts = useMounted();
  const mergerfs = types.data?.mergerfs;
  const configured = Boolean(mergerfs?.allowed && mergerfs.configured);
  const mounted = Boolean(mergerfs?.mounted_branches_allowed);
  const canCreate = Boolean((configured || mounted) && mergerfs?.helper_available && mergerfs.fuse_available);
  const allMounts = mounts.data?.items ?? [];
  const poolMounts = allMounts.filter((item) => item.fs_type === 'fuse.mergerfs');
  const otherMounts = allMounts.filter((item) => item.fs_type !== 'fuse.mergerfs' && (showSystem || !Object.hasOwn(pseudoFilesystems, item.fs_type)));

  return (
    <Stack gap="lg">
      <Stack gap="sm">
        <Group justify="space-between">
          <Title order={2} size="h3">Directory pools</Title>
          <Group gap="xs">
            <Button variant="default" onClick={() => setDialog('change')}>Change live setting…</Button>
            <Button onClick={() => setDialog('create')} disabled={!canCreate}>Create pool…</Button>
          </Group>
        </Group>
        <Text size="sm" c="dimmed">mergerfs combines mounted filesystems or configured folders. Pooling does not provide redundancy or backups.</Text>
        <QueryState pending={types.isPending} error={types.error} retry={() => void types.refetch()} />
        {mergerfs && !canCreate && <Alert color="yellow" title="Pool creation is unavailable">
          <ul style={{ margin: 0, paddingInlineStart: '1.25rem' }}>
            {!mounted && !configured && <li>The host policy disables mounted branch selection, and configured branches are unavailable.</li>}
            {!mergerfs.helper_available && <li>The configured helper is unavailable.</li>}
            {!mergerfs.fuse_available && <li>FUSE is unavailable.</li>}
          </ul>
        </Alert>}
        <QueryState pending={mounts.isPending} error={mounts.error} retry={() => void mounts.refetch()} />
        {mounts.data && <MountTable pools items={poolMounts} inspect={setInspection} />}
      </Stack>

      <Divider />

      <Stack gap="sm">
        <Group justify="space-between" wrap="wrap">
          <Group gap="md">
            <Title order={2} size="h3">Mounted filesystems</Title>
            <Checkbox label="Show system filesystems" checked={showSystem} onChange={(event) => setShowSystem(event.currentTarget.checked)} />
          </Group>
          <Group gap="xs">
            <Button variant="default" onClick={() => setMountDialog('unmount')}>Unmount by name…</Button>
            <Button onClick={() => setMountDialog('mount')}>Mount filesystem…</Button>
          </Group>
        </Group>
        {mounts.data && <MountTable items={otherMounts} inspect={setInspection} />}
        <Text size="sm" c="dimmed">Rows are observations, not ownership records. Only the daemon can verify ownership or whether a pool can be edited.</Text>
      </Stack>

      {inspection && <MountInspection mount={inspection} close={() => setInspection(undefined)} />}
      {dialog && <PoolDialog mode={dialog} mounted={mounted} configured={configured} close={() => setDialog(undefined)} />}
      {mountDialog === 'mount' && <MountDialog initialDevice={null} close={() => setMountDialog(undefined)} />}
      {mountDialog === 'unmount' && <UnmountDialog close={() => setMountDialog(undefined)} />}
    </Stack>
  );
}

function PoolDialog({ mode, mounted, configured, close }: {
  mode: 'create' | 'change';
  mounted: boolean;
  configured: boolean;
  close: () => void;
}) {
  const { client, request } = useStorage();
  const creation = mode === 'create';
  const [name, setName] = useState('');
  const [branches, setBranches] = useState<DraftBranch[]>([{ key: 0, id: '', mode: 'RW' }]);
  const [policy, setPolicy] = useState<CreatePolicy | null>(null);
  const [readOnly, setReadOnly] = useState(false);
  const [persistent, setPersistent] = useState(false);
  const [field, setField] = useState('create_policy');
  const [review, setReview] = useState(false);
  const [source, setSource] = useState(creation && mounted ? 'mounted' : 'configured');
  const useMountedBranches = creation && source === 'mounted';
  const observed = useMounted({ include_mergerfs_candidates: true }, useMountedBranches);
  const candidates = useMemo(() => (observed.data?.items ?? []).flatMap((item): BranchCandidate[] => {
    const candidate = item.mergerfs_candidate;
    if (!candidate) return [];
    return [{
      value: candidate.mount_ref,
      label: `${item.mount_path} (${item.fs_type}${candidate.read_only ? ', read-only' : ''})`,
      path: item.mount_path,
      readOnly: candidate.read_only,
    }];
  }), [observed.data]);
  const selected = useMountedBranches ? branches.flatMap(({ id, mode }): MountedBranch[] => {
    const candidate = candidates.find((item) => item.value === id);
    if (!candidate || (candidate.readOnly && mode !== 'RO')) return [];
    return [{ mount_path: candidate.path, mount_ref: id, mode }];
  }) : [];
  const ordered = useMountedBranches ? null : poolBranches(branches);
  const listed = useMountedBranches
    ? selected.map((branch) => ({ id: branch.mount_path, mode: branch.mode }))
    : ordered;
  const create = useStorageWrite((body: PoolRequest) => request(client.POST('/storage/mounts', { body })));
  const change = useStorageWrite((body: PoolPatch) => request(client.PATCH('/storage/mounts/{name}', { body, params: { path: { name } } })));
  const showBranches = creation || field === 'branches';
  const showPolicy = creation || field === 'create_policy';
  const branchesReady = useMountedBranches
    ? !observed.isError && selected.length === branches.length
    : ordered !== null;
  const ready = namePattern.test(name) && (!showBranches || branchesReady) && (creation || !showPolicy || policy !== null);
  const mutation = creation ? create : change;
  const title = creation ? 'Create a directory pool' : 'Change one live pool setting';
  function apply() {
    if (!ready) return;
    if (creation) {
      const options = { name, fs_type: 'mergerfs' as const, read_only: readOnly, ...(policy !== null && { create_policy: policy }) };
      if (useMountedBranches) create.mutate({ ...options, mounted_branches: selected, persistent: false });
      else if (ordered) create.mutate({ ...options, branches: ordered, persistent });
    } else if (field === 'branches' && ordered) change.mutate({ branches: ordered });
    else if (!creation && field === 'create_policy' && policy) change.mutate({ create_policy: policy });
  }

  return (
    <Dialog title={title} busy={mutation.isPending} close={close}>
      {create.data ? <MountSuccess data={create.data} />
        : change.data ? <><Alert color="green" title="Live setting updated">The following settings were read back from mergerfs. The saved startup entry was not changed.</Alert><PoolDetails info={change.data.mergerfs_info} /></>
          : mutation.isError ? <>
            <ChangeError error={mutation.error} inspect={creation ? 'Inspect the live pool and any fstab entry' : 'Inspect the live configuration'} />
            {useMountedBranches && create.error instanceof ApiError && create.error.code === 'mergerfs_branch_changed' &&
              <Button variant="default" onClick={() => {
                setReview(false);
                setBranches([{ key: 0, id: '', mode: 'RW' }]);
                create.reset();
                void observed.refetch();
              }}>Choose branches again</Button>}
          </>
            : review ? (
              <>
                <Details rows={[
                  ['Hivedenz mount name', <Code>{name}</Code>],
                  ...(showPolicy ? [['Create policy', policy ?? 'mergerfs default'] as const] : []),
                  ...(creation ? [
                    ['Access', readOnly ? 'Read-only' : 'Read and write'] as const,
                    ['After restart', !useMountedBranches && persistent ? 'Request a persistent fstab entry' : 'Runtime only'] as const,
                  ] : []),
                ]} />
                {showBranches && <Stack gap="xs"><Text fw={600} size="sm">Requested branch order</Text>
                  <Stack component="ol" gap="xs" my={0} pl="lg">{listed?.map((branch) => <Text component="li" size="sm" key={branch.id}><Code>{branch.id}</Code> ({branch.mode})</Text>)}</Stack>
                </Stack>}
                {useMountedBranches && !branchesReady && <Alert color="yellow">The mounted filesystems could not be verified. Go back and review the selection.</Alert>}
                <Alert color="yellow">{creation
                  ? useMountedBranches
                    ? 'This pool will not be added to startup. If a selected mount changes before creation, review the branches again.'
                    : 'Only boot-stable branches can be persisted. The pool mount and startup entry are separate operations.'
                  : `${field === 'branches' ? 'This replaces the entire ordered branch list. ' : ''}The daemon verifies ownership and write access. This only changes the live pool; any saved startup configuration still applies on remount.`}</Alert>
                <ReviewActions back={() => setReview(false)} confirm={apply} label={creation ? 'Create pool' : 'Apply live setting'} busy={mutation.isPending} disabled={!ready} />
              </>
            ) : (
              <>
                <TextInput label="Hivedenz mount name" value={name} maxLength={64} onChange={(event) => setName(event.currentTarget.value)}
                  description={creation ? nameHint : 'Enter the name originally given to Hivedenz. Do not copy a path from the inventory.'}
                  error={name && !namePattern.test(name) ? nameHint : undefined} />
                {!creation && <Radio.Group label="Setting to change" value={field} onChange={setField}>
                  <Group mt="xs"><Radio value="create_policy" label="Create policy" /><Radio value="branches" label="Replace ordered branches" /></Group>
                </Radio.Group>}
                {creation && mounted && configured && <Radio.Group label="Branch source" value={source} onChange={(next) => {
                  setSource(next);
                  setBranches([{ key: 0, id: '', mode: 'RW' }]);
                }}>
                  <Group mt="xs"><Radio value="mounted" label="Mounted filesystems" /><Radio value="configured" label="Configured branch IDs" /></Group>
                </Radio.Group>}
                {useMountedBranches && <>
                  <QueryState pending={observed.isPending} error={observed.error} retry={() => void observed.refetch()} />
                  {observed.isSuccess && !candidates.length && <Alert color="yellow" title="No eligible mounts">
                    Mount an eligible ext4 or XFS filesystem, then refresh. System mounts, aliases and mounts containing other mounts are excluded.
                  </Alert>}
                  <Group><Button variant="default" size="xs" loading={observed.isFetching}
                    onClick={() => void observed.refetch()}>Refresh mounted filesystems</Button></Group>
                </>}
                {showBranches && (!useMountedBranches || candidates.length > 0) &&
                  <BranchEditor branches={branches} setBranches={setBranches} candidates={useMountedBranches ? candidates : undefined} />}
                {showPolicy && <Select label="Create policy" placeholder={creation ? 'Use mergerfs default' : 'Choose a policy'} data={policies}
                  value={policy} clearable={creation} onChange={(value) => setPolicy(policies.find((option) => option.value === value)?.value ?? null)} />}
                {creation && <>
                  <Checkbox label="Mount read-only" checked={readOnly} onChange={(event) => setReadOnly(event.currentTarget.checked)} />
                  {useMountedBranches
                    ? <Text size="sm" c="dimmed">Runtime only. Pools created from mounted filesystems do not get a startup entry.</Text>
                    : <Checkbox label="Mount automatically after restart" description="Only verified boot-stable branch configurations are eligible."
                      checked={persistent} onChange={(event) => setPersistent(event.currentTarget.checked)} />}
                </>}
                <Group justify="flex-end"><Button variant="default" onClick={close}>Cancel</Button>
                  <Button disabled={!ready} onClick={() => setReview(true)}>{creation ? 'Review pool' : 'Review live change'}</Button>
                </Group>
              </>
            )}
    </Dialog>
  );
}
