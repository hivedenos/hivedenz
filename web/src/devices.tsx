import {
  Alert, Badge, Button, Checkbox, Code, Divider, Group, Modal, NavLink, Paper, Radio,
  ScrollArea, SegmentedControl, Select, SimpleGrid, Stack, Table, Text, TextInput, Title,
} from '@mantine/core';
import { useMutation, useQuery } from '@tanstack/react-query';
import { Fragment, useEffect, useRef, useState, type ReactNode } from 'react';
import { Link, useSearchParams } from 'react-router-dom';
import { HardDrive, Search } from 'lucide-react';
import { pseudoFilesystems } from './alerts';
import { ApiError, useStorage } from './api';
import type { components, operations } from './schema';
import {
  useDrives, useFilesystemTypes, useMounted, usePartitions, useStorageWrite,
  type MountQuery, type ObservedMount,
} from './storage-queries';
import { bytes, ErrorNotice, namePattern, QueryState } from './ui';
import { PrepareDriveWizard } from './wizard';

type Schemas = components['schemas'];
type PartitionRequest = operations['previewPartitionEdit']['requestBody']['content']['application/json'];
type PartitionPreview = operations['previewPartitionEdit']['responses'][200]['content']['application/json'];
type MountRequest = Schemas['BlockMountRequest'];
type PoolRequest = Schemas['MergerfsMountRequest'];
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

