import { Alert, Badge, Button, Checkbox, Group, Modal, NativeSelect, Paper, PasswordInput, Radio, Stack, Table, Tabs, Text, TextInput } from '@mantine/core';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { FolderOpen, Plus, Users } from 'lucide-react';
import { useState } from 'react';
import type { FormEvent } from 'react';
import { useStorage } from './api';
import type { components } from './schema';
import { ErrorNotice, QueryState } from './ui';

type Overview = components['schemas']['SambaOverview'];
type Share = components['schemas']['SambaShare'];
type User = components['schemas']['SambaUser'];
type Grant = components['schemas']['SambaGrant'];
type ShareInput = components['schemas']['SambaShareInput'];
type Enroll = components['schemas']['SambaEnroll'];
type AccountChange = components['schemas']['SambaAccountChange'];
type Settings = components['schemas']['SambaSettings'];
type SettingsInput = components['schemas']['SambaSettingsInput'];

type Dialog =
  | { kind: 'settings' | 'setup' | 'enroll' }
  | { kind: 'edit'; share?: Share }
  | { kind: 'access'; username: string }
  | { kind: 'remove-share'; share: Share }
  | { kind: 'password' | 'toggle-user' | 'remove-user'; user: User };

type SubmitState = { pending: boolean; cancel: () => void };
const overviewKey = ['shares', 'samba'] as const;
const settingsKey = [...overviewKey, 'settings'] as const;
const settingsPath = '/shares/samba/settings';
const shareCollection = '/shares/samba/shares';
const shareItem = '/shares/samba/shares/{name}';
const userCollection = '/shares/samba/users';
const userItem = '/shares/samba/users/{username}';
const grantLimit = 64;
const shareNamePattern = String.raw`[a-z0-9][a-z0-9_\-]*`;
const usernamePattern = String.raw`[a-z_][a-z0-9_\-]*`;
const pathPattern = String.raw`\/[a-zA-Z0-9\/_\-.]*`;

const status: Record<Overview['state'], { label: string; color: string; description: string }> = {
  disabled: { label: 'Not configured', color: 'gray', description: 'Choose a Samba service and approve the mounted filesystems you want to share.' },
  unavailable: { label: 'Unavailable', color: 'orange', description: 'Samba tools or a supported standalone configuration are unavailable.' },
  setup_required: { label: 'Setup required', color: 'orange', description: 'Set up registry-backed sharing for standalone Samba.' },
  ready: { label: 'Ready', color: 'green', description: 'Manage shares and Samba accounts on this server.' },
};

function DialogActions({ pending, cancel, label, destructive = false }: SubmitState & { label: string; destructive?: boolean }) {
  return <Group justify="flex-end" mt="sm">
    <Button type="button" variant="default" onClick={cancel} disabled={pending}>Cancel</Button>
    <Button type="submit" loading={pending} color={destructive ? 'red' : undefined}>{label}</Button>
  </Group>;
}

