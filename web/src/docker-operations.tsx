import { Alert, Badge, Button, Code, CopyButton, Group, NativeSelect, Paper, SimpleGrid, Stack, Text, Textarea, TextInput, Title } from '@mantine/core';
import { skipToken, useMutation, useQuery } from '@tanstack/react-query';
import { useState } from 'react';
import type { FormEvent } from 'react';
import { ApiError, useStorage } from './api';
import type { components, operations } from './schema';
import { bytes, ErrorNotice } from './ui';

type UpdateBody = operations['updateDockerContainerResources']['requestBody']['content']['application/json'];
type RestartName = NonNullable<UpdateBody['restart_policy']>['name'];
type ResourceField = Exclude<keyof UpdateBody, 'restart_policy'>;
type ContainerDetail = components['schemas']['DockerContainerDetail'];
const memoryMinimum = 6 * 1024 * 1024;
const integerFormat = new Intl.NumberFormat();
const resourceFields = [
  { key: 'cpu_shares', source: 'CpuShares', label: 'CPU shares', min: 2, max: 262_144, zero: 'Default weight' },
  { key: 'nano_cpus', source: 'NanoCpus', label: 'CPU limit (nanocores)', min: 1, zero: 'No limit' },
  { key: 'memory_bytes', source: 'Memory', label: 'Memory limit (bytes)', min: memoryMinimum, zero: 'No limit', size: true },
  { key: 'memory_reservation_bytes', source: 'MemoryReservation', label: 'Soft memory limit (bytes)', min: memoryMinimum, zero: 'Not set', size: true },
  { key: 'memory_swap_bytes', source: 'MemorySwap', label: 'Memory and swap (bytes)', min: memoryMinimum, zero: 'Docker default', size: true, unlimited: true },
  { key: 'pids_limit', source: 'PidsLimit', label: 'Process limit', min: 0, zero: 'No limit', unlimited: true },
] as const satisfies readonly {
  key: ResourceField;
  source: keyof NonNullable<ContainerDetail['HostConfig']>;
  label: string;
  min: number;
  max?: number;
  zero: string;
  size?: boolean;
  unlimited?: boolean;
}[];
const restartLabels: Record<RestartName, string> = {
  no: 'Do not restart', 'on-failure': 'On failure', always: 'Always', 'unless-stopped': 'Unless stopped',
};
const restartOptions = [{ value: '', label: 'Keep current policy' }, ...Object.entries(restartLabels).map(([value, label]) => ({ value, label }))];

function numberSetting(value: string) {
  return /^-?\d+$/.test(value) ? Number(value) : NaN;
}

function currentResource(field: (typeof resourceFields)[number], value: number | null | undefined) {
  if (value == null) return 'Not reported';
  if (value === -1 && 'unlimited' in field) return 'No limit';
  if (value === 0) return field.zero;
  return 'size' in field ? `${integerFormat.format(value)} (${bytes(value)})` : integerFormat.format(value);
}

