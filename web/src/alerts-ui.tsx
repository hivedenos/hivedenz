import { Alert, Badge, Button, Group, Paper, SegmentedControl, Skeleton, Stack, Text, Title } from '@mantine/core';
import { useQuery } from '@tanstack/react-query';
import { AlertTriangle, Bell, CircleCheck } from 'lucide-react';
import { useState } from 'react';
import { Link } from 'react-router-dom';
import { ApiError, useStorage } from './api';
import { evaluateHostAlerts } from './alerts';
import type { AlertCategory, HostAlert } from './alerts';

export interface HostAlertsSnapshot {
  alerts: HostAlert[];
  criticalCount: number;
  warningCount: number;
  pending: boolean;
  dockerEnabled: boolean;
  snapraidCount: number;
  mountCount: number;
  refresh: () => void;
}

function errorText(error: unknown): string | undefined {
  if (!error) return undefined;
  return error instanceof Error ? error.message : 'The server request failed.';
}

export function useHostAlerts(): HostAlertsSnapshot {
  const { client, request } = useStorage();
  const mounts = useQuery({
    queryKey: ['storage', 'mounts', {}],
    queryFn: ({ signal }) => request(client.GET('/storage/mounts', { signal, params: { query: {} } })),
  });
  const snapraid = useQuery({
    queryKey: ['storage', 'snapraid', 'arrays'],
    queryFn: ({ signal }) => request(client.GET('/storage/snapraid/arrays', { signal })),
  });
  const dockerPing = useQuery({
    queryKey: ['docker', 'ping'],
    queryFn: ({ signal }) => request(client.GET('/docker/system/ping', { signal })),
  });
  const dockerDisabled = dockerPing.error instanceof ApiError && dockerPing.error.code === 'docker_disabled';
  const dockerReady = !dockerDisabled && dockerPing.data?.ok === true;
  const containers = useQuery({
    queryKey: ['docker', 'containers'],
    enabled: dockerReady,
    queryFn: ({ signal }) => request(client.GET('/docker/containers', { params: { query: { all: true } }, signal })),
  });
  const stacks = useQuery({
    queryKey: ['docker', 'stacks'],
    enabled: dockerReady,
    queryFn: ({ signal }) => request(client.GET('/docker/stacks', { signal })),
  });

  const stackStoreDisabled = stacks.error instanceof ApiError && stacks.error.code === 'docker_stack_store_disabled';
  const alerts = evaluateHostAlerts({
    mounts: mounts.data?.items,
    mountsError: errorText(mounts.error),
    snapraid: snapraid.data?.items,
    snapraidError: errorText(snapraid.error),
    dockerEnabled: !dockerDisabled,
    dockerPingOk: dockerPing.data?.ok,
    dockerPingError: dockerDisabled ? undefined : errorText(dockerPing.error),
    containers: containers.data?.items,
    containersError: errorText(containers.error),
    stacks: stacks.data?.items,
    stacksError: stackStoreDisabled ? undefined : errorText(stacks.error),
  });

  let criticalCount = 0;
  let warningCount = 0;
  for (const alert of alerts) {
    if (alert.severity === 'critical') criticalCount += 1;
    else warningCount += 1;
  }

  return {
    alerts,
    criticalCount,
    warningCount,
    pending: mounts.isPending || snapraid.isPending || dockerPing.isPending,
    dockerEnabled: !dockerDisabled,
    snapraidCount: snapraid.data?.items.filter(item => item.configured).length ?? 0,
    mountCount: mounts.data?.items.length ?? 0,
    refresh: () => {
      void mounts.refetch();
      void snapraid.refetch();
      void dockerPing.refetch();
      if (dockerReady) {
        void containers.refetch();
        void stacks.refetch();
      }
    },
  };
}

const categoryLabels: Record<AlertCategory, string> = {
  storage: 'Storage',
  protection: 'Protection',
  docker: 'Docker',
};

function AlertRow({ alert }: { alert: HostAlert }) {
  const color = alert.severity === 'critical' ? 'red' : 'orange';
  return <Alert color={color} title={alert.title} icon={<AlertTriangle size={18} />}>
    <Stack gap="xs">
      <Group gap="xs">
        <Badge size="xs" variant="light" color={color}>{alert.severity}</Badge>
        <Badge size="xs" variant="light" color="gray">{categoryLabels[alert.category]}</Badge>
      </Group>
      <Text size="sm">{alert.detail}</Text>
      <Group><Button component={Link} to={alert.to} variant="default" size="compact-sm">{alert.actionLabel}</Button></Group>
    </Stack>
  </Alert>;
}

