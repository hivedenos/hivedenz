import { Alert, Badge, Button, Code, Group, Modal, Paper, Skeleton, Stack, Table, Text, Title } from '@mantine/core';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { useEffect, useRef, useState } from 'react';
import { ApiError, useStorage } from './api';
import type { components } from './schema';
import { bytes, ErrorNotice } from './ui';

type Container = components['schemas']['DockerContainer'] & { Id: string };
type DockerImage = components['schemas']['DockerImage'];
type DockerVolume = components['schemas']['DockerVolume'];

type UsageRow = {
  category: string;
  total: number | null;
  active: number | null;
  size: number | null;
  reclaimable: number | null;
};

type CleanupCandidate = { id: string; label: string };
type PruneKind = 'prune-containers' | 'prune-images' | 'prune-volumes';

type CleanupConfirm =
  | { kind: PruneKind; candidates: CleanupCandidate[] }
  | { kind: 'remove-image'; id: string; label: string }
  | { kind: 'remove-volume'; name: string };

const imagesKey = ['docker', 'images'] as const;
const volumesKey = ['docker', 'volumes'] as const;
const containersKey = ['docker', 'containers'] as const;

function num(value: unknown): number | null {
  return typeof value === 'number' && Number.isFinite(value) ? value : null;
}

function asRecord(value: unknown): Record<string, unknown> | null {
  return value && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, unknown> : null;
}

function parseModernUsage(category: string, raw: unknown): UsageRow | null {
  const entry = asRecord(raw);
  if (!entry) return null;
  return {
    category,
    total: num(entry.TotalCount),
    active: num(entry.ActiveCount),
    size: num(entry.TotalSize),
    reclaimable: num(entry.Reclaimable),
  };
}

function parseDiskUsage(raw: Record<string, unknown> | undefined): UsageRow[] {
  if (!raw) return [];
  const modern = [
    parseModernUsage('Images', raw.ImageUsage),
    parseModernUsage('Containers', raw.ContainerUsage),
    parseModernUsage('Volumes', raw.VolumeUsage),
    parseModernUsage('Build cache', raw.BuildCacheUsage),
  ].filter((row): row is UsageRow => row !== null);
  if (modern.length > 0) return modern;

  const rows: UsageRow[] = [];
  if (Array.isArray(raw.Images) || raw.LayersSize != null) {
    const items = Array.isArray(raw.Images) ? raw.Images.map(asRecord).filter((v): v is Record<string, unknown> => v !== null) : [];
    const active = items.filter(item => (num(item.Containers) ?? 0) > 0).length;
    const size = num(raw.LayersSize) ?? items.reduce((sum, item) => sum + (num(item.Size) ?? 0), 0);
    rows.push({ category: 'Images', total: items.length, active, size, reclaimable: null });
  }
  if (Array.isArray(raw.Containers)) {
    const items = raw.Containers.map(asRecord).filter((v): v is Record<string, unknown> => v !== null);
    const active = items.filter(item => item.State === 'running').length;
    const size = items.reduce((sum, item) => sum + (num(item.SizeRw) ?? 0), 0);
    rows.push({ category: 'Containers', total: items.length, active, size, reclaimable: null });
  }
  if (Array.isArray(raw.Volumes)) {
    const items = raw.Volumes.map(asRecord).filter((v): v is Record<string, unknown> => v !== null);
    const active = items.filter(item => (num(asRecord(item.UsageData)?.RefCount) ?? 0) > 0).length;
    const size = items.reduce((sum, item) => sum + Math.max(0, num(asRecord(item.UsageData)?.Size) ?? 0), 0);
    rows.push({ category: 'Volumes', total: items.length, active, size, reclaimable: null });
  }
  if (Array.isArray(raw.BuildCache)) {
    const items = raw.BuildCache.map(asRecord).filter((v): v is Record<string, unknown> => v !== null);
    const active = items.filter(item => item.InUse === true).length;
    const size = items.reduce((sum, item) => sum + (num(item.Size) ?? 0), 0);
    const reclaimable = items.filter(item => item.InUse !== true).reduce((sum, item) => sum + (num(item.Size) ?? 0), 0);
    rows.push({ category: 'Build cache', total: items.length, active, size, reclaimable });
  }
  return rows;
}

