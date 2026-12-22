import { Alert, Badge, Box, Button, Group, Paper, Progress, SimpleGrid, Stack, Text, Title } from '@mantine/core';
import { Boxes, CircleAlert, Database, FolderOpen, HardDrive, ShieldCheck } from 'lucide-react';
import { useState } from 'react';
import { Link } from 'react-router-dom';
import { pseudoFilesystems } from './alerts';
import { HostAlertsPanel } from './alerts-ui';
import { useDrives, useMounted, usePartitions, useSnapraidArrays } from './storage-queries';
import { bytes, QueryState } from './ui';
import { PrepareDriveWizard } from './wizard';

const tasks = [
  { path: '/drives', title: 'Find a drive', detail: 'Identify devices, capacity, and storage reservations.', icon: HardDrive },
  { path: '/mounts', title: 'Access files', detail: 'See mounted folders or mount an existing filesystem.', icon: FolderOpen },
  { path: '/partitions', title: 'Manage partitions', detail: 'Inspect the disk layout or preview a change.', icon: Database },
  { path: '/pools', title: 'Combine folders', detail: 'Inspect or configure a mergerfs directory pool.', icon: Boxes },
];

const moreTools = [
  { path: '/format', name: 'Format storage' },
  { path: '/images', name: 'Disk images' },
  { path: '/capabilities', name: 'Capabilities' },
];

function CapacityBar({ used, total }: { used: number; total: number }) {
  const percent = total > 0 ? Math.min(100, Math.max(0, (used / total) * 100)) : 0;
  const color = percent >= 95 ? 'red' : percent >= 85 ? 'orange' : 'blue';
  return <Progress value={percent} color={color} size="sm" radius="xl" aria-label={`${Math.round(percent)}% used`} />;
}