export function ContainerResourceControls({ id, detail, unavailable, refresh }: {
  id: string;
  detail: ContainerDetail;
  unavailable: boolean;
  refresh: () => void | Promise<void>;
}) {
  const { client, request } = useStorage();
  const [values, setValues] = useState<Partial<Record<ResourceField, string>>>({});
  const [policy, setPolicy] = useState<RestartName | ''>('');
  const [retryCount, setRetryCount] = useState('');
  const [fieldErrors, setFieldErrors] = useState<Partial<Record<ResourceField | 'retries', string>>>({});
  const update = useMutation({
    mutationFn: (body: UpdateBody) => request(client.POST('/docker/containers/{id}/update', { params: { path: { id } }, body })),
    onSuccess: () => {
      setValues({});
      setPolicy('');
      setRetryCount('');
    },
    onSettled: refresh,
  });
  const disabled = unavailable || update.isPending;
  const host = detail.HostConfig;
  const currentPolicyName = host?.RestartPolicy?.Name;
  const currentPolicy = restartOptions.find(option => option.value === currentPolicyName)?.label;
  const currentRetries = host?.RestartPolicy?.MaximumRetryCount;
  const hasChanges = policy !== '' || resourceFields.some(({ key }) => values[key]?.trim());

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (disabled || !hasChanges) return;
    const body: UpdateBody = {};
    const invalid: typeof fieldErrors = {};
    for (const field of resourceFields) {
      const raw = values[field.key]?.trim();
      if (!raw) continue;
      const value = numberSetting(raw);
      const max = 'max' in field ? field.max : Number.MAX_SAFE_INTEGER;
      if (!Number.isSafeInteger(value) || (value !== -1 || !('unlimited' in field)) && (value < field.min || value > max)) {
        const limits = 'max' in field ? `Enter a whole number from ${integerFormat.format(field.min)} to ${integerFormat.format(max)}.`
          : `Enter a whole number of at least ${integerFormat.format(field.min)}.`;
        invalid[field.key] = 'unlimited' in field ? `${limits} Use −1 for no limit.` : limits;
      } else {
        body[field.key] = value;
      }
    }
    if (body.memory_bytes !== undefined) {
      if (body.memory_reservation_bytes !== undefined && body.memory_reservation_bytes > body.memory_bytes) {
        invalid.memory_reservation_bytes = 'The soft limit cannot exceed the memory limit.';
      }
      if (body.memory_swap_bytes !== undefined && body.memory_swap_bytes !== -1 && body.memory_swap_bytes < body.memory_bytes) {
        invalid.memory_swap_bytes = 'The combined limit cannot be lower than the memory limit.';
      }
    }
    if (policy !== '') {
      body.restart_policy = { name: policy };
      if (policy === 'on-failure' && retryCount.trim()) {
        const value = numberSetting(retryCount.trim());
        if (!Number.isInteger(value) || value < 0 || value > 2_147_483_647) {
          invalid.retries = 'Enter a whole number from 0 to 2,147,483,647.';
        } else {
          body.restart_policy.maximum_retry_count = value;
        }
      }
    }
    setFieldErrors(invalid);
    if (Object.keys(invalid).length === 0) update.mutate(body);
  }

  return <Paper component="section" aria-label="Resource limits and restart policy" withBorder p="md">
    <form onSubmit={submit}><Stack gap="sm">
      <div>
        <Title order={3} size="h4">Resource limits and restart policy</Title>
        <Text size="sm" c="dimmed">Blank fields keep their current settings. These changes apply to this container. A Compose redeploy that replaces the container can overwrite them.</Text>
      </div>
      <SimpleGrid cols={{ base: 1, sm: 2 }} spacing="sm">
        {resourceFields.map(field => <TextInput key={field.key} label={field.label}
          description={`Current: ${currentResource(field, host?.[field.source])}${'unlimited' in field ? '. Enter −1 for no limit.' : ''}`}
          disabled={disabled} value={values[field.key] ?? ''} error={fieldErrors[field.key]}
          inputMode={'unlimited' in field ? 'text' : 'numeric'}
          onChange={event => {
            const value = event.currentTarget.value;
            setValues(current => ({ ...current, [field.key]: value }));
            setFieldErrors(current => ({ ...current, [field.key]: undefined }));
            update.reset();
          }} />)}
        <NativeSelect label="Restart policy" data={restartOptions} value={policy} disabled={disabled}
          description={`Current: ${currentPolicyName === '' ? restartLabels.no : currentPolicy ?? currentPolicyName ?? 'Not reported'}`}
          onChange={event => {
            const value = event.currentTarget.value;
            if (value === '' || value === 'no' || value === 'on-failure' || value === 'always' || value === 'unless-stopped') setPolicy(value);
            setRetryCount('');
            setFieldErrors(current => ({ ...current, retries: undefined }));
            update.reset();
          }} />
        {policy === 'on-failure' && <TextInput label="Maximum restart attempts" inputMode="numeric" value={retryCount}
          description={`Current: ${currentPolicyName === 'on-failure' && currentRetries != null ? currentRetries || 'Unlimited' : 'Not set'}. Use 0 for unlimited retries. Leaving this blank also sets unlimited retries.`}
          error={fieldErrors.retries} disabled={disabled}
          onChange={event => {
            setRetryCount(event.currentTarget.value);
            setFieldErrors(current => ({ ...current, retries: undefined }));
            update.reset();
          }} />}
      </SimpleGrid>
      <ErrorNotice error={update.error} />
      {update.data && (update.data.warnings.length > 0
        ? <Alert color="orange" role="status" title="Docker reported warnings">
          <ul>{update.data.warnings.map((warning, index) => <li key={index}>{warning}</li>)}</ul>
        </Alert>
        : <Alert color="teal" role="status">Docker accepted the resource update.</Alert>)}
      <Group><Button type="submit" disabled={disabled || !hasChanges} loading={update.isPending}>Apply changes</Button></Group>
    </Stack></form>
  </Paper>;
}