function imageLabel(image: DockerImage) {
  const tags = image.RepoTags?.filter(tag => tag && tag !== '<none>:<none>') ?? [];
  if (tags.length) return tags.join(', ');
  return image.Id ? image.Id.replace(/^sha256:/, '').slice(0, 12) : 'Untagged image';
}

function SectionState({ pending, error, retry }: { pending: boolean; error: unknown; retry: () => void }) {
  if (pending) return <Stack gap="xs" role="status" aria-label="Loading Docker storage"><Skeleton height={32} /><Skeleton height={32} /></Stack>;
  if (!error) return null;
  if (error instanceof ApiError && error.code === 'docker_disabled') {
    return <Alert color="gray" title="Docker is disabled">Docker is not enabled on this Hivedenz server.</Alert>;
  }
  return <Stack gap="xs"><ErrorNotice error={error} /><Group><Button variant="default" size="compact-sm" onClick={retry}>Try again</Button></Group></Stack>;
}

export default function DockerDiskUsage({ containers, inventoryReady, refreshing, loadingInventory, volumePruneJobId, setVolumePruneJobId }: {
  containers: Container[];
  inventoryReady: boolean;
  refreshing: boolean;
  loadingInventory: boolean;
  volumePruneJobId: string | null;
  setVolumePruneJobId: (id: string | null) => void;
}) {
  const { client, request } = useStorage();
  const cache = useQueryClient();
  const [usageJobId, setUsageJobId] = useState<string | null>(null);
  const [confirm, setConfirm] = useState<CleanupConfirm | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const autoMeasured = useRef(false);

  const images = useQuery({
    queryKey: imagesKey,
    queryFn: ({ signal }) => request(client.GET('/docker/images', { signal })),
  });
  const volumes = useQuery({
    queryKey: volumesKey,
    queryFn: ({ signal }) => request(client.GET('/docker/volumes', { signal })),
  });

  const measure = useMutation({
    mutationFn: () => request(client.POST('/docker/system/disk-usage')),
    onSuccess: job => setUsageJobId(job.id),
  });
  const usageJob = useQuery({
    queryKey: ['docker', 'job', usageJobId],
    queryFn: ({ signal }) => request(client.GET('/docker/jobs/{id}', {
      params: { path: { id: usageJobId! } }, signal,
    })),
    enabled: usageJobId != null,
    retry: false,
    refetchInterval: query => {
      const state = query.state.data?.state;
      return !state || state === 'queued' || state === 'running' ? 1000 : false;
    },
    gcTime: 0,
  });

  const volumePruneJob = useQuery({
    queryKey: ['docker', 'job', volumePruneJobId],
    queryFn: ({ signal }) => request(client.GET('/docker/jobs/{id}', {
      params: { path: { id: volumePruneJobId! } }, signal,
    })),
    enabled: volumePruneJobId != null,
    retry: false,
    refetchOnWindowFocus: false,
    refetchInterval: query => {
      if (query.state.error) return false;
      const state = query.state.data?.state;
      return !state || state === 'queued' || state === 'running' ? 1000 : false;
    },
  });
  const volumePruneState = volumePruneJob.data?.state;
  const volumePruneMissing = volumePruneState !== 'succeeded' && volumePruneState !== 'failed' &&
    volumePruneJob.error instanceof ApiError && volumePruneJob.error.status === 404;
  const volumePruneSettled = volumePruneState === 'succeeded' || volumePruneState === 'failed' || volumePruneMissing;

  useEffect(() => {
    if (volumePruneSettled) {
      autoMeasured.current = true;
      void cache.invalidateQueries({ queryKey: volumesKey });
      measure.mutate();
    } else if (!autoMeasured.current) {
      autoMeasured.current = true;
      measure.mutate();
    }
  }, [cache, measure.mutate, volumePruneSettled]);

  const cleanup = useMutation({
    mutationFn: async (action: CleanupConfirm) => {
      switch (action.kind) {
        case 'prune-containers': {
          const res = await request(client.POST('/docker/containers/prune', {}));
          const deleted = res.ContainersDeleted?.length ?? 0;
          return `Removed ${deleted} stopped container${deleted === 1 ? '' : 's'} and reclaimed ${bytes(res.SpaceReclaimed ?? 0)}.`;
        }
        case 'prune-images': {
          const res = await request(client.POST('/docker/images/prune', {}));
          const deleted = res.ImagesDeleted?.length ?? 0;
          return `Removed ${deleted} image reference${deleted === 1 ? '' : 's'} and reclaimed ${bytes(res.SpaceReclaimed ?? 0)}.`;
        }
        case 'prune-volumes': {
          const job = await request(client.POST('/docker/volumes/prune', {
            params: { query: { filters: JSON.stringify({ all: ['true'] }) } },
          }));
          return { jobId: job.id };
        }
        case 'remove-image': {
          const res = await request(client.DELETE('/docker/images/{id}', { params: { path: { id: action.id } } }));
          return `Removed image ${action.label} (${res.items.length} layer reference${res.items.length === 1 ? '' : 's'}).`;
        }
        case 'remove-volume': {
          await request(client.DELETE('/docker/volumes/{name}', { params: { path: { name: action.name } } }));
          return `Removed volume ${action.name}.`;
        }
      }
    },
    onSuccess: async result => {
      setConfirm(null);
      if (typeof result !== 'string') {
        setVolumePruneJobId(result.jobId);
        return;
      }
      setNotice(result);
      await Promise.all([
        cache.invalidateQueries({ queryKey: imagesKey }),
        cache.invalidateQueries({ queryKey: volumesKey }),
        cache.invalidateQueries({ queryKey: containersKey }),
      ]);
      measure.mutate();
    },
  });

  // Build container reference maps so operators see active usage before deleting anything.
  const imageRefs = new Map<string, string[]>();
  const volumeRefs = new Map<string, string[]>();
  for (const container of containers) {
    const label = container.Names?.[0]?.replace(/^\//, '') || container.Id.slice(0, 12);
    if (container.ImageID) {
      const list = imageRefs.get(container.ImageID);
      if (list) list.push(label);
      else imageRefs.set(container.ImageID, [label]);
    }
    if (!container.ImageID && container.Image) {
      const list = imageRefs.get(container.Image);
      if (list) list.push(label);
      else imageRefs.set(container.Image, [label]);
    }
    for (const mount of container.Mounts ?? []) {
      if (mount.Type === 'volume' && mount.Name) {
        const list = volumeRefs.get(mount.Name);
        if (list) list.push(label);
        else volumeRefs.set(mount.Name, [label]);
      }
    }
  }

  const usageState = usageJob.data?.state;
  const measuring = measure.isPending || (usageJobId != null && !usageJob.isError && (!usageState || usageState === 'queued' || usageState === 'running'));
  const usageRows = usageState === 'succeeded' ? parseDiskUsage(usageJob.data?.result) : [];
  const imageItems = images.data?.items ?? [];
  const volumeItems = volumes.data?.Volumes ?? [];
  const volumeWarnings = volumes.data?.Warnings ?? [];
  const stoppedContainers = containers.filter(({ State }) => State === 'created' || State === 'exited' || State === 'dead');
  const statesKnown = inventoryReady && containers.every(({ State }) =>
    State === 'created' || State === 'exited' || State === 'dead' || State === 'running' ||
    State === 'paused' || State === 'restarting' || State === 'removing');
  const imageRefsKnown = inventoryReady && containers.every(({ ImageID }) => !!ImageID);
  const volumeRefsKnown = inventoryReady && containers.every(({ Mounts }) =>
    Array.isArray(Mounts) && Mounts.every(mount => !!mount.Type && (mount.Type !== 'volume' || !!mount.Name)));
  const imageRows = imageItems.map(image => {
    const id = image.Id ?? '';
    const label = imageLabel(image);
    const names = new Set(imageRefs.get(id));
    for (const tag of image.RepoTags ?? []) for (const name of imageRefs.get(tag) ?? []) names.add(name);
    const count = image.Containers ?? 0;
    const referenced = names.size > 0 || count > 0;
    const reference = names.size > 0 ? `Referenced by ${[...names].join(', ')}` :
      count > 0 ? `Referenced by ${count} container${count === 1 ? '' : 's'}` : null;
    return { image, id, label, reference, candidate: !!id && !referenced && imageRefsKnown };
  });
  const volumeRows = volumeItems.map(volume => {
    const names = volumeRefs.get(volume.Name) ?? [];
    const usage = asRecord(volume.UsageData);
    const size = num(usage?.Size);
    const count = num(usage?.RefCount) ?? 0;
    const referenced = names.length > 0 || count > 0;
    const reference = names.length > 0 ? `Mounted by ${names.join(', ')}` :
      count > 0 ? `Referenced by ${count} container${count === 1 ? '' : 's'}` : null;
    return { volume, size, reference, candidate: !referenced && volumeRefsKnown };
  });
  const imagesReady = images.isSuccess && !images.isFetching;
  // A list response can succeed while a volume driver reports an incomplete inventory.
  const volumesKnown = volumes.isSuccess && volumeWarnings.length === 0;
  const volumesReady = volumesKnown && !volumes.isFetching;
  const imageCandidates = imagesReady ? imageRows.filter(row => row.candidate) : [];
  const volumeCandidates = volumesReady ? volumeRows.filter(row => row.candidate) : [];
  const volumePrunePending = volumePruneJobId != null && !volumePruneSettled;
  const canClean = inventoryReady && !refreshing && !cleanup.isPending && !volumePrunePending;
  const canPruneContainers = canClean && statesKnown && stoppedContainers.length > 0;
  const canPruneImages = canClean && imageCandidates.length > 0;
  const canPruneVolumes = canClean && volumeCandidates.length > 0;

  function pruneCandidates(kind: PruneKind): CleanupCandidate[] {
    switch (kind) {
      case 'prune-containers': return canPruneContainers ? stoppedContainers.map(container => ({
        id: container.Id, label: container.Names?.[0]?.replace(/^\//, '') || container.Id.slice(0, 12),
      })) : [];
      case 'prune-images': return canPruneImages ? imageCandidates.map(({ id, label }) => ({ id, label })) : [];
      case 'prune-volumes': return canPruneVolumes ? volumeCandidates.map(({ volume: { Name } }) => ({ id: Name, label: Name })) : [];
    }
  }

  function openCleanup(action: CleanupConfirm) {
    cleanup.reset();
    setNotice(null);
    setVolumePruneJobId(null);
    setConfirm(action);
  }

  function reviewPrune(kind: PruneKind) {
    const candidates = pruneCandidates(kind);
    if (candidates.length) openCleanup({ kind, candidates });
  }

  const candidates = confirm && 'candidates' in confirm ? confirm.candidates : null;
  const currentCandidates = confirm && 'candidates' in confirm ? pruneCandidates(confirm.kind) : null;
  const reviewChanged = !!(candidates && currentCandidates?.length && (
    candidates.length !== currentCandidates.length || !sameCandidates(candidates, currentCandidates)
  ));
  const confirmAllowed = !!confirm && canClean && ('candidates' in confirm
    ? !!currentCandidates?.length && !reviewChanged
    : confirm.kind === 'remove-image'
      ? imageCandidates.some(row => row.id === confirm.id)
      : volumeCandidates.some(row => row.volume.Name === confirm.name));

  const pruned = volumePruneJob.data?.result;
  const deleted = pruned?.VolumesDeleted?.length ?? 0;
  const cleanupNotice = volumePruneState === 'succeeded'
    ? `Removed ${deleted} unused volume${deleted === 1 ? '' : 's'} and reclaimed ${bytes(pruned?.SpaceReclaimed ?? 0)}.`
    : notice;

  return <Stack gap="lg">
    <Text c="dimmed">Review Docker disk usage and container references before removing unused images, volumes, or stopped containers.</Text>
    {loadingInventory ? <Text size="sm" role="status">Checking container references…</Text> :
      !inventoryReady && <Alert color="orange" title="Container inventory not verified">
        Cleanup is unavailable until Docker Manager can verify the container list. Use Refresh to check again.
      </Alert>}
    {cleanupNotice && <Alert color="teal" role="status" title="Cleanup completed">{cleanupNotice}</Alert>}
    {volumePrunePending && !volumePruneJob.isError && <Text size="sm" role="status">
      {volumePruneState === 'running' ? 'Pruning unused volumes…' : 'Volume prune queued…'}
    </Text>}
    {volumePruneState === 'failed' && <Alert color="red" title="Volume prune failed">
      {volumePruneJob.data?.failure === 'DockerTimeout'
        ? 'Docker did not respond before the job’s timeout.'
        : `Docker could not complete volume prune (${volumePruneJob.data?.failure_message ?? volumePruneJob.data?.failure ?? 'unknown error'}).`}
      {' '}Some volumes may already have been deleted. Check the volume list before retrying.
    </Alert>}
    {volumePruneMissing && <Alert color="orange" title="Volume prune result unavailable">
      The server no longer has this job. Check the volume list before retrying.
    </Alert>}
    {volumePrunePending && volumePruneJob.isError && <Stack gap="xs">
      <ErrorNotice error={volumePruneJob.error} />
      <Group><Button variant="default" size="compact-sm" loading={volumePruneJob.isFetching}
        onClick={() => void volumePruneJob.refetch()}>Check prune status</Button></Group>
    </Stack>}
    <ErrorNotice error={cleanup.error} />

    <Paper component="section" aria-label="Engine disk usage" withBorder p="md">
      <Stack gap="sm">
        <Group justify="space-between" align="start">
          <div>
            <Title order={2} size="h4">Engine disk usage</Title>
            <Text size="sm" c="dimmed">Measured on demand from the Docker Engine.</Text>
          </div>
          <Button variant="default" size="compact-sm" loading={measuring} onClick={() => { measure.reset(); measure.mutate(); }}>Refresh usage</Button>
        </Group>
        {measuring && <Text size="sm" role="status">Measuring Docker disk usage…</Text>}
        <ErrorNotice error={measure.error || usageJob.error} />
        {usageState === 'failed' && <Alert color="red" title="Disk usage failed">Docker could not measure disk usage ({usageJob.data?.failure_message ?? usageJob.data?.failure ?? 'unknown error'}).</Alert>}
        {usageRows.length > 0 && <Table>
          <Table.Thead>
            <Table.Tr>
              <Table.Th>Category</Table.Th>
              <Table.Th ta="right">Total</Table.Th>
              <Table.Th ta="right">Active</Table.Th>
              <Table.Th ta="right">Size</Table.Th>
              <Table.Th ta="right">Reclaimable</Table.Th>
            </Table.Tr>
          </Table.Thead>
          <Table.Tbody>
            {usageRows.map(row => <Table.Tr key={row.category}>
              <Table.Td>{row.category}</Table.Td>
              <Table.Td ta="right" style={{ fontVariantNumeric: 'tabular-nums' }}>{row.total ?? '—'}</Table.Td>
              <Table.Td ta="right" style={{ fontVariantNumeric: 'tabular-nums' }}>{row.active ?? '—'}</Table.Td>
              <Table.Td ta="right" style={{ fontVariantNumeric: 'tabular-nums' }}>{row.size != null ? bytes(row.size) : '—'}</Table.Td>
              <Table.Td ta="right" style={{ fontVariantNumeric: 'tabular-nums' }}>{row.reclaimable != null ? bytes(row.reclaimable) : '—'}</Table.Td>
            </Table.Tr>)}
          </Table.Tbody>
        </Table>}
      </Stack>
    </Paper>

    <Paper component="section" aria-label="Stopped containers" withBorder p="md">
      <Group justify="space-between" align="center">
        <div>
          <Title order={2} size="h4">Stopped containers</Title>
          <Text size="sm" c="dimmed">
            {!statesKnown ? 'Docker Manager could not verify which containers are stopped.' : stoppedContainers.length === 0
              ? 'No stopped containers are currently present.'
              : `${stoppedContainers.length} stopped container${stoppedContainers.length === 1 ? '' : 's'} can be reviewed for pruning.`}
          </Text>
        </div>
        <Button variant="default" size="compact-sm" disabled={!canPruneContainers}
          onClick={() => reviewPrune('prune-containers')}>
          Review stopped containers
        </Button>
      </Group>
    </Paper>

    <Paper component="section" aria-label="Docker images" withBorder p="md">
      <Stack gap="sm">
        <Group justify="space-between" align="start">
          <div>
            <Title order={2} size="h4">Images</Title>
            <Text size="sm" c="dimmed">{imageRefsKnown ? 'Images referenced by any container cannot be removed here.' : 'Image cleanup requires a complete list of container image IDs.'}</Text>
          </div>
          <Button variant="default" size="compact-sm" disabled={!canPruneImages}
            onClick={() => reviewPrune('prune-images')}>
            Review image cleanup
          </Button>
        </Group>
        <SectionState pending={images.isPending} error={images.error} retry={() => void images.refetch()} />
        {!images.isPending && !images.error && !imageItems.length && <Text size="sm" c="dimmed">No local images found.</Text>}
        {imageItems.length > 0 && <Table>
          <Table.Thead>
            <Table.Tr>
              <Table.Th>Image</Table.Th>
              <Table.Th ta="right">Size</Table.Th>
              <Table.Th>References</Table.Th>
              <Table.Th ta="right">Action</Table.Th>
            </Table.Tr>
          </Table.Thead>
          <Table.Tbody>
            {imageRows.map(({ image, id, label, reference, candidate }) => <Table.Tr key={id || label}>
                <Table.Td>
                  <Text size="sm" fw={650}>{label}</Text>
                  {id && <Text size="xs" c="dimmed"><Code>{id.replace(/^sha256:/, '').slice(0, 12)}</Code></Text>}
                </Table.Td>
                <Table.Td ta="right" style={{ fontVariantNumeric: 'tabular-nums' }}>{bytes(image.Size)}</Table.Td>
                <Table.Td>
                  <CleanupReference reference={reference} known={imageRefsKnown && images.isSuccess} />
                </Table.Td>
                <Table.Td ta="right">
                  <Button variant="default" size="compact-sm" disabled={!candidate || !imagesReady || !canClean}
                    aria-label={`Remove image ${label}`}
                    onClick={() => openCleanup({ kind: 'remove-image', id, label })}>
                    Remove
                  </Button>
                </Table.Td>
              </Table.Tr>)}
          </Table.Tbody>
        </Table>}
      </Stack>
    </Paper>

    <Paper component="section" aria-label="Docker volumes" withBorder p="md">
      <Stack gap="sm">
        <Group justify="space-between" align="start">
          <div>
            <Title order={2} size="h4">Volumes</Title>
            <Text size="sm" c="dimmed">Removing a volume permanently erases its stored data.</Text>
            {!volumeRefsKnown && <Text size="sm" c="dimmed">Volume cleanup requires a complete list of container mounts.</Text>}
            {volumeWarnings.length > 0 && <Text size="sm" c="dimmed">Volume cleanup is unavailable while Docker reports inventory warnings.</Text>}
          </div>
          <Button variant="light" color="red" size="compact-sm" disabled={!canPruneVolumes}
            onClick={() => reviewPrune('prune-volumes')}>
            Review volume cleanup
          </Button>
        </Group>
        {volumeWarnings.map((warning, index) => <Alert key={index} color="orange" title="Docker volume warning">{warning}</Alert>)}
        <SectionState pending={volumes.isPending} error={volumes.error} retry={() => void volumes.refetch()} />
        {!volumes.isPending && !volumes.error && !volumeItems.length && <Text size="sm" c="dimmed">No Docker volumes found.</Text>}
        {volumeItems.length > 0 && <Table>
          <Table.Thead>
            <Table.Tr>
              <Table.Th>Volume</Table.Th>
              <Table.Th>Driver</Table.Th>
              <Table.Th ta="right">Size</Table.Th>
              <Table.Th>References</Table.Th>
              <Table.Th ta="right">Action</Table.Th>
            </Table.Tr>
          </Table.Thead>
          <Table.Tbody>
            {volumeRows.map(({ volume, size, reference, candidate }) => <Table.Tr key={volume.Name}>
                <Table.Td><Code>{volume.Name}</Code></Table.Td>
                <Table.Td>{volume.Driver}</Table.Td>
                <Table.Td ta="right" style={{ fontVariantNumeric: 'tabular-nums' }}>{size != null && size >= 0 ? bytes(size) : 'Not reported'}</Table.Td>
                <Table.Td>
                  <CleanupReference reference={reference} known={volumeRefsKnown && volumesKnown} />
                </Table.Td>
                <Table.Td ta="right">
                  <Button variant="light" color="red" size="compact-sm" disabled={!candidate || !volumesReady || !canClean}
                    aria-label={`Remove volume ${volume.Name}`}
                    onClick={() => openCleanup({ kind: 'remove-volume', name: volume.Name })}>
                    Remove
                  </Button>
                </Table.Td>
              </Table.Tr>)}
          </Table.Tbody>
        </Table>}
      </Stack>
    </Paper>

    <Modal centered opened={confirm != null} onClose={() => { if (!cleanup.isPending) setConfirm(null); }}
      closeOnClickOutside={!cleanup.isPending} closeOnEscape={!cleanup.isPending} withCloseButton={!cleanup.isPending}
      title={confirm ? cleanupTitle(confirm) : ''}>
      {confirm && <Stack>
        <Text size="sm">{cleanupDescription(confirm)}</Text>
        {candidates && <div>
          <Text size="sm" fw={650}>Candidates at the start of this review ({candidates.length})</Text>
          <Text size="sm" c="dimmed">This list is an estimate. Prune runs on the whole Docker host and may remove resources other than those listed.</Text>
          <Stack component="ul" aria-label="Cleanup candidates" tabIndex={0} gap={4} my="xs" ps="md" className="docker-cleanup-candidates">
            {candidates.map(({ id, label }) => <li key={id}><Code>{label}</Code></li>)}
          </Stack>
        </div>}
        {reviewChanged ? <Alert color="orange" title="Cleanup candidates changed" role="status">
          Review the updated list before confirming.
        </Alert> : !confirmAllowed && !cleanup.isPending && <Text size="sm" role="status">
          Cleanup is unavailable while inventory is being refreshed or no longer supports this action.
        </Text>}
        {(confirm.kind === 'prune-volumes' || confirm.kind === 'remove-volume') && (
          <Alert color="red" title="Data will be permanently erased">
            A volume with no container references can still hold application data or backups. Hivedenz cannot recover deleted files.
          </Alert>
        )}
        <ErrorNotice error={cleanup.error} />
        <Group justify="end">
          <Button data-autofocus variant="default" disabled={cleanup.isPending} onClick={() => setConfirm(null)}>Cancel</Button>
          {reviewChanged && 'candidates' in confirm
            ? <Button onClick={() => reviewPrune(confirm.kind)}>Review updated list</Button>
            : <Button color="red" loading={cleanup.isPending} disabled={!confirmAllowed} onClick={() => cleanup.mutate(confirm)}>{cleanupActionLabel(confirm)}</Button>}
        </Group>
      </Stack>}
    </Modal>
  </Stack>;
}

function sameCandidates(reviewed: CleanupCandidate[], current: CleanupCandidate[]) {
  const labels = new Map(current.map(({ id, label }) => [id, label]));
  return reviewed.every(({ id, label }) => labels.get(id) === label);
}

function CleanupReference({ reference, known }: { reference: string | null; known: boolean }) {
  if (reference) return <Text size="sm">{reference}</Text>;
  return <Badge variant="light" color={known ? 'gray' : 'orange'} className="docker-state">
    {known ? 'No references found' : 'References unknown'}
  </Badge>;
}

function cleanupTitle(action: CleanupConfirm) {
  switch (action.kind) {
    case 'prune-containers': return 'Prune stopped containers?';
    case 'prune-images': return 'Prune unused images?';
    case 'prune-volumes': return 'Prune all unused local volumes?';
    case 'remove-image': return `Remove image ${action.label}?`;
    case 'remove-volume': return `Remove volume ${action.name}?`;
  }
}

function cleanupDescription(action: CleanupConfirm) {
  switch (action.kind) {
    case 'prune-containers': return 'Docker will delete all stopped containers and their writable layers. Attached volumes are not deleted.';
    case 'prune-images': return 'Docker will remove eligible dangling or unused images according to Engine prune rules. Active images referenced by containers are kept.';
    case 'prune-volumes': return 'Docker will permanently delete unused local volumes, including named and anonymous volumes, and all their data. Volumes referenced by any container, even a stopped one, are kept.';
    case 'remove-image': return `Docker will remove local image ${action.label}. If needed later, it must be pulled again.`;
    case 'remove-volume': return `Docker will permanently delete volume ${action.name} and all data stored inside it.`;
  }
}

function cleanupActionLabel(action: CleanupConfirm) {
  switch (action.kind) {
    case 'prune-containers': return 'Prune stopped containers';
    case 'prune-images': return 'Prune unused images';
    case 'prune-volumes': return 'Prune all unused local volumes';
    case 'remove-image': return 'Remove image';
    case 'remove-volume': return 'Remove volume';
  }
}
