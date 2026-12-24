import { Alert, Anchor, Button, Code, Group, Modal, Paper, Select, SimpleGrid, Stack, Text, TextInput, Title } from '@mantine/core';
import { AppWindow, ArrowUpRight, Image, Monitor, Play, Plus, Server, Settings } from 'lucide-react';
import { useEffect, useState } from 'react';
import type { FormEvent } from 'react';

export const appIcons = { App: AppWindow, Media: Play, Photos: Image, Server, Dashboard: Monitor };
export type AppIcon = keyof typeof appIcons;
export interface PinnedApp { id: string; name: string; url: string; icon: AppIcon }
interface PinnedAppsProps { apps: PinnedApp[]; error: string | null; edit: (app?: PinnedApp) => void }
export interface DockerAppSource {
  container: string;
  suggestedName: string;
  tcpBindings: string[];
}
type AppForm = Omit<PinnedApp, 'id'> & { id?: string; docker?: DockerAppSource };
const storageKey = 'hivedenz:pinned-apps:v1';
const maxNameLength = 70;
const blank = { name: '', url: '', icon: 'App' as AppIcon };

export function webUrl(value: string) {
  const input = value.trim();
  if (!/^https?:\/\//i.test(input)) return null;
  try {
    const url = new URL(input);
    if (!url.hostname || url.username || url.password) return null;
    return url;
  } catch { return null; }
}

function readApps(): { apps: PinnedApp[]; error: string | null } {
  try {
    const value: unknown = JSON.parse(localStorage.getItem(storageKey) ?? '[]');
    const apps = Array.isArray(value) ? value.filter((app): app is PinnedApp => app && typeof app.id === 'string'
      && typeof app.name === 'string' && typeof app.url === 'string' && webUrl(app.url) !== null && Object.hasOwn(appIcons, app.icon)) : [];
    return { apps, error: null };
  } catch { return { apps: [], error: 'Could not load pinned apps from this browser.' }; }
}

export function usePinnedApps() {
  const [{ apps, error }, setSaved] = useState(readApps);
  const [form, setForm] = useState<AppForm | null>(null);
  const [formError, setFormError] = useState<string | null>(null);
  useEffect(() => {
    const sync = (event: StorageEvent) => {
      if (event.storageArea === localStorage && (event.key === storageKey || event.key === null)) setSaved(readApps());
    };
    window.addEventListener('storage', sync);
    return () => window.removeEventListener('storage', sync);
  }, []);
  function edit(app?: PinnedApp) {
    setFormError(null);
    setForm(app ?? blank);
  }
  function pinDockerApp(docker: DockerAppSource) {
    setFormError(null);
    setForm({ ...blank, name: docker.suggestedName.slice(0, maxNameLength), docker });
  }
  function persist(next: PinnedApp[]) {
    try { localStorage.setItem(storageKey, JSON.stringify(next)); }
    catch { setFormError('This browser did not save the change. Check its storage settings and try again.'); return; }
    setSaved({ apps: next, error: null });
    setForm(null);
  }
  function save(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!form) return;
    const url = webUrl(form.url);
    const name = form.name.trim();
    if (!name || !url) { setFormError('Enter an app name and an absolute HTTP or HTTPS URL without embedded credentials.'); return; }
    if (form.id && !apps.some(item => item.id === form.id)) { setFormError('This shortcut was removed in another tab. Close this form and pin it again.'); return; }
    const app = { id: form.id ?? globalThis.crypto?.randomUUID?.() ?? `${Date.now()}-${Math.random()}`, name, url: url.href, icon: form.icon };
    persist(form.id ? apps.map(item => item.id === form.id ? app : item) : [...apps, app]);
  }
  const dialog = <Modal opened={!!form} onClose={() => setForm(null)} title={form?.id ? 'Configure pinned app' : 'Pin a web app'}>
    {form && <form onSubmit={save} className={form.docker ? 'docker-content' : undefined}><Stack>
      <Text size="sm" c="dimmed">Saved on the desktop in this browser for this Hivedenz address only. Don’t include passwords or access tokens.</Text>
      {form.docker && <Paper component="section" aria-label="Docker connection hints" withBorder p="sm">
        <Stack gap={4}>
          <Text size="sm">Container: <Code>{form.docker.container}</Code></Text>
          {form.docker.tcpBindings.length > 0 ? <>
            <Text size="sm" fw={650}>Published TCP bindings</Text>
            <Stack component="ul" gap={4} my={0} ps="md">
              {form.docker.tcpBindings.map(binding => <li key={binding}><Code>{binding}</Code></li>)}
            </Stack>
            <Text size="sm" c="dimmed">These bindings are on the Docker host. They don’t tell Hivedenz which URL your browser can reach.</Text>
          </> : <Text size="sm" c="dimmed">Docker reports no published TCP ports. Enter the app’s URL if it’s reachable through a reverse proxy or another route.</Text>}
        </Stack>
      </Paper>}
      <TextInput data-autofocus={form.docker ? undefined : true} required label="App name" maxLength={maxNameLength} value={form.name}
        onChange={event => setForm({ ...form, name: event.currentTarget.value })} />
      <TextInput data-autofocus={form.docker ? true : undefined} required label="Web URL" type="url" maxLength={2048}
        description={form.docker ? 'Enter the full HTTP or HTTPS address your browser can reach, including any proxy path.' : 'Enter a URL your browser can reach.'}
        placeholder="https://app.example.net" value={form.url} onChange={event => setForm({ ...form, url: event.currentTarget.value })} />
      <Select label="Icon" data={Object.keys(appIcons)} value={form.icon} allowDeselect={false} onChange={value => { if (value && Object.hasOwn(appIcons, value)) setForm({ ...form, icon: value as AppIcon }); }} />
      {formError && <Alert color="red" role="alert">{formError}</Alert>}
      <Group justify="space-between">
        {form.id && <Button variant="subtle" color="red" onClick={() => persist(apps.filter(app => app.id !== form.id))}>Remove shortcut</Button>}
        <Group ml="auto"><Button variant="default" onClick={() => setForm(null)}>Cancel</Button><Button type="submit">{form.id ? 'Save shortcut' : 'Pin app'}</Button></Group>
      </Group>
    </Stack></form>}
  </Modal>;
  return { apps, error, edit, pinDockerApp, dialog };
}

