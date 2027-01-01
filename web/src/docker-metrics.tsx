import { Button, Code, Group, NativeSelect, Paper, ScrollArea, Stack, Table, Text, Title } from '@mantine/core';
import { useQuery } from '@tanstack/react-query';
import { useEffect, useState } from 'react';
import { useStorage } from './api';
import type { components } from './schema';
import { bytes, ErrorNotice } from './ui';

type Sample = components['schemas']['DockerStatsSample'];
type Metrics = { cpu?: number; memory?: number; received?: number; sent?: number };
const interval = 2000;
const percent = new Intl.NumberFormat(undefined, { style: 'percent', maximumFractionDigits: 1 });
const kilobits = new Intl.NumberFormat(undefined, { maximumFractionDigits: 1 });
const megabits = new Intl.NumberFormat(undefined, { maximumFractionDigits: 2 });

function delta(current?: number, previous?: number) {
  return current != null && previous != null && current >= previous ? current - previous : undefined;
}

function metrics(sample: Sample, previous?: Sample): Metrics {
  const cpu = delta(sample.cpu_total_ns, previous?.cpu_total_ns);
  const system = delta(sample.system_cpu_total_ns, previous?.system_cpu_total_ns);
  const seconds = sample.read && previous?.read ? (Date.parse(sample.read) - Date.parse(previous.read)) / 1000 : 0;
  const received = delta(sample.received_bytes, previous?.received_bytes);
  const sent = delta(sample.sent_bytes, previous?.sent_bytes);
  return {
    cpu: cpu != null && system != null && system > 0 && sample.online_cpus ? cpu / system * sample.online_cpus : undefined,
    memory: sample.memory_bytes,
    received: received != null && seconds > 0 ? received / seconds : undefined,
    sent: sent != null && seconds > 0 ? sent / seconds : undefined,
  };
}

function Trend({ values }: { values: (number | undefined)[] }) {
  if (values.filter(value => value != null).length < 2) return null;
  const max = values.reduce<number>((upper, value) => Math.max(upper, value ?? 0), 0);
  const d = values.map((value, i) => value == null ? '' :
    `${i > 0 && values[i - 1] != null ? 'L' : 'M'}${1 + i * 118 / (values.length - 1)},${27 - (max > 0 ? value / max * 24 : 0)}`).join(' ');
  return <svg aria-hidden="true" viewBox="0 0 120 30" preserveAspectRatio="none" width="100%" height="30">
    <path d={d} fill="none" stroke="var(--mantine-primary-color-filled)" strokeWidth="1.5" vectorEffect="non-scaling-stroke" />
  </svg>;
}

function NetworkRate({ direction, bytesPerSecond }: { direction: 'receive' | 'send'; bytesPerSecond?: number }) {
  const bitsPerSecond = bytesPerSecond == null ? undefined : bytesPerSecond * 8;
  const useMegabits = bitsPerSecond != null && bitsPerSecond >= 1_000_000;
  return <div>
    <Text component="dt" size="xs" c="dimmed">
      <span className="docker-network-arrow" aria-hidden="true">{direction === 'receive' ? '↓' : '↑'}</span>{' '}
      {direction === 'receive' ? 'Receive' : 'Send'}
    </Text>
    <Text component="dd" size="sm" fw={650}>{bitsPerSecond == null ? 'Unavailable' : <>
      {useMegabits ? megabits.format(bitsPerSecond / 1_000_000) : kilobits.format(Math.floor(bitsPerSecond / 100) / 10)}{' '}
      <Text component="span" size="xs" c="dimmed" fw={400}>{useMegabits ? 'Mbps' : 'kbps'}</Text>
    </>}</Text>
  </div>;
}

function ContainerUsage({ id }: { id: string }) {
  const { client, request } = useStorage();
  const [history, setHistory] = useState<{ sample: Sample; time: number; values: Metrics }[]>([]);
  const usage = useQuery({
    queryKey: ['docker', 'stats', id],
    queryFn: ({ signal }) => request(client.GET('/docker/containers/{id}/stats', { params: { path: { id } }, signal })),
    refetchInterval: interval,
    refetchIntervalInBackground: false,
    gcTime: 0,
    retry: false,
  });
  const { data: sample, dataUpdatedAt } = usage;
  useEffect(() => {
    if (!sample) return;
    setHistory(current => {
      const last = current.at(-1);
      if (last?.sample === sample && last.time === dataUpdatedAt) return current;
      const recent = current.filter(point => dataUpdatedAt - point.time <= 60_000).slice(-29);
      const previous = last && dataUpdatedAt - last.time <= 10_000 ? last.sample : undefined;
      return [...recent, { sample, time: dataUpdatedAt, values: metrics(sample, previous) }];
    });
  }, [sample, dataUpdatedAt]);
  const latest = history.at(-1)?.values;
  return <Stack gap="xs">
    <Group justify="space-between">
      <Title order={3} size="h4">Live usage</Title>
      {usage.isError ? <Text size="sm" c="dimmed">Disconnected</Text> : dataUpdatedAt > 0 &&
        <Text size="sm" c="dimmed">Sampled {new Date(dataUpdatedAt).toLocaleTimeString()}</Text>}
    </Group>
    <ErrorNotice error={usage.error} />
    {usage.isPending ? <Text role="status" size="sm">Waiting for Docker’s first sample…</Text> : latest &&
      <div className="docker-usage-grid">
        <Paper withBorder p="sm"><Text size="sm" c="dimmed">CPU</Text>
          <Text fw={650}>{latest.cpu != null ? percent.format(latest.cpu) : history.length < 2 ? 'Waiting for second sample' : 'Unavailable'}</Text>
          <Trend values={history.map(point => point.values.cpu)} />
        </Paper>
        <Paper withBorder p="sm"><Text size="sm" c="dimmed">Memory</Text>
          <Text fw={650}>{latest.memory == null ? 'Unavailable' : bytes(latest.memory)}{sample?.memory_limit_bytes != null ? ` / ${bytes(sample.memory_limit_bytes)}` : ''}</Text>
          <Trend values={history.map(point => point.values.memory)} />
        </Paper>
        <Paper withBorder p="sm" className="docker-network">
          <Text size="sm" c="dimmed">Network</Text>
          {latest.received == null && latest.sent == null
            ? <Text size="sm" fw={650}>{history.length < 2 ? 'Waiting for second sample' : 'Unavailable'}</Text>
            : <dl className="docker-network-rates">
              <NetworkRate direction="receive" bytesPerSecond={latest.received} />
              <NetworkRate direction="send" bytesPerSecond={latest.sent} />
            </dl>}
        </Paper>
      </div>}
  </Stack>;
}

