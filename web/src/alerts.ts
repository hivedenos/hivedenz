import type { components, operations } from './schema';

export type AlertSeverity = 'critical' | 'warning';
export type AlertCategory = 'storage' | 'protection' | 'docker';

export interface HostAlert {
  id: string;
  severity: AlertSeverity;
  category: AlertCategory;
  title: string;
  detail: string;
  to: string;
  actionLabel: string;
}

export type ObservedMount = operations['listMountedFilesystems']['responses'][200]['content']['application/json']['items'][number];
export type SnapraidInstance = components['schemas']['SnapraidInstance'];
export type DockerContainer = components['schemas']['DockerContainer'];
export type DockerStack = components['schemas']['DockerStack'];

export interface HostAlertSources {
  mounts?: ObservedMount[];
  mountsError?: string;
  snapraid?: SnapraidInstance[];
  snapraidError?: string;
  dockerEnabled: boolean;
  dockerPingOk?: boolean;
  dockerPingError?: string;
  containers?: DockerContainer[];
  containersError?: string;
  stacks?: DockerStack[];
  stacksError?: string;
}

const lowSpaceWarningPercent = 15;
const lowSpaceCriticalPercent = 5;
export const pseudoFilesystems: Record<string, true> = {
  autofs: true, bpf: true, cgroup: true, cgroup2: true, configfs: true, debugfs: true,
  devpts: true, devtmpfs: true, efivarfs: true, fusectl: true, hugetlbfs: true, mqueue: true,
  nsfs: true, proc: true, pstore: true, ramfs: true, rpc_pipefs: true, securityfs: true,
  squashfs: true, sysfs: true, tracefs: true,
};

const severityRank: Record<AlertSeverity, number> = { critical: 0, warning: 1 };

