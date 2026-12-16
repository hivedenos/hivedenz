import { Alert, Button, Code, Group, Skeleton, Stack, Text } from '@mantine/core';
import { CircleAlert } from 'lucide-react';
import { ApiError } from './api';

export const namePattern = /^[A-Za-z0-9_-]{1,64}$/;
const readableNumber = new Intl.NumberFormat(undefined, { maximumFractionDigits: 2 });

export function bytes(value: number | null | undefined) {
  if (value == null || !Number.isFinite(value)) return 'Unavailable';
  const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB', 'PiB', 'EiB'];
  let magnitude = value;
  let unit = 0;
  while (magnitude >= 1024 && unit < units.length - 1) {
    magnitude /= 1024;
    unit++;
  }
  const label = `${readableNumber.format(magnitude)}\u00a0${units[unit]}`;
  return Number.isSafeInteger(value) ? label : `≈ ${label}`;
}

export function ErrorNotice({ error }: { error: unknown }) {
  if (!error) return null;
  const apiError = error instanceof ApiError ? error : null;
  return <Alert color="red" role="alert" title={apiError?.status === 401 ? 'Authentication required' : 'Request could not be completed'} icon={<CircleAlert size={18} />}>
    <Text size="sm">{error instanceof Error ? error.message : 'The server request failed.'}</Text>
    {apiError?.status === 401 && <Text size="sm">Disconnect and reconnect with a valid API token.</Text>}
    {apiError?.code && <Text size="xs" mt="xs"><Code>{apiError.code}</Code>{apiError.requestId != null ? ` · Request ${apiError.requestId}` : ''}</Text>}
  </Alert>;
}

export function QueryState({ pending, error, retry }: { pending: boolean; error: unknown; retry?: () => void }) {
  if (pending) return <Stack gap="sm" role="status" aria-label="Loading storage information"><Skeleton height={36} /><Skeleton height={36} /><Skeleton height={36} /></Stack>;
  if (!error) return null;
  return <Stack gap="xs"><ErrorNotice error={error} />{retry && <Group><Button variant="default" onClick={retry}>Try again</Button></Group>}</Stack>;
}