function ShareFields({ share, username, overview, submit, pending, cancel }: SubmitState & {
  share?: Share;
  username?: string;
  overview: Overview;
  submit: (body: ShareInput) => void;
}) {
  const [name, setName] = useState(share?.name ?? '');
  const [mount, setMount] = useState(share?.mount ?? '');
  const [path, setPath] = useState(share?.path ?? '');
  const [grants, setGrants] = useState<{ username: string; mode: Grant['mode'] | '' }[]>(() => {
    const initial = share?.access ?? [];
    if (!username) return initial;
    const mode = initial.find(grant => grant.username === username)?.mode ?? '';
    return [{ username, mode }, ...initial.filter(grant => grant.username !== username)];
  });
  const [adding, setAdding] = useState('');
  const [checking, setChecking] = useState<ShareInput | null>(null);
  const [error, setError] = useState('');
  const availableUsers = overview.users.filter(user => !grants.some(grant => grant.username === user.username));
  const mountOptions: { value: string; label: string; disabled?: boolean }[] = overview.mounts.map(value => ({ value, label: value }));
  if (mount && !overview.mounts.includes(mount)) mountOptions.unshift({ value: mount, label: `${mount} (not currently approved)`, disabled: true });

  function save(event: FormEvent) {
    event.preventDefault();
    if (pending) return;
    if (checking) {
      submit(checking);
      return;
    }
    if (!overview.mounts.includes(mount)) {
      setError('Choose a currently approved mount.');
      return;
    }
    const prefix = mount.endsWith('/') ? mount : `${mount}/`;
    if (path !== mount && !path.startsWith(prefix)) {
      setError('Enter an absolute directory on the selected mount.');
      return;
    }
    const access: Grant[] = [];
    for (const grant of grants) {
      if (grant.mode) access.push({ username: grant.username, mode: grant.mode });
    }
    if (access.length > grantLimit) {
      setError(`A share can grant access to at most ${grantLimit} users.`);
      return;
    }
    setError('');
    const body = { name, mount, path, access };
    const changedLocation = !!share && (path !== share.path || mount !== share.mount);
    const reducedAccess = share?.access.some(before => !access.some(after => after.username === before.username && (before.mode === 'read' || after.mode === 'write')));
    if (changedLocation || reducedAccess) setChecking(body);
    else submit(body);
  }

  return <form onSubmit={save}>
    {checking ? <Stack gap="sm">
      <Alert color="orange" title={`Confirm changes to ${name}`}>
        <Stack gap="xs">
          {(checking.path !== share?.path || checking.mount !== share?.mount) && <Text size="sm" className="samba-path">This share will point to {checking.path} on {checking.mount}. Clients may need to reconnect.</Text>}
          {share?.access.map(before => {
            const after = checking.access.find(grant => grant.username === before.username);
            if (!after) return <Text key={before.username} size="sm">Remove share access for {before.username}.</Text>;
            if (before.mode === 'write' && after.mode === 'read') return <Text key={before.username} size="sm">Reduce {before.username} to read-only access.</Text>;
            return null;
          })}
        </Stack>
      </Alert>
      <Group justify="flex-end">
        <Button type="button" variant="default" onClick={() => setChecking(null)} disabled={pending} autoFocus>Back to edit</Button>
        <Button type="submit" color="red" loading={pending}>Confirm changes</Button>
      </Group>
    </Stack> : <Stack gap="sm">
      <TextInput label="Share name" value={name} onChange={event => setName(event.currentTarget.value)} readOnly={!!share} disabled={pending} required pattern={shareNamePattern} maxLength={32} title="Use lowercase letters, digits, underscores or hyphens. Start with a letter or digit." autoComplete="off" />
      <NativeSelect label="Approved mount" data={[{ value: '', label: 'Choose a mount', disabled: true }, ...mountOptions]} value={mount} disabled={pending} onChange={event => setMount(event.currentTarget.value)} required />
      <TextInput label="Existing directory" description="Absolute path on the selected mount. Use a directory with administrator-controlled ancestors." value={path} onChange={event => setPath(event.currentTarget.value)} disabled={pending} required pattern={pathPattern} maxLength={240} title="Use letters, digits, slash, dot, underscore or hyphen." placeholder={mount ? `${mount}/…` : undefined} autoComplete="off" />
      <fieldset className="samba-access" disabled={pending}>
        <legend>Samba access</legend>
        <Stack gap="xs">
          <Text size="sm" c="dimmed">Regular filesystem permissions still apply. Clients may need to reconnect after you save.</Text>
          {grants.map((grant, index) => <NativeSelect key={grant.username} label={`Access for ${grant.username}`} data={[
            { value: '', label: 'No access' }, { value: 'read', label: 'Read only' }, { value: 'write', label: 'Read and write' },
          ]} value={grant.mode} onChange={event => {
            const value = event.currentTarget.value;
            const mode = value === 'read' || value === 'write' ? value : '';
            setGrants(current => current.map((item, i) => i === index ? { ...item, mode } : item));
          }} data-autofocus={username === grant.username || undefined} autoFocus={username === grant.username} />)}
          {availableUsers.length > 0 && <Group align="end">
            <NativeSelect label="Add user to share" value={adding} onChange={event => setAdding(event.currentTarget.value)} data={[
              { value: '', label: 'Choose a user' }, ...availableUsers.map(user => ({ value: user.username, label: user.username })),
            ]} />
            <Button type="button" variant="default" disabled={!adding || pending} onClick={() => {
              setGrants(current => [...current, { username: adding, mode: 'read' }]);
              setAdding('');
            }}>Add access</Button>
          </Group>}
          {overview.users.length === 0 && grants.length === 0 && <Text size="sm" c="dimmed">Enroll a Samba user to assign access.</Text>}
        </Stack>
      </fieldset>
      {error && <Alert color="red" role="alert">{error}</Alert>}
      <DialogActions pending={pending} cancel={cancel} label={share ? 'Save share' : 'Add share'} />
    </Stack>}
  </form>;
}