export function ContainerDetachedExec({ id, running }: { id: string; running: boolean }) {
  const { client, request } = useStorage();
  const [executable, setExecutable] = useState('');
  const [rawArguments, setRawArguments] = useState('');
  const [fieldError, setFieldError] = useState<{ field: 'executable' | 'arguments'; message: string } | null>(null);
  const [execId, setExecId] = useState<string>();
  const start = useMutation({
    mutationFn: (command: string[]) => request(client.POST('/docker/containers/{id}/exec', {
      params: { path: { id } }, body: { command },
    })),
    onSuccess: ({ id: startedId }) => setExecId(startedId),
  });
  const status = useQuery({
    queryKey: ['docker', 'detached-exec', id, execId],
    queryFn: execId ? ({ signal }) => request(client.GET('/docker/containers/{id}/exec/{exec_id}', {
      params: { path: { id, exec_id: execId } }, signal,
    })) : skipToken,
    refetchInterval: query => query.state.data?.running ? 2000 : false,
  });
  const expired = status.error instanceof ApiError && status.error.code === 'docker_exec_not_found';

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!running || start.isPending) return;
    if (!executable.trim() || executable.includes('\0')) {
      setFieldError({ field: 'executable', message: 'Enter an executable without NUL characters.' });
      return;
    }
    let argumentsValue: unknown;
    try {
      argumentsValue = rawArguments.trim() ? JSON.parse(rawArguments) : [];
    } catch {
      setFieldError({ field: 'arguments', message: 'Enter a JSON array of argument strings.' });
      return;
    }
    if (!Array.isArray(argumentsValue) || argumentsValue.length > 63
        || !argumentsValue.every((value): value is string => typeof value === 'string' && !value.includes('\0'))) {
      setFieldError({ field: 'arguments', message: 'Enter up to 63 argument strings without NUL characters.' });
      return;
    }
    const command = [executable, ...argumentsValue];
    const encoder = new TextEncoder();
    if (command.reduce((size, value) => size + encoder.encode(value).byteLength, 0) > 8192) {
      setFieldError({ field: 'arguments', message: 'The executable and its arguments must fit in 8,192 bytes.' });
      return;
    }
    setFieldError(null);
    start.mutate(command);
  }

  const statusLabel = !status.data ? 'Checking status…' : status.data.running ? 'Running'
    : status.data.exit_code == null ? 'Exited; exit code unavailable' : `Exited with code ${status.data.exit_code}`;
  return <Paper component="section" aria-label="Detached command" withBorder p="md">
    <Stack gap="sm">
      <form onSubmit={submit}><Stack gap="sm">
        <div>
          <Title order={3} size="h4">Detached command</Title>
          <Text size="sm" c="dimmed">Run a command in the background without attaching input or capturing output. Docker runs the executable directly.</Text>
        </div>
        {!running && <Text size="sm">Start the container before running a command.</Text>}
        <TextInput label="Executable" placeholder="/usr/bin/example" value={executable} disabled={!running || start.isPending}
          error={fieldError?.field === 'executable' ? fieldError.message : undefined}
          onChange={event => { setExecutable(event.currentTarget.value); setFieldError(null); start.reset(); }} />
        <Textarea label="Arguments (optional)" description={'Use a JSON array, for example ["--mode", "check only"].'}
          value={rawArguments} disabled={!running || start.isPending}
          error={fieldError?.field === 'arguments' ? fieldError.message : undefined}
          onChange={event => { setRawArguments(event.currentTarget.value); setFieldError(null); start.reset(); }} />
        <ErrorNotice error={start.error} />
        <Group><Button type="submit" disabled={!running || !executable.trim() || start.isPending} loading={start.isPending}>Run in background</Button></Group>
      </Stack></form>
      {execId && <Stack gap="xs">
        <Group gap="xs">
          <Text size="sm">Latest command</Text>
          <Code title={execId}>{execId.slice(0, 12)}</Code>
          <CopyButton value={execId}>{({ copied, copy }) => <Button variant="subtle" size="compact-sm" onClick={copy}>
            {copied ? 'Copied' : 'Copy command ID'}
          </Button>}</CopyButton>
          {!status.isError && <Badge role="status" color={status.data?.running ? 'blue' : status.data?.exit_code ? 'red' : 'gray'}>{statusLabel}</Badge>}
        </Group>
        {expired ? <Alert color="orange" role="status">Docker or Hivedenz no longer tracks this command. Its exit status is unavailable.</Alert>
          : status.isError && <>
            <ErrorNotice error={status.error} />
            <Group><Button variant="default" size="compact-sm" onClick={() => void status.refetch()} loading={status.isFetching}>Check status again</Button></Group>
          </>}
      </Stack>}
    </Stack>
  </Paper>;
}