export function PinnedApps({ apps, error, edit }: PinnedAppsProps) {
  return <Stack gap="md">
    <Group justify="space-between"><Title order={2} size="h3">Pinned apps</Title><Button variant="default" leftSection={<Plus size={16} />} onClick={() => edit()}>Pin app</Button></Group>
    <Text size="sm" c="dimmed">Shortcuts are saved in this browser for this Hivedenz address. Apps open in a new tab.</Text>
    {error && <Alert color="red" role="alert">{error}</Alert>}
    {apps.length ? <SimpleGrid cols={{ base: 1, sm: 2, lg: 3 }}>
      {apps.map(app => {
        const Icon = appIcons[app.icon];
        return <Paper key={app.id} className="pinned-app" withBorder>
          <Anchor className="pinned-app-link" href={app.url} target="_blank" rel="noopener noreferrer" aria-label={`${app.name} (opens in a new tab)`}>
            <span className="shortcut-icon"><Icon size={20} aria-hidden="true" /></span>
            <span><Text component="span" fw={650}>{app.name}</Text><Text component="span" size="xs" c="dimmed" display="block">{webUrl(app.url)?.host}</Text></span>
            <ArrowUpRight size={14} aria-hidden="true" />
          </Anchor>
          <Button size="compact-sm" variant="subtle" aria-label={`Configure ${app.name}`} onClick={() => edit(app)}><Settings size={16} aria-hidden="true" /></Button>
        </Paper>;
      })}
    </SimpleGrid> : !error && <Paper withBorder p="md"><Text c="dimmed" size="sm">No apps pinned yet. Pin a web app to open it from the desktop.</Text></Paper>}
  </Stack>;
}