function MountTable({ items, pools, inspect, onUnmount }: { items: ObservedMount[]; pools?: boolean; inspect: (mount: ObservedMount) => void; onUnmount?: (name: string) => void }) {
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
          return (
            <Table.Tr key={`${key}:${occurrence}`}>
              <Table.Td>
                <Code style={dataText}>{mount.mount_path}</Code>
                {mount.owned_name
                  ? <Text size="xs" c="dimmed">Owned: <Code>{mount.owned_name}</Code></Text>
                  : <Text size="xs" c="dimmed">Not owned by this daemon</Text>}
              </Table.Td>
              <Table.Td>{mount.fs_type}<Text size="xs" c="dimmed" style={dataText}>{mount.device}</Text></Table.Td>
              <Table.Td ta="right">{mount.capacity ? bytes(mount.capacity.available_bytes) : 'Unavailable'}
                {mount.capacity && <Text size="xs" c="dimmed">{bytes(mount.capacity.total_bytes)} total</Text>}
              </Table.Td>
              <Table.Td>
                <Group gap="xs" wrap="nowrap">
                  <Button variant="default" size="xs" onClick={() => inspect(mount)} aria-label={`Inspect ${mount.mount_path}`}>Inspect</Button>
                  {mount.owned_name && onUnmount && (
                    <Button variant="light" color="orange" size="xs" onClick={() => onUnmount(mount.owned_name!)} aria-label={`Unmount ${mount.owned_name}`}>Unmount</Button>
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
        ['Ownership', mount.owned_name ? <>Owned (<Code>{mount.owned_name}</Code>)</> : 'Not owned by this daemon session — unmount on host'],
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

export function Mounts() {
  const [params, setParams] = useSearchParams();
  const device = params.get('device');
  const [dialog, setDialog] = useState<'mount' | 'unmount'>();
  const [unmountName, setUnmountName] = useState('');
  const [inspection, setInspection] = useState<ObservedMount>();
  const mounts = useMounted();
  const closeMount = () => {
    setDialog(undefined);
    if (device) setParams({}, { replace: true });
  };
  return (
    <Stack>
      <Group justify="space-between">
        <Text size="sm" c="dimmed">{mounts.data ? `${mounts.data.items.length} observed mounts` : 'Mount namespace inventory'}</Text>
        <Group gap="xs">
          <Button variant="default" onClick={() => { setUnmountName(''); setDialog('unmount'); }}>Unmount by name…</Button>
          <Button onClick={() => setDialog('mount')}>Mount filesystem…</Button>
        </Group>
      </Group>
      <QueryState pending={mounts.isPending} error={mounts.error} retry={() => void mounts.refetch()} />
      {mounts.data && <MountTable items={mounts.data.items} inspect={setInspection} onUnmount={(name) => { setUnmountName(name); setDialog('unmount'); }} />}
      <Text size="sm" c="dimmed">Owned mounts can be unmounted directly. Loop mounts created by Hivedenz are adopted across daemon restarts when their runtime state matches; other prior mounts must be unmounted on the host.</Text>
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
  const types = useFilesystemTypes();
  const [device, setDevice] = useState(initialDevice);
  const [fs, setFs] = useState<string | null>(null);
  const [name, setName] = useState('');
  const [readOnly, setReadOnly] = useState(true);
  const [persistent, setPersistent] = useState(false);
  const [subvolume, setSubvolume] = useState('');
  const [review, setReview] = useState<{ body: MountRequest; path: string; image?: string }>();
  const partition = partitions.data?.items.find((item) => item.name === device);
  const source = partition ?? drives.data?.items.find((item) => item.name === device);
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
  const body: MountRequest | null = source && namePattern.test(source.name) && fs && allowlist?.includes(fs) && namePattern.test(name) && subvolumeId !== null
    ? { device_name: source.name, name, fs_type: fs, read_only: readOnly || mustReadOnly,
      persistent: persistent && canPersist, ...(subvolumeId !== undefined && { subvolume_id: subvolumeId }) } : null;
  const mutation = useStorageWrite((payload: MountRequest) => request(client.POST('/storage/mounts', { body: payload })));

  return (
    <Dialog title="Mount a filesystem" busy={mutation.isPending} close={close}>
      {mutation.data ? <MountSuccess data={mutation.data} />
        : mutation.isError ? <ChangeError error={mutation.error} inspect="Inspect the mount inventory and any saved startup entry" />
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
              <ReviewActions back={() => setReview(undefined)} confirm={() => mutation.mutate(review.body)} label="Mount filesystem" busy={mutation.isPending} />
            </>
          ) : (
            <>
              <QueryState pending={drives.isPending} error={drives.error} retry={() => void drives.refetch()} />
              <QueryState pending={partitions.isPending} error={partitions.error} retry={() => void partitions.refetch()} />
              <QueryState pending={types.isPending} error={types.error} retry={() => void types.refetch()} />
              <Select label="Device or partition" placeholder="Select from the inventory" searchable value={device}
                onChange={(value) => { setDevice(value); setPersistent(false); }} data={[
                  { group: 'Whole devices', items: drives.data?.items.filter((item) => namePattern.test(item.name)).map((item) => ({ value: item.name, label: item.device_path })) ?? [] },
                  { group: 'Partitions', items: partitions.data?.items.filter((item) => namePattern.test(item.name)).map((item) => ({ value: item.name, label: item.device_path })) ?? [] },
                ]} error={device && drives.isSuccess && partitions.isSuccess && !source ? 'This device is no longer listed.' : undefined} />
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

function poolBranches(draft: DraftBranch[]): Branches | null {
  const ids = new Set<string>();
  for (const { id } of draft) {
    if (!namePattern.test(id) || ids.has(id)) return null;
    ids.add(id);
  }
  return draft.map(({ id, mode }) => ({ id, mode }));
}

function BranchEditor({ branches, setBranches }: { branches: DraftBranch[]; setBranches: (branches: DraftBranch[]) => void }) {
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
      <Text size="sm" c="dimmed">Enter branch IDs provided by the administrator. The API does not list configured IDs and does not accept paths.</Text>
      {branches.map(({ key, id, mode }, index) => (
        <Paper withBorder p="sm" key={key}>
          <Stack gap="xs">
            <SimpleGrid cols={{ base: 1, sm: 2 }}>
              <TextInput label={`Branch ${index + 1} ID`} maxLength={64} value={id} onChange={(event) => update(index, { id: event.currentTarget.value })}
                error={id && !namePattern.test(id) ? nameHint : id && branches.some((other) => other.key !== key && other.id === id) ? 'Use each branch ID only once.' : undefined} />
              <Select label={`Branch ${index + 1} mode`} data={modes} value={mode} allowDeselect={false}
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
      <Group><Button variant="default" disabled={branches.length >= 16} onClick={() => {
        const key = branches.reduce((max, branch) => Math.max(max, branch.key), 0) + 1;
        setBranches([...branches, { key, id: '', mode: 'RW' }]);
      }}>Add branch</Button>
        <Text size="sm" c="dimmed">Up to 16 unique branch IDs.</Text></Group>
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
  const canCreate = Boolean(mergerfs?.allowed && mergerfs.configured && mergerfs.helper_available && mergerfs.fuse_available);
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
        <Text size="sm" c="dimmed">mergerfs combines configured folders. Pooling does not provide redundancy or backups.</Text>
        <QueryState pending={types.isPending} error={types.error} retry={() => void types.refetch()} />
        {mergerfs && !canCreate && <Alert color="yellow" title="Pool creation is unavailable">
          <ul style={{ margin: 0, paddingInlineStart: '1.25rem' }}>
            {!mergerfs.allowed && <li>The daemon’s mount allowlist does not include mergerfs.</li>}
            {!mergerfs.configured && <li>An administrator must configure a helper and branch IDs.</li>}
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
      {dialog && <PoolDialog mode={dialog} close={() => setDialog(undefined)} />}
      {mountDialog === 'mount' && <MountDialog initialDevice={null} close={() => setMountDialog(undefined)} />}
      {mountDialog === 'unmount' && <UnmountDialog close={() => setMountDialog(undefined)} />}
    </Stack>
  );
}

function PoolDialog({ mode, close }: { mode: 'create' | 'change'; close: () => void }) {
  const { client, request } = useStorage();
  const creation = mode === 'create';
  const [name, setName] = useState('');
  const [branches, setBranches] = useState<DraftBranch[]>([{ key: 0, id: '', mode: 'RW' }]);
  const [policy, setPolicy] = useState<CreatePolicy | null>(null);
  const [readOnly, setReadOnly] = useState(true);
  const [persistent, setPersistent] = useState(false);
  const [field, setField] = useState('create_policy');
  const [review, setReview] = useState(false);
  const ordered = poolBranches(branches);
  const create = useStorageWrite((body: PoolRequest) => request(client.POST('/storage/mounts', { body })));
  const change = useStorageWrite((body: PoolPatch) => request(client.PATCH('/storage/mounts/{name}', { body, params: { path: { name } } })));
  const showBranches = creation || field === 'branches';
  const showPolicy = creation || field === 'create_policy';
  const ready = namePattern.test(name) && (!showBranches || ordered !== null) && (creation || !showPolicy || policy !== null);
  const mutation = creation ? create : change;
  const title = creation ? 'Create a directory pool' : 'Change one live pool setting';
  function apply() {
    if (!ready) return;
    if (creation && ordered) create.mutate({ name, fs_type: 'mergerfs', branches: ordered, read_only: readOnly, persistent,
      ...(policy !== null && { create_policy: policy }) });
    else if (!creation && field === 'branches' && ordered) change.mutate({ branches: ordered });
    else if (!creation && field === 'create_policy' && policy) change.mutate({ create_policy: policy });
  }

  return (
    <Dialog title={title} busy={mutation.isPending} close={close}>
      {create.data ? <MountSuccess data={create.data} />
        : change.data ? <><Alert color="green" title="Live setting updated">The following settings were read back from mergerfs. The saved startup entry was not changed.</Alert><PoolDetails info={change.data.mergerfs_info} /></>
          : mutation.isError ? <ChangeError error={mutation.error} inspect={creation ? 'Inspect the live pool and any fstab entry' : 'Inspect the live configuration'} />
            : review ? (
              <>
                <Details rows={[
                  ['Hivedenz mount name', <Code>{name}</Code>],
                  ...(showPolicy ? [['Create policy', policy ?? 'mergerfs default'] as const] : []),
                  ...(creation ? [
                    ['Access', readOnly ? 'Read-only' : 'Read and write'] as const,
                    ['After restart', persistent ? 'Request a persistent fstab entry' : 'Do not add a startup entry'] as const,
                  ] : []),
                ]} />
                {showBranches && <Stack gap="xs"><Text fw={600} size="sm">Requested branch order</Text>
                  <Stack component="ol" gap="xs" my={0} pl="lg">{ordered?.map((branch) => <Text component="li" size="sm" key={branch.id}><Code>{branch.id}</Code> ({branch.mode})</Text>)}</Stack>
                </Stack>}
                <Alert color="yellow">{creation
                  ? 'Only boot-stable branches can be persisted. The pool mount and startup entry are separate operations.'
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
                {showBranches && <BranchEditor branches={branches} setBranches={setBranches} />}
                {showPolicy && <Select label="Create policy" placeholder={creation ? 'Use mergerfs default' : 'Choose a policy'} data={policies}
                  value={policy} clearable={creation} onChange={(value) => setPolicy(policies.find((option) => option.value === value)?.value ?? null)} />}
                {creation && <>
                  <Checkbox label="Mount read-only" checked={readOnly} onChange={(event) => setReadOnly(event.currentTarget.checked)} />
                  <Checkbox label="Mount automatically after restart" description="Only verified boot-stable branch configurations are eligible."
                    checked={persistent} onChange={(event) => setPersistent(event.currentTarget.checked)} />
                </>}
                <Group justify="flex-end"><Button variant="default" onClick={close}>Cancel</Button>
                  <Button disabled={!ready} onClick={() => setReview(true)}>{creation ? 'Review pool' : 'Review live change'}</Button>
                </Group>
              </>
            )}
    </Dialog>
  );
}