function ContainerProcesses({ id }: { id: string }) {
  const { client, request } = useStorage();
  const [sort, setSort] = useState<{ index: number; descending: boolean }>();
  const processes = useQuery({
    queryKey: ['docker', 'processes', id],
    queryFn: ({ signal }) => request(client.GET('/docker/containers/{id}/top', { params: { path: { id } }, signal })),
    retry: false,
    refetchOnWindowFocus: false,
  });
  const columns = processes.data?.columns ?? [];
  const rows = processes.data?.rows ?? [];
  const active = sort && sort.index < columns.length ? sort : undefined;
  const ordered = active ? [...rows].sort((a, b) => (active.descending ? -1 : 1) *
    (a[active.index] ?? '').localeCompare(b[active.index] ?? '', undefined, { numeric: true })) : rows;
  return <Stack gap="xs">
    <Group justify="space-between"><Title order={3} size="h4">Running processes</Title>
      <Button variant="default" loading={processes.isFetching} onClick={() => void processes.refetch()}>Refresh processes</Button></Group>
    <ErrorNotice error={processes.error} />
    {processes.isSuccess && (!columns.length || !rows.length) && <Text size="sm" c="dimmed">Docker did not report any processes.</Text>}
    {!!columns.length && !!rows.length && <ScrollArea>
      <Table aria-label="Container processes" verticalSpacing="xs">
        <Table.Thead><Table.Tr>{columns.map((label, index) => <Table.Th key={index}
          aria-sort={index === active?.index ? active.descending ? 'descending' : 'ascending' : undefined}>
          <Button size="compact-sm" variant="subtle" onClick={() => setSort({ index, descending: active?.index === index && !active.descending })}>{label}</Button>
        </Table.Th>)}</Table.Tr></Table.Thead>
        <Table.Tbody>{ordered.map((row, i) => <Table.Tr key={i}>{columns.map((_, j) =>
          <Table.Td key={j} className="docker-process-cell">{row[j] ?? '—'}</Table.Td>)}</Table.Tr>)}</Table.Tbody>
      </Table>
    </ScrollArea>}
  </Stack>;
}

export function ContainerMonitoring({ id, running }: { id: string; running: boolean }) {
  if (!running) return <Text size="sm" c="dimmed">Live usage and processes are available while the container is running.</Text>;
  return <Stack gap="lg"><ContainerUsage id={id} /><ContainerProcesses id={id} /></Stack>;
}

const kindNames = { modified: 'Modified', added: 'Added', deleted: 'Deleted', unknown: 'Unknown' };

export function ContainerChanges({ id }: { id: string }) {
  const { client, request } = useStorage();
  const [kind, setKind] = useState('all');
  const changes = useQuery({
    queryKey: ['docker', 'changes', id],
    queryFn: ({ signal }) => request(client.GET('/docker/containers/{id}/changes', { params: { path: { id } }, signal })),
    retry: false,
    refetchOnWindowFocus: false,
  });
  const items = changes.data?.items;
  const visible = kind === 'all' ? items : items?.filter(item => item.kind === kind);
  return <Stack gap="sm">
    <Text size="sm" c="dimmed">Changes in the writable layer since creation. This list excludes changes inside mounted volumes.</Text>
    <Group align="end"><NativeSelect label="Change type" value={kind} onChange={event => setKind(event.currentTarget.value)}
      data={[{ value: 'all', label: 'All changes' }, ...Object.entries(kindNames).map(([value, label]) => ({ value, label }))]} />
      <Button variant="default" loading={changes.isFetching} onClick={() => void changes.refetch()}>Refresh changes</Button></Group>
    <ErrorNotice error={changes.error} />
    {visible?.length === 0 && <Text size="sm" c="dimmed">No matching changes.</Text>}
    {!!visible?.length && <Table aria-label="Writable layer changes">
      <Table.Thead><Table.Tr><Table.Th>Path</Table.Th><Table.Th>Change</Table.Th></Table.Tr></Table.Thead>
      <Table.Tbody>{visible.map((item, index) => <Table.Tr key={`${item.path}:${index}`}>
        <Table.Td><Code>{item.path}</Code></Table.Td><Table.Td>{kindNames[item.kind]}</Table.Td>
      </Table.Tr>)}</Table.Tbody>
    </Table>}
  </Stack>;
}
