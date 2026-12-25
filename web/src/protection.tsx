import { useEffect, useRef, useState, type ReactNode } from 'react';
import {
  Alert, Badge, Button, Checkbox, Code, Group, Modal, MultiSelect, NativeSelect,
  NumberInput, Paper, Progress, SimpleGrid, Stack, Stepper, Table, Tabs, Text, Textarea, TextInput, Title,
} from '@mantine/core';
import { useIsMutating, useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { Link, useSearchParams } from 'react-router-dom';
import type { RequestBodyOption } from 'openapi-fetch';
import { ApiError, useStorage, type StorageSession } from './api';
import type { components, operations } from './schema';
import { SnapraidMountInventory, SnapraidSetup, type RegisteredDefinition } from './snapraid-setup';
import { bytes, ErrorNotice, QueryState } from './ui';

type Schema = components['schemas'];
type ResponseBody<T extends keyof operations> = operations[T]['responses'] extends { 200: { content: { 'application/json': infer R } } } ? R : never;
type Slot = ResponseBody<'listSnapraidSlots'>['items'][number];
type Target = ResponseBody<'listSnapraidTargets'>['items'][number];
type Config = ResponseBody<'getSnapraidConfig'>;
type Detail = ResponseBody<'getSnapraidArray'>;
type Tasks = ResponseBody<'listSnapraidTasks'>;
type Settings = Schema['SnapraidSettings'];
type SettingsPatch = Schema['SnapraidSettingsPatch'];
type Stage = Schema['SnapraidStage'];
type Proposal = RequestBodyOption<operations['previewSnapraidChange']>['body'];
type Change = Schema['SnapraidChange'];
type Sections = Omit<NonNullable<Proposal['definition']>, 'unknown_directives'>;
type Definition = Schema['SnapraidOptionalDefinition'];
type Job = Schema['SnapraidJob'];
type JobName = Job['operation'];
type Operation = Job | { operation: 'settings'; settings: SettingsPatch };
type TopologyReview = ResponseBody<'previewSnapraidChange'>;
type OperationReview = ResponseBody<'previewSnapraidOperation'>;
type Draft = { kind: 'topology'; body: Proposal } | { kind: 'operation'; body: Operation };
type Review = { expires: number } & (
  | { kind: 'topology'; body: Proposal; preview: TopologyReview; config: Config | null; change: Change | null }
  | { kind: 'operation'; body: Operation; preview: OperationReview }
);
type Action = { preview: Draft } | { apply: Review } | { run: Job };

const stageLabel: Record<Stage, string> = {
  active: 'Active', external: 'Externally managed', archived: 'Archived',
  applying: 'Applying configuration', needs_replacement: 'Format the reserved replacement',
  needs_mount: 'Verify the mounted replacement', needs_diff: 'Run a difference scan',
  needs_sync: 'Synchronize parity', needs_check: 'Check the array', needs_fix: 'Run a scoped repair',
  needs_acceptance: 'Finish recovery', verifying: 'Verify the daemon result',
  reconciliation_required: 'Reconciliation required',
};
const stageInstructions: Partial<Record<Stage, string>> = {
  needs_replacement: 'Format only the reserved ext4 replacement with the preserved UUID. Keep the failed disk disconnected.',
  needs_mount: 'Mount the replacement read-write as ext4 at the original location. Recreate the required empty directories, wait for the UUID link, and keep the pool and sharing offline.',
  needs_diff: 'Compare the files with the last parity baseline before approving any parity writes.',
  needs_check: 'Review checksum verification separately from any parity update.',
  needs_fix: 'Repair only the recorded member. Keep other writers stopped. This does not synchronize parity.',
  needs_acceptance: 'Verify recovered files independently after the check. Keep sharing, the pool and other writers stopped.',
  needs_sync: 'Review actual differences and recovery results first. Sync can replace the previous recovery baseline.',
  verifying: 'Inspect the recorded daemon task, including its exit status. Once it finishes, request a fresh stage preview. Polling does not advance this change.',
  reconciliation_required: 'Keep writers stopped. Inspect the active configuration, daemon binding, task history and disk identities before further changes. Do not blindly roll back after a possible parity or content write.',
  applying: 'The service has not reached a verified stage. Refresh the journal; do not replay the change.',
};
const actionLabel: Record<Proposal['action'], string> = {
  create: 'Create an array', adopt: 'Adopt an external array', edit: 'Edit the array definition',
  replace: 'Replace a healthy member', retire: 'Retire a member', recover: 'Recover a failed member',
  finish_recovery: 'Finish recovery', release: 'Release array ownership', delete: 'Archive the array',
  restore: 'Restore the archived configuration', rollback: 'Roll back the configuration', confirm: 'Approve the next stage',
};
const actionHint: Partial<Record<Proposal['action'], string>> = {
  create: 'Use an inactive slot. Existing parity or content is never overwritten. Initial sync requires a separate approval.',
  adopt: 'Record ownership and back up the existing supported definition without rewriting it.',
  edit: 'Each edited section replaces that section in full. Adding parity requires fresh metadata; review the resulting differences before approving sync.',
  replace: 'Prepare and verify a mounted copy. Use recovery instead if the original member has failed.',
  retire: 'For data, evacuate the original mounted target and relocate its content copies first. For parity, only the highest level can be retired.',
  recover: 'Pause sharing and other clients. For UUID-preserving recovery, first provision the replacement identity in the server configuration and quarantine the failed disk. Daemon 2.2 cannot repair a member if its recorded UUID changes.',
  release: 'This relinquishes management without stopping the array or changing parity.',
  delete: 'Stop the daemon and archive its configuration. Data, parity, content and disk reservations remain.',
  restore: 'Restore the last archived file on an inactive slot. This does not restore data or prior parity.',
  rollback: 'Restore an exact saved configuration revision. This does not restore data or prior parity.',
};
const jobLabel: Record<JobName | 'settings', string> = {
  diff: 'Check changes (diff)', check: 'Verify files (check)', refresh: 'Refresh report', sync: 'Update parity (sync)',
  scrub: 'Scrub array (scrub)', maintenance: 'Run maintenance', undelete: 'Restore deleted files (undelete)',
  heal: 'Repair silent corruption (heal)', settings: 'Change maintenance settings',
};
const jobHint: Record<JobName, string> = {
  diff: 'Compare against the last parity baseline without updating it.',
  check: 'Verify files without repairing them.',
  refresh: 'Reread content and generate a report. Disks may wake.',
  sync: 'Requires the latest task to be a successful diff recorded within 120 seconds, passing health and enabled thresholds. This replaces the parity baseline.',
  scrub: 'Read blocks and update metadata using the engine’s direct scrub defaults.',
  maintenance: 'Update parity with both deletion and update thresholds. May also scrub and run configured finalizers.',
  undelete: 'Restore deleted files on the selected data members. Disable automatic maintenance and stop independent writers and schedulers first.',
  heal: 'Repair reported silent corruption across the entire array and scrub affected blocks. Disable automatic maintenance and stop independent writers and schedulers first.',
};
const readOnlyOps = ['diff', 'check', 'refresh'] as const;
const writeOps = ['sync', 'scrub', 'maintenance', 'undelete', 'heal'] as const;
const settingFields = [
  { key: 'sync_threshold_deletes', label: 'Deletion threshold', min: 1, max: 10000, scale: 0, placeholder: '100', hint: 'Abort sync if more than this many files are deleted (1–10000).' },
  { key: 'sync_threshold_updates', label: 'Update threshold', min: 1, max: 10000, scale: 0, placeholder: '100', hint: 'Abort sync if more than this many files are updated (1–10000).' },
  { key: 'scrub_percentage', label: 'Scrub percentage', min: 0, max: 100, scale: 2, placeholder: '8', hint: 'Percentage of the array to scrub during maintenance (0–100).' },
  { key: 'scrub_older_than', label: 'Scrub blocks older than (days)', min: 0, max: 1000, scale: 0, placeholder: '10', hint: 'Minimum block age in days before re-scrubbing (0–1000).' },
] as const;
const sectionNames = { data: 'Data members', parity: 'Parity levels', content: 'Content copies', rules: 'File rules', options: 'Engine options' } as const;
const sectionKeys = ['data', 'parity', 'content', 'rules', 'options'] as const;
const baseKey = ['storage', 'snapraid'] as const;
const emptyDefinition: Required<Sections> = {
  data: [{ name: 'd1', target_id: '' }], parity: [{ level: 1, targets: [], z_parity: false }],
  content: [], rules: [], options: { snapshot: false, nohidden: false },
};

function nextDataMemberName(existing: { name: string }[]) {
  const used = new Set(existing.map((item) => item.name.trim()));
  let index = 1;
  while (used.has(`d${index}`)) index++;
  return `d${index}`;
}
const stable = (stage: Stage) => stage === 'active' || stage === 'external' || stage === 'archived';
const terms = (input: string) => input.split(/\r?\n/).map((line) => line.trim()).filter(Boolean);
const daemonTime = (time?: string) => time ? `${time.replace('T', ' ')} (daemon time)` : '—';
const observedTime = (time: number) => new Date(time * 1000).toLocaleString();
const healthLabel = (health?: string | null) => health === 'passed' ? 'Health checks passed' : health === 'corrupt' ? 'Silent corruption reported' : health || 'Unknown';
const parityName = (level: number, z: boolean) => z ? 'z-parity' : level === 1 ? 'parity' : `${level}-parity`;

function Panel({ title, children }: { title: string; children: ReactNode }) {
  return <Paper withBorder p="lg" radius="md"><Stack gap="sm"><Title order={2} size="h4">{title}</Title>{children}</Stack></Paper>;
}

function Facts({ rows }: { rows: [string, ReactNode][] }) {
  return <Table variant="vertical" withRowBorders={false} style={{ overflowWrap: 'anywhere' }}><Table.Tbody>
    {rows.map(([label, value]) => <Table.Tr key={label}>
      <Table.Th scope="row" w="34%">{label}</Table.Th><Table.Td>{value ?? '—'}</Table.Td>
    </Table.Tr>)}
  </Table.Tbody></Table>;
}

function Raw({ title, value }: { title: string; value: unknown }) {
  return <details><summary>{title}</summary><Code block mt="xs" style={{ whiteSpace: 'pre-wrap', overflowWrap: 'anywhere' }}>{JSON.stringify(value, null, 2)}</Code></details>;
}

function readConfig({ client, request }: StorageSession, id: string, signal?: AbortSignal): Promise<Config | null> {
  return request(client.GET('/storage/snapraid/arrays/{id}/config', { params: { path: { id } }, signal }))
    .catch((error: unknown) => {
      if (error instanceof ApiError && error.code === 'snapraid_not_found') return null;
      throw error;
    });
}

function readChange({ client, request }: StorageSession, change_id: string, signal?: AbortSignal) {
  return request(client.GET('/storage/snapraid/changes/{change_id}', { params: { path: { change_id } }, signal }));
}

async function topologySnapshot(storage: StorageSession, body: Proposal) {
  const [config, change] = await Promise.all([
    readConfig(storage, body.id), body.change_id ? readChange(storage, body.change_id) : null,
  ]);
  if (body.change_id && (!change || change.id !== body.id || config?.change_id !== body.change_id || config.stage !== change.stage)) {
    throw new Error('The active lifecycle stage changed. Refresh the journal and choose a new preview.');
  }
  return { config, change };
}

function sameConfig(before: Config | null, current: Config | null) {
  return before?.revision === current?.revision && before?.stage === current?.stage &&
    before?.change_id === current?.change_id && before?.managed === current?.managed &&
    before?.previous_revision === current?.previous_revision && before?.drift === current?.drift;
}

function sameStage(before: Change | null, current: Change | null) {
  return before?.change_id === current?.change_id && before?.stage === current?.stage &&
    before?.revision === current?.revision && before?.next === current?.next && before?.task === current?.task;
}

async function applyTopology(storage: StorageSession, review: Extract<Review, { kind: 'topology' }>) {
  const { client, request } = storage;
  const { body, preview } = review;
  const { config, change } = await topologySnapshot(storage, body);
  if (!sameConfig(review.config, config) || !sameStage(review.change, change) || Date.now() >= review.expires) {
    throw new Error('The revision, lifecycle stage or approval window changed. Request and review a fresh preview.');
  }
  const confirmation = { 'X-Confirmation-Token': preview.token };
  const absent = { ...confirmation, 'If-None-Match': '*' as const };
  const match = { ...confirmation, 'If-Match': `"${preview.revision}"` };
  const path = { id: body.id };
  switch (body.action) {
    case 'create': return request(client.POST('/storage/snapraid/arrays', { body, params: { header: absent } }));
    case 'edit': return body.patch
      ? request(client.PATCH('/storage/snapraid/arrays/{id}', { body, params: { path, header: match } }))
      : request(client.PUT('/storage/snapraid/arrays/{id}', { body, params: { path, header: match } }));
    case 'delete': return request(client.DELETE('/storage/snapraid/arrays/{id}', { body, params: { path, header: match } }));
    case 'confirm': {
      if (!change) throw new Error('There is no active journal change to confirm.');
      return request(client.POST('/storage/snapraid/changes/{change_id}/confirm', {
        body, params: { path: { change_id: change.change_id }, header: match },
      }));
    }
    default: return request(client.POST('/storage/snapraid/arrays/{id}/changes', {
      body, params: { path, header: body.action === 'restore' ? absent : match },
    }));
  }
}

function DefinitionView({ value }: { value?: Definition }) {
  if (!value) return <Text size="sm" c="dimmed">No active definition.</Text>;
  return <Stack gap="xs">
    <Facts rows={[
      ['Data', value.data?.map((row) => `${row.name} → ${row.target_id}`).join(', ') || 'None'],
      ['Parity', value.parity?.map((row) => `${parityName(row.level, row.z_parity)}: ${row.targets.join(' → ')}`).join('; ') || 'None'],
      ['Content copies', value.content?.join(', ') || 'None'],
      ['Rules (in order)', value.rules?.length ? value.rules.map((rule, i) => <Text key={i} size="sm">{rule.include != null ? 'Include' : 'Exclude'} <Code>{rule.include ?? rule.exclude}</Code></Text>) : 'None'],
      ['Unknown directives', value.unknown_directives ?? 0],
    ]} />
    {value.options && <Raw title="Engine options" value={value.options} />}
  </Stack>;
}

function Targets({ values }: { values: Target[] }) {
  const { client, request } = useStorage();
  const queryClient = useQueryClient();
  const [editing, setEditing] = useState<Target | null>(null);
  const [removing, setRemoving] = useState<Target | null>(null);
  const [targetId, setTargetId] = useState('');
  const [diskId, setDiskId] = useState('');
  const [uuid, setUuid] = useState('');
  const [mountpoint, setMountpoint] = useState('');
  const [dataPath, setDataPath] = useState('');
  const [parityPath, setParityPath] = useState('');
  const [contentPath, setContentPath] = useState('');

  const openEdit = (target: Target) => {
    setEditing(target);
    setTargetId(target.id);
    setDiskId(target.disk_id);
    setUuid(target.uuid);
    setMountpoint(target.mountpoint);
    setDataPath(target.data_path ?? '');
    setParityPath(target.parity_path ?? '');
    setContentPath(target.content_path ?? '');
  };

  const update = useMutation({
    mutationFn: async (target: Target) => {
      await request(client.PATCH('/storage/snapraid/targets/{id}', {
        params: { path: { id: target.id } },
        body: {
          ...(targetId.trim() && targetId.trim() !== target.id ? { id: targetId.trim() } : {}),
          disk_id: diskId.trim(),
          uuid: uuid.trim(),
          mountpoint: mountpoint.trim(),
          data: dataPath.trim() || null,
          parity: parityPath.trim() || null,
          content: contentPath.trim() || null,
        },
      }));
    },
    onSuccess: () => {
      setEditing(null);
      void queryClient.invalidateQueries({ queryKey: ['storage'] });
    },
  });

  const remove = useMutation({
    mutationFn: async (target: Target) => {
      await request(client.DELETE('/storage/snapraid/targets/{id}', {
        params: { path: { id: target.id } },
      }));
    },
    onSuccess: () => {
      setRemoving(null);
      void queryClient.invalidateQueries({ queryKey: ['storage'] });
    },
  });

  if (!values.length) return <Text c="dimmed" size="sm">No physical targets are provisioned.</Text>;
  return <>
    <Table.ScrollContainer minWidth={720}><Table>
      <Table.Thead><Table.Tr>{['Target', 'Physical disk / UUID', 'Approved roles', 'Mount and capacity', 'Arrays', 'Actions'].map((col) => <Table.Th key={col} scope="col">{col}</Table.Th>)}</Table.Tr></Table.Thead>
      <Table.Tbody>{values.map((target) => {
        const locked = !target.editable || target.arrays.length > 0;
        const lockReason = !target.editable
          ? 'Configured in host configuration'
          : target.arrays.length > 0
            ? 'Referenced by an array'
            : undefined;
        return <Table.Tr key={target.id}>
          <Table.Td><Code>{target.id}</Code></Table.Td>
          <Table.Td><Text size="sm">{target.disk_id}</Text><Code>{target.uuid}</Code></Table.Td>
          <Table.Td>{(['data', 'parity', 'content'] as const).filter((role) => target[role]).join(', ') || '—'}</Table.Td>
          <Table.Td>{target.mounted ? <>Mounted<br />{bytes(target.available_bytes)} free of {bytes(target.total_bytes)}</> : <><Text size="sm">Not observed mounted</Text><Code>{target.mountpoint}</Code></>}</Table.Td>
          <Table.Td>{target.arrays.join(', ') || 'No active references'}</Table.Td>
          <Table.Td>
            <Group gap="xs" wrap="nowrap">
              <Button size="xs" variant="default" disabled={locked} title={lockReason} onClick={() => { update.reset(); openEdit(target); }}>Edit</Button>
              <Button size="xs" variant="light" color="red" disabled={locked} title={lockReason} onClick={() => { remove.reset(); setRemoving(target); }}>Remove</Button>
            </Group>
          </Table.Td>
        </Table.Tr>;
      })}</Table.Tbody>
    </Table></Table.ScrollContainer>

    <Modal opened={editing != null} onClose={() => setEditing(null)} title={editing ? `Edit target ${editing.id}` : 'Edit target'}>
      {editing && <Stack gap="sm">
        <TextInput label="Target ID" value={targetId} onChange={(e) => setTargetId(e.currentTarget.value)} disabled={update.isPending} />
        <TextInput label="Physical disk ID" value={diskId} onChange={(e) => setDiskId(e.currentTarget.value)} disabled={update.isPending} />
        <TextInput label="Filesystem UUID" value={uuid} onChange={(e) => setUuid(e.currentTarget.value)} disabled={update.isPending} />
        <TextInput label="Mountpoint" value={mountpoint} onChange={(e) => setMountpoint(e.currentTarget.value)} disabled={update.isPending} />
        <TextInput label="Data path (optional)" placeholder="Leave blank to clear" value={dataPath} onChange={(e) => setDataPath(e.currentTarget.value)} disabled={update.isPending} />
        <TextInput label="Parity path (optional)" placeholder="Leave blank to clear" value={parityPath} onChange={(e) => setParityPath(e.currentTarget.value)} disabled={update.isPending} />
        <TextInput label="Content path (optional)" placeholder="Leave blank to clear" value={contentPath} onChange={(e) => setContentPath(e.currentTarget.value)} disabled={update.isPending} />
        {update.error && <ErrorNotice error={update.error} />}
        <Group justify="flex-end">
          <Button variant="default" onClick={() => setEditing(null)} disabled={update.isPending}>Cancel</Button>
          <Button loading={update.isPending} onClick={() => update.mutate(editing)}>Save changes</Button>
        </Group>
      </Stack>}
    </Modal>

    <Modal opened={removing != null} onClose={() => setRemoving(null)} title={removing ? `Remove target ${removing.id}` : 'Remove target'}>
      {removing && <Stack gap="sm">
        <Text size="sm">Remove the SnapRAID target reservation for <Code>{removing.id}</Code> (<Code>{removing.mountpoint}</Code>)? Files on disk are not deleted.</Text>
        {remove.error && <ErrorNotice error={remove.error} />}
        <Group justify="flex-end">
          <Button variant="default" onClick={() => setRemoving(null)} disabled={remove.isPending}>Cancel</Button>
          <Button color="red" loading={remove.isPending} onClick={() => remove.mutate(removing)}>Remove reservation</Button>
        </Group>
      </Stack>}
    </Modal>
  </>;
}

function Observation({ instance, detail, pending, error, retry }: {
  instance?: Schema['SnapraidInstance']; detail?: Detail; pending: boolean; error: unknown; retry: () => void;
}) {
  const stale = error != null || detail?.stale || instance?.stale;
  const health = detail?.state.health ?? detail?.array.health ?? instance?.health;
  const disks = detail?.disks;
  return <Panel title="Array observation">
    <QueryState pending={pending} error={error} retry={retry} />
    {instance?.error && <Alert color="orange" title={instance.reachable ? 'Daemon binding or compatibility unavailable' : 'Daemon unreachable'}>{instance.error}</Alert>}
    {stale && <Alert color="yellow" title="Current health is unknown">A stale or failed observation is not evidence that parity or disks are healthy.</Alert>}
    <Facts rows={[
      ['Daemon', instance ? `${instance.reachable ? 'Reachable' : 'Unreachable'} · ${instance.compatible ? 'Compatible' : 'Compatibility not verified'}` : 'Not observed'],
      ['Observed', detail ? observedTime(detail.observed_at) : instance ? observedTime(instance.observed_at) : '—'],
      [stale ? 'Last reported health' : 'Reported health', healthLabel(health)],
      ['Daemon / engine version', detail ? `${detail.array.daemon_version ?? '—'} / ${detail.array.engine_version ?? '—'}` : '—'],
      ['Last sync / scrub', detail ? `${daemonTime(detail.array.last_sync_at)} / ${daemonTime(detail.array.last_scrub_at)}` : '—'],
      ['Cached differences', detail?.differences_available ? `${detail.array.diff_removed ?? '—'} removed, ${detail.array.diff_updated ?? '—'} updated · ${daemonTime(detail.array.last_diff_at)} · Not a live scan` : 'No cached difference report available'],
      ['Active / next command', detail ? `${detail.state.active_command ?? '—'} / ${detail.state.next_command ?? '—'}` : '—'],
      ['Allowed operations', instance?.permitted_operations.map((op) => jobLabel[op as keyof typeof jobLabel] ?? op).join(', ') || 'None reported'],
    ]} />
    {detail?.state.progress != null && detail.state.active_command && <Progress aria-label="Active command progress" value={detail.state.progress} />}
    {disks && <Table.ScrollContainer minWidth={440}><Table>
      <Table.Thead><Table.Tr>{['Disk', 'Role', 'Reported health', 'Splits'].map((label) => <Table.Th key={label} scope="col">{label}</Table.Th>)}</Table.Tr></Table.Thead>
      <Table.Tbody>{(['data_disks', 'parity_disks'] as const).flatMap((role) => (disks[role] ?? []).map((disk) => <Table.Tr key={`${role}:${disk.name}`}>
        <Table.Td><Code>{disk.name}</Code></Table.Td><Table.Td>{role === 'data_disks' ? 'Data' : 'Parity'}</Table.Td><Table.Td>{healthLabel(disk.health)}</Table.Td>
        <Table.Td>{disk.splits.map((split, i) => <div key={i}><Code>{split.path ?? '—'}</Code> <Text size="xs" span>{split.uuid}</Text></div>)}
          {!!disk.devices.length && <Raw title="Device telemetry" value={disk.devices} />}</Table.Td>
      </Table.Tr>))}</Table.Tbody>
    </Table></Table.ScrollContainer>}
    {detail?.differences_available && <Raw title="Cached difference entries" value={detail.array.diffs ?? []} />}
    {!!detail?.array.fixes?.length && <Raw title="Recorded fixes" value={detail.array.fixes} />}
  </Panel>;
}

function TaskTable({ tasks, label }: { tasks: Schema['SnapraidTask'][]; label: string }) {
  return <Stack gap="xs"><Text fw={600}>{label}</Text>{tasks.length === 0 ? <Text size="sm" c="dimmed">None recorded.</Text> :
    <Table.ScrollContainer minWidth={590}><Table>
      <Table.Thead><Table.Tr>{['Task', 'Command', 'Status / health', 'Result', 'Finished', 'Messages'].map((col) => <Table.Th key={col} scope="col">{col}</Table.Th>)}</Table.Tr></Table.Thead>
      <Table.Tbody>{tasks.map((task, index) => <Table.Tr key={`${task.number}:${task.finished_at ?? ''}:${index}`}>
        <Table.Td>{task.number ?? '—'}</Table.Td><Table.Td>{task.high_command || task.command || '—'}</Table.Td>
        <Table.Td>{task.status ?? '—'}{task.health ? ` · ${task.health}` : ''}{task.percentage != null && (task.status === 'processing' || task.status === 'finalizing') ? ` · ${task.percentage}%` : ''}</Table.Td>
        <Table.Td>{[task.exit_code == null ? '' : `Exit ${task.exit_code}`, task.exit_sig ? `Signal ${task.exit_sig}` : '', task.exit_msg].filter(Boolean).join(' · ') || '—'}</Table.Td>
        <Table.Td>{daemonTime(task.finished_at)}</Table.Td><Table.Td>{task.messages?.length ? <Raw title={`${task.messages.length} messages`} value={task.messages} /> : '—'}</Table.Td>
      </Table.Tr>)}</Table.Tbody>
    </Table></Table.ScrollContainer>}
  </Stack>;
}

function SettingsView({ settings }: { settings: Settings }) {
  return <Facts rows={[
    ['Automatic maintenance', settings.maintenance_schedule === '' ? 'Disabled' : settings.maintenance_schedule],
    ...settingFields.map(({ key, label }): [string, ReactNode] => [label,
      settings[key] === 0 && (key === 'sync_threshold_deletes' || key === 'sync_threshold_updates') ? 'Disabled (server setting)' : settings[key],
    ]),
  ]} />;
}

function SettingsEditor({ current, busy, onPreview }: { current: Settings; busy: boolean; onPreview: (patch: SettingsPatch) => void }) {
  const [edits, setEdits] = useState<Partial<Record<keyof Settings, string>>>({});
  const [error, setError] = useState('');
  return <form onSubmit={(event) => {
    event.preventDefault();
    const patch: SettingsPatch = {};
    if (edits.maintenance_schedule !== undefined && edits.maintenance_schedule !== current.maintenance_schedule) {
      const schedule = edits.maintenance_schedule.trim();
      if (!/^(([01]\d|2[0-3]):[0-5]\d)?$/.test(schedule)) { setError('Use a daily time in HH:MM format, or leave it empty to disable scheduling.'); return; }
      patch.maintenance_schedule = schedule;
    }
    for (const { key, label, min, max, scale } of settingFields) {
      const input = edits[key];
      if (input === undefined || input === String(current[key])) continue;
      const value = Number(input);
      if (!(scale ? /^\d+(\.\d{1,2})?$/ : /^\d+$/).test(input) || value < min || value > max) {
        setError(`${label} must be ${min}–${max}${scale ? ', with at most two decimal places' : ''}.`); return;
      }
      if (value !== current[key]) patch[key] = value;
    }
    if (!Object.keys(patch).length) { setError('Change at least one setting to request a preview.'); return; }
    setError(''); onPreview(patch);
  }}><Stack gap="sm">
    <SimpleGrid cols={{ base: 1, sm: 2 }}>
      <TextInput label="Daily maintenance time" description="HH:MM in daemon time. Empty disables scheduling." placeholder="03:00" value={edits.maintenance_schedule ?? current.maintenance_schedule ?? ''}
        onChange={(event) => setEdits({ ...edits, maintenance_schedule: event.currentTarget.value })} />
      {settingFields.map(({ key, label, scale, placeholder, hint }) => <TextInput key={key} label={label} description={hint} placeholder={placeholder}
        inputMode={scale ? 'decimal' : 'numeric'} value={edits[key] ?? current[key] ?? ''}
        onChange={(event) => setEdits({ ...edits, [key]: event.currentTarget.value })} />)}
    </SimpleGrid>
    {error && <Alert color="red" role="alert">{error}</Alert>}
    <Group><Button type="submit" disabled={busy}>Preview settings</Button></Group>
  </Stack></form>;
}

function JobEditor({ can, disks, busy, settings, onPreview }: {
  can: (op: JobName) => boolean; disks: string[]; busy: boolean; settings?: Settings; onPreview: (job: Job) => void;
}) {
  const [selected, setSelected] = useState<string>('');
  const [members, setMembers] = useState<string[]>([]);
  const [filters, setFilters] = useState('');
  const [paused, setPaused] = useState(false);
  const [error, setError] = useState('');
  const allowed = writeOps.filter(can);
  const op = allowed.find((value) => value === selected) ?? allowed[0];
  if (!op) return <Text c="dimmed" size="sm">No maintenance or recovery jobs are currently available.</Text>;
  const recovery = op === 'undelete' || op === 'heal';
  const scheduled = !!settings?.maintenance_schedule;
  return <form onSubmit={(event) => {
    event.preventDefault();
    if (busy) return;
    if (recovery && (scheduled || !paused)) {
      setError('Disable automatic maintenance and confirm that all independent writers and schedulers are stopped.'); return;
    }
    let body: Job;
    if (op === 'undelete') {
      const paths = terms(filters);
      if (!members.length || members.length > 16 || members.some((name) => !disks.includes(name))) {
        setError('Choose 1–16 data members from the current daemon inventory.'); return;
      }
      if (paths.length > 16 || new Set(paths).size !== paths.length || paths.some((path) => path.startsWith('-') || path.length > 240 || path.split('/').some((part) => !/^[\w.\-]+$/.test(part) || part === '.' || part === '..'))) {
        setError('Enter up to 16 distinct literal relative paths. Do not use absolute paths, globs or dot components.'); return;
      }
      body = { operation: op, writers_quiescent: true, filter_disks: members, ...(paths.length ? { filters: paths } : {}) };
    } else if (op === 'heal') body = { operation: op, writers_quiescent: true };
    else body = { operation: op };
    setError(''); onPreview(body);
  }}><Stack gap="sm">
    <NativeSelect label="Operation" data={allowed.map((value) => ({ value, label: jobLabel[value] }))} value={op}
      onChange={(event) => { setSelected(event.currentTarget.value); setPaused(false); setError(''); }} />
    <Text size="sm" c="dimmed">{jobHint[op]}</Text>
    {op === 'undelete' && <>
      <MultiSelect label="Data members to restore" data={disks} value={members} onChange={setMembers} maxValues={16} searchable />
      <Textarea label="Specific files (optional)" description="One literal relative path per line. Empty includes every missing file on the selected members." value={filters} onChange={(event) => setFilters(event.currentTarget.value)} />
    </>}
    {recovery && <Checkbox label="Independent writers and schedulers are stopped" checked={paused} onChange={(event) => setPaused(event.currentTarget.checked)} />}
    {recovery && scheduled && <Alert color="yellow">Disable automatic maintenance in Maintenance settings before requesting recovery.</Alert>}
    {error && <Alert color="red" role="alert">{error}</Alert>}
    <Group><Button type="submit" disabled={busy || (recovery && scheduled)}>Preview operation</Button></Group>
  </Stack></form>;
}

const targetsFor = (targets: Target[], role: 'data' | 'parity' | 'content', current: string[]) =>
  [...new Set([...targets.filter((target) => target[role]).map((target) => target.id), ...current])];

function DefinitionEditor({ value, sections, targets, onChange }: {
  value: Required<Sections>; sections: readonly (keyof Sections)[]; targets: Target[]; onChange: (value: Required<Sections>) => void;
}) {
  const update = <K extends keyof Sections>(key: K, entry: Required<Sections>[K]) => onChange({ ...value, [key]: entry });
  const data = value.data;
  const parity = value.parity;
  const rules = value.rules;
  const options = value.options;
  return <Stack gap="md">
    {sections.includes('data') && <Stack gap="xs">
      <Text fw={600}>Data members</Text>
      {data.map((member, index) => <Group key={index} align="end">
        <TextInput label={`Logical name ${index + 1}`} placeholder={`d${index + 1}`} value={member.name} maxLength={64} onChange={(event) => {
          const name = event.currentTarget.value;
          update('data', data.map((item, i) => i === index ? { ...item, name } : item));
        }} />
        <NativeSelect label={`Data target ${index + 1}`}
          data={[{ value: '', label: 'Select a target' }, ...targetsFor(targets, 'data', member.target_id ? [member.target_id] : []).map((id) => ({ value: id, label: id }))]}
          value={member.target_id} onChange={(event) => {
            const target_id = event.currentTarget.value;
            update('data', data.map((item, i) => i === index ? { ...item, target_id } : item));
          }} />
        <Button type="button" variant="subtle" disabled={data.length <= 1} aria-label={`Remove data member ${index + 1}`} onClick={() => update('data', data.filter((_, i) => i !== index))}>Remove</Button>
      </Group>)}
      <Group><Button type="button" variant="default" onClick={() => update('data', [...data, { name: nextDataMemberName(data), target_id: '' }])}>Add data member</Button></Group>
    </Stack>}
    {sections.includes('parity') && <Stack gap="xs">
      <Text fw={600}>Parity levels</Text>
      {parity.map((entry, index) => <MultiSelect key={entry.level} label={`Level ${entry.level} targets`}
        description="Select targets in split order. Remove and add a target again to change its position."
        data={targetsFor(targets, 'parity', entry.targets)} value={entry.targets} maxValues={8}
        onChange={(ids) => update('parity', parity.map((item, i) => i === index ? { ...item, targets: ids } : item))} searchable />)}
      {parity.length === 3 && <Checkbox label="Use alternate third parity level (z-parity)" checked={parity[2].z_parity}
        onChange={(event) => {
          const z_parity = event.currentTarget.checked;
          update('parity', parity.map((entry, i) => i === 2 ? { ...entry, z_parity } : entry));
        }} />}
      <Group>
        <Button type="button" variant="default" disabled={parity.length >= 6} onClick={() => update('parity', [...parity.map((entry) => ({ ...entry, z_parity: false })), { level: parity.length + 1, targets: [], z_parity: false }])}>Add parity level</Button>
        <Button type="button" variant="subtle" disabled={parity.length <= 1} onClick={() => update('parity', parity.slice(0, -1))}>Remove last level</Button>
      </Group>
    </Stack>}
    {sections.includes('content') && <MultiSelect label="Content copies" description="At least one more copy than parity levels, on independent disks."
      data={targetsFor(targets, 'content', value.content)} value={value.content} onChange={(ids) => update('content', ids)} searchable />}
    {sections.includes('rules') && <Stack gap="xs">
      <Text fw={600}>File rules</Text><Text size="sm" c="dimmed">Rules are evaluated in the order shown. Use SnapRAID patterns such as *.tmp or /lost+found/.</Text>
      {rules.map((rule, index) => <Group key={index} align="end">
        <NativeSelect label={`Rule ${index + 1}`} data={['Include', 'Exclude']} value={rule.include != null ? 'Include' : 'Exclude'}
          onChange={(event) => {
            const pattern = rule.include ?? rule.exclude ?? '';
            const row = event.currentTarget.value === 'Include' ? { include: pattern } : { exclude: pattern };
            update('rules', rules.map((item, i) => i === index ? row : item));
          }} />
        <TextInput label={`Pattern ${index + 1}`} placeholder="e.g. *.tmp or /lost+found/" value={rule.include ?? rule.exclude ?? ''} maxLength={4087}
          onChange={(event) => {
            const pattern = event.currentTarget.value;
            const row = rule.include != null ? { include: pattern } : { exclude: pattern };
            update('rules', rules.map((item, i) => i === index ? row : item));
          }} />
        <Button variant="subtle" aria-label={`Move rule ${index + 1} up`} disabled={index === 0} onClick={() => {
          const reordered = rules.slice();
          [reordered[index - 1], reordered[index]] = [reordered[index], reordered[index - 1]];
          update('rules', reordered);
        }}>Move up</Button>
        <Button variant="subtle" aria-label={`Remove rule ${index + 1}`} onClick={() => update('rules', rules.filter((_, i) => i !== index))}>Remove</Button>
      </Group>)}
      <Group><Button variant="default" disabled={rules.length >= 4096} onClick={() => update('rules', [...rules, { exclude: '' }])}>Add rule</Button></Group>
    </Stack>}
    {sections.includes('options') && <details><summary>Engine options</summary><Stack gap="xs" mt="xs">
      <Checkbox label="Snapshot" checked={options.snapshot} onChange={(event) => update('options', { ...options, snapshot: event.currentTarget.checked })} />
      <Checkbox label="Exclude hidden files" checked={options.nohidden} onChange={(event) => update('options', { ...options, nohidden: event.currentTarget.checked })} />
      <SimpleGrid cols={{ base: 1, sm: 2 }}>
        <NativeSelect label="Hash size" data={[{ value: '', label: 'Engine default' }, '4', '8', '16']} value={options.hashsize?.toString() ?? ''}
          onChange={(event) => update('options', { ...options, hashsize: ({ '4': 4, '8': 8, '16': 16 } as const)[event.currentTarget.value as '4' | '8' | '16'] ?? null })} />
        {([
          ['blocksize', 'Block size (KiB, power of two)', 1, 16384, '256', 'Engine default: 256 KiB.'],
          ['autosave', 'Autosave interval (GB)', 0, 4294967295, '500', 'Save sync progress every N GB (0 disables).'],
          ['temp_limit', 'Temperature limit (°C)', 40, 70, '45', 'Pause if a disk reaches this temperature (40–70 °C).'],
          ['temp_sleep', 'Temperature pause (minutes)', 3, 120, '5', 'Minutes to wait before resuming (3–120).'],
        ] as const).map(([key, label, min, max, placeholder, description]) => <NumberInput key={key} label={label} placeholder={placeholder} description={description}
          value={options[key] ?? ''} min={min} max={max} allowDecimal={false} allowNegative={false}
          onChange={(number) => update('options', { ...options, [key]: typeof number === 'number' ? number : null })} />)}
      </SimpleGrid>
    </Stack></details>}
  </Stack>;
}

function topologyChoices(slot: Slot, config: Config | null, recovery: boolean): Proposal['action'][] {
  if (!slot.allow_management) return [];
  if (!config) return ['create'];
  const { stage, managed, compatible, drift, previous_revision } = config;
  if (stage === 'archived' && config.revision === 'absent') return ['restore'];
  if (!managed) return compatible && stable(stage) && config.definition ? ['adopt'] : [];
  const rollback = previous_revision && previous_revision !== 'absent' && stage !== 'applying' && stage !== 'verifying' ? ['rollback' as const] : [];
  if (drift || !stable(stage)) return rollback;
  if (!compatible) return ['release'];
  return ['edit', 'replace', 'retire', ...(recovery ? ['recover' as const] : []), 'release', 'delete', ...rollback];
}

function TopologyEditor({ slot, config, targets, recovery, busy, registered, onPreview }: {
  slot: Slot; config: Config | null; targets: Target[]; recovery: boolean; busy: boolean;
  registered: RegisteredDefinition | null; onPreview: (body: Proposal) => void;
}) {
  const [action, setAction] = useState<Proposal['action']>();
  const [mode, setMode] = useState('patch');
  const [sections, setSections] = useState<(keyof Sections)[]>(['rules']);
  const [definition, setDefinition] = useState<Required<Sections>>(() => {
    const value = config?.definition;
    return {
      data: registered?.data ?? value?.data ?? emptyDefinition.data,
      parity: registered?.parity ?? value?.parity ?? emptyDefinition.parity,
      content: registered?.content ?? value?.content ?? [],
      rules: value?.rules?.map((rule) => rule.include != null ? { include: rule.include } : { exclude: rule.exclude ?? '' }) ?? [],
      options: value?.options ?? emptyDefinition.options,
    };
  });
  const [seed, setSeed] = useState(registered);
  const [memberName, setMember] = useState('');
  const [targetId, setTarget] = useState('');
  const [preserve, setPreserve] = useState(true);
  const [paused, setPaused] = useState(false);
  const [revision, setRevision] = useState(config?.previous_revision === 'absent' ? '' : config?.previous_revision ?? '');
  const [error, setError] = useState('');
  if (seed !== registered) {
    setSeed(registered);
    if (registered) {
      setDefinition({ ...definition, data: registered.data, parity: registered.parity, content: registered.content });
      setError('');
    }
  }
  const choices = topologyChoices(slot, config, recovery);
  const selected = (action && choices.includes(action) ? action : choices[0]);
  if (!selected) return <Text size="sm" c="dimmed">{slot.allow_management ? 'No configuration action is available in this stage. Inspect the definition and change record.' : 'Configuration management is not authorized for this slot.'}</Text>;
  const edit = selected === 'edit' || selected === 'create';
  const patchMode = selected === 'edit' && mode === 'patch';
  const migration = selected === 'replace' || selected === 'retire' || selected === 'recover';
  const destructive = migration || selected === 'rollback';
  const creating = selected === 'create';
  const writersRequired = migration || (selected === 'rollback' && config != null && !stable(config.stage));
  const shownSections = patchMode ? sections : sectionKeys;
  const members = [
    ...(config?.definition?.data ?? []).map((entry) => ({ name: entry.name, role: 'data' as const, original: entry.target_id })),
    ...(config?.definition?.parity ?? []).filter((entry, _, whole) => selected === 'retire' ? entry.level > 1 && entry.level === whole.length : entry.targets.length === 1)
      .map((entry) => ({ name: parityName(entry.level, entry.z_parity), role: 'parity' as const, original: entry.targets[0] })),
  ];
  const member = members.find((item) => item.name === memberName);
  const pinned = !!member && ((selected === 'retire' && member.role === 'data') || (selected === 'recover' && preserve));
  const targetOptions = member ? targets.filter((target) => target[member.role] && target.id !== member.original && target.mounted && !target.arrays.length) : [];
  const needsTarget = selected === 'replace' || selected === 'recover';
  const choose = (value: string) => {
    setAction(choices.find((entry) => entry === value)); setMember(''); setTarget(''); setPaused(false); setError('');
  };
  return <form onSubmit={(event) => {
    event.preventDefault();
    if (busy) return;
    const body: Proposal = { action: selected, id: slot.id, preserve_uuid: selected === 'recover' && preserve };
    if (edit) {
      if (!shownSections.length) { setError('Choose at least one section to edit.'); return; }
      if (shownSections.includes('data') && definition.data.some((entry) => !/^[A-Za-z0-9_][A-Za-z0-9_-]{0,63}$/.test(entry.name) || !entry.target_id)) {
        setError('Give every data member a valid logical name and approved target.'); return;
      }
      if (shownSections.includes('parity') && definition.parity.some((entry) => !entry.targets.length)) { setError('Choose at least one target at each parity level.'); return; }
      const parityLevels = shownSections.includes('parity') ? definition.parity.length : config?.definition?.parity?.length ?? 0;
      if (shownSections.includes('content') && definition.content.length <= parityLevels) { setError('Choose at least one more content copy than parity levels.'); return; }
      if (shownSections.includes('rules') && definition.rules.some((rule) => !(rule.include ?? rule.exclude))) { setError('Enter a pattern for each file rule.'); return; }
      if (patchMode) body.patch = {
        ...(sections.includes('data') ? { data: definition.data } : {}), ...(sections.includes('parity') ? { parity: definition.parity } : {}),
        ...(sections.includes('content') ? { content: definition.content } : {}), ...(sections.includes('rules') ? { rules: definition.rules } : {}),
        ...(sections.includes('options') ? { options: definition.options } : {}),
      };
      else body.definition = definition;
    }
    if (migration) {
      if (!member) { setError('Select a logical member of the current definition.'); return; }
      if (!pinned && needsTarget && !targetOptions.some((target) => target.id === targetId)) { setError('Select an available approved replacement target.'); return; }
      body.member = member.name;
      if (pinned) body.target_id = member.original;
      else if (needsTarget) body.target_id = targetId;
    }
    if (selected === 'rollback') {
      if (!/^[0-9a-f]{64}$/.test(revision)) { setError('Enter the exact saved revision (64 lowercase hexadecimal characters).'); return; }
      body.revision = revision;
    }
    if (writersRequired && !paused) { setError('Stop other writers and schedulers before requesting this change.'); return; }
    if (destructive && paused) body.writers_quiescent = true;
    setError(''); onPreview(body);
  }}><Stack gap="sm">
    <NativeSelect label="Topology action" data={choices.map((value) => ({ value, label: actionLabel[value] }))} value={selected} onChange={(event) => choose(event.currentTarget.value)} />
    <Text size="sm" c="dimmed">{actionHint[selected]}</Text>
    {selected === 'edit' && <NativeSelect label="Edit scope" value={mode} onChange={(event) => setMode(event.currentTarget.value)} data={[
      { value: 'patch', label: 'Replace selected sections' }, { value: 'full', label: 'Replace the complete definition' },
    ]} />}
    {patchMode && <Checkbox.Group label="Sections to replace" value={sections}
      onChange={(values) => setSections(sectionKeys.filter((key) => values.includes(key)))}>
      <Group mt="xs">{sectionKeys.map((key) => <Checkbox key={key} value={key} label={sectionNames[key]} />)}</Group>
    </Checkbox.Group>}
    {edit && <DefinitionEditor value={definition} sections={creating ? sectionKeys : shownSections} targets={targets} onChange={setDefinition} />}
    {migration && <NativeSelect label="Logical member" data={[{ value: '', label: 'Select a member' }, ...members.map((entry) => ({ value: entry.name, label: `${entry.name} · ${entry.role}` }))]}
      value={memberName} onChange={(event) => { setMember(event.currentTarget.value); setTarget(''); }} />}
    {selected === 'recover' && <Checkbox label="Preserve the original filesystem UUID (ext4 replacement)" checked={preserve} onChange={(event) => { setPreserve(event.currentTarget.checked); setTarget(''); }} />}
    {pinned && <Text size="sm">Original logical target: <Code>{member.original}</Code></Text>}
    {needsTarget && !pinned && <NativeSelect label="Approved replacement target" data={[{ value: '', label: 'Select a target' }, ...targetOptions.map((target) => target.id)]}
      value={targetId} onChange={(event) => setTarget(event.currentTarget.value)} />}
    {selected === 'rollback' && <TextInput label="Saved configuration revision" value={revision} onChange={(event) => setRevision(event.currentTarget.value.trim())} />}
    {destructive && <Checkbox label="Independent writers and schedulers are stopped" checked={paused} onChange={(event) => setPaused(event.currentTarget.checked)} required={writersRequired} />}
    {error && <Alert color="red" role="alert">{error}</Alert>}
    <Group><Button type="submit" disabled={busy}>Preview change</Button></Group>
  </Stack></form>;
}

const recoverySteps: Stage[] = ['needs_replacement', 'needs_mount', 'needs_check', 'needs_fix', 'needs_acceptance'];

function Lifecycle({ change, busy, onPreview }: { change: Change; busy: boolean; onPreview: (body: Proposal) => void }) {
  const [quiescent, setQuiescent] = useState(false);
  const [verified, setVerified] = useState(false);
  const { stage, id, action, change_id } = change;
  const recovery = action === 'recover' || stage === 'needs_fix' || stage === 'needs_acceptance';
  const canAdvance = stage === 'needs_mount' || stage === 'needs_diff' || stage === 'needs_check' || stage === 'needs_fix' || stage === 'needs_sync' || stage === 'needs_acceptance' || stage === 'verifying';
  const recoveryStepIndex = recoverySteps.indexOf(stage);
  return <>
    <Group>
      <Badge variant="light" color={stage === 'reconciliation_required' ? 'red' : stable(stage) ? 'gray' : 'yellow'}>{stageLabel[stage]}</Badge>
      <Text size="sm" c="dimmed">{actionLabel[action]}</Text>
    </Group>
    {recovery && recoveryStepIndex >= 0 && (
      <Stepper active={recoveryStepIndex} size="xs" allowNextStepsSelect={false}>
        <Stepper.Step label="Format" description="Reserved target" />
        <Stepper.Step label="Mount" description="Original path" />
        <Stepper.Step label="Check" description="Verify array" />
        <Stepper.Step label="Fix" description="Scoped repair" />
        <Stepper.Step label="Accept" description="Finish recovery" />
      </Stepper>
    )}
    {change.warning && <Text size="sm">{change.warning}</Text>}
    {stageInstructions[stage] && <Alert color={stage === 'reconciliation_required' ? 'red' : 'yellow'}>{stageInstructions[stage]}</Alert>}
    {stage === 'needs_replacement' && change.replacement_target_id && <Group>{busy
      ? <Button disabled variant="default">Open replacement format review</Button>
      : <Button component={Link} to={`/format?${new URLSearchParams({ array: id, change: change_id })}`} variant="default">Open replacement format review</Button>}
    </Group>}
    {canAdvance && <>
      {recovery && <Checkbox label="Independent writers and schedulers remain stopped" checked={quiescent} onChange={(event) => setQuiescent(event.currentTarget.checked)} />}
      {stage === 'needs_acceptance' && <Checkbox label="I independently verified the recovered files" checked={verified} onChange={(event) => setVerified(event.currentTarget.checked)} />}
      <Group><Button disabled={busy || (recovery && !quiescent) || (stage === 'needs_acceptance' && !verified)} onClick={() => onPreview({
        id, change_id, action: stage === 'needs_acceptance' ? 'finish_recovery' : 'confirm', preserve_uuid: false,
        ...(quiescent ? { writers_quiescent: true } : {}),
      })}>{stage === 'needs_acceptance' ? 'Preview recovery acceptance' : 'Preview next stage'}</Button></Group>
    </>}
    <details>
      <summary style={{ fontSize: '0.85rem' }}>Change journal metadata</summary>
      <Stack mt="xs">
        <Facts rows={[
          ['Change ID', <Code>{change_id}</Code>], ['Action', actionLabel[action]], ['Revision', <Code>{change.revision}</Code>],
          ['Member', change.member], ['Replacement target', change.replacement_target_id], ['Recorded daemon task', change.task],
          ['Next journal stage', change.next && stageLabel[change.next]],
        ]} />
      </Stack>
    </details>
  </>;
}

function ReviewModal({ review, onClose, onApprove }: { review: Review; onClose: () => void; onApprove: () => void }) {
  const topology = review.kind === 'topology';
  const job = topology ? undefined : review.body;
  return <Modal opened onClose={onClose} title={topology ? 'Review before applying' : 'Review operation'} size="xl">
    <Stack gap="sm">
      <Text size="sm" c="dimmed">This approval can be used once. If the reviewed state changes or the approval expires, request a fresh preview.</Text>
      {topology ? <>
        <Group><Text fw={600}>{actionLabel[review.body.action]}</Text><Code>{review.body.id}</Code></Group>
        <SimpleGrid cols={{ base: 1, md: 2 }}>
          <Stack gap="xs"><Text fw={600}>Before</Text><DefinitionView value={review.preview.before} /></Stack>
          <Stack gap="xs"><Text fw={600}>After approval</Text><DefinitionView value={review.preview.after} /></Stack>
        </SimpleGrid>
        <Facts rows={[
          ['Reviewed revision', <Code>{review.preview.revision}</Code>], ['Member', review.preview.member ?? review.body.member],
          ['Target', review.body.target_id], ['Stage', stageLabel[review.preview.stage]],
          ['Preserve UUID', review.body.preserve_uuid ? 'Yes' : undefined],
        ]} />
        <Alert color="yellow">{review.preview.warning}</Alert>
        {review.preview.revision === 'absent' ? <Text c="dimmed" size="sm">No current daemon health is inferred from this inactive slot.</Text> : <Raw title="Preflight observation" value={review.preview.observation} />}
      </> : <>
        <Group><Text fw={600}>{jobLabel[review.body.operation]}</Text><Code>{review.preview.id}</Code></Group>
        <Text>{review.preview.side_effects}</Text>
        {review.preview.warnings.map((warning) => <Alert key={warning} color="yellow">{warning}</Alert>)}
        <Facts rows={[
          ['Health at preview', healthLabel(review.preview.health)], ['Recorded removed / updated', `${review.preview.diff_removed ?? '—'} / ${review.preview.diff_updated ?? '—'}`],
          ...(job?.operation === 'undelete' ? [
            ['Data members', job.filter_disks.join(', ')], ['Specific files', job.filters?.join(', ') || 'All missing files on these members'],
          ] as [string, ReactNode][] : []),
        ]} />
        {job?.operation === 'settings' ? <SimpleGrid cols={{ base: 1, md: 2 }}>
          <Stack gap="xs"><Text fw={600}>Effective before</Text><SettingsView settings={review.preview.settings} /></Stack>
          <Stack gap="xs"><Text fw={600}>Requested after</Text><SettingsView settings={{ ...review.preview.settings, ...job.settings }} /></Stack>
        </SimpleGrid> : <Stack gap="xs"><Text fw={600}>Effective maintenance settings</Text><SettingsView settings={review.preview.settings} /></Stack>}
        <Raw title="Scope returned by the server" value={review.preview.scope} />
      </>}
      <Group justify="end"><Button variant="default" onClick={onClose}>Back to proposal</Button>
        <Button color={topology && review.body.action === 'delete' ? 'red' : undefined} onClick={onApprove}>{topology ? 'Apply change' : job?.operation === 'settings' ? 'Apply settings' : 'Submit job'}</Button>
      </Group>
    </Stack>
  </Modal>;
}

function ArrayProtection({ slot, instance, targets, configuration, globalRefresh, globalPending }: {
  slot: Slot; instance?: Schema['SnapraidInstance']; targets: Target[]; configuration: boolean;
  globalRefresh: () => void; globalPending: boolean;
}) {
  const storage = useStorage();
  const { client, request } = storage;
  const queryClient = useQueryClient();
  const { id } = slot;
  const path = { id };
  const mutationKey = [...baseKey, id, 'submission'];
  const pendingRequest = useRef(false);
  const inFlight = useIsMutating({ mutationKey, exact: true }) > 0;
  const [review, setReview] = useState<Review | null>(null);
  const [setupOpen, setSetupOpen] = useState(false);
  const [registered, setRegistered] = useState<RegisteredDefinition | null>(null);
  const [message, setMessage] = useState('');
  const uncertaintyKey = [...baseKey, id, 'uncertain'];
  const { data: uncertain } = useQuery({ queryKey: uncertaintyKey, enabled: false, initialData: false });
  const [pollUntil, setPollUntil] = useState(0);
  const [settingsVersion, setSettingsVersion] = useState(0);
  const [reportLimit, setReportLimit] = useState(20);
  const [taskLimit, setTaskLimit] = useState(20);
  const config = useQuery({
    queryKey: [...baseKey, id, 'config'], queryFn: ({ signal }) => readConfig(storage, id, signal), retry: false,
    refetchInterval: (query) => {
      const stage = query.state.data?.stage;
      return !query.state.error && (stage === 'applying' || stage === 'verifying' || stage === 'needs_replacement') ? 4000 : false;
    },
  });
  const reachableSlot = slot.configured || Boolean(config.data?.definition);
  const tasks = useQuery({
    queryKey: [...baseKey, id, 'tasks', taskLimit], enabled: reachableSlot, retry: false,
    queryFn: ({ signal }) => request(client.GET('/storage/snapraid/arrays/{id}/tasks', { params: { path, query: { limit_history: taskLimit, limit_messages: taskLimit } }, signal })),
    refetchInterval: (query) => query.state.error ? false : (Date.now() < pollUntil || taskBusy(query.state.data) ? 4000 : false),
  });
  const detail = useQuery({
    queryKey: [...baseKey, id, 'detail', reportLimit], enabled: reachableSlot, retry: false,
    queryFn: ({ signal }) => request(client.GET('/storage/snapraid/arrays/{id}', { params: { path, query: { limit_diffs: reportLimit, limit_fixes: reportLimit } }, signal })),
    refetchInterval: (query) => !query.state.error && (Date.now() < pollUntil || taskBusy(tasks.data)) ? 4000 : false,
  });
  const settings = useQuery({
    queryKey: [...baseKey, id, 'settings'], enabled: reachableSlot, retry: false,
    queryFn: ({ signal }) => request(client.GET('/storage/snapraid/arrays/{id}/settings', { params: { path }, signal })),
  });
  const changeId = config.data?.change_id || '';
  const changeKey = [...baseKey, id, 'change', changeId];
  const change = useQuery({
    queryKey: changeKey, enabled: !!changeId, queryFn: ({ signal }) => readChange(storage, changeId, signal), retry: false,
    refetchInterval: (query) => !query.state.error && (query.state.data?.stage === 'applying' || query.state.data?.stage === 'verifying') ? 4000 : false,
  });
  const freshChange = !change.isError && !config.isError && change.data?.id === id && change.data.change_id === changeId
    && change.data.revision === config.data?.revision && change.data.stage === config.data?.stage;
  const configDrift = config.data?.drift ?? false;
  const settingsAllowed = instance?.permitted_operations.includes('settings') ?? false;
  const opsAvailable = !detail.isError && detail.data && !detail.data.stale && instance?.reachable && instance.compatible && !instance.stale;
  const canUse = (op: JobName) => Boolean(opsAvailable && instance?.permitted_operations.includes(op));
  const mutation = useMutation({
    mutationKey,
    retry: false,
    networkMode: 'always',
    mutationFn: async (action: Action) => {
      if ('preview' in action) {
        const draft = action.preview;
        if (draft.kind === 'topology') {
          const before = await topologySnapshot(storage, draft.body);
          const startedAt = Date.now();
          const preview = await request(client.POST('/storage/snapraid/array-previews', { body: draft.body }));
          if (preview.revision !== (before.config?.revision ?? 'absent')) throw new Error('The configuration changed while previewing. Refresh it and request a new preview.');
          const next: Review = { ...draft, ...before, preview, expires: startedAt + preview.expires_in_seconds * 1000 };
          return { review: next };
        }
        const startedAt = Date.now();
        const preview = await request(client.POST('/storage/snapraid/arrays/{id}/previews', { body: draft.body, params: { path } }));
        if (preview.id !== id || preview.operation !== draft.body.operation) throw new Error('The server returned a preview for a different array or operation.');
        const next: Review = { ...draft, preview, expires: startedAt + preview.expires_in_seconds * 1000 };
        return { review: next };
      }
      const approval = 'apply' in action ? action.apply : undefined;
      if (approval && Date.now() >= approval.expires) throw new Error('The approval expired. Request and review a fresh preview.');
      if (approval?.kind === 'topology') return { change: await applyTopology(storage, approval) };
      const body = 'run' in action ? action.run : approval?.body;
      if (!body) throw new Error('There is no operation to submit.');
      const header = approval && { 'X-Confirmation-Token': approval.preview.confirmation_token };
      if (body.operation === 'settings') {
        if (!header) throw new Error('Settings require a fresh reviewed preview.');
        const result = await request(client.PATCH('/storage/snapraid/arrays/{id}/settings', { body: body.settings, params: { path, header } }));
        return { settings: result };
      }
      return { job: await request(client.POST('/storage/snapraid/arrays/{id}/jobs', { body, params: { path, header } })) };
    },
    onSuccess: (result) => {
      if (result.review) { setReview(result.review); return; }
      if (result.change) {
        queryClient.setQueryData([...baseKey, id, 'change', result.change.change_id], result.change);
        setMessage(`Change ${result.change.change_id} recorded. Configuration progress and parity completion are separate.`);
      } else if (result.job) {
        setPollUntil(Date.now() + 20000);
        setMessage(`${jobLabel[result.job.operation as JobName] ?? result.job.operation} accepted. See Task history for daemon results; acceptance is not completion.`);
      } else if (result.settings) {
        queryClient.setQueryData([...baseKey, id, 'settings'], result.settings);
        setSettingsVersion((version) => version + 1);
        setMessage('Maintenance settings updated and read back from the daemon.');
      }
      globalRefresh();
    },
    onError: (error, action) => {
      if ('preview' in action) return;
      if (error instanceof ApiError ? error.status >= 500 : !(error instanceof Error) || 'cause' in error) {
        queryClient.setQueryData(uncertaintyKey, true);
      } else {
        setMessage('The operation was not confirmed. Inspect the current state and request a fresh preview before applying any change.');
      }
      globalRefresh();
    },
    onSettled: () => { pendingRequest.current = false; },
  });
  useEffect(() => {
    if (!review) return;
    const timeout = window.setTimeout(() => {
      setReview(null);
      setMessage('The approval expired. Request and review a fresh preview.');
    }, Math.max(0, review.expires - Date.now()));
    return () => window.clearTimeout(timeout);
  }, [review]);

  const blocked = inFlight || !!review || uncertain;
  const canRegister = !slot.configured && slot.allow_management && slot.allow_jobs && !config.isError && config.data === null;
  const registeringTargets = setupOpen && canRegister;
  const execute = (action: Action) => {
    if (pendingRequest.current || inFlight || uncertain) return;
    pendingRequest.current = true;
    setMessage('');
    mutation.mutate(action);
  };
  const previewTopology = (body: Proposal) => execute({ preview: { kind: 'topology', body } });
  const taskPanel = <Panel title="Task history">
    <Group justify="space-between" align="end">
      <Text size="sm" c="dimmed">Includes scheduled and external activity. Numbers belong to this daemon and can repeat after restart.</Text>
      {reachableSlot && <Group align="end">
        <NativeSelect label="History and message limit" data={['10', '20', '50', '100']} value={taskLimit} onChange={(event) => setTaskLimit(Number(event.currentTarget.value))} />
        <Button variant="default" onClick={() => { void tasks.refetch(); void detail.refetch(); }} loading={tasks.isFetching}>Refresh tasks</Button>
      </Group>}
    </Group>
    {reachableSlot ? <QueryState pending={tasks.isPending} error={tasks.error} retry={() => void tasks.refetch()} /> : <Text size="sm" c="dimmed">No active configuration to observe.</Text>}
    {tasks.data && <>
      {tasks.data.stale && <Alert color="yellow">The task and activity snapshots are stale. Refresh them before drawing conclusions.</Alert>}
      <Text size="sm" c="dimmed">Observed {observedTime(tasks.data.observed_at)}</Text>
      {tasks.data.activity && <TaskTable tasks={[tasks.data.activity]} label="Current or latest activity" />}
      <TaskTable tasks={tasks.data.tasks.active ?? []} label="Active" />
      <TaskTable tasks={tasks.data.tasks.pending ?? []} label="Queued" />
      <TaskTable tasks={tasks.data.tasks.history ?? []} label="History" />
    </>}
  </Panel>;
  return <Stack gap="md">
    {mutation.isPending && <Text size="sm" role="status">{mutation.variables && 'preview' in mutation.variables ? 'Checking preconditions and preparing the preview…' : 'Submitting the reviewed request…'}</Text>}
    {message && <Alert role="status" color={mutation.isError || uncertain ? 'yellow' : 'blue'}>{message}</Alert>}
    {mutation.error && <ErrorNotice error={mutation.error} />}
    {uncertain && <Alert color="yellow" title="Submission outcome unknown">
      <Stack gap="xs">
        <Text size="sm">Inspect task history, effective settings and the recorded configuration before continuing. Nothing was replayed.</Text>
        <Group><Button variant="default" onClick={globalRefresh} loading={globalPending}>Refresh observed state</Button>
          <Button variant="default" disabled={globalPending} onClick={() => {
            queryClient.setQueryData(uncertaintyKey, false); setMessage(''); mutation.reset();
          }}>I inspected the current state</Button></Group>
      </Stack>
    </Alert>}
    {configuration ? (
      <Stack gap="md">
        {changeId && <Panel title="Configuration change journal">
          <Group><Button variant="default" onClick={() => { void config.refetch(); void change.refetch(); }} loading={change.isFetching}>Refresh change</Button></Group>
          <QueryState pending={change.isPending} error={change.error} retry={() => void change.refetch()} />
          {!freshChange && change.data && <Alert color="yellow">The configuration and the recorded change no longer agree. Refresh both and inspect the state before proceeding.</Alert>}
          {change.data?.id === id && <Lifecycle key={`${change.data.change_id}:${change.data.stage}`} change={change.data} busy={blocked || configDrift || !freshChange} onPreview={previewTopology} />}
        </Panel>}
        <Tabs defaultValue="topology">
          <Tabs.List mb="md">
            <Tabs.Tab value="topology">Topology changes</Tabs.Tab>
            <Tabs.Tab value="definition">Current definition</Tabs.Tab>
            <Tabs.Tab value="tasks">Task history</Tabs.Tab>
          </Tabs.List>
          <Tabs.Panel value="topology">
            {!config.isError && config.data !== undefined ? <Panel title="Propose a topology change">
              {!instance?.compatible && slot.configured && <Text size="sm" c="dimmed">The daemon is unavailable or unverified. The configuration remains readable; the server will recheck daemon and target preconditions before issuing a preview.</Text>}
              {canRegister && <SnapraidSetup id={id} open={registeringTargets} busy={blocked} mutationKey={mutationKey} onClose={() => setSetupOpen(false)}
                onRefresh={globalRefresh}
                onSaved={(definition) => {
                  setRegistered(definition);
                  setSetupOpen(false);
                  setMessage('Targets registered. Review the prefilled topology before creating the configuration. Sync has not started.');
                  globalRefresh();
                }} />}
              <div hidden={registeringTargets}><Stack gap="sm">
                {canRegister && <Group><Button variant="default" disabled={blocked} onClick={() => setSetupOpen(true)}>Register mounted targets</Button></Group>}
                {!slot.configured && slot.allow_management && !slot.allow_jobs &&
                  <Text size="sm" c="dimmed">An administrator must enable SnapRAID jobs for this slot before you can register targets.</Text>}
                <TopologyEditor key={`${config.data?.revision}:${config.data?.stage}`} slot={slot} config={config.data} targets={targets}
                  registered={config.data === null ? registered : null}
                  recovery={instance?.recovery_enabled ?? false} busy={blocked || registeringTargets} onPreview={previewTopology} />
              </Stack></div>
            </Panel> : <QueryState pending={config.isPending} error={config.error} retry={() => void config.refetch()} />}
          </Tabs.Panel>
          <Tabs.Panel value="definition">
            <Panel title="Desired configuration">
              <Text size="sm" c="dimmed">The local file is independent of the daemon report. Its revision does not prove that parity is current.</Text>
              <QueryState pending={config.isPending} error={config.error} retry={() => void config.refetch()} />
              {config.data === null && <Text size="sm">This provisioned slot has no active definition.</Text>}
              {config.data && <>
                {configDrift && <Alert color="red" title="Configuration drift">The current file differs from the recorded revision. Reconcile this change before advancing.</Alert>}
                {!config.data.compatible && config.data.definition && <Alert color="yellow">The definition contains directives the API cannot validate. Inspect it locally before editing or adopting it.</Alert>}
                <Facts rows={[
                  ['Stage', stageLabel[config.data.stage]], ['Ownership', config.data.managed ? 'Managed' : 'Not managed'],
                  ['Revision', <Code>{config.data.revision}</Code>], ['Previous revision', <Code>{config.data.previous_revision || '—'}</Code>], ['Change ID', config.data.change_id || '—'],
                ]} />
                <DefinitionView value={config.data.definition} />
              </>}
            </Panel>
          </Tabs.Panel>
          <Tabs.Panel value="tasks">{taskPanel}</Tabs.Panel>
        </Tabs>
      </Stack>
    ) : reachableSlot ? (
      <Tabs defaultValue="status">
        <Tabs.List mb="md">
          <Tabs.Tab value="status">Status &amp; Parity</Tabs.Tab>
          <Tabs.Tab value="tasks" rightSection={taskBusy(tasks.data) ? <Badge size="xs" color="blue" variant="light">Active</Badge> : undefined}>Tasks &amp; History</Tabs.Tab>
          <Tabs.Tab value="settings">Settings</Tabs.Tab>
        </Tabs.List>
        <Tabs.Panel value="status">
          <Stack gap="md">
            <Panel title="Before you update parity">
              <Text size="sm" c="dimmed">Compare file changes first. Checking verifies files without repairing them; refreshing rereads the report and may wake disks.</Text>
              <Group>{readOnlyOps.map((op) => <Button key={op} variant={op === 'diff' ? 'filled' : 'default'} disabled={blocked || !canUse(op)}
                onClick={() => execute({ run: { operation: op } })}>{jobLabel[op]}</Button>)}</Group>
              {!opsAvailable && <Text size="sm" c="dimmed">Operations require a current compatible daemon observation and server permission.</Text>}
            </Panel>
            <Observation instance={instance} detail={detail.data} pending={detail.isPending} error={detail.error} retry={() => void detail.refetch()} />
            <Group><NativeSelect label="Difference and fix entry limit" data={['10', '20', '50', '100']} value={reportLimit} onChange={(event) => setReportLimit(Number(event.currentTarget.value))} /></Group>
            <Panel title="Maintenance and recovery jobs">
              {config.data && !stable(config.data.stage) && <Alert color="yellow">A configuration change is pending. Inspect its journal in Configuration and recovery before running other work.</Alert>}
              <JobEditor can={canUse} disks={detail.data?.disks.data_disks?.map((disk) => disk.name) ?? []}
                busy={blocked || config.isError || (config.data != null && !stable(config.data.stage))} settings={settings.isError ? undefined : settings.data?.settings}
                onPreview={(body) => execute({ preview: { kind: 'operation', body } })} />
            </Panel>
          </Stack>
        </Tabs.Panel>
        <Tabs.Panel value="tasks">{taskPanel}</Tabs.Panel>
        <Tabs.Panel value="settings">
          <Panel title="Maintenance settings">
            <Text size="sm" c="dimmed">Effective daemon settings. The scrub percentage and age apply to maintenance, not a direct scrub job.</Text>
            <QueryState pending={settings.isPending} error={settings.error} retry={() => void settings.refetch()} />
            {settings.data && <SettingsView settings={settings.data.settings} />}
            {settingsAllowed && !settings.isError && settings.data && <SettingsEditor key={settingsVersion} current={settings.data.settings}
              busy={blocked || !opsAvailable || (config.data != null && !stable(config.data.stage))}
              onPreview={(patch) => execute({ preview: { kind: 'operation', body: { operation: 'settings', settings: patch } } })} />}
            {!settingsAllowed && <Text size="sm" c="dimmed">Settings changes are not currently authorized.</Text>}
          </Panel>
        </Tabs.Panel>
      </Tabs>
    ) : <Panel title="No active array in this slot"><Text size="sm">Open Configuration and recovery to inspect the provisioned slot.</Text></Panel>}
    {review && <ReviewModal review={review} onClose={() => setReview(null)} onApprove={() => {
      setReview(null); execute({ apply: review });
    }} />}
  </Stack>;
}

function taskBusy(tasks?: Tasks) {
  return !!((tasks?.tasks.active?.length ?? 0) + (tasks?.tasks.pending?.length ?? 0));
}

export function Protection() {
  const { client, request } = useStorage();
  const queryClient = useQueryClient();
  const [search, setSearch] = useSearchParams();
  const [refreshing, setRefreshing] = useState(false);
  const configuration = search.get('view') === 'configuration';
  const submitting = useIsMutating({ mutationKey: baseKey }) > 0;
  const slots = useQuery({ queryKey: [...baseKey, 'slots'], retry: false,
    queryFn: ({ signal }) => request(client.GET('/storage/snapraid/slots', { signal })) });
  const targets = useQuery({ queryKey: [...baseKey, 'targets'], retry: false,
    queryFn: ({ signal }) => request(client.GET('/storage/snapraid/targets', { signal })) });
  const arrays = useQuery({ queryKey: [...baseKey, 'arrays'], retry: false,
    queryFn: ({ signal }) => request(client.GET('/storage/snapraid/arrays', { signal })) });
  const slot = slots.data?.items.find((item) => item.id === search.get('array')) ?? slots.data?.items.find((item) => item.configured) ?? slots.data?.items[0];
  const instance = arrays.isError ? undefined : arrays.data?.items.find((item) => item.id === slot?.id);
  const refresh = () => {
    setRefreshing(true);
    void queryClient.invalidateQueries({ queryKey: baseKey }).finally(() => setRefreshing(false));
  };
  const route = (key: string, value: string) => {
    const next = new URLSearchParams(search);
    if (value) next.set(key, value); else next.delete(key);
    setSearch(next);
  };
  return <Stack gap="md">
    {configuration && <Title order={2} size="h3">Array configuration and recovery</Title>}
    <Text c="dimmed" size="sm">{configuration ? 'Review each change before applying it.' : 'Check SnapRAID array health, parity and maintenance.'}</Text>
    <Group justify="space-between" align="end">
      {slot ? <NativeSelect label="SnapRAID slot" data={(slots.data?.items ?? []).map((item) => ({ value: item.id, label: `${item.id} · ${item.configured ? item.managed ? 'Managed' : 'External' : 'Inactive'}` }))}
        value={slot.id} disabled={submitting} onChange={(event) => route('array', event.currentTarget.value)} /> : <span />}
      <Button variant="default" disabled={submitting} onClick={() => route('view', configuration ? '' : 'configuration')}>{configuration ? 'Back to Storage protection' : 'Configuration and recovery'}</Button>
    </Group>
    <Text size="sm" c="dimmed">SnapRAID is opt-in. Parity covers files as of the last successful sync and does not replace a backup.</Text>
    <QueryState pending={slots.isPending} error={slots.error} retry={() => void slots.refetch()} />
    {arrays.error && <Alert color="yellow" title="Daemon inventory unavailable"><ErrorNotice error={arrays.error} /> Local configuration is read separately.</Alert>}
    {slots.isSuccess && !slot && <>
      <Panel title="SnapRAID has no provisioned slots"><Text size="sm">An administrator must provision a slot on the server before targets can be registered.</Text></Panel>
      <Panel title="Mount inventory"><SnapraidMountInventory /></Panel>
    </>}
    {slot && <ArrayProtection key={slot.id} slot={slot} instance={instance} targets={targets.data?.items ?? []} configuration={configuration} globalRefresh={refresh} globalPending={refreshing} />}
    <Panel title="Reserved physical targets">
      <Text size="sm" c="dimmed">These targets remain reserved even if unused, offline or archived. A reservation is not evidence of parity coverage.</Text>
      <QueryState pending={targets.isPending} error={targets.error} retry={() => void targets.refetch()} />
      {targets.data && <Targets values={targets.data.items} />}
    </Panel>
    {configuration && !!slots.data?.items.length && <Panel title="Provisioned slots">
      <Table.ScrollContainer minWidth={380}><Table>
        <Table.Thead><Table.Tr>{['Slot', 'Active file', 'Ownership', 'Management permission'].map((col) => <Table.Th key={col} scope="col">{col}</Table.Th>)}</Table.Tr></Table.Thead>
        <Table.Tbody>{slots.data.items.map((item) => <Table.Tr key={item.id}>
          <Table.Td><Code>{item.id}</Code></Table.Td><Table.Td>{item.configured ? 'Present' : 'Absent'}</Table.Td>
          <Table.Td>{item.managed ? 'Managed' : 'Not managed'}</Table.Td><Table.Td>{item.allow_management ? 'Allowed' : 'Disabled'}</Table.Td>
        </Table.Tr>)}</Table.Tbody>
      </Table></Table.ScrollContainer>
    </Panel>}
  </Stack>;
}