export function Overview() {
  const [wizardDisk, setWizardDisk] = useState<string | null>(null);
  const drives = useDrives(true);
  const partitions = usePartitions(true);
  const mounts = useMounted();
  const snapraid = useSnapraidArrays();

  const allDrives = drives.data?.items ?? [];
  const allPartitions = partitions.data?.items ?? [];
  const allMounts = mounts.data?.items ?? [];
  const mountedDevices = new Set(allMounts.map(item => item.device));

  const unassigned = allDrives.filter(drive => {
    if (drive.read_only) return false;
    if (mountedDevices.has(drive.device_path)) return false;
    if ((drive.snapraid_info?.length ?? 0) > 0) return false;
    const children = allPartitions.filter(part => part.parent_name === drive.name);
    return children.every(part => !mountedDevices.has(part.device_path) && (part.snapraid_info?.length ?? 0) === 0);
  });

  const realMounts = allMounts.filter(item => !Object.hasOwn(pseudoFilesystems, item.fs_type));
  const pools = realMounts.filter(item => item.fs_type === 'fuse.mergerfs');
  const standaloneMounts = realMounts.filter(item => item.fs_type !== 'fuse.mergerfs');

  const capacitySource = pools.length > 0 ? pools : standaloneMounts;
  const capacityRows = capacitySource.filter(item => item.capacity && item.capacity.total_bytes > 0);
  const totalBytes = capacityRows.reduce((sum, item) => sum + (item.capacity?.total_bytes ?? 0), 0);
  const availableBytes = capacityRows.reduce((sum, item) => sum + (item.capacity?.available_bytes ?? 0), 0);
  const usedBytes = Math.max(0, totalBytes - availableBytes);

  const configuredArrays = (snapraid.data?.items ?? []).filter(item => item.configured);

  return (
    <Stack gap="xl">
      <HostAlertsPanel compact />

      {drives.isSuccess && partitions.isSuccess && mounts.isSuccess && unassigned.length > 0 && (
        <Alert color="blue" variant="light" title={`${unassigned.length} unassigned ${unassigned.length === 1 ? 'drive' : 'drives'} available`} icon={<HardDrive size={18} />}>
          <Stack gap="sm">
            <Text size="sm">These writable drives have no active mounts or SnapRAID roles yet.</Text>
            <Group gap="xs">
              {unassigned.slice(0, 6).map(drive => (
                <Badge key={drive.name} variant="default" size="md">{drive.name} · {bytes(drive.size_bytes)}</Badge>
              ))}
              {unassigned.length > 6 && <Badge variant="light">+{unassigned.length - 6} more</Badge>}
            </Group>
            <Group gap="xs">
              <Button size="xs" onClick={() => setWizardDisk(unassigned[0].name)}>Set up drive…</Button>
              <Button size="xs" variant="default" component={Link} to={`/drives?disk=${encodeURIComponent(unassigned[0].name)}`}>Inspect drives</Button>
              <Button size="xs" variant="subtle" component={Link} to={`/mounts?device=${encodeURIComponent(unassigned[0].name)}`}>Mount existing…</Button>
            </Group>
          </Stack>
        </Alert>
      )}

      <SimpleGrid cols={{ base: 1, md: 3 }}>
        <Paper withBorder p="md" radius="md">
          <Stack gap="sm" justify="space-between" h="100%">
            <Stack gap="xs">
              <Group justify="space-between">
                <Group gap="xs"><HardDrive size={18} aria-hidden="true" /><Text fw={650} size="sm">Drives</Text></Group>
                {drives.isSuccess && <Badge variant="light">{allDrives.length}</Badge>}
              </Group>
              <QueryState pending={drives.isPending} error={drives.error} retry={() => void drives.refetch()} />
              {drives.isSuccess && (
                <>
                  <Text size="xl" fw={700}>{bytes(allDrives.reduce((sum, item) => sum + item.size_bytes, 0))}</Text>
                  <Text size="sm" c="dimmed">
                    {allDrives.filter(item => !item.read_only).length} writable · {unassigned.length} unassigned
                  </Text>
                </>
              )}
            </Stack>
            <Button variant="default" size="xs" component={Link} to="/drives">Manage drives</Button>
          </Stack>
        </Paper>

        <Paper withBorder p="md" radius="md">
          <Stack gap="sm" justify="space-between" h="100%">
            <Stack gap="xs">
              <Group justify="space-between">
                <Group gap="xs"><Boxes size={18} aria-hidden="true" /><Text fw={650} size="sm">Pools &amp; Mounts</Text></Group>
                {mounts.isSuccess && <Badge variant="light">{pools.length} {pools.length === 1 ? 'pool' : 'pools'}</Badge>}
              </Group>
              <QueryState pending={mounts.isPending} error={mounts.error} retry={() => void mounts.refetch()} />
              {mounts.isSuccess && (
                <>
                  <Text size="xl" fw={700}>{totalBytes > 0 ? `${bytes(availableBytes)} free` : `${realMounts.length} mounted`}</Text>
                  {totalBytes > 0 && <CapacityBar used={usedBytes} total={totalBytes} />}
                  <Text size="sm" c="dimmed">
                    {totalBytes > 0 ? `${bytes(usedBytes)} used of ${bytes(totalBytes)} (${pools.length > 0 ? 'pools' : 'mounts'})` : `${standaloneMounts.length} standalone filesystems`}
                  </Text>
                </>
              )}
            </Stack>
            <Group gap="xs">
              <Button variant="default" size="xs" component={Link} to="/pools">Pools</Button>
              <Button variant="subtle" size="xs" component={Link} to="/mounts">Mounts</Button>
            </Group>
          </Stack>
        </Paper>

        <Paper withBorder p="md" radius="md">
          <Stack gap="sm" justify="space-between" h="100%">
            <Stack gap="xs">
              <Group justify="space-between">
                <Group gap="xs"><ShieldCheck size={18} aria-hidden="true" /><Text fw={650} size="sm">Protection</Text></Group>
                {snapraid.isSuccess && <Badge variant="light" color={configuredArrays.length > 0 ? 'blue' : 'gray'}>{configuredArrays.length} {configuredArrays.length === 1 ? 'array' : 'arrays'}</Badge>}
              </Group>
              <QueryState pending={snapraid.isPending} error={snapraid.error} retry={() => void snapraid.refetch()} />
              {snapraid.isSuccess && (configuredArrays.length === 0 ? (
                <Text size="sm" c="dimmed">No SnapRAID parity arrays configured. Parity does not replace a backup.</Text>
              ) : (
                <Stack gap={6}>
                  {configuredArrays.map(array => {
                    const ok = array.reachable && array.compatible && array.health !== 'corrupt';
                    const label = !array.reachable ? 'Unreachable' : !array.compatible ? 'Incompatible' : array.health === 'corrupt' ? 'Corruption reported' : array.health === 'passed' ? 'Healthy' : 'Configured';
                    return (
                      <Group key={array.id} justify="space-between" gap="xs">
                        <Text size="sm" fw={600}>{array.id}</Text>
                        <Badge size="sm" variant="light" color={ok ? 'green' : 'red'} leftSection={!ok ? <CircleAlert size={12} /> : undefined}>{label}</Badge>
                      </Group>
                    );
                  })}
                  <Text size="xs" c="dimmed">Check changed files before updating parity.</Text>
                </Stack>
              ))}
            </Stack>
            <Button variant="default" size="xs" component={Link} to="/protection">Open Protection</Button>
          </Stack>
        </Paper>
      </SimpleGrid>

      <Paper className="protection-highlight" p="lg" withBorder>
        <Box className="shortcut-icon"><ShieldCheck size={26} /></Box>
        <Stack gap="xs" align="start">
          <Text fw={650} size="sm" c="var(--desktop-accent-text)">Storage protection</Text>
          <Title order={2} size="h3">Check before updating parity</Title>
          <Text c="dimmed" size="sm">Compare changed files, review array health, and inspect SnapRAID activity. Parity does not replace a backup.</Text>
          <Button component={Link} to="/protection">Open Protection</Button>
        </Stack>
      </Paper>

      <section aria-labelledby="common-tasks">
        <Title id="common-tasks" order={2} size="h3" mb="xs">Common tasks</Title>
        <div className="task-list">{tasks.map(task => <Link className="task-link" key={task.path} to={task.path}>
          <span className="shortcut-icon"><task.icon size={21} /></span>
          <span><Text component="span" fw={650}>{task.title}</Text><Text component="span" size="sm" c="dimmed" display="block">{task.detail}</Text></span>
          <span aria-hidden="true">→</span>
        </Link>)}</div>
      </section>

      <details><summary>More storage tools</summary><Group mt="sm" gap="xs">{moreTools.map(page => <Button key={page.path} component={Link} to={page.path} variant="default">{page.name}</Button>)}</Group></details>
      {wizardDisk !== null && <PrepareDriveWizard initialDisk={wizardDisk || undefined} close={() => setWizardDisk(null)} />}
    </Stack>
  );
}