function ShareAccess({ username, overview, submit, pending, cancel }: SubmitState & {
  username: string;
  overview: Overview;
  submit: (share: Share, body: ShareInput) => void;
}) {
  const [selected, setSelected] = useState('');
  const editableShares = overview.shares.filter(item => item.mount !== null);
  const share = editableShares.find(item => item.name === selected);
  return <Stack>
    {!share ? <NativeSelect label="Share to edit" value={selected} onChange={event => setSelected(event.currentTarget.value)} data={[
      { value: '', label: 'Choose a share', disabled: true }, ...editableShares.map(item => ({ value: item.name, label: item.name })),
    ]} data-autofocus /> : <>
      <Group justify="space-between">
        <Text size="sm" fw={600}>Share: {share.name}</Text>
        <Button variant="subtle" size="compact-sm" disabled={pending} onClick={() => setSelected('')}>Choose another share</Button>
      </Group>
      <ShareFields key={share.name} share={share} username={username} overview={overview} submit={body => submit(share, body)} pending={pending} cancel={cancel} />
    </>}
  </Stack>;
}

function AccountFields({ user, submit, pending, cancel }: SubmitState & { user?: User; submit: (body: Enroll) => void }) {
  const [mode, setMode] = useState('existing');
  const [username, setUsername] = useState(user?.username ?? '');
  const [password, setPassword] = useState('');
  return <form onSubmit={event => {
    event.preventDefault();
    if (!pending) submit({ username, password, create_linux: mode === 'create' });
  }}>
    <Stack gap="sm">
      {!user && <>
        <Radio.Group label="Linux account" value={mode} onChange={setMode}>
          <Stack gap="xs" mt="xs">
            <Radio value="existing" label="Use an existing Linux account" disabled={pending} />
            <Radio value="create" label="Create a dedicated Linux account" disabled={pending} />
          </Stack>
        </Radio.Group>
        <Text size="sm" c="dimmed">{mode === 'create' ? 'The new Linux account is locked and cannot sign in to a shell.' : 'The existing Linux account and its password stay unchanged.'}</Text>
        <TextInput label="Username" required value={username} disabled={pending} onChange={event => setUsername(event.currentTarget.value)} pattern={usernamePattern} maxLength={32} title="Use lowercase letters, digits, underscores or hyphens. Start with a letter or underscore." autoComplete="off" />
      </>}
      {user && <Text size="sm">This replaces the Samba password for {user.username}. Clients may need to reconnect with the new password.</Text>}
      <PasswordInput label={user ? 'New Samba password' : 'Samba password'} required value={password} disabled={pending} onChange={event => setPassword(event.currentTarget.value)} maxLength={127} autoComplete="new-password" data-autofocus={!!user} />
      <DialogActions pending={pending} cancel={cancel} label={user ? 'Reset password' : 'Enroll user'} />
    </Stack>
  </form>;
}

function SettingsFields({ settings, submit, pending, cancel }: SubmitState & {
  settings: Settings;
  submit: (body: SettingsInput) => void;
}) {
  const availableUnits = settings.service_units.filter(service => service.installed);
  const [unit, setUnit] = useState(settings.unit ?? availableUnits[0]?.name ?? '');
  const [selected, setSelected] = useState(settings.approved_mounts);
  const options = [...new Set([...settings.eligible_mounts, ...settings.approved_mounts])].sort();
  const canSave = !!unit && selected.length <= 32;
  return <form onSubmit={event => {
    event.preventDefault();
    if (canSave && !pending) submit({ revision: settings.revision, unit, mounts: selected });
  }}>
    <Stack gap="sm">
      {settings.unit ? <TextInput label="Samba service" value={settings.unit} readOnly /> :
        <NativeSelect label="Samba service" required value={unit} disabled={pending || availableUnits.length === 0}
          onChange={event => setUnit(event.currentTarget.value)}
          data={[{ value: '', label: 'Choose a service', disabled: true }, ...availableUnits.map(service => service.name)]} />}
      {!settings.unit && availableUnits.length === 0 &&
        <Alert color="orange" title="Samba service not found">Install standalone Samba on the server, then reopen settings.</Alert>}
      <fieldset className="samba-access" disabled={pending}>
        <legend>Approved mounts</legend>
        <Stack gap="xs">
          <Text size="sm" c="dimmed">Approval lets you create shares on the selected filesystems. It does not publish any directories.</Text>
          {options.length === 0 && <Text size="sm">No eligible data filesystems are mounted. You can save now and approve mounts later.</Text>}
          {options.map(path => <Checkbox key={path} label={path}
            description={settings.eligible_mounts.includes(path) ? undefined : 'Not currently eligible'}
            checked={selected.includes(path)} disabled={!selected.includes(path) && selected.length >= 32}
            onChange={event => {
              const checked = event.currentTarget.checked;
              setSelected(current => checked ? [...current, path] : current.filter(item => item !== path));
            }} />)}
        </Stack>
      </fieldset>
      <Group justify="flex-end" mt="sm">
        <Button type="button" variant="default" disabled={pending} onClick={cancel}>Cancel</Button>
        <Button type="submit" disabled={!canSave} loading={pending}>Save settings</Button>
      </Group>
    </Stack>
  </form>;
}

