import {
  Alert, Badge, Button, Checkbox, Code, Group, Modal, ScrollArea, SegmentedControl,
  Select, Stack, Stepper, Text, TextInput, Title,
} from '@mantine/core';
import { skipToken, useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { useEffect, useMemo, useState } from 'react';
import { Link } from 'react-router-dom';
import { useStorage } from './api';
import { isEmptyLoopDevice, mountedDevicePaths, useDrives, useFilesystemTypes, useMounted, usePartitions, useStorageWrite } from './storage-queries';
import { bytes, ErrorNotice, namePattern, QueryState } from './ui';

type SetupGoal = 'format-mount' | 'mount-existing';

export function PrepareDriveWizard({ initialDisk, close }: { initialDisk?: string; close: () => void }) {
  const { client, request } = useStorage();
  const queryClient = useQueryClient();
  const drives = useDrives(true);
  const partitions = usePartitions(true);
  const mounts = useMounted();
  const types = useFilesystemTypes();
  const formatTargets = useQuery({
    queryKey: ['storage', 'format-targets'],
    queryFn: ({ signal }) => request(client.GET('/storage/format-targets', { signal })),
  });

  const [step, setStep] = useState(0);
  const [diskName, setDiskName] = useState<string | null>(initialDisk ?? null);
  const [goal, setGoal] = useState<SetupGoal>('format-mount');
  const [targetId, setTargetId] = useState<string | null>(null);
  const [mountDevice, setMountDevice] = useState<string | null>(null);
  const [fsType, setFsType] = useState<string | null>('ext4');
  const [mountName, setMountName] = useState('');
  const [readOnly, setReadOnly] = useState(false);
  const [persistent, setPersistent] = useState(true);
  const [subvolume, setSubvolume] = useState('');
  const [eraseConfirmed, setEraseConfirmed] = useState(false);
  const [formatJobId, setFormatJobId] = useState<string | null>(null);
  const [mountedAfterFormat, setMountedAfterFormat] = useState(false);

  const writableDrives = (drives.data?.items ?? []).filter(d => !d.read_only && !isEmptyLoopDevice(d));
  const selectedDrive = writableDrives.find(d => d.name === diskName) ?? writableDrives[0] ?? null;
  const drivePartitions = selectedDrive
    ? (partitions.data?.items ?? []).filter(p => p.parent_name === selectedDrive.name)
    : [];

  const eligibleFormatTargets = (formatTargets.data?.items ?? []).filter(t => {
    if (!t.eligible || !selectedDrive) return false;
    return t.device_name === selectedDrive.name || drivePartitions.some(p => p.name === t.device_name);
  });
  const activeFormatTarget = eligibleFormatTargets.find(t => t.id === targetId) ?? eligibleFormatTargets[0] ?? null;

  const mountedPaths = useMemo(() => mountedDevicePaths(mounts.data?.items), [mounts.data?.items]);
  const mountsReady = mounts.isSuccess && !mounts.isFetching;
  const mountCandidates = selectedDrive && mountsReady
    ? [
        ...drivePartitions.flatMap(p => mountedPaths.has(p.device_path) ? [] :
          [{ value: p.name, label: `${p.device_path} (${bytes(p.size_bytes)})` }]),
        ...(!mountedPaths.has(selectedDrive.device_path)
          ? [{ value: selectedDrive.name, label: `${selectedDrive.device_path} (whole disk, ${bytes(selectedDrive.size_bytes)})` }]
          : []),
      ]
    : [];
  const activeMountDevice = mountDevice === null ? mountCandidates[0]?.value ?? null
    : mountCandidates.find(c => c.value === mountDevice)?.value ?? null;

  const allowlist = (types.data?.mount_allowlist ?? []).filter(t => t !== 'mergerfs');
  const effectiveFs = goal === 'format-mount' ? 'ext4' : fsType;
  const parsedSubvolume = effectiveFs === 'btrfs' && subvolume ? (/^\d+$/.test(subvolume) ? Number(subvolume) : null) : undefined;
  const validSubvolume = parsedSubvolume === undefined || (parsedSubvolume !== null && Number.isSafeInteger(parsedSubvolume) && parsedSubvolume > 0);
  const validName = namePattern.test(mountName);

  const formatPreview = useMutation({
    retry: false,
    networkMode: 'always',
    mutationFn: (id: string) => request(client.POST('/storage/format-previews', {
      body: { target_id: id, fs_type: 'ext4' },
    })),
  });

  const submitFormat = useMutation({
    retry: false,
    networkMode: 'always',
    mutationFn: (confirmation_token: string) => request(client.POST('/storage/format-jobs', {
      body: { confirmation_token, erase_confirmed: true },
    })),
    onSuccess: ({ id }) => {
      setFormatJobId(id);
    },
  });

  const formatJob = useQuery({
    queryKey: ['storage', 'format-jobs', formatJobId],
    queryFn: formatJobId
      ? ({ signal }) => request(client.GET('/storage/format-jobs/{id}', { params: { path: { id: formatJobId } }, signal }))
      : skipToken,
    retry: false,
    refetchInterval: q => (q.state.status === 'success' && q.state.data?.state !== 'succeeded' && q.state.data?.state !== 'failed') ? 1200 : false,
  });

  const mountMutation = useStorageWrite((body: {
    device_name: string; name: string; fs_type: string; read_only: boolean; persistent: boolean; subvolume_id?: number;
  }) => request(client.POST('/storage/mounts', { body })));

  useEffect(() => {
    if (goal === 'format-mount' && formatJob.data?.state === 'succeeded' && activeFormatTarget && !mountedAfterFormat && !mountMutation.isPending && !mountMutation.isSuccess) {
      setMountedAfterFormat(true);
      mountMutation.mutate({
        device_name: activeFormatTarget.device_name,
        name: mountName,
        fs_type: 'ext4',
        read_only: readOnly,
        persistent,
      });
      void queryClient.invalidateQueries({ queryKey: ['storage'] });
    }
  }, [activeFormatTarget, formatJob.data?.state, goal, mountMutation, mountName, mountedAfterFormat, persistent, queryClient, readOnly]);

  const busy = formatPreview.isPending || submitFormat.isPending || mountMutation.isPending
    || (formatJobId !== null && formatJob.data?.state !== 'succeeded' && formatJob.data?.state !== 'failed' && !formatJob.isError);

  const canStep0Next = Boolean(selectedDrive) && Boolean(goal === 'mount-existing' ? activeMountDevice : activeFormatTarget);
  const canStep1Next = validName && Boolean(effectiveFs) && validSubvolume && (goal === 'format-mount' || Boolean(activeMountDevice));

  return (
    <Modal opened title="Prepare a drive" onClose={close} withCloseButton={!busy} closeOnEscape={!busy} closeOnClickOutside={false}
      size="lg" scrollAreaComponent={ScrollArea.Autosize}>
      <Stack gap="md">
        <Stepper active={step} onStepClick={s => { if (!busy && s < step && !mountMutation.isSuccess) setStep(s); }} size="sm">
          <Stepper.Step label="Drive & goal" />
          <Stepper.Step label="Folder & options" />
          <Stepper.Step label="Review & apply" />
        </Stepper>

        {step === 0 && (
          <Stack gap="md">
            <QueryState pending={drives.isPending || formatTargets.isPending} error={drives.error ?? formatTargets.error} />
            <Select label="Select drive" searchable data={writableDrives.map(d => ({
              value: d.name, label: `${d.name} — ${d.device_path} (${bytes(d.size_bytes)})`,
            }))} value={selectedDrive?.name ?? null} onChange={value => {
              setDiskName(value);
              setTargetId(null);
              setMountDevice(null);
              formatPreview.reset();
            }} />

            <Stack gap={6}>
              <Text size="sm" fw={600}>What would you like to do?</Text>
              <SegmentedControl value={goal} onChange={v => {
                setGoal(v as SetupGoal);
                setEraseConfirmed(false);
                formatPreview.reset();
              }} data={[
                { value: 'format-mount', label: 'Format as ext4 & mount' },
                { value: 'mount-existing', label: 'Mount existing filesystem' },
              ]} />
            </Stack>

            {goal === 'format-mount' && selectedDrive && (
              eligibleFormatTargets.length > 0 ? (
                <Select label="Target to format" data={eligibleFormatTargets.map(t => ({
                  value: t.id, label: `${t.device_path} (${bytes(t.size_bytes)})`,
                }))} value={activeFormatTarget?.id ?? null} onChange={setTargetId} />
              ) : (
                <Alert color="yellow" title="No eligible format target on this drive">
                  <Stack gap="xs">
                    <Text size="sm">If this drive is blank or has existing partitions in use, create a partition on the Drives page first or switch to "Mount existing filesystem".</Text>
                    <Group><Button size="xs" variant="default" component={Link} to={`/drives?disk=${encodeURIComponent(selectedDrive.name)}`} onClick={close}>Inspect disk layout</Button></Group>
                  </Stack>
                </Alert>
              )
            )}

            {goal === 'mount-existing' && selectedDrive && (
              <>
                <QueryState pending={mounts.isFetching} error={mounts.error} retry={() => void mounts.refetch()} />
                <Select label="Device or partition to mount" data={mountCandidates} value={activeMountDevice}
                  disabled={!mountsReady} onChange={setMountDevice} placeholder="Select an unmounted device"
                  error={mountsReady && !mountCandidates.length ? 'This drive has no unmounted devices or partitions.' : undefined} />
              </>
            )}

            <Group justify="flex-end">
              <Button variant="default" onClick={close}>Cancel</Button>
              <Button disabled={!canStep0Next} onClick={() => {
                if (goal === 'mount-existing') setMountDevice(activeMountDevice);
                setStep(1);
              }}>Continue</Button>
            </Group>
          </Stack>
        )}

        {step === 1 && (
          <Stack gap="md">
            <TextInput label="Folder name (mount name)" description="Created under your configured mount root. Use 1–64 letters, digits, hyphens, or underscores."
              value={mountName} maxLength={64} placeholder="e.g. media-disk-1"
              error={mountName && !validName ? 'Use 1–64 ASCII letters, digits, hyphens, or underscores.' : undefined}
              onChange={e => setMountName(e.currentTarget.value)} />

            {goal === 'mount-existing' && (
              <Select label="Filesystem type" data={allowlist} value={fsType} onChange={setFsType} />
            )}

            <Stack gap={6}>
              <Text size="sm" fw={600}>Access mode</Text>
              <SegmentedControl value={readOnly ? 'ro' : 'rw'} onChange={v => setReadOnly(v === 'ro')} data={[
                { value: 'rw', label: 'Read & write' },
                { value: 'ro', label: 'Read-only' },
              ]} />
            </Stack>

            <Checkbox label="Mount automatically after restart (save to fstab)" checked={persistent}
              onChange={e => setPersistent(e.currentTarget.checked)} />

            {goal === 'mount-existing' && effectiveFs === 'btrfs' && (
              <details>
                <summary style={{ fontSize: '0.85rem' }}>Advanced Btrfs options</summary>
                <TextInput mt="xs" label="Btrfs subvolume ID" inputMode="numeric" value={subvolume}
                  description="Leave empty for default, or enter 5 for top level."
                  error={!validSubvolume ? 'Enter a positive whole number.' : undefined}
                  onChange={e => setSubvolume(e.currentTarget.value)} />
              </details>
            )}

            <Group justify="flex-end">
              <Button variant="default" onClick={() => setStep(0)}>Back</Button>
              <Button disabled={!canStep1Next} onClick={() => {
                setStep(2);
                if (goal === 'format-mount' && activeFormatTarget && !formatPreview.data) {
                  formatPreview.mutate(activeFormatTarget.id);
                }
              }}>Review</Button>
            </Group>
          </Stack>
        )}

        {step === 2 && (
          <Stack gap="md">
            {mountMutation.isSuccess ? (
              <Stack gap="md">
                <Alert color="green" title="Drive is ready">
                  Mounted at <Code>{mountMutation.data.mount_path}</Code> ({mountMutation.data.read_only ? 'Read-only' : 'Read & write'}).
                </Alert>
                <Group justify="flex-end">
                  <Button variant="default" component={Link} to="/pools" onClick={close}>Open Pools &amp; Mounts</Button>
                  <Button onClick={close}>Done</Button>
                </Group>
              </Stack>
            ) : (
              <>
                <Title order={3} size="h4">Review setup</Title>
                <Stack gap={4}>
                  <Group justify="space-between"><Text size="sm" c="dimmed">Target</Text><Code>{goal === 'format-mount' ? activeFormatTarget?.device_path : activeMountDevice}</Code></Group>
                  <Group justify="space-between"><Text size="sm" c="dimmed">Action</Text><Badge variant="light" color={goal === 'format-mount' ? 'red' : 'blue'}>{goal === 'format-mount' ? 'Format ext4 + Mount' : `Mount (${effectiveFs})`}</Badge></Group>
                  <Group justify="space-between"><Text size="sm" c="dimmed">Mount name</Text><Code>{mountName}</Code></Group>
                  <Group justify="space-between"><Text size="sm" c="dimmed">Access</Text><Text size="sm">{readOnly ? 'Read-only' : 'Read & write'}</Text></Group>
                  <Group justify="space-between"><Text size="sm" c="dimmed">After restart</Text><Text size="sm">{persistent ? 'Persistent (fstab)' : 'Temporary'}</Text></Group>
                </Stack>

                {goal === 'format-mount' && (
                  <>
                    {formatPreview.isPending && <Text size="sm" c="dimmed">Requesting format safety preview…</Text>}
                    <ErrorNotice error={formatPreview.error} />
                    {formatPreview.data && !formatJobId && (
                      <>
                        <Alert color="red" title="Data will be permanently erased">
                          Formatting <Code>{formatPreview.data.target.device_path}</Code> ({bytes(formatPreview.data.target.size_bytes)}) as ext4 destroys all existing data on this target.
                        </Alert>
                        <Checkbox label={`I understand that all data on ${formatPreview.data.target.device_path} will be permanently deleted.`}
                          checked={eraseConfirmed} onChange={e => setEraseConfirmed(e.currentTarget.checked)} />
                      </>
                    )}
                    {formatJobId && (
                      <Alert color={formatJob.data?.state === 'failed' ? 'red' : 'blue'} title={`Format status: ${formatJob.data?.state ?? 'starting'}`}>
                        {formatJob.data?.state === 'succeeded' ? 'Format complete. Mounting filesystem…'
                          : formatJob.data?.state === 'failed' ? `Format failed${formatJob.data.failure?.code ? `: ${formatJob.data.failure.code}` : '.'}`
                          : 'Formatting in progress…'}
                      </Alert>
                    )}
                  </>
                )}

                <ErrorNotice error={submitFormat.error ?? formatJob.error ?? mountMutation.error} />
                {goal === 'mount-existing' && !mountMutation.isPending && !mountMutation.isError && (
                  <>
                    <QueryState pending={mounts.isFetching} error={mounts.error} retry={() => void mounts.refetch()} />
                    {mountsReady && !activeMountDevice && <Alert color="yellow">This device is no longer available to mount. Go back to select another device.</Alert>}
                  </>
                )}

                <Group justify="flex-end">
                  <Button variant="default" disabled={busy} onClick={() => setStep(1)}>Back</Button>
                  {goal === 'format-mount' ? (
                    <Button color="red" loading={busy}
                      disabled={!formatPreview.data || !eraseConfirmed || Boolean(formatJobId)}
                      onClick={() => { if (formatPreview.data) submitFormat.mutate(formatPreview.data.confirmation_token); }}>
                      Format &amp; mount
                    </Button>
                  ) : (
                    <Button loading={busy} disabled={!activeMountDevice || !effectiveFs}
                      onClick={() => {
                        if (!activeMountDevice || !effectiveFs) return;
                        mountMutation.mutate({
                          device_name: activeMountDevice,
                          name: mountName,
                          fs_type: effectiveFs,
                          read_only: readOnly,
                          persistent,
                          ...(parsedSubvolume != null && { subvolume_id: parsedSubvolume }),
                        });
                      }}>
                      Mount filesystem
                    </Button>
                  )}
                </Group>
              </>
            )}
          </Stack>
        )}
      </Stack>
    </Modal>
  );
}
