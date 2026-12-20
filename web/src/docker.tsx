import { Alert, Badge, Button, Code, Group, Modal, NativeSelect, Paper, Skeleton, Stack, Table, Text, Textarea, TextInput, Title } from '@mantine/core';
import { skipToken, useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { ArrowLeft, Plus, Search } from 'lucide-react';
import { useEffect, useId, useRef, useState } from 'react';
import type { RefObject } from 'react';
import { Link, Navigate, Route, Routes, useLocation, useParams, useSearchParams } from 'react-router-dom';
import { ApiError, useStorage } from './api';
import { readLogStream } from './docker-log-stream';
import DockerDiskUsage from './docker-storage';
import type { components } from './schema';
import { ErrorNotice } from './ui';

type Container = components['schemas']['DockerContainer'] & { Id: string };
type StackSummary = components['schemas']['DockerStack'];
type StackDetail = components['schemas']['DockerStackDetail'];
type StackPreview = components['schemas']['DockerStackPreview'];
type StackRevision = { project: string; revision: number };
type AcceptedDeployment = { id: string; revision: number };
type InventoryState = { isPending: boolean; error: unknown; refetch: () => void };
type Draft = { project: string; yaml: string; revision: number };
type EditDraft = (value: Draft | null, expected?: Draft) => void;
const composeProject = 'com.docker.compose.project';
const composeService = 'com.docker.compose.service';
const stacksPath = '/docker/stacks';
const containersPath = '/docker/containers';
const newPath = `${stacksPath}/new`;
const managedPath = (project: string) => `${stacksPath}/managed/${encodeURIComponent(project)}`;
const externalPath = (project: string) => `${stacksPath}/external/${encodeURIComponent(project)}`;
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
  if (error instanceof ApiError && error.code === 'docker_stack_store_disabled') return <Alert color="gray" title="Managed Compose stacks are disabled">Configure the Compose storage directory on the Hivedenz server to save and deploy stacks.</Alert>;
  return <Stack gap="xs"><ErrorNotice error={error} /><Group><Button variant="default" onClick={retry}>Try again</Button></Group></Stack>;
}