export function DesktopAlertsBanner({ snapshot }: { snapshot: HostAlertsSnapshot }) {
  if (snapshot.pending) return null;
  if (snapshot.alerts.length === 0) {
    return <Paper component="section" aria-label="Host health" withBorder p="md">
      <Group justify="space-between" align="center">
        <Group gap="xs">
          <CircleCheck size={18} aria-hidden="true" />
          <Text size="sm" fw={600}>No active host health alerts</Text>
        </Group>
        <Button component={Link} to="/alerts" variant="default" size="compact-sm">View health</Button>
      </Group>
    </Paper>;
  }
  const top = snapshot.alerts[0];
  const color = snapshot.criticalCount > 0 ? 'red' : 'orange';
  return <Alert component="section" aria-label="Host health alerts" color={color} icon={<Bell size={18} />}
    title={`${snapshot.alerts.length} host health alert${snapshot.alerts.length === 1 ? '' : 's'} require attention`}>
    <Stack gap="xs">
      <Text size="sm">{top.title}: {top.detail}</Text>
      <Group gap="xs">
        <Button component={Link} to="/alerts" variant="default" size="compact-sm">Review all alerts</Button>
        <Button component={Link} to={top.to} variant="subtle" size="compact-sm">{top.actionLabel}</Button>
      </Group>
    </Stack>
  </Alert>;
}

export function HostAlertsPanel({ compact = false }: { compact?: boolean }) {
  const snapshot = useHostAlerts();
  const [filter, setFilter] = useState<'all' | AlertCategory>('all');
  const visible = filter === 'all' ? snapshot.alerts : snapshot.alerts.filter(alert => alert.category === filter);
  const items = compact ? visible.slice(0, 3) : visible;

  return <Paper component="section" aria-label="Host health alerts" withBorder p="md">
    <Stack gap="sm">
      <Group justify="space-between" align="start">
        <div>
          <Title order={2} size="h4">Host health alerts</Title>
          <Text size="sm" c="dimmed">
            Checks mounted filesystem space, SnapRAID disk and array health, and Docker workload status.
          </Text>
        </div>
        <Group gap="xs">
          {snapshot.criticalCount > 0 && <Badge variant="light" color="red">{snapshot.criticalCount} critical</Badge>}
          {snapshot.warningCount > 0 && <Badge variant="light" color="orange">{snapshot.warningCount} warning</Badge>}
          {!snapshot.pending && snapshot.alerts.length === 0 && <Badge variant="light" color="teal">Healthy</Badge>}
          <Button variant="default" size="compact-sm" onClick={snapshot.refresh}>Refresh checks</Button>
        </Group>
      </Group>

      {!compact && <SegmentedControl size="xs" value={filter} onChange={value => setFilter(value as 'all' | AlertCategory)} data={[
        { value: 'all', label: `All (${snapshot.alerts.length})` },
        { value: 'storage', label: 'Storage' },
        { value: 'protection', label: 'Protection' },
        { value: 'docker', label: 'Docker' },
      ]} />}

      {snapshot.pending && <Stack gap="xs" role="status" aria-label="Checking host health"><Skeleton height={44} /><Skeleton height={44} /></Stack>}

      {!snapshot.pending && items.length === 0 && (
        <Alert color="teal" icon={<CircleCheck size={18} />} title={filter === 'all' ? 'No active alerts' : `No ${categoryLabels[filter].toLowerCase()} alerts`}>
          <Text size="sm">
            Checked {snapshot.mountCount} mounted filesystem{snapshot.mountCount === 1 ? '' : 's'}, {snapshot.snapraidCount} configured SnapRAID array{snapshot.snapraidCount === 1 ? '' : 's'}, and {snapshot.dockerEnabled ? 'Docker engine' : 'Docker (disabled)'}.
          </Text>
        </Alert>
      )}

      {items.map(alert => <AlertRow key={alert.id} alert={alert} />)}

      {compact && visible.length > items.length && (
        <Group><Button component={Link} to="/alerts" variant="default" size="compact-sm">View all {visible.length} alerts</Button></Group>
      )}
    </Stack>
  </Paper>;
}

export function AlertsPage() {
  return <Stack gap="lg">
    <Text c="dimmed">Live health checks aggregated from mounted filesystems, SnapRAID observations, and Docker workloads.</Text>
    <HostAlertsPanel />
  </Stack>;
}
