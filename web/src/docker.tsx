import { Alert, Badge, Button, Code, CopyButton, FileButton, Group, Menu, Modal, NativeSelect, Paper, SegmentedControl, Skeleton, Stack, Table, Tabs, Text, Textarea, TextInput, Title } from '@mantine/core';
import { useMediaQuery } from '@mantine/hooks';
import { skipToken, useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { ArrowLeft, Ellipsis, Pin, Plus, Search } from 'lucide-react';
import { useEffect, useId, useRef, useState } from 'react';
import type { ReactNode, RefObject } from 'react';
import { Link, Navigate, Route, Routes, useLocation, useNavigationType, useParams, useSearchParams } from 'react-router-dom';
import { ApiError, useStorage } from './api';
import type { DockerAppSource } from './docker-apps';
import ContainerFiles from './docker-files';
import ContainerTerminal from './docker-terminal';
import { readLogStream } from './docker-log-stream';
import { ContainerMonitoring } from './docker-metrics';
import { ContainerDetachedExec, ContainerResourceControls } from './docker-operations';
import DockerDiskUsage from './docker-storage';
import { DockerImages } from './docker-transfers';
import type { components, operations } from './schema';
import { ErrorNotice } from './ui';

type Container = components['schemas']['DockerContainer'] & { Id: string };
type ContainerDetailData = components['schemas']['DockerContainerDetail'];
type PinApp = (source: DockerAppSource) => void;
type StackSummary = components['schemas']['DockerStack'];
type StackDetail = components['schemas']['DockerStackDetail'];
type StackPreview = components['schemas']['DockerStackPreview'];
type StackRevision = { project: string; revision: number };
type AcceptedDeployment = { id: string; revision: number };
type InventoryState = { isPending: boolean; error: unknown; refetch: () => void };
type ComposeVariables = components['schemas']['DockerComposeVariables'];
type ComposeInspection = operations['inspectDockerComposeDefinition']['responses'][200]['content']['application/json'];
type StackFile = components['schemas']['DockerStackFileInput'];
type Draft = { project: string; yaml: string; revision: number; variables: ComposeVariables; files?: StackFile[] };
const noVariables: ComposeVariables = [];
type EditDraft = (value: Draft | null, expected?: Draft | null) => void;
const composeProject = 'com.docker.compose.project';
const composeService = 'com.docker.compose.service';
const stacksPath = '/docker/stacks';
const containersPath = '/docker/containers';
const newPath = `${stacksPath}/new`;
const managedPath = (project: string) => `${stacksPath}/managed/${encodeURIComponent(project)}`;
const externalPath = (project: string) => `${stacksPath}/external/${encodeURIComponent(project)}`;
type ContainerFilterState = 'all' | 'attention' | 'running' | 'stopped';
function parseContainerFilterState(value: string | null): ContainerFilterState {
  return value === 'attention' || value === 'running' || value === 'stopped' ? value : 'all';
}
function containerFilters(project?: string | null, query?: string | null, state?: ContainerFilterState | null) {
  const params = new URLSearchParams();
  if (project) params.set('project', project);
  if (query) params.set('q', query);
  if (state && state !== 'all') params.set('state', state);
  return params;
}
function projectContainers(project?: string | null, query?: string | null, state?: ContainerFilterState | null) {
  const params = containerFilters(project, query, state);
  return params.size ? `${containersPath}?${params}` : containersPath;
}
function containerDetailPath(id: string, { project, query, state, tab }: {
  project?: string | null;
  query?: string | null;
  state?: ContainerFilterState | null;
  tab?: 'logs';
} = {}) {
  const params = containerFilters(project, query, state);
  if (tab) params.set('tab', tab);
  const path = `${containersPath}/${encodeURIComponent(id)}`;
  return params.size ? `${path}?${params}` : path;
}
function stackSearch(attention: boolean) {
  return attention ? '?attention=1' : '';
}
const stackKey = ['docker', 'stacks'] as const;
const detailKey = (project: string) => ['docker', 'stack', project] as const;
const acceptedDeploymentKey = (project: string) => ['docker', 'accepted-deployment', project] as const;
const containersKey = ['docker', 'containers'] as const;
const projectPattern = /^[a-z0-9][a-z0-9_-]{0,63}$/;
const deploymentLabels = { idle: 'Not deployed', deploying: 'Deployment queued or running', succeeded: 'Deployment succeeded', failed: 'Deployment failed', unknown: 'Deployment outcome unknown' };
const deploymentColors = { idle: 'gray', deploying: 'blue', succeeded: 'teal', failed: 'red', unknown: 'orange' };

function DockerQueryState({ pending, error, retry }: { pending: boolean; error: unknown; retry: () => void }) {
  if (pending) return <Stack gap="sm" role="status" aria-label="Loading Docker information"><Skeleton height={36} /><Skeleton height={36} /></Stack>;
  if (!error) return null;
  if (error instanceof ApiError && error.code === 'docker_disabled') return <Alert color="gray" title="Docker is disabled">Docker is not enabled on this Hivedenz server.</Alert>;
  if (error instanceof ApiError && error.code === 'docker_stack_store_disabled') return <Alert color="gray" title="Managed Compose stacks are disabled">Set <Code>docker.compose_root</Code> in the server’s <Code>config.json</Code>, then restart Hivedenz to enable saving and deploying stacks.</Alert>;
  return <Stack gap="xs"><ErrorNotice error={error} /><Group><Button variant="default" onClick={retry}>Try again</Button></Group></Stack>;
}

function containerName(container: Container) { return container.Names?.[0]?.replace(/^\//, '') || container.Id.slice(0, 12); }
function publishedBinding(ip: string | null | undefined, port: string | number) {
  if (!ip) return String(port);
  return `${ip.includes(':') ? `[${ip}]` : ip}:${port}`;
}

function PinContainerApp({ container, project, pinApp, inMenu = false }: { container: Container; project?: string; pinApp: PinApp; inMenu?: boolean }) {
  const name = containerName(container);
  function pin() {
    const service = container.Labels?.[composeService];
    const bindings = new Set<string>();
    for (const port of container.Ports ?? []) {
      if (port.Type !== 'tcp' || !port.PublicPort) continue;
      const binding = publishedBinding(port.IP, port.PublicPort);
      bindings.add(port.PrivatePort ? `${binding} → ${port.PrivatePort}/tcp` : binding);
    }
    pinApp({
      container: name,
      suggestedName: project && service ? `${project} · ${service}` : name,
      tcpBindings: [...bindings],
    });
  }
  if (inMenu) return <Menu.Item leftSection={<Pin size={15} aria-hidden="true" />} onClick={pin}>Pin web app</Menu.Item>;
  return <Button variant="subtle" leftSection={<Pin size={15} aria-hidden="true" />} aria-label={`Pin web app for ${name}`}
    onClick={pin}>Pin web app</Button>;
}
function containerHealth(health?: string | null, status?: string | null) {
  return health || /\((healthy|unhealthy|health: starting)\)/i.exec(status ?? '')?.[1]?.toLowerCase();
}
function isUnhealthy(container: Container) {
  return containerHealth(container.Health?.Status, container.Status) === 'unhealthy';
}
function needsAttention(container: Container) {
  return (!!container.State && container.State !== 'running') || isUnhealthy(container);
}
function problemContainer(containers: Container[]) {
  return containers.find(isUnhealthy) ?? containers.find(needsAttention);
}
function serviceLabel(container: Container) {
  return container.Labels?.[composeService] || containerName(container);
}
function stackNeedsAttention(stack: StackSummary, containers: Container[]) {
  return containers.some(needsAttention) ||
    stack.deployment_state === 'failed' ||
    stack.deployment_state === 'unknown' ||
    !!stack.deployment_warning ||
    (stack.deployed_revision != null && containers.length === 0);
}
function ContainerStatus({ state, health, status }: { state?: string | null; health?: string | null; status?: string | null }) {
  const healthValue = containerHealth(health, status);
  return <Group gap={5}>
    <Badge variant="light" color={state === 'running' ? 'teal' : 'gray'}>{state || 'Unknown state'}</Badge>
    {healthValue && healthValue !== 'none' && <Badge variant="light" color={healthValue === 'unhealthy' ? 'red' : healthValue === 'healthy' ? 'teal' : 'orange'}>{healthValue === 'starting' ? 'Health: starting' : healthValue}</Badge>}
  </Group>;
}

function DeploymentStatus({ stack }: { stack: StackSummary }) {
  const savedChanges = stack.deployment_state === 'succeeded' && stack.revision !== stack.deployed_revision;
  return <Badge variant="light" color={savedChanges ? 'blue' : deploymentColors[stack.deployment_state]} className="docker-state">
    {savedChanges ? 'Saved changes not deployed' : deploymentLabels[stack.deployment_state]}
  </Badge>;
}

function StackRuntime({ containers, ready, showAffected = false }: { containers: Container[]; ready: boolean; showAffected?: boolean }) {
  if (!ready) return <Text size="sm" c="dimmed">Runtime status unavailable</Text>;
  if (!containers.length) return <Text size="sm" c="dimmed">No containers</Text>;
  let running = 0, unhealthy = 0, unknown = 0;
  const affectedNames: string[] = [];
  for (const container of containers) {
    if (container.State === 'running') running++;
    if (!container.State) unknown++;
    if (isUnhealthy(container)) unhealthy++;
    if (showAffected && needsAttention(container)) affectedNames.push(serviceLabel(container));
  }
  return <Stack gap={2}>
    <Group gap={5}>
      <Text size="sm">{running} of {containers.length} running</Text>
      {unhealthy > 0 && <Badge variant="light" color="red">{unhealthy} unhealthy</Badge>}
      {containers.length - running - unknown > 0 && <Badge variant="light" color="orange">{containers.length - running - unknown} not running</Badge>}
      {unknown > 0 && <Badge variant="light" color="gray">{unknown} unknown</Badge>}
    </Group>
    {affectedNames.length > 0 && <Text size="xs" c="dimmed">Needs attention: {affectedNames.join(', ')}</Text>}
  </Stack>;
}

function useContainers() {
  const { client, request } = useStorage();
  return useQuery({ queryKey: containersKey, queryFn: ({ signal }) => request(client.GET('/docker/containers', { params: { query: { all: true } }, signal })) });
}

export default function DockerManager({ pinApp, dirtyRef }: { pinApp: PinApp; dirtyRef: RefObject<boolean> }) {
  const { client, request } = useStorage();
  const location = useLocation();
  const { pathname } = location;
  const [params, setParams] = useSearchParams();
  const attention = params.get('attention') === '1';
  const cache = useQueryClient();
  const [drafts, setDrafts] = useState<ReadonlyMap<string, Draft>>(() => new Map());
  const [volumePruneJobId, setVolumePruneJobId] = useState<string | null>(null);
  const dirty = drafts.size > 0;
  useEffect(() => {
    dirtyRef.current = dirty;
    if (!dirty) return;
    const warn = (event: BeforeUnloadEvent) => { event.preventDefault(); event.returnValue = ''; };
    window.addEventListener('beforeunload', warn);
    return () => { dirtyRef.current = false; window.removeEventListener('beforeunload', warn); };
  }, [dirty, dirtyRef]);
  function updateDraft(key: string, value: Draft | null, expected?: Draft | null) {
    setDrafts(current => {
      if (expected !== undefined && (current.get(key) ?? null) !== expected) return current;
      const next = new Map(current);
      if (value) next.set(key, value);
      else next.delete(key);
      return next;
    });
  }
  const ping = useQuery({ queryKey: ['docker', 'ping'], queryFn: ({ signal }) => request(client.GET('/docker/system/ping', { signal })) });
  const [engineDetailsOpen, setEngineDetailsOpen] = useState(false);
  const engineVersion = useQuery({
    queryKey: ['docker', 'version'],
    queryFn: ({ signal }) => request(client.GET('/docker/system/version', { signal })),
    enabled: engineDetailsOpen && ping.data?.ok === true && !ping.isError,
  });
  const stacks = useQuery({
    queryKey: stackKey,
    queryFn: ({ signal }) => request(client.GET('/docker/stacks', { signal })),
    refetchInterval: query => query.state.data?.items.some(stack => stack.deployment_state === 'deploying') ? 1500 : false,
    refetchIntervalInBackground: true,
  });
  const inventory = useContainers();
  const previous = useRef<StackSummary[]>([]);
  useEffect(() => {
    if (!stacks.data) return;
    const items = stacks.data.items;
    if (previous.current.some(before => {
      const after = items.find(stack => stack.project === before.project);
      return after && (before.deployed_revision !== after.deployed_revision || (before.deployment_state === 'deploying' && after.deployment_state !== 'deploying'));
    })) void cache.invalidateQueries({ queryKey: containersKey });
    previous.current = items;
  }, [cache, stacks.data]);
  const managed = stacks.data?.items ?? [];
  const containers = inventory.data?.items.filter((container): container is Container => !!container.Id) ?? [];
  const inventoryReady = inventory.isSuccess && containers.length === inventory.data.items.length;
  const managedByEngine = new Map(managed.map(stack => [stack.engine_project, stack]));
  const storeDisabled = stacks.error instanceof ApiError && stacks.error.code === 'docker_stack_store_disabled';
  const canIdentifyExternal = !!stacks.data || storeDisabled;
  const projects = new Map<string, Container[]>();
  for (const container of containers) {
    const name = container.Labels?.[composeProject];
    if (!name) continue;
    const group = projects.get(name);
    if (group) group.push(container);
    else projects.set(name, [container]);
  }
  const external = canIdentifyExternal
    ? [...projects].filter(([project]) => !managedByEngine.has(project)).sort(([a], [b]) => a.localeCompare(b))
    : [];
  const affected = new Map<string, Container>();
  if (inventoryReady) for (const [project, group] of projects) {
    const problem = problemContainer(group);
    if (problem) affected.set(project, problem);
  }
  const managedAttention = inventoryReady ? managed.filter(stack => stackNeedsAttention(stack, projects.get(stack.engine_project) ?? [])) : [];
  const externalAttention = inventoryReady ? external.filter(([project]) => affected.has(project)) : [];
  const attentionCount = managedAttention.length + externalAttention.length;
  const totalStacks = managed.length + external.length;
  const visibleManaged = attention && inventoryReady ? managedAttention : managed;
  const visibleExternal = attention && inventoryReady ? externalAttention : external;
  function stackActions(path: string, project: string, engineProject: string) {
    const problem = affected.get(engineProject);
    return <Group gap="xs">
      <Button component={Link} to={path + stackSearch(attention)} variant="default" aria-label={`View ${project} stack`}>View stack</Button>
      {problem && <Button component={Link} to={containerDetailPath(problem.Id, { project: engineProject, tab: 'logs' })}
        state={{ containerOrigin: { pathname, search: location.search } }} variant="subtle"
        aria-label={`View logs for ${containerName(problem)}`}>View logs</Button>}
    </Group>;
  }
  const disabled = ping.error instanceof ApiError && ping.error.code === 'docker_disabled';
  const canCreate = !disabled && !!stacks.data && !stacks.isError;
  return <Stack gap="lg" className="docker-content">
    <Group gap="xs" aria-live="polite">
      <Badge variant="light" color={ping.isError ? disabled ? 'gray' : 'red' : ping.data?.ok ? 'teal' : 'gray'}>
        {ping.isPending ? 'Checking Docker engine' : disabled ? 'Docker disabled' : ping.isError || !ping.data?.ok ? 'Docker engine unavailable' : 'Engine connected'}
      </Badge>
      {dirty && <Badge variant="light" color="orange">Unsaved Compose edits</Badge>}
    </Group>
    <details className="docker-engine-details" onToggle={event => setEngineDetailsOpen(event.currentTarget.open)}>
      <summary>Engine details</summary>
      <Stack gap="xs" mt="xs">
        {ping.data?.connection_source && <Text size="sm">Connection source: <Code>{ping.data.connection_source}</Code>{ping.data.context ? <> · context <Code>{ping.data.context}</Code></> : null}</Text>}
        {ping.data?.api_version_policy && <Text size="sm">API version mode: {ping.data.api_version_policy === 'exact' ? 'Pinned' : 'Negotiated'}</Text>}
        {ping.dataUpdatedAt > 0 && <Text size="sm">Last successful check: {new Date(ping.dataUpdatedAt).toLocaleTimeString()}</Text>}
        {engineDetailsOpen && ping.data?.ok && !ping.isError && engineVersion.isPending && <Text size="sm" role="status">Reading Docker version…</Text>}
        <ErrorNotice error={engineVersion.error} />
        {engineVersion.data && <>
          <Text size="sm">Docker Engine {engineVersion.data.Version ?? 'version not reported'}</Text>
          <Text size="sm">Daemon API: {[engineVersion.data.MinAPIVersion, engineVersion.data.ApiVersion].filter(Boolean).join('–') || 'Not reported'}</Text>
          {engineVersion.data.Os && <Text size="sm">Platform: {engineVersion.data.Os}{engineVersion.data.Arch ? ` / ${engineVersion.data.Arch}` : ''}</Text>}
        </>}
      </Stack>
    </details>
    {stacks.isError && managed.some(stack => stack.deployment_state === 'deploying') && <Alert color="orange" role="status" title="Deployment status unavailable">The last known status is shown. Hivedenz will keep checking for the deployment result.</Alert>}
    {(pathname === '/docker' || pathname.startsWith('/docker/')) && <Routes>
      <Route path="/docker/stacks" element={<Stack gap="lg">
        <Group justify="space-between" align="start">
          <Text c="dimmed">Check what’s running, troubleshoot services, and manage Compose deployments.</Text>
          {canCreate ? <Button component={Link} to={newPath + stackSearch(attention)} leftSection={<Plus size={16} />}>New stack</Button> : <Button disabled leftSection={<Plus size={16} />}>New stack</Button>}
        </Group>
        <Group>
          <SegmentedControl aria-label="Filter stacks by runtime status" value={attention && inventoryReady ? 'attention' : 'all'}
            data={[
              { value: 'all', label: inventoryReady ? `All stacks (${totalStacks})` : 'All stacks' },
              { value: 'attention', label: inventoryReady ? `Needs attention (${attentionCount})` : 'Needs attention', disabled: !inventoryReady },
            ]}
            onChange={value => setParams(value === 'attention' ? { attention: '1' } : {})} />
          {inventoryReady && <Text size="sm" c="dimmed">Needs attention shows stacks with unhealthy or non-running containers, or deployment issues.</Text>}
        </Group>
        <DockerQueryState pending={inventory.isPending} error={inventory.error} retry={() => void inventory.refetch()} />
        {!inventoryReady && !inventory.isPending && !inventory.isError &&
          <Alert color="orange" title="Container inventory incomplete">Refresh to check stack runtime status again.</Alert>}
        <DockerQueryState pending={stacks.isPending} error={stacks.error} retry={() => void stacks.refetch()} />
        {stacks.data && <section aria-label="Managed stacks"><Title order={2} size="h4" mb="xs">Managed by Hivedenz</Title>
          {visibleManaged.length ? <ul className="docker-entries">{visibleManaged.map(stack => <li className="docker-entry" key={stack.project}>
            <div><Text fw={650}>{stack.project}</Text>{drafts.has(stack.project) && <Text size="xs" c="dimmed">Unsaved edits</Text>}</div>
            <Stack gap={4}>
              <StackRuntime containers={projects.get(stack.engine_project) ?? []} ready={inventoryReady} showAffected />
              <Group gap={5}>
                <DeploymentStatus stack={stack} />
                {stack.deployment_warning ? <Badge variant="light" color="orange">Deployment warning</Badge> : null}
              </Group>
              <Text size="xs" c="dimmed">Saved {stack.revision} · {stack.deployed_revision == null ? 'No confirmed deployment' : `Deployed ${stack.deployed_revision}`}</Text>
            </Stack>
            {stackActions(managedPath(stack.project), stack.project, stack.engine_project)}
          </li>)}</ul> : <Text c="dimmed" size="sm">{attention && inventoryReady && managed.length ? 'No managed stacks match this filter.' : 'No Compose drafts have been saved.'}</Text>}
        </section>}
        <section aria-label="External stacks"><Title order={2} size="h4" mb="xs">Managed externally</Title>
          {visibleExternal.length ? <ul className="docker-entries">{visibleExternal.map(([project, group]) => <li className="docker-entry" key={project}>
            <Text fw={650}>{project}</Text><StackRuntime containers={group} ready={inventoryReady} showAffected />
            {stackActions(externalPath(project), project, project)}
          </li>)}</ul> : canIdentifyExternal && inventoryReady && <Text c="dimmed" size="sm">
            {attention && external.length ? 'No external stacks match this filter.' : 'No external Compose projects discovered.'}
          </Text>}
        </section>
      </Stack>} />
      <Route path="/docker/stacks/new" element={<>
        <DockerQueryState pending={stacks.isPending} error={stacks.error} retry={() => void stacks.refetch()} />
        <StackEditor draft={drafts.get('')} onChange={(draft, expected) => updateDraft('', draft, expected)} disabled={!canCreate} />
      </>} />
      <Route path="/docker/stacks/managed/:project" element={<ManagedStack drafts={drafts} updateDraft={updateDraft} managed={managed} inventory={inventory} inventoryReady={inventoryReady} projects={projects} pinApp={pinApp} disabled={disabled} canDeploy={!!ping.data?.ok && !ping.isError && !stacks.isError} />} />
      <Route path="/docker/stacks/external/:project" element={<ExternalStack projects={projects} managed={managedByEngine} pinApp={pinApp} ready={inventoryReady} pending={inventory.isPending || stacks.isPending} error={inventory.error || (!storeDisabled && stacks.error)} retry={() => { void inventory.refetch(); void stacks.refetch(); }} />} />
      <Route path="/docker/containers" element={<Containers containers={containers} managed={managedByEngine} pinApp={pinApp} hasStackData={canIdentifyExternal} pending={inventory.isPending} error={inventory.error} retry={() => void inventory.refetch()} />} />
      <Route path="/docker/containers/:id" element={<ContainerDetail containers={containers} managed={managedByEngine} hasStackData={canIdentifyExternal} pinApp={pinApp} />} />
      <Route path="/docker/images" element={<DockerImages />} />
      <Route path="/docker/storage" element={<DockerDiskUsage containers={containers} inventoryReady={inventoryReady}
        refreshing={inventory.isFetching} loadingInventory={inventory.isPending}
        volumePruneJobId={volumePruneJobId} setVolumePruneJobId={setVolumePruneJobId} />} />
      <Route path="/docker" element={<Navigate to={stacksPath} replace />} />
      <Route path="*" element={<Alert title="Page not found">This Docker page does not exist. <Link to={stacksPath}>Return to Compose stacks</Link>.</Alert>} />
    </Routes>}
  </Stack>;
}

function BackToStacks() {
  const [params] = useSearchParams();
  return <Group><Button component={Link} to={stacksPath + stackSearch(params.get('attention') === '1')} variant="subtle" leftSection={<ArrowLeft size={15} />}>All stacks</Button></Group>;
}

function ExternalStack({ projects, managed, pinApp, ready, pending, error, retry }: {
  projects: Map<string, Container[]>;
  managed: Map<string, StackSummary>;
  pinApp: PinApp;
  ready: boolean;
  pending: boolean;
  error: unknown;
  retry: () => void;
}) {
  const { project = '' } = useParams();
  const group = !managed.has(project) ? projects.get(project) : undefined;
  return <Stack>
    <BackToStacks />
    <DockerQueryState pending={pending} error={error} retry={retry} />
    {group ? <>
      <Group justify="space-between"><Title order={2} size="h3">{project}</Title><Badge variant="light" color="gray">Managed externally</Badge></Group>
      <Text c="dimmed">Discovered from Docker. Use the original Compose file to make stack changes.</Text>
      <StackServices key={project} containers={group} project={project} pinApp={pinApp} ready={ready} />
      <Group><Button component={Link} to={projectContainers(project)} variant="default">View containers</Button></Group>
    </> : !pending && !error && (ready
      ? <Alert title="Stack not found">This external Compose project is no longer present in the container inventory.</Alert>
      : <Alert color="orange" title="Container inventory incomplete">Refresh to check for this project again.</Alert>)}
  </Stack>;
}

function ManagedStack({ drafts, updateDraft, managed, inventory, inventoryReady, projects, pinApp, disabled, canDeploy }: {
  drafts: ReadonlyMap<string, Draft>;
  updateDraft: (project: string, ...args: Parameters<EditDraft>) => void;
  managed: StackSummary[];
  inventory: InventoryState;
  inventoryReady: boolean;
  projects: Map<string, Container[]>;
  pinApp: PinApp;
  disabled: boolean;
  canDeploy: boolean;
}) {
  const { project = '' } = useParams();
  const [params, setParams] = useSearchParams();
  const { client, request } = useStorage();
  const detail = useQuery({ queryKey: detailKey(project), queryFn: ({ signal }) => request(client.GET('/docker/stacks/{project}', { params: { path: { project } }, signal })) });
  const { data: acceptedDeployment } = useQuery<AcceptedDeployment | null>({
    queryKey: acceptedDeploymentKey(project),
    queryFn: skipToken,
    gcTime: Infinity,
  });
  const summary = managed.find(stack => stack.project === project);
  const latest = summary && (!detail.data || summary.revision >= detail.data.revision) ? summary : detail.data;
  const engineProject = detail.data?.engine_project ?? summary?.engine_project;
  const stackContainers = engineProject ? projects.get(engineProject) ?? [] : [];
  const draft = drafts.get(project);
  const needsRevision = detail.data && summary && summary.revision > detail.data.revision ? summary.revision : null;
  useEffect(() => { if (needsRevision != null) void detail.refetch(); }, [needsRevision, detail.refetch]);
  const tabParam = params.get('tab');
  const defaultCompose = !!latest && latest.deployed_revision == null && stackContainers.length === 0;
  const tab = tabParam === 'compose' || tabParam === 'services' ? tabParam : defaultCompose ? 'compose' : 'services';
  const savedChanges = !!latest && latest.deployment_state === 'succeeded' && latest.revision !== latest.deployed_revision;
  function selectTab(nextTab: string | null) {
    const next = new URLSearchParams(params);
    if (!nextTab || nextTab === 'services') next.set('tab', 'services');
    else next.set('tab', nextTab);
    setParams(next, { replace: true });
  }
  return <Stack>
    <BackToStacks />
    <Group justify="space-between"><Title order={2} size="h3">{project}</Title><Badge variant="light" color="gray">Managed by Hivedenz</Badge></Group>
    <Tabs value={tab} activateTabWithKeyboard={false} onChange={selectTab}>
      <Tabs.List aria-label="Stack sections">
        <Tabs.Tab value="services">Services{inventoryReady ? ` (${stackContainers.length})` : ''}</Tabs.Tab>
        <Tabs.Tab value="compose">Edit Compose{draft ? ' · Unsaved' : savedChanges ? ' · Undeployed' : ''}</Tabs.Tab>
      </Tabs.List>
      <Tabs.Panel value="services" pt="md">
        <Stack gap="lg">
          {latest && <Paper withBorder p="md">
            <Group justify="space-between" align="center">
              <Stack gap={4}>
                <Group gap="xs">
                  <DeploymentStatus stack={latest} />
                  {latest.deployment_warning && <Badge variant="light" color="orange">Deployment warning</Badge>}
                </Group>
                <Text size="xs" c="dimmed">Saved revision {latest.revision} · {latest.deployed_revision == null ? 'No confirmed deployment' : `Deployed revision ${latest.deployed_revision}`}</Text>
              </Stack>
              <Button variant="default" size="compact-sm" onClick={() => selectTab('compose')}>Edit Compose</Button>
            </Group>
          </Paper>}
          <DockerQueryState pending={inventory.isPending} error={inventory.error} retry={() => void inventory.refetch()} />
          {!inventory.isPending && engineProject && <StackServices key={project} containers={stackContainers} project={project}
            pinApp={pinApp} ready={inventoryReady} />}
          {latest && acceptedDeployment && <StackDeploymentJob key={acceptedDeployment.id}
            id={acceptedDeployment.id} revision={acceptedDeployment.revision} engineProject={latest.engine_project}
            containers={stackContainers} />}
        </Stack>
      </Tabs.Panel>
      <Tabs.Panel value="compose" pt="md">
        <Stack gap="lg">
          <DockerQueryState pending={detail.isPending} error={detail.error} retry={() => void detail.refetch()} />
          {detail.data && <StackEditor key={project} saved={detail.data} summary={summary} draft={draft} containers={stackContainers} onChange={(nextDraft, expected) => updateDraft(project, nextDraft, expected)} disabled={disabled} canDeploy={canDeploy} refreshing={needsRevision != null || detail.isError} />}
        </Stack>
      </Tabs.Panel>
    </Tabs>
  </Stack>;
}

const localComposeMaxBytes = 192 * 1024;

async function readLocalCompose(file: File) {
  if (file.size > localComposeMaxBytes) throw new Error('Choose a file no larger than 192 KiB.');
  const bytes = await file.arrayBuffer().catch(() => { throw new Error('The browser could not read this file. Choose the file again.'); });
  let yaml: string;
  try {
    yaml = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(bytes);
  } catch {
    throw new Error('This file is not valid UTF-8. Choose a UTF-8 YAML file.');
  }
  if (!yaml.trim()) throw new Error('This file is empty. Choose a file containing Compose YAML.');
  return yaml;
}

function ComposeDraftSources({ disabled, onLoad }: { disabled: boolean; onLoad: (source: File | string) => void }) {
  const { client, request } = useStorage();
  const fileReset = useRef<() => void>(null);
  const [selectedProject, setSelectedProject] = useState('');
  const sources = useQuery({
    queryKey: ['docker', 'compose-sources'],
    queryFn: ({ signal }) => request(client.GET('/docker/compose-sources', { signal })),
    enabled: false,
    retry: false,
    networkMode: 'always',
  });
  const items = sources.data?.items;
  const project = items?.some(item => item.project === selectedProject) ? selectedProject : '';
  return <Stack gap="xs">
    <Group gap="xs">
      <FileButton accept=".yaml,.yml" resetRef={fileReset} onChange={file => {
        if (!file) return;
        fileReset.current?.();
        onLoad(file);
      }}>
        {props => <Button {...props} type="button" variant="default" disabled={disabled}>Choose YAML file</Button>}
      </FileButton>
      <Button type="button" variant="default" loading={sources.isFetching} disabled={disabled} onClick={() => void sources.refetch()}>
        {sources.isError ? 'Retry scan' : items ? 'Refresh folders' : 'Scan folders'}
      </Button>
    </Group>
    <Text size="xs" c="dimmed">Local files must be UTF-8 and no larger than 192 KiB.</Text>
    {sources.isFetching && <Text size="sm" role="status">Scanning server folders…</Text>}
    <ErrorNotice error={sources.error} />
    {!sources.isFetching && !sources.isError && items?.length === 0 && <Text size="sm" role="status">No Compose files found in the configured server folders.</Text>}
    {!sources.isError && !!items?.length && <Group gap="xs" align="end">
      <NativeSelect label="Compose folder" value={project} onChange={event => setSelectedProject(event.currentTarget.value)}
        disabled={disabled || sources.isFetching}
        data={[{ value: '', label: 'Select a folder', disabled: true }, ...items.map(item => ({ value: item.project, label: `${item.project}/${item.filename}` }))]} />
      <Button type="button" variant="default" disabled={disabled || sources.isFetching || !project} onClick={() => onLoad(project)}>Load from folder</Button>
    </Group>}
  </Stack>;
}

function removeComposeRanges(yaml: string, ranges: ComposeInspection['removals']) {
  const bytes = new TextEncoder().encode(yaml);
  let read = 0;
  let write = 0;
  for (const { start, end } of ranges) {
    if (write !== read) bytes.copyWithin(write, read, start);
    write += start - read;
    read = end;
  }
  bytes.copyWithin(write, read);
  return new TextDecoder('utf-8', { ignoreBOM: true }).decode(bytes.subarray(0, write + bytes.length - read));
}

function ComposeDraftInspection({ yaml, variables, disabled, onVariablesChange, onYamlChange }: {
  yaml: string;
  variables: ComposeVariables;
  disabled: boolean;
  onVariablesChange: (variables: ComposeVariables) => void;
  onYamlChange: (yaml: string) => void;
}) {
  const { client, request } = useStorage();
  const heading = useId();
  const [attempt, setAttempt] = useState(0);
  const [removal, setRemoval] = useState<{ before: string; after: string; count: number }>();
  const [inspection, setInspection] = useState<{
    yaml: string;
    variables: ComposeVariables;
    attempt: number;
    result?: ComposeInspection;
    error?: unknown;
  }>();

  useEffect(() => {
    if (!yaml.trim()) return;
    const controller = new AbortController();
    const timer = window.setTimeout(async () => {
      try {
        const result = await request(client.POST('/docker/compose-inspection', {
          body: { yaml, variables }, signal: controller.signal,
        }));
        if (!controller.signal.aborted) setInspection({ yaml, variables, attempt, result });
      } catch (error) {
        if (!controller.signal.aborted) setInspection(previous => ({
          yaml, variables, attempt, error, result: previous?.yaml === yaml ? previous.result : undefined,
        }));
      }
    }, 350);
    return () => { window.clearTimeout(timer); controller.abort(); };
  }, [attempt, client, request, variables, yaml]);

  const result = inspection?.yaml === yaml ? inspection.result : undefined;
  const current = inspection?.yaml === yaml && inspection.variables === variables && inspection.attempt === attempt;
  const names = new Map(result?.variables.map(variable => [variable.name, variable]));
  const values = new Map(variables.map(variable => [variable.name, variable.value]));
  const unused = variables.filter(({ name }) => !names.has(name));
  const undo = removal?.after === yaml ? removal : undefined;
  if (!yaml.trim() && !variables.length && !undo) return null;
  const issues = current ? result?.issues : undefined;
  const removals = current ? result?.removals : undefined;
  const hasVariables = names.size > 0 || unused.length > 0;

  function setValue(name: string, value: string) {
    onVariablesChange(values.has(name)
      ? variables.map(variable => variable.name === name ? { name, value } : variable)
      : [...variables, { name, value }]);
  }
  function field(name: string, description: string, missing: boolean, defaultValue?: string) {
    const value = values.get(name);
    return <Group key={name} align="flex-end" wrap="nowrap">
      <TextInput
        label={<Code>{name}</Code>}
        description={value === '' ? `${description} Set to an empty value.` : description}
        error={missing ? 'Enter a value for this variable.' : undefined}
        value={value ?? ''}
        placeholder={value === undefined ? defaultValue : undefined}
        autoComplete="off"
        autoCapitalize="off"
        spellCheck={false}
        disabled={disabled}
        style={{ minWidth: 0, flex: 1 }}
        onChange={event => setValue(name, event.currentTarget.value)}
      />
      {value !== undefined && <Button type="button" variant="subtle" disabled={disabled}
        aria-label={`Unset ${name}`} onClick={() => onVariablesChange(variables.filter(variable => variable.name !== name))}>
        Unset
      </Button>}
    </Group>;
  }

  return <>
    {!current && !hasVariables && yaml.trim() &&
      <Text size="sm" role="status">Checking Compose YAML…</Text>}
    {current && inspection.error ? <Group align="center">
      <ErrorNotice error={inspection.error} />
      <Button type="button" size="compact-sm" variant="default" onClick={() => setAttempt(value => value + 1)}>Check again</Button>
    </Group> : null}
    {hasVariables && <Paper component="section" aria-labelledby={heading} withBorder p="md">
      <Stack gap="sm">
        <Title id={heading} order={3} size="h4">Compose variables</Title>
        <Text size="sm" c="dimmed">
          Values are saved with this stack revision. Unset a value to use its Compose fallback, if it has one.
        </Text>
        {[...names.values()].map(({ name, required, missing, default_value }) =>
          field(name, required ? 'Required for this configuration.' : 'Optional override.', current && missing, default_value))}
        {unused.map(({ name }) => field(name, current ? 'Not used by the current configuration.' : 'Saved value.', false))}
      </Stack>
    </Paper>}
    {!!issues?.length && <ComposeFindings title="Compose definition findings" issues={issues}
      action={!!removals?.length && <Stack gap="xs">
        <Text size="sm">Removal changes only this draft. Review the YAML before saving.</Text>
        <Group><Button type="button" size="compact-sm" variant="default" disabled={disabled} onClick={() => {
          const after = removeComposeRanges(yaml, removals);
          setRemoval({ before: yaml, after, count: removals.length });
          onYamlChange(after);
        }}>Remove all unsupported fields</Button></Group>
      </Stack>}
    />}
    {undo && <Group gap="xs">
      <Text size="sm" role="status">{undo.count === 1 ? 'Removed 1 unsupported field' : `Removed ${undo.count} unsupported fields`} from the draft.</Text>
      <Button type="button" size="compact-sm" variant="subtle" disabled={disabled} onClick={() => {
        setRemoval(undefined);
        onYamlChange(undo.before);
      }}>Undo removal</Button>
    </Group>}
  </>;
}

function StackEditor({ saved, summary, draft, containers = [], onChange, disabled, canDeploy, refreshing }: { saved?: StackDetail; summary?: StackSummary; draft?: Draft; containers?: Container[]; onChange: EditDraft; disabled: boolean; canDeploy?: boolean; refreshing?: boolean }) {
  const fullScreenReview = useMediaQuery('(max-width: 700px)');
  const { client, request } = useStorage();
  const cache = useQueryClient();
  const { data: acceptedDeployment } = useQuery<AcceptedDeployment | null>({
    queryKey: acceptedDeploymentKey(saved?.project ?? ''),
    queryFn: skipToken,
    gcTime: Infinity,
  });
  const [reviewOpen, setReviewOpen] = useState(false);
  const [discard, setDiscard] = useState(false);
  const yamlInput = useRef<HTMLTextAreaElement>(null);
  const baseline: Draft = saved
    ? { project: saved.project, yaml: saved.yaml, revision: saved.revision, variables: saved.variables ?? noVariables }
    : { project: '', yaml: '', revision: 0, variables: noVariables };
  const form: Draft = draft ?? baseline;
  const latest = summary && (!saved || summary.revision >= saved.revision) ? summary : saved;
  const deploying = latest?.deployment_state === 'deploying';
  const conflict = !!draft && draft.revision !== baseline.revision;
  const validProject = projectPattern.test(form.project);
  function edit(changes: Partial<Draft>, expected?: Draft | null) {
    const next = { ...form, ...changes };
    let changed = next.project !== baseline.project || next.yaml !== baseline.yaml ||
      next.variables.length !== baseline.variables.length || next.files !== undefined;
    if (!changed && next.variables !== baseline.variables) {
      const original = new Map(baseline.variables.map(({ name, value }) => [name, value]));
      changed = next.variables.some(({ name, value }) => original.get(name) !== value);
    }
    onChange(changed ? next : null, expected);
  }
  const composeImport = useMutation({
    gcTime: 0,
    networkMode: 'always',
    mutationFn: async (source: File | string): Promise<{ yaml: string; files?: StackFile[] }> => typeof source === 'string'
      ? request(client.GET('/docker/compose-sources/{project}', { params: { path: { project: source } } }))
      : { yaml: await readLocalCompose(source) },
  });
  const save = useMutation({
    mutationFn: (value: Draft) => request(client.PUT('/docker/stacks/{project}', {
      params: { path: { project: value.project } },
      body: { revision: value.revision, yaml: value.yaml, variables: value.variables, ...(value.files !== undefined ? { files: value.files } : {}) },
    })),
    onSuccess: (detail, submitted) => {
      cache.setQueryData(detailKey(detail.project), detail);
      onChange(null, submitted);
      void cache.invalidateQueries({ queryKey: stackKey });
    },
    onError: () => {
      void cache.invalidateQueries({ queryKey: stackKey });
      if (saved) void cache.invalidateQueries({ queryKey: detailKey(saved.project) });
    },
  });
  function loadCompose(source: File | string) {
    if (disabled || saved || save.isPending || composeImport.isPending) return;
    const project = typeof source === 'string' ? source : form.project;
    const replacesName = !!form.project && form.project !== project;
    if ((form.yaml || replacesName) && !window.confirm(replacesName
      ? 'Replace the current stack name and unsaved Compose edits, including variable values?'
      : 'Replace the unsaved Compose YAML and variable values?')) return;
    composeImport.mutate(source, { onSuccess: ({ yaml, files }) => {
      edit({ project, yaml, variables: noVariables, files }, draft ?? null);
      composeImport.reset();
    } });
  }
  const preview = useMutation({
    mutationFn: ({ project, revision }: StackRevision) => request(client.POST('/docker/stacks/{project}/preview', { params: { path: { project } }, body: { revision } })),
    onError: (error, { project }) => {
      if (error instanceof ApiError && error.code === 'docker_stack_revision_conflict') {
        void cache.invalidateQueries({ queryKey: stackKey });
        void cache.invalidateQueries({ queryKey: detailKey(project) });
      }
    },
  });
  const deploy = useMutation({
    mutationFn: async ({ project, revision }: StackRevision) => {
      let jobId: string | undefined;
      const stack = await request(client.POST('/docker/stacks/{project}/deploy', { params: { path: { project } }, body: { revision } }).then(result => {
        jobId = /\/docker\/jobs\/([a-f0-9]{32})$/.exec(result.response.headers.get('Location') ?? '')?.[1];
        return result;
      }));
      return { stack, jobId };
    },
    onSuccess: ({ stack: result, jobId }, { project, revision }) => {
      cache.setQueryData<AcceptedDeployment | null>(acceptedDeploymentKey(project), jobId ? { id: jobId, revision } : null);
      cache.setQueryData<{ items: StackSummary[] }>(stackKey, current => ({ items: current?.items.some(item => item.project === result.project)
        ? current.items.map(item => item.project === result.project ? result : item) : [...(current?.items ?? []), result] }));
    },
    onSettled: async (_result, _error, { project }) => {
      await Promise.all([
        cache.invalidateQueries({ queryKey: stackKey }),
        cache.invalidateQueries({ queryKey: detailKey(project) }),
        cache.invalidateQueries({ queryKey: containersKey }),
      ]);
    },
  });
  if (!saved && save.data && !draft) return <Navigate to={`${managedPath(save.data.project)}?tab=compose`} replace />;
  const saveDisabled = !draft || !validProject || !form.yaml.trim() || conflict || disabled || refreshing || deploying || deploy.isPending || save.isPending || composeImport.isPending;
  const reviewDisabled = !saved || !!draft || !canDeploy || refreshing || deploying || deploy.isPending || !latest || latest.revision !== saved.revision;
  const review = saved && preview.data?.revision === saved.revision ? preview.data : undefined;
  const staleReview = preview.variables != null && preview.variables.revision !== saved?.revision;
  const confirmDisabled = reviewDisabled || preview.isPending || !review?.can_deploy || !review.impact;
  const redeploy = latest?.deployed_revision != null;
  const uncertainSubmission = deploy.isError && (!(deploy.error instanceof ApiError) || deploy.error.status >= 500);
  const readinessUnknown = preview.isError && (!(preview.error instanceof ApiError) || preview.error.status >= 500);
  const reviewRequired = deploy.error instanceof ApiError && (
    deploy.error.code === 'docker_stack_definition_invalid' || deploy.error.code === 'docker_stack_revision_conflict'
  );
  function runReview() {
    if (!saved || reviewDisabled || preview.isPending) return;
    setReviewOpen(true);
    preview.mutate({ project: saved.project, revision: saved.revision });
  }
  function closeReview() {
    setReviewOpen(false);
    preview.reset();
  }
  return <Stack>
    {!saved && <BackToStacks />}
    <div><Title order={saved ? 3 : 2} size="h3">{saved ? 'Edit Compose' : 'New Compose stack'}</Title><Text c="dimmed" size="sm">{saved ? 'Edit the saved Compose file for this stack.' : 'Paste Compose YAML, choose a local file, or load a Compose file from a server folder.'}</Text></div>
    <div className="compose-editor-grid">
      <form onSubmit={event => { event.preventDefault(); if (!saveDisabled) save.mutate(form); }}>
        <Stack>
          {!saved && <>
            <ComposeDraftSources disabled={disabled || save.isPending || composeImport.isPending} onLoad={loadCompose} />
            {composeImport.isPending && <Text size="sm" role="status">Reading Compose YAML…</Text>}
            {composeImport.error && (typeof composeImport.variables === 'string'
              ? <ErrorNotice error={composeImport.error} />
              : <Alert color="red" role="alert" title="Local file could not be loaded">{composeImport.error.message}</Alert>)}
            <TextInput required label="Stack name" description="Use up to 64 lowercase letters, digits, hyphens, and underscores. Start with a letter or digit." value={form.project} maxLength={64} onChange={event => edit({ project: event.currentTarget.value })} disabled={save.isPending || composeImport.isPending} error={form.project && !validProject ? 'Enter a valid stack name.' : undefined} />
          </>}
          <Textarea ref={yamlInput} required label="Compose YAML" description="Saving this file does not change running containers." placeholder="services:" className="compose-yaml" value={form.yaml} onChange={event => edit({ yaml: event.currentTarget.value })} rows={11} spellCheck={false} autoCapitalize="off" autoComplete="off" wrap="off" readOnly={save.isPending || composeImport.isPending} />
          <ErrorNotice error={save.error} />
          {conflict && <Alert color="orange" title="A newer revision was saved">Your changes have been kept. Copy any edits you want to keep, then discard your local changes to load the latest version.</Alert>}
          <Group>
            <Button type="submit" variant={saved ? 'default' : 'filled'} loading={save.isPending} disabled={saveDisabled}>Save draft</Button>
            {saved && <Button disabled={reviewDisabled} onClick={runReview}>Review {redeploy ? 'redeploy' : 'deployment'}</Button>}
            {draft && <Button variant="subtle" disabled={save.isPending || composeImport.isPending} onClick={() => setDiscard(true)}>Discard edits</Button>}
          </Group>
          {saved && !canDeploy && <Text size="sm" c="dimmed">Deployment requires a reachable engine and current stack status. Use Refresh to check again.</Text>}
          {uncertainSubmission ? <Alert color="orange" title="Deployment submission outcome unknown">
            Hivedenz could not confirm whether the deployment was queued. Check stack status and inspect the containers before trying again.
          </Alert> : <ErrorNotice error={deploy.error} />}
          {reviewRequired ? <Text size="sm">Review the current saved revision again before deploying.</Text> : null}
          {deploy.isPending && <Text size="sm" role="status">Submitting deployment…</Text>}
        </Stack>
      </form>
      <Stack component="aside" aria-label="Compose validation and revisions">
        <ComposeDraftInspection key={baseline.revision} yaml={form.yaml} variables={form.variables}
          disabled={save.isPending || composeImport.isPending || disabled || deploying}
          onVariablesChange={variables => edit({ variables })}
          onYamlChange={yaml => {
            edit({ yaml });
            yamlInput.current?.focus();
          }} />
        <Paper withBorder p="md" component="section" aria-label="Project files">
          <Stack gap="xs">
            <Group justify="space-between">
              <Title order={3} size="h4">Project files</Title>
              <FileButton multiple disabled={disabled || save.isPending || composeImport.isPending || deploying}
                onChange={files => {
                  if (!files.length) return;
                  void Promise.all(files.map(async file => ({
                    path: (file.webkitRelativePath || file.name).replace(/^\/+/, ''),
                    content: await file.text(),
                  }))).then(loaded => {
                    const merged = new Map((form.files ?? []).map(item => [item.path, item.content]));
                    for (const item of loaded) merged.set(item.path, item.content);
                    edit({ files: [...merged.entries()].map(([path, content]) => ({ path, content })) });
                  });
                }}>
                {props => <Button {...props} size="compact-sm" variant="default">Attach files</Button>}
              </FileButton>
            </Group>
            <Text size="xs" c="dimmed">Optional env files or build context frozen per revision. Saved file contents are never shown again.</Text>
            {form.files !== undefined ? (form.files.length > 0 ? <Stack gap={4}>
              {form.files.map(file => <Group key={file.path} justify="space-between" gap="xs">
                <Code>{file.path}</Code>
                <Button size="compact-xs" variant="subtle" onClick={() => edit({ files: form.files!.filter(item => item.path !== file.path) })}>Remove</Button>
              </Group>)}
            </Stack> : <Text size="xs" c="dimmed">Saving will clear attached project files.</Text>) : (saved?.files?.length ? <Stack gap={4}>
              {saved.files.map(file => <Group key={file.path} justify="space-between" gap="xs">
                <Code>{file.path}</Code>
                <Text size="xs" c="dimmed">{file.size_bytes} B</Text>
              </Group>)}
              <Button size="compact-xs" variant="subtle" color="red" onClick={() => edit({ files: [] })}>Clear saved files</Button>
            </Stack> : <Text size="xs" c="dimmed">No project files attached.</Text>)}
          </Stack>
        </Paper>
        {latest && <Paper className="compose-revisions" withBorder p="md">
          <Stack gap="xs" aria-live="polite">
            <Title order={3} size="h4">Revisions</Title>
            <div><Text size="sm" fw={650}>Saved Compose file</Text><Text size="sm">Revision {latest.revision}{draft ? ' · Unsaved edits' : ''}</Text></div>
            <div><Text size="sm" fw={650}>Last successfully deployed revision</Text><Text size="sm">{latest.deployed_revision == null ? 'None' : `Revision ${latest.deployed_revision}`}</Text></div>
            <DeploymentStatus stack={latest} />
            {latest.deployment_state === 'deploying' && <Text size="sm" c="dimmed">Hivedenz is checking the deployment status.</Text>}
            {latest.deployment_state === 'failed' && <Text size="sm" c="red.8">{latest.deployment_error ?? 'Docker did not complete the deployment.'} Check the containers before trying again.</Text>}
            {latest.deployment_state === 'unknown' && <Text size="sm">{latest.deployment_error ?? 'Hivedenz could not verify the outcome.'} Inspect the containers before trying again.</Text>}
            {latest.deployment_warning ? <Alert color="orange" title="Deployment warning">{latest.deployment_warning}</Alert> : null}
            <Text size="xs" c="dimmed">Docker project: <Code>{latest.engine_project}</Code></Text>
          </Stack>
        </Paper>}
      </Stack>
    </div>
    {latest && acceptedDeployment && <StackDeploymentJob key={acceptedDeployment.id}
      id={acceptedDeployment.id} revision={acceptedDeployment.revision} engineProject={latest.engine_project} containers={containers} />}
    <Modal opened={discard} onClose={() => setDiscard(false)} title="Discard unsaved Compose edits?">
      <Stack><Text size="sm">The saved Compose definition and running containers will not change.</Text>
        <Group justify="end"><Button data-autofocus variant="default" onClick={() => setDiscard(false)}>Keep editing</Button><Button color="red" onClick={() => { onChange(null); save.reset(); composeImport.reset(); setDiscard(false); }}>Discard edits</Button></Group>
      </Stack>
    </Modal>
    <Modal centered size="xl" fullScreen={fullScreenReview} classNames={{ body: 'docker-review-body' }}
      opened={reviewOpen} onClose={closeReview} title={`Review deployment: ${saved?.project ?? 'stack'}`}>
      <Stack>
        <Text size="sm">Saved revision {saved?.revision} · Docker project <Code>{latest?.engine_project}</Code></Text>
        {preview.isPending ? <Text size="sm" role="status">Checking the definition and Docker resources…</Text> : null}
        {staleReview ? <Alert color="orange" title="The saved revision changed">Run the review again to check the current revision.</Alert> : readinessUnknown ? <Alert color="orange" title="Deployment readiness unknown">
          Hivedenz could not complete its checks. Verify that Docker is reachable, then select Review again.
        </Alert> : <ErrorNotice error={preview.error} />}
        {review ? <StackReview preview={review} /> : null}
        {latest?.deployment_state === 'unknown' || uncertainSubmission ? <Text size="sm">The previous outcome is unknown. Check the current containers before continuing.</Text> : null}
        {(() => {
          const removals = review?.impact?.filter(c => c.action === 'remove').length ?? 0;
          const replacements = review?.impact?.filter(c => c.action === 'replace').length ?? 0;
          const confirmColor = removals > 0 ? 'red' : replacements > 0 ? 'orange' : undefined;
          return <Group justify="end" className="docker-review-actions">
            <Button data-autofocus variant="default" onClick={closeReview}>Close</Button>
            <Button variant="default" disabled={reviewDisabled || preview.isPending} onClick={runReview}>Review again</Button>
            <Button color={confirmColor} disabled={confirmDisabled} onClick={() => {
              if (!saved || !review || confirmDisabled) return;
              deploy.mutate({ project: saved.project, revision: review.revision });
              closeReview();
            }}>{redeploy ? 'Redeploy stack' : 'Deploy stack'}</Button>
          </Group>;
        })()}
      </Stack>
    </Modal>
  </Stack>;
}

function StackDeploymentJob({ id, revision, engineProject, containers = [] }: {
  id: string;
  revision: number;
  engineProject: string;
  containers?: Container[];
}) {
  const { client, request } = useStorage();
  const cache = useQueryClient();
  const { pathname, search } = useLocation();
  const detailOrigin = { containerOrigin: { pathname, search } };
  const settledRef = useRef<string | null>(null);
  const job = useQuery({
    queryKey: ['docker', 'job', id],
    queryFn: ({ signal }) => request(client.GET('/docker/jobs/{id}', { params: { path: { id } }, signal })),
    retry: false,
    staleTime: Infinity,
    refetchInterval: query => {
      const state = query.state.data?.state;
      return state === 'queued' || state === 'running' ? 1000 : false;
    },
  });
  const result = job.data?.result;
  const cleanup = result?.cleanup_errors ?? [];
  const recovery = result?.replacement_recovery ?? [];
  const buildFailure = result?.build_failure;
  const dependencyFailure = result?.dependency_failure;
  const dependencyWarnings = result?.dependency_warnings ?? [];
  const state = job.data?.state;
  const progressEvents = job.data?.progress_events ?? 0;
  useEffect(() => {
    if ((state === 'succeeded' || state === 'failed') && settledRef.current !== id) {
      settledRef.current = id;
      void Promise.all([
        cache.invalidateQueries({ queryKey: stackKey }),
        cache.invalidateQueries({ queryKey: containersKey }),
      ]);
    }
  }, [cache, id, state]);
  const status = job.isError ? 'Job details unavailable' : state === 'queued' ? 'Queued' : state === 'running' ? 'Running' :
    state === 'succeeded' ? 'Completed' : state === 'failed' ? 'Failed' : 'Checking job…';
  const statusColor = job.isError ? 'orange' : state === 'succeeded' ? 'teal' : state === 'failed' ? 'red' : 'blue';
  const summaryParts: string[] = [];
  if (result?.created_containers != null) summaryParts.push(`${result.created_containers} container${result.created_containers === 1 ? '' : 's'} created`);
  if (result?.created_networks != null) summaryParts.push(`${result.created_networks} network${result.created_networks === 1 ? '' : 's'} created`);
  const affected = problemContainer(containers);
  return <Paper component="section" aria-label="Latest deployment job" withBorder p="md">
    <Stack gap="sm">
      <Group justify="space-between">
        <Title order={3} size="h4">Deployment job · revision {revision}</Title>
        <Badge variant="light" color={statusColor} role="status">{status}</Badge>
      </Group>
      {state === 'running' && progressEvents > 0 && <Text size="sm" c="dimmed" role="status">
        Pulling images ({progressEvents} progress {progressEvents === 1 ? 'update' : 'updates'} received).
      </Text>}
      {summaryParts.length > 0 && <Text size="sm">{summaryParts.join(' · ')}</Text>}
      {job.isError && <Group>
        <Text size="sm" c="dimmed">The job may have expired or the server may be unreachable. Check the stack status and its containers before retrying.</Text>
        <Button size="compact-sm" variant="default" loading={job.isFetching} onClick={() => void job.refetch()}>Check job again</Button>
      </Group>}
      {state === 'failed' && <Alert color="orange" title={job.data?.failure === 'DockerStackMigrationRequired' ? 'Legacy migration required' : 'Deployment did not finish'}>
        {job.data?.failure === 'DockerStackMigrationRequired'
          ? 'Review the current saved revision to see which resources need migration.'
          : <>Docker may have changed resources before the job failed. Inspect the containers before trying again.
            {job.data?.failure_message
              ? <> Docker reported: <Code>{job.data.failure_message}</Code>
                {job.data.failure && <> (<Code>{job.data.failure}</Code>)</>}.</>
              : job.data?.failure && <> Error: <Code>{job.data.failure}</Code>.</>}</>}
      </Alert>}
      {buildFailure && <Alert color="red" title={`Image build failed for ${buildFailure.service}`}>
        <Text size="sm">{buildFailure.message || 'Docker could not build the service image from the saved context.'}</Text>
      </Alert>}
      {dependencyFailure && <Alert color="red" title="Required dependency did not become ready">
        <Text size="sm"><strong>{dependencyFailure.service}</strong> could not start after waiting for <strong>{dependencyFailure.dependency}</strong>. <Code>{dependencyFailure.error_code}</Code></Text>
        {(() => {
          const dependency = containers.find(container => serviceLabel(container) === dependencyFailure.dependency);
          return dependency && <Button component={Link} to={containerDetailPath(dependency.Id, { project: engineProject, tab: 'logs' })}
            state={detailOrigin} variant="subtle" size="compact-sm">View dependency logs</Button>;
        })()}
      </Alert>}
      {dependencyWarnings.length > 0 && <Alert color="orange" title="Optional dependencies were not ready">
        <Stack component="ul" gap={4} my={0} ps="md">
          {dependencyWarnings.map(({ service, dependency, error_code: code }) =>
            <li key={`${service}:${dependency}`}>{service} continued without {dependency}: <Code>{code}</Code></li>)}
        </Stack>
      </Alert>}
      {result?.ensured_volumes && result.ensured_volumes.length > 0 && <Group gap={5}>
        <Text size="sm">Volumes verified or created:</Text>
        {result.ensured_volumes.map(name => <Code key={name}>{name}</Code>)}
      </Group>}
      {cleanup.length > 0 && <Alert color="orange" title="Cleanup errors">
        <Stack component="ul" gap={4} my={0} ps="md">
          {cleanup.map(({ kind, id, operation, error_code: code }, index) => <li key={`${kind}:${id}:${operation}:${index}`}>
            Could not {operation} {kind} {kind === 'container'
              ? <Link to={containerDetailPath(id, { project: engineProject })} state={detailOrigin}><Code>{id}</Code></Link> : <Code>{id}</Code>}: <Code>{code}</Code>
          </li>)}
        </Stack>
      </Alert>}
      {recovery.length > 0 && <Alert color="orange" title="Replacement backups remain">
        <Text size="sm">Inspect the current container and its retained backup before retrying.</Text>
        <Stack component="ul" gap={4} my={0} ps="md">
          {recovery.map(({ container_name: name, backup_id: backup }) => <li key={backup}>
            <Group gap="xs" align="baseline">
              <Code>{name}</Code>
              <Link to={containerDetailPath(name, { project: engineProject })} state={detailOrigin}>Inspect current container</Link>
              <Link to={containerDetailPath(backup, { project: engineProject })} state={detailOrigin}>Inspect retained backup</Link>
            </Group>
          </li>)}
        </Stack>
      </Alert>}
      {(job.isError || state === 'succeeded' || state === 'failed') && <Group gap="xs">
        <Button component={Link} to={projectContainers(engineProject)} variant="default">View stack containers</Button>
        {affected && <Button component={Link} to={containerDetailPath(affected.Id, { project: engineProject, tab: 'logs' })}
          state={detailOrigin} variant="subtle">View logs for {serviceLabel(affected)}</Button>}
      </Group>}
    </Stack>
  </Paper>;
}

const reviewFindingLabels: Record<string, string> = {
  container_name_collision: 'Container name already in use',
  network_name_collision: 'Network name already in use',
  volume_name_collision: 'Volume name already in use',
  external_network_missing: 'External network not found',
  external_volume_missing: 'External volume not found',
};

function ComposeFindings({ title, issues, action }: { title: string; issues: components['schemas']['DockerComposeIssue'][]; action?: ReactNode }) {
  return <Alert color="orange" title={title}>
    <Stack gap="sm">
      <Stack component="ul" gap="xs" my={0} ps="md" style={{ overflowWrap: 'anywhere' }}>
        {issues.map(({ code, path, message }, index) => <li key={`${code}:${path ?? ''}:${index}`}>
          {path ? <><Code>{path}</Code>{' '}</> : null}
          {Object.hasOwn(reviewFindingLabels, code) ? `${reviewFindingLabels[code]}: ` : null}{message}
        </li>)}
      </Stack>
      {action}
    </Stack>
  </Alert>;
}

const reviewActions = [
  { action: 'create', label: 'Create', color: 'teal', description: 'Create and start a new container.' },
  { action: 'replace', label: 'Replace', color: 'orange', description: 'Replace the current container. This may interrupt the service.' },
  { action: 'remove', label: 'Remove', color: 'red', description: 'Retire containers for services removed from the saved file.' },
  { action: 'preserve', label: 'Preserve', color: 'gray', description: 'Keep the existing container and start it if needed.' },
  { action: 'resolve_image', label: 'Image not cached', color: 'blue', description: 'Docker must resolve the image before it can determine whether to keep or replace the container.' },
] as const;

function StackReview({ preview }: { preview: StackPreview }) {
  const { legacy, issues, services, impact, can_deploy: canDeploy } = preview;
  const serviceDetails = new Map(services.map(service => [service.name, service]));
  const counts = new Map<string, number>();
  for (const change of impact ?? []) counts.set(change.action, (counts.get(change.action) ?? 0) + 1);
  const resourceGroups = [
    { label: 'Containers', names: legacy.containers },
    { label: 'Networks', names: legacy.networks },
    { label: 'Volumes', names: legacy.volumes },
    { label: 'Networks attached to old containers', names: legacy.attached_networks },
  ];
  return <>
    {!canDeploy && <Alert color="orange" title="Deployment blocked">Resolve the findings and run the review again before deploying.</Alert>}
    {issues.length > 0 && <ComposeFindings title={canDeploy ? 'Review findings' : 'Findings to resolve'} issues={issues} />}
    {impact ? <Stack component="section" aria-label="Deployment impact" gap="sm">
      <Title order={3} size="h4">Deployment impact</Title>
      {((counts.get('replace') ?? 0) > 0 || (counts.get('remove') ?? 0) > 0) &&
        <Alert color="orange" title="Container files may be lost">Replacing or removing a container can discard files in its writable layer. Docker volumes are retained.</Alert>}
      <Text size="sm" c="dimmed">Based on Docker’s current state. Deployment checks again before applying changes.</Text>
      {impact.length > 0 ? <>
        <Group gap="xs" aria-label="Deployment impact summary">
          {reviewActions.map(({ action, label, color }) => counts.has(action) &&
            <Badge key={action} variant="light" color={color}>{label}: {counts.get(action)}</Badge>)}
        </Group>
        <ul className="docker-entries" aria-label="Planned container changes">
          {reviewActions.filter(({ action }) => counts.has(action)).flatMap(({ action, label, color, description }) =>
            impact.filter(change => change.action === action).map(({ service, container_id: id }) => {
              const detail = serviceDetails.get(service);
              return <li className="docker-review-row" key={id ?? service}>
                <div><Text fw={650}>{service}</Text>{detail && <Text size="xs" c="dimmed">{detail.image}</Text>}
                  {detail?.build_configured && <Text size="xs">Image built on deploy</Text>}
                  {detail?.healthcheck_configured && <Text size="xs">Health check configured</Text>}
                  {detail?.dependencies?.map(({ service: dependency, condition, required, restart }) =>
                    <Text key={dependency} size="xs">
                      {required ? 'Requires' : 'Optional:'} {dependency}{' · '}
                      {condition === 'service_healthy' ? 'healthy' : condition === 'service_completed_successfully' ? 'successful exit' : 'started'}
                      {restart && ' · restart on explicit dependency change'}
                    </Text>)}
                </div>
                <div><Badge variant="light" color={color}>{label}</Badge><Text size="sm" mt={4}>{action === 'resolve_image' && detail?.build_configured
                  ? 'Build required — Docker will build the image on deploy and check whether this container needs replacement.'
                  : description}</Text>
                  {id && <Code>{id.slice(0, 12)}</Code>}</div>
              </li>;
            }))}
        </ul>
      </> : <Text size="sm" c="dimmed">No container changes planned.</Text>}
    </Stack> : canDeploy && <Alert color="orange" title="Deployment impact unavailable">
      The server did not provide an impact preview. Refresh and review again before deploying.
    </Alert>}
    {resourceGroups.some(({ names }) => names.length > 0) ? <Alert color="orange" title="Legacy Docker resources">
      <Stack gap="xs" style={{ overflowWrap: 'anywhere' }}>
        {resourceGroups.map(({ label, names }) => names.length > 0 ? <div key={label}>
          <Text size="sm" fw={650}>{label}</Text>
          <Stack component="ul" gap={4} my={0} ps="md">{names.map(name => <li key={name}><Code>{name}</Code></li>)}</Stack>
        </div> : null)}
        {legacy.mounts.length > 0 ? <div>
          <Text size="sm" fw={650}>Mount sources and destinations</Text>
          <Stack component="ul" gap={4} my={0} ps="md">{legacy.mounts.map(({ container, source, target }) =>
            <li key={`${container}:${target}`}><Text size="sm">{container}: <Code>{source}</Code> → <Code>{target}</Code></Text></li>
          )}</Stack>
        </div> : null}
        {!canDeploy ? <>
          {legacy.containers.length > 0 || legacy.networks.length > 0 ? <>
            <Text size="sm">Schedule downtime, back up application data, and record each volume name and mount destination before retiring any containers. Anonymous volumes can be hard to identify afterward.</Text>
            <Text size="sm">Outside Hivedenz, use the original Compose file and project name to take the old stack down. Omit <Code>--volumes</Code> (<Code>-v</Code>) and leave bind-mounted data in place. Do not prune volumes.</Text>
          </> : null}
          {legacy.volumes.length > 0 ? <Text size="sm">In the saved YAML, declare each retained volume with <Code>external: true</Code> and its exact Docker <Code>name</Code>. Mount it in the appropriate service at the original destination.</Text> : null}
          <Text size="sm">After maintenance, select Review again. If the YAML needs changes, close this dialog, save the draft, and open a new review.</Text>
        </> : <Text size="sm">Verify that the reviewed mounts point to the intended data before deploying. Leave retained volumes in place.</Text>}
      </Stack>
    </Alert> : null}
    {!impact && services.length > 0 ? <section aria-label="Services in the reviewed revision">
      <Text fw={650} size="sm">Services in this revision</Text>
      <Stack component="ul" gap={4} my={0} ps="md" style={{ overflowWrap: 'anywhere' }}>
        {services.map(({ name, image }) => <li key={name}><Text size="sm">{name} · <Code>{image}</Code></Text></li>)}
      </Stack>
    </section> : null}
  </>;
}

function StackServices({ containers, project, pinApp, ready }: {
  containers: Container[];
  project: string;
  pinApp: PinApp;
  ready: boolean;
}) {
  const titleId = useId();
  const { pathname, search } = useLocation();
  const detailOrigin = { containerOrigin: { pathname, search } };
  return <Stack component="section" gap="sm" aria-labelledby={titleId}>
    <Group justify="space-between">
      <Title id={titleId} order={3} size="h4">Services</Title>
      <StackRuntime containers={containers} ready={ready} />
    </Group>
    {!containers.length && ready && <Text size="sm" c="dimmed">This stack has no containers.</Text>}
    {containers.length > 0 && <ul className="docker-entries">
      {containers.map(container => {
        const name = containerName(container);
        const engineProject = container.Labels?.[composeProject];
        return <li className="docker-entry" key={container.Id}>
          <div><Text fw={650}>{container.Labels?.[composeService] ?? name}</Text>
            {container.Labels?.[composeService] && <Text size="xs" c="dimmed">{name}</Text>}
          </div>
          <ContainerStatus state={container.State} health={container.Health?.Status} status={container.Status} />
          <Group gap="xs">
            <Button component={Link} to={containerDetailPath(container.Id, { project: engineProject, tab: 'logs' })}
              state={detailOrigin} aria-label={`View logs for ${name}`} variant="subtle">View logs</Button>
            <Button component={Link} to={containerDetailPath(container.Id, { project: engineProject })}
              state={detailOrigin} variant="default" aria-label={`Inspect ${name}`}>Inspect</Button>
            <PinContainerApp container={container} project={project} pinApp={pinApp} />
          </Group>
        </li>;
      })}
    </ul>}
  </Stack>;
}

const logTail = 100;
const liveChannelMaxChars = 32 * 1024;
type LiveLog = { stdout: string; stderr: string; status: string; error?: Error };

function ContainerLogs({ id }: { id: string }) {
  const { client, request } = useStorage();
  const controller = useRef<AbortController | null>(null);
  const [following, setFollowing] = useState(false);
  const [live, setLive] = useState<LiveLog | null>(null);
  const [tail, setTail] = useState(logTail);
  const [search, setSearch] = useState('');
  useEffect(() => () => controller.current?.abort(), []);
  const logs = useQuery({
    queryKey: ['docker', 'logs', id, tail],
    queryFn: ({ signal }) => request(client.GET('/docker/containers/{id}/logs', {
      params: { path: { id }, query: { tail } }, signal,
    })),
    retry: false,
    refetchOnWindowFocus: false,
    refetchOnReconnect: false,
    gcTime: 0,
  });
  const snapshot = logs.data;
  const output = live ?? snapshot;
  const term = search.trim().toLowerCase();
  const stdout = matchingLogLines(output?.stdout, term);
  const stderr = matchingLogLines(output?.stderr, term);
  const hasOutput = !!(output?.stdout || output?.stderr);

  async function follow() {
    if (controller.current) return;
    const session = new AbortController();
    controller.current = session;
    const buffer: LiveLog = { stdout: '', stderr: '', status: 'Connecting to live logs…' };
    let frame: number | undefined;
    setLive({ ...buffer });
    setFollowing(true);
    try {
      const stream = await request(client.GET('/docker/containers/{id}/logs/follow', {
        params: { path: { id } }, parseAs: 'stream', signal: session.signal,
      }));
      if (!stream) throw new Error('The server did not return a log stream.');
      if (session.signal.aborted) return;
      buffer.status = 'Following logs. Only the most recent output is kept.';
      setLive({ ...buffer });
      buffer.status = await readLogStream(stream, (channel, text) => {
        if (!text || session.signal.aborted) return;
        const recent = (buffer[channel] + text).slice(-liveChannelMaxChars);
        const first = recent.charCodeAt(0);
        buffer[channel] = first >= 0xdc00 && first <= 0xdfff ? recent.slice(1) : recent;
        frame ??= requestAnimationFrame(() => {
          frame = undefined;
          if (!session.signal.aborted) setLive({ ...buffer });
        });
      });
    } catch (error) {
      buffer.status = 'Live logs stopped.';
      buffer.error = error instanceof Error ? error : new Error('Could not read live logs.');
    } finally {
      if (frame !== undefined) cancelAnimationFrame(frame);
      if (controller.current === session && !session.signal.aborted) {
        controller.current = null;
        setLive({ ...buffer });
        setFollowing(false);
      }
    }
  }

  function stop() {
    controller.current?.abort();
    controller.current = null;
    setFollowing(false);
    setLive(current => current && { ...current, status: 'Live logs stopped.' });
  }

  return <Stack gap="sm">
    <Text size="sm" c="dimmed">Search filters loaded lines only. Logs may contain secrets.</Text>
    <Group align="end" gap="sm">
      <TextInput type="search" label="Search logs" placeholder="Find text in output" leftSection={<Search size={16} />}
        value={search} onChange={event => setSearch(event.currentTarget.value)} />
      <NativeSelect label="Snapshot lines" data={['50', '100', '250', '500']} value={String(tail)}
        disabled={following} onChange={event => { setLive(null); setTail(Number(event.currentTarget.value)); }} />
    </Group>
    <Group gap="xs">
      <Button variant="default" disabled={following} loading={!live && logs.isFetching}
        onClick={() => { setLive(null); void logs.refetch(); }}>Refresh logs</Button>
      {following
        ? <Button variant="default" onClick={stop}>Stop following</Button>
        : <Button variant="default" onClick={() => void follow()}>Follow logs</Button>}
    </Group>
    {live && <Text size="sm" c="dimmed">Live follow starts with the latest {logTail} lines, regardless of snapshot size.</Text>}
    {live && <Text size="sm" role="status">{live.status}</Text>}
    {!live && logs.isPending && <Text size="sm" role="status">Loading logs…</Text>}
    <ErrorNotice error={live ? live.error : logs.error} />
    {!live && logs.isError && snapshot && <Text size="sm" c="dimmed">Showing the last successful snapshot.</Text>}
    {!live && snapshot?.truncated && <Alert color="orange" title="Output truncated">The snapshot reached the 32 KiB limit for one output channel.</Alert>}
    {!live && snapshot && !snapshot.stdout && !snapshot.stderr && <Text size="sm" c="dimmed">Docker returned no output for this container.</Text>}
    {term && hasOutput && !stdout.text && !stderr.text && <Text size="sm" role="status">No loaded lines match this search.</Text>}
    {stdout.text && <LogOutput label={logChannelLabel('Standard output', stdout, !!term)} text={stdout.text} follow={following && !term} />}
    {stderr.text && <LogOutput label={logChannelLabel('Standard error', stderr, !!term)} text={stderr.text} follow={following && !term} />}
  </Stack>;
}

function matchingLogLines(text: string | undefined, term: string) {
  if (!text) return { text: '', matched: 0, total: 0 };
  const lines = text.split('\n');
  const total = lines[lines.length - 1] === '' ? lines.length - 1 : lines.length;
  if (!term) return { text, matched: total, total };
  const matched = lines.filter(line => line.toLowerCase().includes(term));
  return { text: matched.join('\n'), matched: matched.length, total };
}

function logChannelLabel(name: string, result: { matched: number; total: number }, filtered: boolean) {
  if (!filtered) return name;
  return `${name} · ${result.matched} of ${result.total} ${result.total === 1 ? 'line' : 'lines'}`;
}

function LogOutput({ label, text, follow }: { label: string; text: string; follow: boolean }) {
  const labelId = useId();
  const outputRef = useRef<HTMLElement>(null);
  const pinned = useRef(true);
  useEffect(() => {
    if (follow && pinned.current && outputRef.current) outputRef.current.scrollTop = outputRef.current.scrollHeight;
  }, [follow, text]);
  function onScroll() {
    const element = outputRef.current;
    if (element) pinned.current = element.scrollHeight - element.scrollTop - element.clientHeight < 24;
  }
  return <Stack gap={4}>
    <Text id={labelId} size="sm" fw={650}>{label}</Text>
    <Code ref={outputRef} onScroll={onScroll} block role="region" aria-labelledby={labelId} tabIndex={0} className="docker-log-output">{text}</Code>
  </Stack>;
}

function Containers({ containers, managed, pinApp, hasStackData, pending, error, retry }: {
  containers: Container[];
  managed: Map<string, StackSummary>;
  pinApp: PinApp;
  hasStackData: boolean;
  pending: boolean;
  error: unknown;
  retry: () => void;
}) {
  const [params, setParams] = useSearchParams();
  const navigationType = useNavigationType();
  const { state: routeState } = useLocation();
  const returnLink = useRef<HTMLAnchorElement>(null);
  const returnTo = routeState?.returnToContainer;
  const project = params.get('project');
  const stateFilter = parseContainerFilterState(params.get('state'));
  const urlQuery = params.get('q') ?? '';
  const [query, setQuery] = useState(urlQuery);
  useEffect(() => {
    // Typing replaces the URL asynchronously; only other navigation should reset the input.
    if (navigationType !== 'REPLACE') setQuery(urlQuery);
  }, [navigationType, urlQuery]);
  const scoped = project ? containers.filter(container => container.Labels?.[composeProject] === project) : containers;
  const byState = stateFilter === 'all' ? scoped : scoped.filter(container => {
    switch (stateFilter) {
      case 'attention': return needsAttention(container);
      case 'running': return container.State === 'running';
      case 'stopped': return container.State === 'exited' || container.State === 'created' || container.State === 'dead';
    }
  });
  const term = query.trim().toLowerCase();
  const matches = term ? byState.filter(container => {
    const owner = container.Labels?.[composeProject];
    return [container.Id, containerName(container), container.Image, container.State, container.Health?.Status, container.Status, owner, owner && managed.get(owner)?.project]
      .some(value => value && value.toLowerCase().includes(term));
  }) : byState;
  const canRestoreFocus = !!returnTo && matches.some(container => container.Id === returnTo);
  useEffect(() => {
    if (!canRestoreFocus) return;
    // The desktop window focuses its heading when the route changes.
    const frame = requestAnimationFrame(() => returnLink.current?.focus());
    return () => cancelAnimationFrame(frame);
  }, [canRestoreFocus, returnTo]);
  const filtered = !!(term || project || stateFilter !== 'all');
  function clearFilters() {
    setQuery('');
    setParams(new URLSearchParams());
  }
  return <Stack>
    <div className="docker-inventory-toolbar">
      <TextInput type="search" label="Search containers" placeholder="Name, image, state, or stack"
        leftSection={<Search size={16} aria-hidden="true" />} value={query} onChange={event => {
          const value = event.currentTarget.value;
          setQuery(value);
          setParams(containerFilters(project, value, stateFilter), { replace: true });
        }} />
      <NativeSelect label="Status" value={stateFilter} data={[
        { value: 'all', label: `All (${scoped.length})` },
        { value: 'attention', label: `Needs attention (${scoped.filter(needsAttention).length})` },
        { value: 'running', label: `Running (${scoped.filter(c => c.State === 'running').length})` },
        { value: 'stopped', label: `Stopped (${scoped.filter(c => c.State === 'exited' || c.State === 'created' || c.State === 'dead').length})` },
      ]} onChange={event => setParams(containerFilters(project, query, parseContainerFilterState(event.currentTarget.value)))} />
    </div>
    {project && <Group><Text size="sm">Project: <Code>{project}</Code></Text>
      <Button variant="default" size="compact-sm" onClick={() => setParams(containerFilters(null, query, stateFilter))}>Clear project filter</Button>
    </Group>}
    <DockerQueryState pending={pending} error={error} retry={retry} />
    {!pending && !error && !matches.length && <Paper withBorder p="md">
      <Stack gap="xs" align="start">
        <Text fw={650}>{filtered ? 'No matching containers' : 'No containers on this Docker host'}</Text>
        {filtered && <Button variant="default" onClick={clearFilters}>Clear filters</Button>}
      </Stack>
    </Paper>}
    {!!matches.length && <div className="docker-inventory">
      <div className="docker-inventory-row docker-inventory-head" aria-hidden="true">
        <span>Name and image</span><span>State and health</span><span>Stack</span><span>Actions</span>
      </div>
      <ul className="docker-entries" aria-label="Containers">{matches.map(container => {
        const owner = container.Labels?.[composeProject];
        const stack = owner ? managed.get(owner) : undefined;
        const name = containerName(container);
        const detailPath = containerDetailPath(container.Id, { project, query, state: stateFilter });
        return <li className="docker-inventory-row" key={container.Id}>
          <div><Text component={Link} to={detailPath} fw={650} ref={returnTo === container.Id ? returnLink : undefined}>{name}</Text>
            <Text size="xs" c="dimmed">{container.Image}</Text></div>
          <ContainerStatus state={container.State} health={container.Health?.Status} status={container.Status} />
          <Text size="sm">{stack ? <Link to={managedPath(stack.project)}>{stack.project}</Link> : owner && hasStackData ? <Link to={externalPath(owner)}>{owner}</Link> : owner ?? 'No stack'}</Text>
          <Group gap={4} wrap="nowrap">
            <Button component={Link} to={containerDetailPath(container.Id, { project, query, state: stateFilter, tab: 'logs' })}
              variant="subtle" aria-label={`View logs for ${name}`}>Logs</Button>
            <Menu position="bottom-end" withinPortal>
              <Menu.Target><Button variant="subtle" className="docker-row-menu" aria-label={`More actions for ${name}`}><Ellipsis size={18} aria-hidden="true" /></Button></Menu.Target>
              <Menu.Dropdown><PinContainerApp container={container} project={stack?.project ?? owner} pinApp={pinApp} inMenu /></Menu.Dropdown>
            </Menu>
          </Group>
        </li>;
      })}</ul>
    </div>}
  </Stack>;
}

type ContainerWaitResult = {
  container_id: string;
  condition: string;
  exit_code: number;
  error_message?: string;
  stdout: string;
  stderr: string;
  logs_truncated: boolean;
  logs_error?: string;
};

function parseWaitResult(raw: Record<string, unknown> | undefined): ContainerWaitResult | null {
  if (!raw || typeof raw.exit_code !== 'number' || typeof raw.stdout !== 'string' || typeof raw.stderr !== 'string' || typeof raw.logs_truncated !== 'boolean') {
    return null;
  }
  return {
    container_id: typeof raw.container_id === 'string' ? raw.container_id : '',
    condition: typeof raw.condition === 'string' ? raw.condition : 'not-running',
    exit_code: raw.exit_code,
    error_message: typeof raw.error_message === 'string' ? raw.error_message : undefined,
    stdout: raw.stdout,
    stderr: raw.stderr,
    logs_truncated: raw.logs_truncated,
    logs_error: typeof raw.logs_error === 'string' ? raw.logs_error : undefined,
  };
}

function waitFailureMessage(code: string | undefined) {
  switch (code) {
    case 'DockerTimeout': return 'The container did not exit before the wait timeout.';
    case 'DockerNotFound': return 'This container is no longer available.';
    case 'DockerUnavailable': return 'Docker daemon became unreachable while waiting.';
    default: return code ? `Wait failed (${code}).` : 'Wait did not complete.';
  }
}

function ContainerWaitSection({ id, onComplete }: { id: string; onComplete: () => void }) {
  const { client, request } = useStorage();
  const [jobId, setJobId] = useState<string | null>(null);
  const settledRef = useRef<string | null>(null);
  const submit = useMutation({
    mutationFn: () => request(client.POST('/docker/containers/{id}/wait', {
      params: { path: { id } },
      body: { condition: 'not-running', tail: logTail },
    })),
    onSuccess: job => {
      settledRef.current = null;
      setJobId(job.id);
    },
  });
  const job = useQuery({
    queryKey: ['docker', 'job', jobId],
    queryFn: ({ signal }) => request(client.GET('/docker/jobs/{id}', {
      params: { path: { id: jobId! } }, signal,
    })),
    enabled: jobId != null,
    retry: false,
    refetchInterval: query => {
      const state = query.state.data?.state;
      return !state || state === 'queued' || state === 'running' ? 1000 : false;
    },
    gcTime: 0,
  });
  const state = job.data?.state;
  const waiting = submit.isPending || (jobId != null && !job.isError && (!state || state === 'queued' || state === 'running'));
  useEffect(() => {
    if (jobId && (state === 'succeeded' || state === 'failed') && settledRef.current !== jobId) {
      settledRef.current = jobId;
      onComplete();
    }
  }, [jobId, onComplete, state]);
  const result = state === 'succeeded' ? parseWaitResult(job.data?.result) : null;
  return <Paper component="section" aria-label="One-shot job result" withBorder p="md">
    <Stack gap="xs">
      <Group justify="space-between">
        <div>
          <Title order={3} size="h4">One-shot job result</Title>
          <Text size="sm" c="dimmed">Wait for this container to exit and capture its exit code and final logs.</Text>
        </div>
        <Group gap="xs">
          {waiting
            ? <Button variant="default" size="compact-sm" onClick={() => setJobId(null)}>Stop waiting</Button>
            : <Button variant="default" size="compact-sm" loading={submit.isPending} onClick={() => { submit.reset(); submit.mutate(); }}>Wait for exit</Button>}
        </Group>
      </Group>
      {waiting && <Text size="sm" role="status">Waiting for container to exit…</Text>}
      <ErrorNotice error={submit.error || job.error} />
      {state === 'failed' && <Alert color="red" title="Could not capture exit result">{job.data?.failure_message ?? waitFailureMessage(job.data?.failure)}</Alert>}
      {result && <Stack gap="xs">
        <Group gap="xs">
          <Badge variant="light" color={result.exit_code === 0 ? 'teal' : 'red'}>Exit code {result.exit_code}</Badge>
          <Text size="xs" c="dimmed">Condition: <Code>{result.condition}</Code></Text>
        </Group>
        {result.error_message && <Alert color="red" title="Docker wait error">{result.error_message}</Alert>}
        {result.logs_error && <Alert color="orange" title="Final logs unavailable">Docker returned the exit code, but final logs could not be read ({result.logs_error}).</Alert>}
        {result.logs_truncated && <Alert color="orange" title="Final logs truncated">Final logs reached the 16 KiB limit for one output channel.</Alert>}
        {!result.logs_error && !result.stdout && !result.stderr && <Text size="sm" c="dimmed">Container exited with no output.</Text>}
        {result.stdout && <LogOutput label="Final standard output" text={result.stdout} follow={false} />}
        {result.stderr && <LogOutput label="Final standard error" text={result.stderr} follow={false} />}
      </Stack>}
    </Stack>
  </Paper>;
}

type ContainerAction = 'start' | 'stop' | 'restart';
const actionLabels = { start: 'Start', stop: 'Stop', restart: 'Restart' };

function formatDockerTime(value?: string | null) {
  if (!value || value.startsWith('0001-01-01')) return null;
  const parsed = new Date(value);
  return Number.isNaN(parsed.getTime()) ? value : parsed.toLocaleString();
}

function ContainerDetail({ containers, managed, hasStackData, pinApp }: {
  containers: Container[];
  managed: Map<string, StackSummary>;
  hasStackData: boolean;
  pinApp: PinApp;
}) {
  const { id: identifier = '' } = useParams();
  const { state: routeState } = useLocation();
  const [params, setParams] = useSearchParams();
  const activeTab = params.get('tab');
  const tab = activeTab === 'logs' || activeTab === 'resources' || activeTab === 'files' || activeTab === 'terminal'
    ? activeTab : 'overview';
  const origin = routeState?.containerOrigin as { pathname: string; search: string } | undefined;
  const backLabel = origin ? origin.pathname === stacksPath ? 'Back to stacks' : 'Back to stack' : 'Back to containers';
  const { client, request } = useStorage();
  const cache = useQueryClient();
  const queryKey = ['docker', 'container', identifier] as const;
  const detail = useQuery({
    queryKey,
    queryFn: ({ signal }) => request(client.GET('/docker/containers/{id}', { params: { path: { id: identifier } }, signal })),
    staleTime: 0,
  });
  const missing = detail.error instanceof ApiError && detail.error.status === 404;
  const data = missing ? undefined : detail.data;
  const id = data?.Id;
  const name = data?.Name?.replace(/^\//, '') || (id === identifier ? identifier.slice(0, 12) : identifier);
  const summaryContainer = containers.find(item => item.Id === id || item.Id === identifier || containerName(item) === identifier);
  const owner = summaryContainer?.Labels?.[composeProject];
  const stack = owner ? managed.get(owner) : undefined;
  const state = data?.State;
  const exited = state?.Status === 'exited' || state?.Status === 'dead';
  const startedAt = formatDockerTime(state?.StartedAt);
  const finishedAt = formatDockerTime(state?.FinishedAt);
  const hasFailure = !!(state?.Error || state?.OOMKilled || state?.Health?.Status === 'unhealthy' || (exited && state?.ExitCode));
  function selectTab(value: string | null) {
    const next = new URLSearchParams(params);
    if (!value || value === 'overview') next.delete('tab');
    else next.set('tab', value);
    setParams(next, { replace: true, state: routeState });
  }
  async function refreshContainer() {
    await Promise.all([cache.invalidateQueries({ queryKey: containersKey }), cache.invalidateQueries({ queryKey })]);
  }
  return <Stack>
    <Group justify="space-between">
      <Button component={Link} to={origin ?? projectContainers(params.get('project'), params.get('q'), parseContainerFilterState(params.get('state')))}
        state={!origin && id ? { returnToContainer: id } : undefined}
        variant="subtle" leftSection={<ArrowLeft size={15} />}>{backLabel}</Button>
      {summaryContainer && <PinContainerApp container={summaryContainer} project={stack?.project ?? owner} pinApp={pinApp} />}
    </Group>
    {missing ? <Alert color="orange" title="Container not found">Docker no longer reports this container. Return to the list or stack to find its replacement.</Alert>
      : <DockerQueryState pending={detail.isPending} error={detail.error} retry={() => void detail.refetch()} />}
    {data && <>
      <div className="docker-detail-header">
        <Stack gap={6}>
          <Title order={2} size="h3">{name}</Title>
          <Group gap="xs">
            <ContainerStatus state={state?.Status} health={state?.Health?.Status} />
            {exited && state?.ExitCode != null &&
              <Badge variant="light" color={state.ExitCode === 0 ? 'teal' : 'red'}>Exit code {state.ExitCode}</Badge>}
          </Group>
          {owner && <Text size="sm">Stack: {stack ? <Link to={managedPath(stack.project)}>{stack.project}</Link>
            : hasStackData ? <Link to={externalPath(owner)}>{owner}</Link> : <Code>{owner}</Code>}</Text>}
        </Stack>
        {id && <ContainerControls key={id} id={id} name={name} state={state?.Status}
          unavailable={detail.isFetching || detail.isError} refresh={refreshContainer} />}
      </div>
      {detail.isError && <Text size="sm" c="dimmed">Showing the last successful inspection. Actions are unavailable.</Text>}
      {hasFailure && <Alert color="red" title={state?.OOMKilled ? 'Container ran out of memory' : 'Container needs attention'}>
        <Stack gap="xs" align="start">
          {state?.Error && <Text size="sm">{state.Error}</Text>}
          {tab !== 'logs' && id && <Button variant="subtle" size="compact-sm" onClick={() => selectTab('logs')}>View logs</Button>}
        </Stack>
      </Alert>}
      <Tabs value={tab} activateTabWithKeyboard={false} onChange={selectTab}>
        <Tabs.List aria-label="Container detail sections">
          <Tabs.Tab value="overview">Overview</Tabs.Tab>
          <Tabs.Tab value="logs">Logs</Tabs.Tab>
          <Tabs.Tab value="files">Files</Tabs.Tab>
          <Tabs.Tab value="terminal">Terminal</Tabs.Tab>
          <Tabs.Tab value="resources">Resources</Tabs.Tab>
        </Tabs.List>
        <Tabs.Panel value="overview" pt="md">
          <Stack gap="md">
            <dl className="docker-detail-facts">
              <dt>Image</dt><dd>{data.Config?.Image ? <Code>{data.Config.Image}</Code> : 'Not reported'}</dd>
              <dt>Container ID</dt><dd>{id ? <Group gap="xs"><Code>{id}</Code><CopyButton value={id}>
                {({ copied, copy }) => <Button size="compact-sm" variant="subtle" onClick={copy} aria-label={copied ? 'Container ID copied' : 'Copy container ID'}>
                  {copied ? 'Copied' : 'Copy'}
                </Button>}
              </CopyButton></Group> : 'Not reported'}</dd>
              {data.RestartCount != null && <><dt>Restart count</dt><dd>{data.RestartCount}</dd></>}
              {startedAt && <><dt>Started</dt><dd>{startedAt}</dd></>}
              {exited && finishedAt && <><dt>Finished</dt><dd>{finishedAt}</dd></>}
            </dl>
            {tab === 'overview' && id && <ContainerMonitoring key={`${id}:${state?.StartedAt ?? ''}`} id={id} running={state?.Status === 'running'} />}
            {id && <ContainerWaitSection key={`wait:${id}`} id={id} onComplete={refreshContainer} />}
          </Stack>
        </Tabs.Panel>
        <Tabs.Panel value="logs" pt="md">
          {tab === 'logs' && (id ? <ContainerLogs key={id} id={id} />
            : <Alert color="orange" title="Logs unavailable">Docker did not report a container ID.</Alert>)}
        </Tabs.Panel>
        <Tabs.Panel value="files" pt="md">
          {tab === 'files' && (id ? <ContainerFiles key={id} id={id} />
            : <Alert color="orange">Docker did not report a container ID.</Alert>)}
        </Tabs.Panel>
        <Tabs.Panel value="terminal" pt="md">
          {tab === 'terminal' && (id ? <Stack>
            <ContainerTerminal key={id} id={id} running={state?.Status === 'running'} />
            <ContainerDetachedExec key={`detached:${id}`} id={id} running={state?.Status === 'running'} />
          </Stack>
            : <Alert color="orange">Docker did not report a container ID.</Alert>)}
        </Tabs.Panel>
        <Tabs.Panel value="resources" pt="md">
          {tab === 'resources' && <Stack>
            {id && <ContainerResourceControls key={id} id={id} detail={data} unavailable={detail.isFetching || detail.isError} refresh={refreshContainer} />}
            <ContainerResources detail={data} />
          </Stack>}
        </Tabs.Panel>
      </Tabs>
    </>}
  </Stack>;
}

function ContainerControls({ id, name, state, unavailable, refresh }: {
  id: string;
  name: string;
  state?: string | null;
  unavailable: boolean;
  refresh: () => Promise<void>;
}) {
  const { client, request } = useStorage();
  const [confirm, setConfirm] = useState<'stop' | 'restart' | null>(null);
  const [completed, setCompleted] = useState<ContainerAction | null>(null);
  const control = useMutation({
    mutationFn: (action: ContainerAction) => {
      const options = { params: { path: { id } } };
      switch (action) {
        case 'start': return request(client.POST('/docker/containers/{id}/start', options));
        case 'stop': return request(client.POST('/docker/containers/{id}/stop', options));
        case 'restart': return request(client.POST('/docker/containers/{id}/restart', options));
      }
    },
    onSuccess: (_, action) => { setCompleted(action); setConfirm(null); },
    onSettled: refresh,
  });
  const running = state === 'running';
  const disabled = unavailable || control.isPending;
  function act(action: ContainerAction) {
    setCompleted(null);
    control.reset();
    if (action === 'start') control.mutate(action);
    else setConfirm(action);
  }
  function cancel() {
    control.reset();
    setConfirm(null);
  }
  return <Stack gap="xs">
    {!confirm && <ErrorNotice error={control.error} />}
    {completed && <Alert color="teal" role="status">{actionLabels[completed]} completed for {name}.</Alert>}
    <Group>
      {(state === 'exited' || state === 'created' || control.isPending && control.variables === 'start') &&
        <Button disabled={disabled} loading={control.isPending} onClick={() => act('start')}>Start</Button>}
      {(running || confirm) && <>
        <Button variant="default" disabled={disabled || !running} onClick={() => act('restart')}>Restart</Button>
        <Button variant="light" color="red" disabled={disabled || !running} onClick={() => act('stop')}>Stop</Button>
      </>}
    </Group>
    <Modal opened={!!confirm} onClose={cancel} title={confirm ? `${actionLabels[confirm]} ${name}?` : undefined}
      closeOnClickOutside={!control.isPending} closeOnEscape={!control.isPending} withCloseButton={!control.isPending}>
      {confirm && <Stack>
        <Text>This will {confirm} container <strong>{name}</strong> (<Code>{id.slice(0, 12)}</Code>) and may interrupt its service.</Text>
        <ErrorNotice error={control.error} />
        <Group justify="end">
          <Button data-autofocus variant="default" disabled={control.isPending} onClick={cancel}>Cancel</Button>
          <Button color="red" loading={control.isPending} disabled={disabled || !running}
            onClick={() => control.mutate(confirm)}>{actionLabels[confirm]} container</Button>
        </Group>
      </Stack>}
    </Modal>
  </Stack>;
}

function ContainerResources({ detail }: { detail: ContainerDetailData }) {
  const ports = Object.entries(detail.NetworkSettings?.Ports ?? {});
  const networks = Object.keys(detail.NetworkSettings?.Networks ?? {});
  const mounts = detail.Mounts ?? [];
  return <Stack gap="lg">
    <section aria-label="Ports">
      <Title order={3} size="h4" mb="xs">Ports</Title>
      {ports.length ? <Table><Table.Thead><Table.Tr><Table.Th>Container</Table.Th><Table.Th>Host binding</Table.Th></Table.Tr></Table.Thead>
        <Table.Tbody>{ports.map(([port, bindings]) => {
          const published = bindings?.flatMap(binding => binding.HostPort ? [publishedBinding(binding.HostIp, binding.HostPort)] : []) ?? [];
          return <Table.Tr key={port}>
            <Table.Td><Code>{port}</Code></Table.Td>
            <Table.Td>{published.length ? <Group gap={5}>{published.map((binding, index) => <Code key={`${binding}:${index}`}>{binding}</Code>)}</Group> : 'Not published'}</Table.Td>
          </Table.Tr>;
        })}</Table.Tbody>
      </Table> : <Text size="sm" c="dimmed">No ports reported.</Text>}
    </section>
    <section aria-label="Networks">
      <Title order={3} size="h4" mb="xs">Networks</Title>
      {networks.length ? <Group gap="xs">{networks.map(network => <Code key={network}>{network}</Code>)}</Group> : <Text size="sm" c="dimmed">No attached networks reported.</Text>}
    </section>
    <section aria-label="Mounts">
      <Title order={3} size="h4" mb={4}>Mounts</Title>
      <Text size="sm" c="dimmed" mb="xs">Use the Docker volume name or host path when preserving data across a stack redeploy.</Text>
      {mounts.length ? <Table><Table.Thead><Table.Tr><Table.Th>Type</Table.Th><Table.Th>Docker volume or host source</Table.Th><Table.Th>Target inside container</Table.Th></Table.Tr></Table.Thead>
        <Table.Tbody>{mounts.map((mount, index) => {
          const source = mount.Type === 'volume' ? (mount.Name || mount.Source) : mount.Source;
          return <Table.Tr key={index}>
            <Table.Td>{mount.Type ?? 'Unknown'}</Table.Td>
            <Table.Td>{source ? <Code>{source}</Code> : mount.Type === 'tmpfs' ? 'In memory' : 'Not reported'}</Table.Td>
            <Table.Td>{mount.Destination ? <Code>{mount.Destination}</Code> : 'Not reported'}</Table.Td>
          </Table.Tr>;
        })}</Table.Tbody>
      </Table> : <Text size="sm" c="dimmed">No mounts reported.</Text>}
    </section>
  </Stack>;
}