function SambaSettings({ submit, pending, cancel }: SubmitState & { submit: (body: SettingsInput) => void }) {
  const { client, request } = useStorage();
  const settings = useQuery({ queryKey: settingsKey, staleTime: 0, gcTime: 0,
    queryFn: ({ signal }) => request(client.GET(settingsPath, { signal })) });
  if (!settings.data || settings.isFetching || settings.isError) {
    return <QueryState pending={settings.isFetching} error={settings.error} retry={() => void settings.refetch()} />;
  }
  return <SettingsFields key={settings.data.revision} settings={settings.data} submit={submit} pending={pending} cancel={cancel} />;
}

export default function SharesManager() {
  const { client, request } = useStorage();
  const cache = useQueryClient();
  const overview = useQuery({ queryKey: overviewKey, queryFn: ({ signal }) => request(client.GET('/shares/samba', { signal })) });
  const [dialog, setDialog] = useState<Dialog | null>(null);
  const change = useMutation<unknown, Error, () => Promise<unknown>>({
    gcTime: 0,
    mutationFn: (run: () => Promise<unknown>) => run(),
    onSuccess: () => {
      setDialog(null);
      change.reset();
      void cache.invalidateQueries({ queryKey: overviewKey });
    },
  });

  if (!overview.data) return <QueryState pending={overview.isPending} error={overview.error} retry={() => void overview.refetch()} />;
  const data = overview.data;
  const info = status[data.state];
  const canEdit = data.state === 'ready' && !overview.isError && !overview.isFetching;
  const hasManagedShares = data.shares.some(share => share.mount !== null);
  const close = () => {
    if (change.isPending) return;
    setDialog(null);
    change.reset();
  };
  const open = (next: Dialog) => {
    change.reset();
    setDialog(next);
  };
  const formState = { pending: change.isPending, cancel: close };

  function saveShare(body: ShareInput, share?: Share) {
    change.mutate(() => share
      ? request(client.PUT(shareItem, { params: { path: { name: share.name } }, body }))
      : request(client.POST(shareCollection, { body })));
  }

  function updateAccount(user: User, body: AccountChange) {
    change.mutate(() => request(client.PATCH(userItem, { params: { path: { username: user.username } }, body })));
  }

  let title = '';
  let content = null;
  let confirmation: { label: string; text: string; run: () => void; destructive?: boolean } | undefined;
  if (dialog) switch (dialog.kind) {
    case 'settings':
      title = 'Samba settings';
      content = <SambaSettings {...formState} submit={body => change.mutate(() => request(client.PUT(settingsPath, { body })))} />;
      break;
    case 'setup':
      title = 'Set up Samba';
      confirmation = { label: 'Set up Samba', text: 'Configure standalone Samba to load managed shares from its registry.', run: () => change.mutate(() => request(client.POST('/shares/samba/setup'))) };
      break;
    case 'edit': {
      const share = dialog.share;
      title = share ? `Edit share: ${share.name}` : 'Add Samba share';
      content = <ShareFields share={share} overview={data} submit={body => saveShare(body, share)} {...formState} />;
      break;
    }
    case 'access':
      title = `Edit share access for ${dialog.username}`;
      content = <ShareAccess username={dialog.username} overview={data} submit={(share, body) => saveShare(body, share)} {...formState} />;
      break;
    case 'remove-share': {
      const { name, path } = dialog.share;
      title = `Remove share: ${name}`;
      confirmation = { label: 'Remove share', text: `Remove the Samba share ${name}? Files at ${path} will stay on disk.`, destructive: true,
        run: () => change.mutate(() => request(client.DELETE(shareItem, { params: { path: { name } } }))) };
      break;
    }
    case 'enroll':
      title = 'Enroll Samba user';
      content = <AccountFields submit={body => change.mutate(() => request(client.POST(userCollection, { body })))} {...formState} />;
      break;
    case 'password': {
      const { user } = dialog;
      title = `Reset Samba password for ${user.username}`;
      content = <AccountFields user={user} submit={({ password }) => updateAccount(user, { password })} {...formState} />;
      break;
    }
    case 'toggle-user': {
      const { user } = dialog;
      const label = user.enabled ? 'Disable Samba sign-in' : 'Enable Samba sign-in';
      title = `${label} for ${user.username}`;
      confirmation = { label, text: user.enabled ? `Prevent ${user.username} from signing in to Samba? Share permissions will stay assigned.` : `Allow ${user.username} to sign in to Samba with their existing password?`, destructive: user.enabled,
        run: () => updateAccount(user, { enabled: !user.enabled }) };
      break;
    }
    case 'remove-user': {
      const { username } = dialog.user;
      title = `Remove Samba user: ${username}`;
      confirmation = { label: 'Remove Samba user', text: `Remove ${username}’s Samba login, including access to shares outside Hivedenz? The Linux account and files will stay on disk.`, destructive: true,
        run: () => change.mutate(() => request(client.DELETE(userItem, { params: { path: { username } } }))) };
      break;
    }
  }
  if (confirmation) {
    const { label, text, run, destructive } = confirmation;
    content = <form onSubmit={event => { event.preventDefault(); if (!change.isPending) run(); }}>
      <Stack gap="sm"><Text size="sm" className="samba-path">{text}</Text><DialogActions {...formState} label={label} destructive={destructive} /></Stack>
    </form>;
  }

  return <Stack>
    {overview.isError && <QueryState pending={false} error={overview.error} retry={() => void overview.refetch()} />}
    <Paper withBorder p="md">
      <Group justify="space-between" align="start">
        <Stack gap="xs">
          <Group gap="xs">
            <Badge color={info.color} variant="light">{info.label}</Badge>
            {(data.running || data.state === 'ready' || data.state === 'setup_required') && <Badge color={data.running ? 'green' : 'gray'} variant="light">{data.running ? 'Service running' : 'Service stopped'}</Badge>}
          </Group>
          <Text size="sm">{info.description}</Text>
        </Stack>
        <Group gap="xs">
          <Button variant={data.state === 'disabled' ? 'filled' : 'default'} onClick={() => open({ kind: 'settings' })}>
            {data.state === 'disabled' ? 'Configure Samba' : 'Samba settings'}
          </Button>
          {data.state === 'setup_required' && <Button disabled={overview.isError || overview.isFetching} onClick={() => open({ kind: 'setup' })}>Set up Samba</Button>}
        </Group>
      </Group>
    </Paper>
    {data.state === 'ready' && <Tabs defaultValue="shares" keepMounted={false}>
      <Tabs.List aria-label="Samba management">
        <Tabs.Tab value="shares" leftSection={<FolderOpen size={16} aria-hidden="true" />}>Shares</Tabs.Tab>
        <Tabs.Tab value="users" leftSection={<Users size={16} aria-hidden="true" />}>Users</Tabs.Tab>
      </Tabs.List>
      <Tabs.Panel value="shares" pt="md"><Stack>
        <Group justify="space-between">
          <Text size="sm" c="dimmed">Share existing directories on approved mounts.</Text>
          <Button size="sm" leftSection={<Plus size={16} aria-hidden="true" />} disabled={!canEdit || data.mounts.length === 0} onClick={() => open({ kind: 'edit' })}>Add share</Button>
        </Group>
        {data.mounts.length === 0 && <Alert title="No approved mounts are available">Mount a data filesystem in Storage Manager, then approve it in Samba settings.</Alert>}
        {data.shares.length === 0 ? <Text size="sm" c="dimmed">No Samba shares have been added.</Text> : <Table.ScrollContainer minWidth={560}>
          <Table verticalSpacing="sm">
            <Table.Thead><Table.Tr><Table.Th scope="col">Share</Table.Th><Table.Th scope="col">Access</Table.Th><Table.Th scope="col">Actions</Table.Th></Table.Tr></Table.Thead>
            <Table.Tbody>{data.shares.map(share => <Table.Tr key={share.name}>
              <Table.Td><Text size="sm" fw={600}>{share.name}</Text><Text size="xs" c="dimmed" className="samba-path">{share.path}</Text>{share.mount !== null && <Text size="xs" c="dimmed" className="samba-path">Mount: {share.mount}</Text>}</Table.Td>
              <Table.Td>{share.mount === null ? <Text size="xs" c="dimmed">Managed outside Hivedenz</Text> : share.access.length ? <Stack gap={4}>{share.access.map(grant => <Text key={grant.username} size="xs">{grant.username} · {grant.mode === 'write' ? 'Read and write' : 'Read only'}</Text>)}</Stack> : <Text size="xs" c="dimmed">No users assigned</Text>}</Table.Td>
              <Table.Td>{share.mount !== null && <Group gap="xs">
                <Button size="compact-xs" variant="default" aria-label={`Edit share ${share.name}`} disabled={!canEdit || data.mounts.length === 0} onClick={() => open({ kind: 'edit', share })}>Edit</Button>
                <Button size="compact-xs" variant="subtle" color="red" aria-label={`Remove share ${share.name}`} disabled={!canEdit} onClick={() => open({ kind: 'remove-share', share })}>Remove</Button>
              </Group>}</Table.Td>
            </Table.Tr>)}</Table.Tbody>
          </Table>
        </Table.ScrollContainer>}
      </Stack></Tabs.Panel>
      <Tabs.Panel value="users" pt="md"><Stack>
        <Group justify="space-between">
          <Text size="sm" c="dimmed">Enroll Linux accounts for Samba sign-in.</Text>
          <Button size="sm" leftSection={<Plus size={16} aria-hidden="true" />} disabled={!canEdit} onClick={() => open({ kind: 'enroll' })}>Enroll user</Button>
        </Group>
        {data.users.length === 0 ? <Text size="sm" c="dimmed">No Samba users have been enrolled.</Text> : <Table.ScrollContainer minWidth={560}>
          <Table verticalSpacing="sm">
            <Table.Thead><Table.Tr><Table.Th scope="col">User</Table.Th><Table.Th scope="col">Sign-in</Table.Th><Table.Th scope="col">Actions</Table.Th></Table.Tr></Table.Thead>
            <Table.Tbody>{data.users.map(user => <Table.Tr key={user.username}>
              <Table.Td><Text size="sm" fw={600}>{user.username}</Text></Table.Td>
              <Table.Td><Badge size="sm" color={user.enabled ? 'green' : 'gray'} variant="light">{user.enabled ? 'Enabled' : 'Disabled'}</Badge></Table.Td>
              <Table.Td><Group gap="xs">
                <Button size="compact-xs" variant="default" aria-label={`Edit share access for ${user.username}`} disabled={!canEdit || !hasManagedShares || data.mounts.length === 0} onClick={() => open({ kind: 'access', username: user.username })}>Edit access</Button>
                <Button size="compact-xs" variant="default" aria-label={`Reset Samba password for ${user.username}`} disabled={!canEdit || !user.enabled} title={user.enabled ? undefined : 'Enable Samba sign-in before resetting the password.'} onClick={() => open({ kind: 'password', user })}>Reset password</Button>
                <Button size="compact-xs" variant="default" aria-label={`${user.enabled ? 'Disable' : 'Enable'} Samba sign-in for ${user.username}`} disabled={!canEdit} onClick={() => open({ kind: 'toggle-user', user })}>{user.enabled ? 'Disable' : 'Enable'}</Button>
                <Button size="compact-xs" variant="subtle" color="red" aria-label={`Remove Samba user ${user.username}`} disabled={!canEdit} onClick={() => open({ kind: 'remove-user', user })}>Remove</Button>
              </Group></Table.Td>
            </Table.Tr>)}</Table.Tbody>
          </Table>
        </Table.ScrollContainer>}
      </Stack></Tabs.Panel>
    </Tabs>}
    <Modal opened={!!dialog} onClose={close} title={title} size="lg" closeOnClickOutside={false} closeOnEscape={!change.isPending} withCloseButton={!change.isPending}>
      <Stack gap="sm"><ErrorNotice error={change.error} />{content}</Stack>
    </Modal>
  </Stack>;
}