function containerName(container: Container) { return container.Names?.[0]?.replace(/^\//, '') || container.Id.slice(0, 12); }
function ContainerStatus({ state, health, status }: { state?: string | null; health?: string | null; status?: string | null }) {
  const healthValue = health || /\((healthy|unhealthy|health: starting)\)/i.exec(status ?? '')?.[1]?.toLowerCase();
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

function useContainers() {
  const { client, request } = useStorage();
  return useQuery({ queryKey: containersKey, queryFn: ({ signal }) => request(client.GET('/docker/containers', { params: { query: { all: true } }, signal })) });
}

export default function DockerManager({ pinApp, dirtyRef }: { pinApp: () => void; dirtyRef: RefObject<boolean> }) {
  const { client, request } = useStorage();
  const { pathname } = useLocation();
  const cache = useQueryClient();
  const [drafts, setDrafts] = useState<ReadonlyMap<string, Draft>>(() => new Map());
  const dirty = drafts.size > 0;
  useEffect(() => {
    dirtyRef.current = dirty;
    if (!dirty) return;
    const warn = (event: BeforeUnloadEvent) => { event.preventDefault(); event.returnValue = ''; };
    window.addEventListener('beforeunload', warn);
    return () => { dirtyRef.current = false; window.removeEventListener('beforeunload', warn); };
  }, [dirty, dirtyRef]);
  function updateDraft(key: string, value: Draft | null, expected?: Draft) {
    setDrafts(current => {
      if (expected && current.get(key) !== expected) return current;
      const next = new Map(current);
      if (value) next.set(key, value);
      else next.delete(key);
      return next;
    });
  }
  const ping = useQuery({ queryKey: ['docker', 'ping'], queryFn: ({ signal }) => request(client.GET('/docker/system/ping', { signal })) });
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
  const managedByEngine = new Map(managed.map(stack => [stack.engine_project, stack]));
  const storeDisabled = stacks.error instanceof ApiError && stacks.error.code === 'docker_stack_store_disabled';
  const canIdentifyExternal = !!stacks.data || storeDisabled;
  const external = new Map<string, Container[]>();
  if (canIdentifyExternal) for (const container of containers) {
    const name = container.Labels?.[composeProject];
    if (!name || managedByEngine.has(name)) continue;
    const group = external.get(name);
    if (group) group.push(container);
    else external.set(name, [container]);
  }
  const disabled = ping.error instanceof ApiError && ping.error.code === 'docker_disabled';
  const canCreate = !disabled && !!stacks.data && !stacks.isError;
  return <Stack gap="lg" className="docker-content">
    <Group justify="space-between" align="start">
      <Group gap="xs" aria-live="polite">
        <Badge variant="light" color={ping.isError ? disabled ? 'gray' : 'red' : ping.data?.ok ? 'teal' : 'gray'}>
          {ping.isPending ? 'Checking Docker engine' : disabled ? 'Docker disabled' : ping.isError || !ping.data?.ok ? 'Docker engine unavailable' : 'Engine connected'}
        </Badge>
        {dirty && <Badge variant="light" color="orange">Unsaved Compose edits</Badge>}
      </Group>
      <Button variant="default" leftSection={<Plus size={16} />} onClick={pinApp}>Pin a web app</Button>
    </Group>
    {stacks.isError && managed.some(stack => stack.deployment_state === 'deploying') && <Alert color="orange" role="status" title="Deployment status unavailable">The last known status is shown. Hivedenz will keep checking for the deployment result.</Alert>}
    {(pathname === '/docker' || pathname.startsWith('/docker/')) && <Routes>
      <Route path="/docker/stacks" element={<Stack gap="lg">
        <Group justify="space-between" align="start">
          <Text c="dimmed">Manage saved Compose files and see projects discovered on this host.</Text>
          {canCreate ? <Button component={Link} to={newPath} leftSection={<Plus size={16} />}>New stack</Button> : <Button disabled leftSection={<Plus size={16} />}>New stack</Button>}
        </Group>
        <DockerQueryState pending={stacks.isPending} error={stacks.error} retry={() => void stacks.refetch()} />
        {stacks.data && <section aria-label="Managed stacks"><Title order={2} size="h4" mb="xs">Managed by Hivedenz</Title>
          {managed.length ? <ul className="docker-entries">{managed.map(stack => <li className="docker-entry" key={stack.project}>
            <div><Text fw={650}>{stack.project}</Text>{drafts.has(stack.project) && <Text size="xs" c="dimmed">Unsaved edits</Text>}</div>
            <div>
              <Group gap={5}>
                <DeploymentStatus stack={stack} />
                {stack.deployment_warning ? <Badge variant="light" color="orange">Deployment warning</Badge> : null}
              </Group>
              <Text size="xs" c="dimmed">Saved {stack.revision} · {stack.deployed_revision == null ? 'No confirmed deployment' : `Deployed ${stack.deployed_revision}`}</Text>
            </div>
            <Button component={Link} to={managedPath(stack.project)} variant="default" aria-label={`Edit ${stack.project} stack`}>Edit stack</Button>
          </li>)}</ul> : <Text c="dimmed" size="sm">No Compose drafts have been saved.</Text>}
        </section>}
        <section aria-label="External stacks"><Title order={2} size="h4" mb="xs">Managed externally</Title>
          <DockerQueryState pending={inventory.isPending} error={inventory.error} retry={() => void inventory.refetch()} />
          {canIdentifyExternal && inventory.data && (external.size ? <ul className="docker-entries">{[...external].sort(([a], [b]) => a.localeCompare(b)).map(([project, group]) => <li className="docker-entry" key={project}>
            <Text fw={650}>{project}</Text><Text size="sm">{group.filter(container => container.State === 'running').length} of {group.length} containers running</Text>
            <Button component={Link} to={externalPath(project)} variant="default" aria-label={`View ${project} stack`}>View stack</Button>
          </li>)}</ul> : <Text c="dimmed" size="sm">No external Compose projects discovered.</Text>)}
        </section>
      </Stack>} />
      <Route path="/docker/stacks/new" element={<>
        <DockerQueryState pending={stacks.isPending} error={stacks.error} retry={() => void stacks.refetch()} />
        <StackEditor draft={drafts.get('')} onChange={(draft, expected) => updateDraft('', draft, expected)} disabled={!canCreate} />
      </>} />
      <Route path="/docker/stacks/managed/:project" element={<ManagedStack drafts={drafts} updateDraft={updateDraft} managed={managed} inventory={inventory} containers={containers} disabled={disabled} canDeploy={!!ping.data?.ok && !ping.isError && !stacks.isError} />} />
      <Route path="/docker/stacks/external/:project" element={<ExternalStack groups={external} pending={inventory.isPending || stacks.isPending} error={inventory.error || (!storeDisabled && stacks.error)} retry={() => { void inventory.refetch(); void stacks.refetch(); }} />} />
      <Route path="/docker/containers" element={<Containers containers={containers} managed={managedByEngine} hasStackData={canIdentifyExternal} pending={inventory.isPending} error={inventory.error} retry={() => void inventory.refetch()} />} />
      <Route path="/docker/storage" element={<DockerDiskUsage containers={containers} />} />
      <Route path="/docker" element={<Navigate to={stacksPath} replace />} />
      <Route path="*" element={<Alert title="Page not found">This Docker page does not exist. <Link to={stacksPath}>Return to Compose stacks</Link>.</Alert>} />
    </Routes>}
  </Stack>;
}

function BackToStacks() { return <Group><Button component={Link} to={stacksPath} variant="subtle" leftSection={<ArrowLeft size={15} />}>All stacks</Button></Group>; }

function ExternalStack({ groups, pending, error, retry }: { groups: Map<string, Container[]>; pending: boolean; error: unknown; retry: () => void }) {
  const { project } = useParams();
  const group = project ? groups.get(project) : undefined;
  return <Stack>
    <BackToStacks />
    <DockerQueryState pending={pending} error={error} retry={retry} />
    {group ? <>
      <Group justify="space-between"><Title order={2} size="h3">{project}</Title><Badge variant="light" color="gray">Managed externally</Badge></Group>
      <Text c="dimmed">Discovered from Docker. Use the original Compose file to make stack changes.</Text>
      <ul className="docker-entries">{group.map(container => <li className="docker-entry" key={container.Id}>
        <div><Text fw={650}>{containerName(container)}</Text><Text size="xs" c="dimmed">{container.Labels?.[composeService] ?? container.Image}</Text></div>
        <ContainerStatus state={container.State} health={container.Health?.Status} status={container.Status} />
      </li>)}</ul>
      <Group><Button component={Link} to={`${containersPath}?project=${encodeURIComponent(project ?? '')}`} variant="default">View containers</Button></Group>
      <StackLogs key={project} containers={group} />
    </> : !pending && !error && <Alert title="Stack not found">This external Compose project is no longer present in the container inventory.</Alert>}
  </Stack>;
}

function ManagedStack({ drafts, updateDraft, managed, inventory, containers, disabled, canDeploy }: {
  drafts: ReadonlyMap<string, Draft>;
  updateDraft: (project: string, value: Draft | null, expected?: Draft) => void;
  managed: StackSummary[];
  inventory: InventoryState;
  containers: Container[];
  disabled: boolean;
  canDeploy: boolean;
}) {
  const { project = '' } = useParams();
  const { client, request } = useStorage();
  const detail = useQuery({ queryKey: detailKey(project), queryFn: ({ signal }) => request(client.GET('/docker/stacks/{project}', { params: { path: { project } }, signal })) });
  const summary = managed.find(stack => stack.project === project);
  const engineProject = detail.data?.engine_project;
  const needsRevision = detail.data && summary && summary.revision > detail.data.revision ? summary.revision : null;
  useEffect(() => { if (needsRevision != null) void detail.refetch(); }, [needsRevision, detail.refetch]);
  return <>
    {!detail.data && <BackToStacks />}
    <DockerQueryState pending={detail.isPending} error={detail.error} retry={() => void detail.refetch()} />
    {detail.data && <>
      <StackEditor key={project} saved={detail.data} summary={summary} draft={drafts.get(project)} onChange={(draft, expected) => updateDraft(project, draft, expected)} disabled={disabled} canDeploy={canDeploy} refreshing={needsRevision != null || detail.isError} />
      <StackLogs key={project} containers={containers.filter(container => container.Labels?.[composeProject] === engineProject)}
        pending={inventory.isPending} error={inventory.error} retry={() => void inventory.refetch()} />
    </>}
  </>;
}

function StackEditor({ saved, summary, draft, onChange, disabled, canDeploy, refreshing }: { saved?: StackDetail; summary?: StackSummary; draft?: Draft; onChange: EditDraft; disabled: boolean; canDeploy?: boolean; refreshing?: boolean }) {
  const { client, request } = useStorage();
  const cache = useQueryClient();
  const { data: acceptedDeployment } = useQuery<AcceptedDeployment | null>({
    queryKey: acceptedDeploymentKey(saved?.project ?? ''),
    queryFn: skipToken,
    gcTime: Infinity,
  });
  const [reviewOpen, setReviewOpen] = useState(false);
  const [discard, setDiscard] = useState(false);
  const baseline = saved ? { project: saved.project, yaml: saved.yaml, revision: saved.revision } : { project: '', yaml: '', revision: 0 };
  const form = draft ?? baseline;
  const latest = summary && (!saved || summary.revision >= saved.revision) ? summary : saved;
  const deploying = latest?.deployment_state === 'deploying';
  const conflict = !!draft && draft.revision !== baseline.revision;
  const validProject = projectPattern.test(form.project);
  function edit(changes: Partial<Draft>) {
    const next = { ...form, ...changes };
    onChange(next.project !== baseline.project || next.yaml !== baseline.yaml ? next : null);
  }
  const save = useMutation({
    mutationFn: (value: Draft) => request(client.PUT('/docker/stacks/{project}', { params: { path: { project: value.project } }, body: { revision: value.revision, yaml: value.yaml } })),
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
  if (!saved && save.data && !draft) return <Navigate to={managedPath(save.data.project)} replace />;
  const saveDisabled = !draft || !validProject || !form.yaml.trim() || conflict || disabled || refreshing || deploying || deploy.isPending || save.isPending;
  const reviewDisabled = !saved || !!draft || !canDeploy || refreshing || deploying || deploy.isPending || !latest || latest.revision !== saved.revision;
  const review = saved && preview.data?.revision === saved.revision ? preview.data : undefined;
  const staleReview = preview.variables != null && preview.variables.revision !== saved?.revision;
  const confirmDisabled = reviewDisabled || preview.isPending || !review?.can_deploy;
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
    <BackToStacks />
    <div><Title order={2} size="h3">{saved?.project ?? 'New Compose stack'}</Title><Text c="dimmed" size="sm">{saved ? 'Edit the saved Compose file for this stack.' : 'Name the stack and paste its Compose YAML to save a draft.'}</Text></div>
    <div className="compose-editor-grid">
      <form onSubmit={event => { event.preventDefault(); if (!saveDisabled) save.mutate(form); }}>
        <Stack>
          {!saved && <TextInput required label="Stack name" description="Use up to 64 lowercase letters, digits, hyphens, and underscores. Start with a letter or digit." value={form.project} maxLength={64} onChange={event => edit({ project: event.currentTarget.value })} disabled={save.isPending} error={form.project && !validProject ? 'Enter a valid stack name.' : undefined} />}
          <Textarea required label="Compose YAML" description="Saving this file does not change running containers." placeholder="services:" className="compose-yaml" value={form.yaml} onChange={event => edit({ yaml: event.currentTarget.value })} rows={11} spellCheck={false} autoCapitalize="off" autoComplete="off" wrap="off" readOnly={save.isPending} />
          <ErrorNotice error={save.error} />
          {conflict && <Alert color="orange" title="A newer revision was saved">Your changes have been kept. Copy any edits you want to keep, then discard your local changes to load the latest version.</Alert>}
          <Group>
            <Button type="submit" variant={saved ? 'default' : 'filled'} loading={save.isPending} disabled={saveDisabled}>Save draft</Button>
            {saved && <Button disabled={reviewDisabled} onClick={runReview}>Review {redeploy ? 'redeploy' : 'deployment'}</Button>}
            {draft && <Button variant="subtle" disabled={save.isPending} onClick={() => setDiscard(true)}>Discard edits</Button>}
          </Group>
          {saved && !canDeploy && <Text size="sm" c="dimmed">Deployment requires a reachable engine and current stack status. Use Refresh to check again.</Text>}
          {uncertainSubmission ? <Alert color="orange" title="Deployment submission outcome unknown">
            Hivedenz could not confirm whether the deployment was queued. Check stack status and inspect the containers before trying again.
          </Alert> : <ErrorNotice error={deploy.error} />}
          {reviewRequired ? <Text size="sm">Review the current saved revision again before deploying.</Text> : null}
          {deploy.isPending && <Text size="sm" role="status">Submitting deployment…</Text>}
        </Stack>
      </form>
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
          {!deploying && acceptedDeployment ? <StackDeploymentJob id={acceptedDeployment.id} revision={acceptedDeployment.revision} /> : null}
          <Text size="xs" c="dimmed">Docker project: <Code>{latest.engine_project}</Code></Text>
        </Stack>
      </Paper>}
    </div>
    <Modal opened={discard} onClose={() => setDiscard(false)} title="Discard unsaved Compose edits?">
      <Stack><Text size="sm">The saved Compose file and running containers will not change.</Text>
        <Group justify="end"><Button data-autofocus variant="default" onClick={() => setDiscard(false)}>Keep editing</Button><Button color="red" onClick={() => { onChange(null); save.reset(); setDiscard(false); }}>Discard edits</Button></Group>
      </Stack>
    </Modal>
    <Modal centered opened={reviewOpen} onClose={closeReview} title={`Review deployment: ${saved?.project ?? 'stack'}`}>
      <Stack>
        <Text size="sm">Saved revision {saved?.revision} · Docker project <Code>{latest?.engine_project}</Code></Text>
        {preview.isPending ? <Text size="sm" role="status">Checking the definition and Docker resources…</Text> : null}
        {staleReview ? <Alert color="orange" title="The saved revision changed">Run the review again to check the current revision.</Alert> : readinessUnknown ? <Alert color="orange" title="Deployment readiness unknown">
          Hivedenz could not complete its checks. Verify that Docker is reachable, then select Review again.
        </Alert> : <ErrorNotice error={preview.error} />}
        {review ? <StackReview preview={review} /> : null}
        {latest?.deployment_state === 'unknown' || uncertainSubmission ? <Text size="sm">The previous outcome is unknown. Check the current containers before continuing.</Text> : null}
        <Group justify="end">
          <Button data-autofocus variant="default" onClick={closeReview}>Close</Button>
          <Button variant="default" disabled={reviewDisabled || preview.isPending} onClick={runReview}>Review again</Button>
          <Button disabled={confirmDisabled} onClick={() => {
            if (!saved || !review || confirmDisabled) return;
            deploy.mutate({ project: saved.project, revision: review.revision });
            closeReview();
          }}>{redeploy ? 'Redeploy stack' : 'Deploy stack'}</Button>
        </Group>
      </Stack>
    </Modal>
  </Stack>;
}

function StackDeploymentJob({ id, revision }: { id: string; revision: number }) {
  const { client, request } = useStorage();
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
  if (job.isError) return <Text size="sm" c="dimmed">Job details are unavailable. Inspect the current project in Docker before retrying.</Text>;
  if (job.data?.failure === 'DockerStackMigrationRequired') return <Alert color="orange" title="Legacy migration required">
    Review the current saved revision again to see what is blocking deployment and how to preserve the data.
  </Alert>;
  if (cleanup.length === 0 && recovery.length === 0) return null;
  return <Stack gap="xs" style={{ overflowWrap: 'anywhere' }}>
    <Text size="sm" fw={650}>Deployment job for revision {revision}</Text>
    {cleanup.length > 0 ? <Alert color="orange" title="Cleanup errors">
      <Stack component="ul" gap={4} my={0} ps="md">
        {cleanup.map(({ kind, id, operation, error_code: code }, index) => <li key={`${kind}:${id}:${operation}:${index}`}>
          Could not {operation} {kind} <Code>{id}</Code>: <Code>{code}</Code>
        </li>)}
      </Stack>
    </Alert> : null}
    {recovery.length > 0 ? <Alert color="orange" title="Replacement backups remain">
      <Text size="sm">Inspect the current container and its retained backup before retrying.</Text>
      <Stack component="ul" gap={4} my={0} ps="md">
        {recovery.map(({ container_name: name, backup_id: backup }) => <li key={backup}>
          <Code>{name}</Code> · backup ID <Code>{backup}</Code>
        </li>)}
      </Stack>
    </Alert> : null}
  </Stack>;
}

const reviewFindingLabels: Record<string, string> = {
  container_name_collision: 'Container name already in use',
  network_name_collision: 'Network name already in use',
  volume_name_collision: 'Volume name already in use',
  external_network_missing: 'External network not found',
  external_volume_missing: 'External volume not found',
};

function StackReview({ preview }: { preview: StackPreview }) {
  const { legacy, issues, services, can_deploy: canDeploy } = preview;
  const resourceGroups = [
    { label: 'Containers', names: legacy.containers },
    { label: 'Networks', names: legacy.networks },
    { label: 'Volumes', names: legacy.volumes },
    { label: 'Networks attached to old containers', names: legacy.attached_networks },
  ];
  return <>
    {issues.length > 0 ? <Alert color="orange" title={canDeploy ? 'Review findings' : 'Resolve these findings before deploying'}>
      <Stack component="ul" gap="xs" my={0} ps="md" style={{ overflowWrap: 'anywhere' }}>
        {issues.map(({ code, path, message }, index) => <li key={`${code}:${path ?? ''}:${index}`}>
          {path ? <><Code>{path}</Code>{' '}</> : null}
          {Object.hasOwn(reviewFindingLabels, code) ? `${reviewFindingLabels[code]}: ` : null}{message}
        </li>)}
      </Stack>
    </Alert> : null}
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
    {services.length > 0 ? <section aria-label="Services in the reviewed revision">
      <Text fw={650} size="sm">Services in this revision</Text>
      <Stack component="ul" gap={4} my={0} ps="md" style={{ overflowWrap: 'anywhere' }}>
        {services.map(({ name, image }) => <li key={name}><Text size="sm">{name} · <Code>{image}</Code></Text></li>)}
      </Stack>
    </section> : null}
    {canDeploy ? <Alert color="orange" title="Running services may be interrupted">
      Deployment can replace changed containers and remove containers for deleted services. This review does not guarantee that deployment will succeed.
    </Alert> : null}
  </>;
}

function StackLogs({ containers, pending = false, error, retry }: {
  containers: Container[];
  pending?: boolean;
  error?: unknown;
  retry?: () => void;
}) {
  const titleId = useId();
  const [selectedId, setSelectedId] = useState('');
  const selected = containers.find(container => container.Id === selectedId);
  return <Paper component="section" aria-labelledby={titleId} withBorder p="md">
    <Stack gap="sm">
      <Title id={titleId} order={3} size="h4">Stack logs</Title>
      {retry && <DockerQueryState pending={pending} error={error} retry={retry} />}
      {!containers.length && !pending && !error && <Text size="sm" c="dimmed">This stack has no containers to read logs from.</Text>}
      {!!containers.length && <NativeSelect label="Container" description="Choose a service container to read its recent output."
        value={selected?.Id ?? ''} onChange={event => setSelectedId(event.currentTarget.value)}
        data={[{ value: '', label: 'Choose a container' }, ...containers.map(container => {
          const service = container.Labels?.[composeService];
          const name = containerName(container);
          return { value: container.Id, label: service ? `${service} · ${name}` : name };
        })]} />}
      {selected && <ContainerLogs key={selected.Id} id={selected.Id} />}
    </Stack>
  </Paper>;
}

const logTail = 100;
const liveChannelMaxChars = 32 * 1024;
type LiveLog = { stdout: string; stderr: string; status: string; error?: Error };

function ContainerLogs({ id }: { id: string }) {
  const { client, request } = useStorage();
  const controller = useRef<AbortController | null>(null);
  const [following, setFollowing] = useState(false);
  const [live, setLive] = useState<LiveLog | null>(null);
  useEffect(() => () => controller.current?.abort(), []);
  const logs = useQuery({
    queryKey: ['docker', 'logs', id],
    queryFn: ({ signal }) => request(client.GET('/docker/containers/{id}/logs', {
      params: { path: { id }, query: { tail: logTail } }, signal,
    })),
    retry: false,
    refetchOnWindowFocus: false,
    refetchOnReconnect: false,
    gcTime: 0,
  });
  const snapshot = logs.data;
  const output = live ?? snapshot;

  async function follow() {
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

  return <Stack gap="xs">
    <Group justify="space-between">
      <Text size="sm" c="dimmed">Latest {logTail} lines requested. Logs may contain secrets.</Text>
      <Group gap="xs">
        <Button variant="default" size="compact-sm" disabled={following} loading={!live && logs.isFetching}
          onClick={() => { setLive(null); void logs.refetch(); }}>Refresh logs</Button>
        {following
          ? <Button variant="default" size="compact-sm" onClick={stop}>Stop following</Button>
          : <Button variant="default" size="compact-sm" onClick={() => void follow()}>Follow logs</Button>}
      </Group>
    </Group>
    {live && <Text size="sm" role="status">{live.status}</Text>}
    {!live && logs.isPending && <Text size="sm" role="status">Loading logs…</Text>}
    <ErrorNotice error={live ? live.error : logs.error} />
    {!live && logs.isError && snapshot && <Text size="sm" c="dimmed">Showing the last successful snapshot.</Text>}
    {!live && snapshot?.truncated && <Alert color="orange" title="Output truncated">The snapshot reached the 32 KiB limit for one output channel.</Alert>}
    {!live && snapshot && !snapshot.stdout && !snapshot.stderr && <Text size="sm" c="dimmed">Docker returned no output for this container.</Text>}
    {output?.stdout && <LogOutput label="Standard output" text={output.stdout} follow={following} />}
    {output?.stderr && <LogOutput label="Standard error" text={output.stderr} follow={following} />}
  </Stack>;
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

function Containers({ containers, managed, hasStackData, pending, error, retry }: {
  containers: Container[];
  managed: Map<string, StackSummary>;
  hasStackData: boolean;
  pending: boolean;
  error: unknown;
  retry: () => void;
}) {
  const [query, setQuery] = useState('');
  const [params, setParams] = useSearchParams();
  const [selected, setSelected] = useState<Container | null>(null);
  const project = params.get('project');
  const term = query.trim().toLowerCase();
  const matches = containers.filter(container => {
    const owner = container.Labels?.[composeProject];
    return (!project || owner === project) && (!term || [container.Id, containerName(container), container.Image, container.State, container.Health?.Status, container.Status, owner, owner && managed.get(owner)?.project]
      .some(value => value && value.toLowerCase().includes(term)));
  });
  return <Stack>
    <Text c="dimmed">Find, inspect, and control containers on this Docker host.</Text>
    <TextInput label="Search containers" placeholder="Name, image, state, or stack" leftSection={<Search size={16} />} value={query} onChange={event => setQuery(event.currentTarget.value)} />
    {project && <Group><Text size="sm">Project: <Code>{project}</Code></Text><Button variant="default" size="compact-sm" onClick={() => setParams({})}>Clear project filter</Button></Group>}
    <DockerQueryState pending={pending} error={error} retry={retry} />
    {!pending && !error && !matches.length && <Text c="dimmed">{term || project ? 'No containers match these filters.' : 'No containers found on this Docker host.'}</Text>}
    {!!matches.length && <ul className="docker-entries" aria-label="Containers">{matches.map(container => {
      const owner = container.Labels?.[composeProject];
      const stack = owner ? managed.get(owner) : undefined;
      const name = containerName(container);
      return <li className="docker-entry docker-container" key={container.Id}>
        <div><Text fw={650}>{name}</Text><Text size="xs" c="dimmed">{container.Image}</Text></div>
        <div><ContainerStatus state={container.State} health={container.Health?.Status} status={container.Status} />
          <Text size="xs" mt={4}>{stack ? <Link to={managedPath(stack.project)}>{stack.project}</Link> : owner && hasStackData ? <Link to={externalPath(owner)}>{owner}</Link> : owner ?? 'No Compose stack'}</Text>
        </div>
        <Button variant="default" onClick={() => setSelected(container)} aria-label={`Inspect ${name}`}>Inspect</Button>
      </li>;
    })}</ul>}
    {selected && <ContainerInspector key={selected.Id} selected={containers.find(item => item.Id === selected.Id) ?? selected} close={() => setSelected(null)} />}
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
      {state === 'failed' && <Alert color="red" title="Could not capture exit result">{waitFailureMessage(job.data?.failure)}</Alert>}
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

function ContainerInspector({ selected, close }: { selected: Container; close: () => void }) {
  const { client, request } = useStorage();
  const cache = useQueryClient();
  const [confirm, setConfirm] = useState<'stop' | 'restart' | null>(null);
  const [completed, setCompleted] = useState<ContainerAction | null>(null);
  const [showLogs, setShowLogs] = useState(false);
  const logsId = useId();
  const id = selected.Id;
  const path = { id };
  const key = ['docker', 'container', id];
  const detail = useQuery({ queryKey: key, queryFn: ({ signal }) => request(client.GET('/docker/containers/{id}', { params: { path }, signal })), staleTime: 0 });
  const control = useMutation({
    mutationFn: (action: ContainerAction) => {
      const options = { params: { path } };
      switch (action) {
        case 'start': return request(client.POST('/docker/containers/{id}/start', options));
        case 'stop': return request(client.POST('/docker/containers/{id}/stop', options));
        case 'restart': return request(client.POST('/docker/containers/{id}/restart', options));
      }
    },
    onSuccess: (_, action) => { setCompleted(action); setConfirm(null); },
    onSettled: async () => {
      await Promise.all([cache.invalidateQueries({ queryKey: containersKey }), cache.invalidateQueries({ queryKey: key })]);
    },
  });
  const name = detail.data?.Name?.replace(/^\//, '') || containerName(selected);
  const state = detail.data?.State?.Status;
  const running = state === 'running';
  const unavailable = detail.isFetching || detail.isError || control.isPending;
  const networks = Object.keys(detail.data?.NetworkSettings?.Networks ?? {});
  const mounts = detail.data?.Mounts ?? [];
  const ports = selected.Ports ?? [];
  function act(action: ContainerAction) {
    setCompleted(null);
    control.reset();
    if (action === 'start') control.mutate(action);
    else setConfirm(action);
  }
  return <Modal opened onClose={close} title={confirm ? `${actionLabels[confirm]} ${name}?` : name} size="lg" closeOnClickOutside={!control.isPending} closeOnEscape={!control.isPending} withCloseButton={!control.isPending}>
    <Stack className="docker-content">
      <ErrorNotice error={control.error} />
      {confirm ? <>
        <Text>This will {confirm} container <strong>{name}</strong> (<Code>{id.slice(0, 12)}</Code>) and may interrupt its service.</Text>
        <Group justify="end"><Button data-autofocus variant="default" disabled={control.isPending} onClick={() => { control.reset(); setConfirm(null); }}>Cancel</Button>
          <Button color="red" loading={control.isPending} disabled={detail.isFetching || detail.isError || !running} onClick={() => control.mutate(confirm)}>{actionLabels[confirm]} container</Button>
        </Group>
      </> : <>
        <DockerQueryState pending={detail.isPending} error={detail.error} retry={() => void detail.refetch()} />
        {completed && <Alert color="teal" role="status">{actionLabels[completed]} completed for {name}.</Alert>}
        {detail.data && <>
          <Group>
            <ContainerStatus state={state} health={detail.data.State?.Health?.Status ?? selected.Health?.Status} status={selected.Status} />
            {(state === 'exited' || state === 'dead') && detail.data.State?.ExitCode != null && (
              <Badge variant="light" color={detail.data.State.ExitCode === 0 ? 'teal' : 'red'}>Exit code {detail.data.State.ExitCode}</Badge>
            )}
            {detail.data.State?.OOMKilled && <Badge variant="light" color="red">OOM killed</Badge>}
            <Code>{id.slice(0, 12)}</Code>
          </Group>
          {detail.data.State?.Error && <Alert color="red" title="Container error">{detail.data.State.Error}</Alert>}
          <Text size="sm">Image: <Code>{detail.data.Config?.Image ?? selected.Image}</Code></Text>
          <Group>
            <Button disabled={unavailable || (state !== 'exited' && state !== 'created')} loading={control.isPending} onClick={() => act('start')}>Start</Button>
            <Button variant="default" disabled={unavailable || !running} onClick={() => act('restart')}>Restart</Button>
            <Button variant="light" color="red" disabled={unavailable || !running} onClick={() => act('stop')}>Stop</Button>
          </Group>
          <ContainerWaitSection id={id} onComplete={() => {
            void cache.invalidateQueries({ queryKey: containersKey });
            void cache.invalidateQueries({ queryKey: key });
          }} />
          <section aria-label="Container logs">
            <Button variant="default" aria-expanded={showLogs} aria-controls={logsId} onClick={() => setShowLogs(open => !open)}>
              {showLogs ? 'Hide logs' : 'View logs'}
            </Button>
            <div id={logsId} hidden={!showLogs}>{showLogs && <Stack mt="sm"><ContainerLogs id={id} /></Stack>}</div>
          </section>
          <section aria-label="Ports"><Title order={3} size="h4" mb="xs">Ports</Title>
            {ports.length ? <Table><Table.Thead><Table.Tr><Table.Th>Container</Table.Th><Table.Th>Host binding</Table.Th></Table.Tr></Table.Thead>
              <Table.Tbody>{ports.map((port, index) => <Table.Tr key={index}><Table.Td>{port.PrivatePort}/{port.Type}</Table.Td><Table.Td>{port.PublicPort ? `${port.IP ? `${port.IP.includes(':') ? `[${port.IP}]` : port.IP}:` : ''}${port.PublicPort}` : 'Not published'}</Table.Td></Table.Tr>)}</Table.Tbody></Table> : <Text size="sm" c="dimmed">No ports reported.</Text>}
          </section>
          <section aria-label="Networks"><Title order={3} size="h4" mb="xs">Networks</Title>
            {networks.length ? <Group gap="xs">{networks.map(network => <Code key={network}>{network}</Code>)}</Group> : <Text size="sm" c="dimmed">No attached networks reported.</Text>}
          </section>
          <section aria-label="Mounts"><Title order={3} size="h4" mb="xs">Mount targets</Title>
            {mounts.length ? <Table><Table.Thead><Table.Tr><Table.Th>Target inside container</Table.Th><Table.Th>Type</Table.Th></Table.Tr></Table.Thead>
              <Table.Tbody>{mounts.map((mount, index) => <Table.Tr key={index}><Table.Td><Code>{mount.Destination ?? 'Unknown'}</Code></Table.Td><Table.Td>{mount.Type ?? 'Unknown'}</Table.Td></Table.Tr>)}</Table.Tbody></Table> : <Text size="sm" c="dimmed">No mounts reported.</Text>}
          </section>
        </>}
      </>}
    </Stack>
  </Modal>;
}