export function evaluateHostAlerts(sources: HostAlertSources): HostAlert[] {
  const alerts: HostAlert[] = [];

  if (sources.mountsError) {
    alerts.push({
      id: 'source:mounts',
      severity: 'warning',
      category: 'storage',
      title: 'Mount capacity check failed',
      detail: sources.mountsError,
      to: '/mounts',
      actionLabel: 'Open Mounts',
    });
  } else {
    for (const mount of sources.mounts ?? []) {
      if (Object.hasOwn(pseudoFilesystems, mount.fs_type)) continue;
      if (mount.capacity_error) {
        alerts.push({
          id: `mount:error:${mount.mount_path}`,
          severity: 'warning',
          category: 'storage',
          title: `Capacity unavailable on ${mount.mount_path}`,
          detail: `Filesystem capacity check reported ${mount.capacity_error} (${mount.fs_type}).`,
          to: '/mounts',
          actionLabel: 'Inspect mounts',
        });
        continue;
      }
      if (!mount.capacity || mount.capacity.total_bytes <= 0) continue;
      const availablePercent = (mount.capacity.available_bytes / mount.capacity.total_bytes) * 100;
      if (availablePercent >= lowSpaceWarningPercent) continue;
      const critical = availablePercent < lowSpaceCriticalPercent;
      const rounded = Math.max(0, Math.round(availablePercent * 10) / 10);
      alerts.push({
        id: `mount:${mount.mount_path}`,
        severity: critical ? 'critical' : 'warning',
        category: 'storage',
        title: `${critical ? 'Critically low' : 'Low'} disk space on ${mount.mount_path}`,
        detail: `${rounded}% available (${mount.fs_type}). Free space or expand storage before writes fail.`,
        to: '/mounts',
        actionLabel: 'Inspect mounts',
      });
    }
  }

  if (sources.snapraidError) {
    alerts.push({
      id: 'source:snapraid',
      severity: 'warning',
      category: 'protection',
      title: 'SnapRAID health check failed',
      detail: sources.snapraidError,
      to: '/protection',
      actionLabel: 'Open Protection',
    });
  } else {
    for (const instance of sources.snapraid ?? []) {
      if (!instance.configured) continue;
      if (!instance.reachable) {
        alerts.push({
          id: `snapraid:unreachable:${instance.id}`,
          severity: 'critical',
          category: 'protection',
          title: `SnapRAID array ${instance.id} is unreachable`,
          detail: instance.error ?? 'Hivedenz could not reach the SnapRAID daemon for this slot.',
          to: '/protection',
          actionLabel: 'Inspect array',
        });
        continue;
      }
      if (!instance.compatible) {
        alerts.push({
          id: `snapraid:incompatible:${instance.id}`,
          severity: 'critical',
          category: 'protection',
          title: `SnapRAID array ${instance.id} is incompatible`,
          detail: instance.error ?? 'The SnapRAID daemon version or API is not compatible with Hivedenz.',
          to: '/protection',
          actionLabel: 'Inspect array',
        });
        continue;
      }
      const health = instance.health?.toLowerCase() ?? '';
      if (health && health !== 'passed') {
        const critical = health === 'corrupt' || health === 'failing' || health === 'failed';
        alerts.push({
          id: `snapraid:health:${instance.id}`,
          severity: critical ? 'critical' : 'warning',
          category: 'protection',
          title: `SnapRAID array ${instance.id} reports ${health === 'corrupt' ? 'silent corruption' : health}`,
          detail: instance.error ?? 'Inspect disk SMART/array health and recent task history before running sync.',
          to: '/protection',
          actionLabel: 'Inspect array',
        });
      }
      if (instance.stale) {
        alerts.push({
          id: `snapraid:stale:${instance.id}`,
          severity: 'warning',
          category: 'protection',
          title: `SnapRAID array ${instance.id} observation is stale`,
          detail: 'A stale observation is not evidence that parity or disks are healthy.',
          to: '/protection',
          actionLabel: 'Inspect array',
        });
      }
    }
  }

  if (sources.dockerEnabled) {
    if (sources.dockerPingError || sources.dockerPingOk === false) {
      alerts.push({
        id: 'docker:engine',
        severity: 'critical',
        category: 'docker',
        title: 'Docker engine is unavailable',
        detail: sources.dockerPingError ?? 'The configured Docker daemon did not respond to ping.',
        to: '/docker/containers',
        actionLabel: 'Open Docker',
      });
    } else {
      if (sources.containersError) {
        alerts.push({
          id: 'source:docker-containers',
          severity: 'warning',
          category: 'docker',
          title: 'Docker container check failed',
          detail: sources.containersError,
          to: '/docker/containers',
          actionLabel: 'Open Containers',
        });
      }
      for (const container of sources.containers ?? []) {
        const id = container.Id ?? '';
        const name = container.Names?.[0]?.replace(/^\//, '') || id.slice(0, 12) || 'Container';
        const health = container.Health?.Status?.toLowerCase()
          || /\((unhealthy)\)/i.exec(container.Status ?? '')?.[1]?.toLowerCase();
        if (health === 'unhealthy') {
          alerts.push({
            id: `docker:unhealthy:${id || name}`,
            severity: 'critical',
            category: 'docker',
            title: `Container ${name} is unhealthy`,
            detail: container.Status ?? 'Health checks are failing for this container.',
            to: '/docker/containers',
            actionLabel: 'Inspect containers',
          });
          continue;
        }
        const state = container.State?.toLowerCase();
        if (state === 'dead' || state === 'restarting') {
          alerts.push({
            id: `docker:state:${id || name}`,
            severity: 'warning',
            category: 'docker',
            title: `Container ${name} is ${state}`,
            detail: container.Status ?? 'Check container logs and exit status.',
            to: '/docker/containers',
            actionLabel: 'Inspect containers',
          });
          continue;
        }
        const exitMatch = /Exited \((\d+)\)/i.exec(container.Status ?? '');
        if (state === 'exited' && exitMatch && Number(exitMatch[1]) !== 0) {
          alerts.push({
            id: `docker:exit:${id || name}`,
            severity: 'warning',
            category: 'docker',
            title: `Container ${name} exited with code ${exitMatch[1]}`,
            detail: container.Status ?? 'One-shot or stopped container exited with a nonzero status.',
            to: '/docker/containers',
            actionLabel: 'Inspect containers',
          });
        }
      }

      if (sources.stacksError) {
        alerts.push({
          id: 'source:docker-stacks',
          severity: 'warning',
          category: 'docker',
          title: 'Compose stack check failed',
          detail: sources.stacksError,
          to: '/docker/stacks',
          actionLabel: 'Open Stacks',
        });
      }
      for (const stack of sources.stacks ?? []) {
        if (stack.deployment_state === 'failed' || stack.deployment_state === 'unknown') {
          const critical = stack.deployment_state === 'failed';
          alerts.push({
            id: `docker:stack:${stack.project}`,
            severity: critical ? 'critical' : 'warning',
            category: 'docker',
            title: `Compose stack ${stack.project} deployment ${stack.deployment_state}`,
            detail: stack.deployment_error ?? 'Inspect the stack and its containers before retrying.',
            to: `/docker/stacks/managed/${encodeURIComponent(stack.project)}`,
            actionLabel: 'Inspect stack',
          });
        }
      }
    }
  }

  return alerts.sort((a, b) => severityRank[a.severity] - severityRank[b.severity] || a.title.localeCompare(b.title));
}
