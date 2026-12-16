import '@mantine/core/styles.css';
import './desktop.css';
import { ActionIcon, Alert, Anchor, AppShell, Badge, Box, Button, createTheme, Group, MantineProvider, NavLink, Paper, PasswordInput, Stack, Text, Title } from '@mantine/core';
import { QueryClient, QueryClientProvider, useQueryClient } from '@tanstack/react-query';
import { Boxes, CircleHelp, Database, Disc3, FolderOpen, Grid2X2, HardDrive, Info, LogOut, Maximize, Minus, RefreshCw, ShieldCheck, X } from 'lucide-react';
import { Component, lazy, Suspense, useEffect, useRef, useState } from 'react';
import type { FormEvent, PointerEvent, ReactNode } from 'react';
import { createRoot } from 'react-dom/client';
import { HashRouter, Link, Route, Routes, useLocation } from 'react-router-dom';
import { createStorage, StorageContext } from './api';
import type { StorageSession } from './api';
import { ErrorNotice, QueryState } from './ui';

const Drives = lazy(() => import('./devices').then(m => ({ default: m.Drives })));
const Partitions = lazy(() => import('./devices').then(m => ({ default: m.Partitions })));
const Mounts = lazy(() => import('./devices').then(m => ({ default: m.Mounts })));
const Pools = lazy(() => import('./devices').then(m => ({ default: m.Pools })));
const Protection = lazy(() => import('./protection').then(m => ({ default: m.Protection })));
const DiskImages = lazy(() => import('./tools').then(m => ({ default: m.DiskImages })));
const FormatStorage = lazy(() => import('./tools').then(m => ({ default: m.FormatStorage })));
const Capabilities = lazy(() => import('./tools').then(m => ({ default: m.Capabilities })));

const theme = createTheme({
  primaryColor: 'blue', primaryShade: 8, defaultRadius: 'md',
  fontFamily: 'system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif',
  headings: { fontWeight: '650' },
});
const pages = [
  { path: '/', name: 'Overview', icon: Grid2X2, component: Overview },
  { path: '/drives', name: 'Drives', icon: HardDrive, component: Drives },
  { path: '/partitions', name: 'Partitions', icon: Database, component: Partitions },
  { path: '/mounts', name: 'Mounts', icon: FolderOpen, component: Mounts },
  { path: '/pools', name: 'Directory pools', icon: Boxes, component: Pools },
  { path: '/protection', name: 'Protection', icon: ShieldCheck, component: Protection },
  { path: '/images', name: 'Disk images', icon: Disc3, component: DiskImages },
  { path: '/format', name: 'Format storage', icon: Database, component: FormatStorage },
  { path: '/capabilities', name: 'Capabilities', icon: Info, component: Capabilities },
  { path: '/guide', name: 'Quick guide', icon: CircleHelp, component: Guide },
];
const tasks = [
  { path: '/drives', title: 'Find a drive', detail: 'Identify devices, capacity, and storage reservations.', icon: HardDrive },
  { path: '/mounts', title: 'Access files', detail: 'See mounted folders or mount an existing filesystem.', icon: FolderOpen },
  { path: '/partitions', title: 'Manage partitions', detail: 'Inspect the disk layout or preview a change.', icon: Database },
  { path: '/pools', title: 'Combine folders', detail: 'Inspect or configure a mergerfs directory pool.', icon: Boxes },
];

function Overview() {
  return <Stack gap="xl">
    <Paper className="protection-highlight" p="lg" withBorder>
      <Box className="shortcut-icon"><ShieldCheck size={26} /></Box>
      <Stack gap="xs" align="start">
        <Text fw={650} size="sm" c="blue.8">Storage protection</Text>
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
    <details><summary>More storage tools</summary><Group mt="sm" gap="xs">{pages.slice(6, 9).map(page => <Button key={page.path} component={Link} to={page.path} variant="default">{page.name}</Button>)}</Group></details>
  </Stack>;
}

function Guide() {
  return <Stack gap="lg">
    <div><Title order={2} size="h3">Make files accessible</Title><Text c="dimmed" mt="xs">A drive is a physical or virtual block device; a partition is a region of it. Mount an existing filesystem to access its contents through a folder. Mounting does not format it.</Text></div>
    <div><Title order={2} size="h3">Check the target before writing</Title><Text c="dimmed" mt="xs">Formatting erases the selected target. A partition or format preview does not write to the disk. If the server cannot confirm the outcome, inspect the device before retrying.</Text></div>
    <div><Title order={2} size="h3">Know what parity protects</Title><Text c="dimmed" mt="xs">A mergerfs pool combines directories. SnapRAID tracks parity separately. A reserved branch does not mean the whole pool is protected. Keep backups apart from parity.</Text></div>
    <div><Title order={2} size="h3">About the connection</Title><Text c="dimmed" mt="xs">The API token is kept in this tab’s memory. Reloading or disconnecting clears the session. For remote use, connect through a trusted HTTPS reverse proxy.</Text></div>
  </Stack>;
}

function Connect({ onConnect }: { onConnect: (storage: StorageSession) => void }) {
  const [token, setToken] = useState('');
  const [error, setError] = useState<unknown>(null);
  const [pending, setPending] = useState(false);
  async function connect(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (pending) return;
    const value = token.trim();
    if (!value || value.length > 4096 || !/^[A-Za-z0-9._~+/=-]+$/.test(value)) {
      setError(new Error('Enter the API token from your Hivedenz configuration.'));
      return;
    }
    setError(null);
    setPending(true);
    const storage = createStorage(value);
    try {
      await storage.request(storage.client.GET('/storage/filesystem-types'));
      onConnect(storage);
    } catch (failure) {
      setError(failure);
      setPending(false);
    }
  }
  return <Paper className="connect-panel" withBorder p="xl" shadow="xl" component="main">
    <Stack gap="lg">
      <Box className="shortcut-icon"><HardDrive size={24} /></Box>
      <div><Title order={1} size="h2">Connect to Storage Manager</Title><Text size="sm" c="dimmed" mt="xs">Use the API token configured on your Hivedenz server. It stays in this tab until you disconnect or reload.</Text></div>
      <form onSubmit={connect}><Stack>
        <PasswordInput label="API token" required autoComplete="off" spellCheck={false} value={token} onChange={event => setToken(event.currentTarget.value)} disabled={pending} />
        <ErrorNotice error={error} />
        <Button type="submit" loading={pending}>Connect</Button>
      </Stack></form>
    </Stack>
  </Paper>;
}

const origin = { x: 0, y: 0 };
interface DragStart { id: number; x: number; y: number; left: number; top: number; right: number; bottom: number; offset: typeof origin }

function StorageDesktop() {
  const location = useLocation();
  const query = useQueryClient();
  const [windowState, setWindowState] = useState<'open' | 'minimized' | 'closed'>('open');
  const visible = windowState === 'open';
  const open = () => setWindowState('open');
  const [maximized, setMaximized] = useState(false);
  const [offset, setOffset] = useState(origin);
  const windowRef = useRef<HTMLElement>(null);
  const heading = useRef<HTMLHeadingElement>(null);
  const reopen = useRef<HTMLButtonElement>(null);
  const drag = useRef<DragStart | null>(null);
  const title = pages.find(page => page.path === location.pathname)?.name ?? 'Page not found';
  const toolsOpen = pages.slice(6, 9).some(page => page.path === location.pathname);
  useEffect(() => {
    if (visible) heading.current?.focus();
    else reopen.current?.focus();
  }, [location.pathname, visible]);
  useEffect(() => {
    const reset = () => { drag.current = null; setOffset(origin); };
    window.addEventListener('resize', reset);
    return () => window.removeEventListener('resize', reset);
  }, []);
  function toggleMaximize() {
    setOffset(origin);
    setMaximized(value => !value);
  }
  function startDrag(event: PointerEvent<HTMLDivElement>) {
    if (!event.isPrimary || event.button !== 0 || maximized || matchMedia('(max-width: 700px)').matches || !(event.target instanceof Element) || event.target.closest('button')) return;
    const bounds = windowRef.current?.getBoundingClientRect();
    if (!bounds) return;
    drag.current = { id: event.pointerId, x: event.clientX, y: event.clientY, left: bounds.left, top: bounds.top, right: bounds.right, bottom: bounds.bottom, offset };
    event.currentTarget.setPointerCapture(event.pointerId);
  }
  function moveDrag(event: PointerEvent<HTMLDivElement>) {
    const start = drag.current;
    if (!start || start.id !== event.pointerId) return;
    const x = Math.max(12 - start.left, Math.min(innerWidth - 12 - start.right, event.clientX - start.x));
    const y = Math.max(48 - start.top, Math.min(innerHeight - 80 - start.bottom, event.clientY - start.y));
    setOffset({ x: start.offset.x + x, y: start.offset.y + y });
  }
  const renderNav = (page: typeof pages[number]) => <NavLink key={page.path} component={Link} to={page.path} label={page.name} leftSection={<page.icon size={17} />} active={title === page.name} aria-current={title === page.name ? 'page' : undefined} />;
  return <>
    <div className="workspace">
      <aside className="desktop-shortcuts" aria-label="Desktop applications">
        <button className="desktop-shortcut" onClick={open}><span className="app-icon"><HardDrive /></span>Storage Manager</button>
        <Link className="desktop-shortcut" to="/guide" onClick={open}><span className="app-icon help-icon"><CircleHelp /></span>Quick guide</Link>
      </aside>
      {!visible && <Paper className="reopen" p="xl" withBorder><Stack align="start"><Title order={1} size="h3">Storage Manager is {windowState}</Title><Button ref={reopen} onClick={open}>Open Storage Manager</Button></Stack></Paper>}
      <section ref={windowRef} className={`storage-window${maximized ? ' maximized' : ''}`} aria-label="Storage Manager application" hidden={!visible} style={{ translate: `${offset.x}px ${offset.y}px` }}>
        <div className="titlebar" onPointerDown={startDrag} onPointerMove={moveDrag} onLostPointerCapture={() => { drag.current = null; }} onDoubleClick={event => { if (event.target instanceof Element && !event.target.closest('button') && !matchMedia('(max-width: 700px)').matches) toggleMaximize(); }}>
          <Group gap="xs"><HardDrive size={17} /><Text size="sm" fw={650}>Storage Manager</Text></Group>
          <Group gap={4}>
            <ActionIcon variant="subtle" color="gray" aria-label="Minimize Storage Manager" title="Minimize" onClick={() => setWindowState('minimized')}><Minus size={16} /></ActionIcon>
            <ActionIcon className="maximize-button" variant="subtle" color="gray" aria-label={maximized ? 'Restore Storage Manager' : 'Maximize Storage Manager'} title={maximized ? 'Restore' : 'Maximize'} onClick={toggleMaximize}><Maximize size={15} /></ActionIcon>
            <ActionIcon variant="subtle" color="gray" aria-label="Close Storage Manager" title="Close" onClick={() => { setOffset(origin); setMaximized(false); setWindowState('closed'); }}><X size={17} /></ActionIcon>
          </Group>
        </div>
        <AppShell className="storage-layout" padding={0}>
          <nav className="storage-nav" aria-label="Storage sections">
            {pages.slice(0, 6).map(renderNav)}
            <details key={toolsOpen ? 'tools open' : 'tools closed'} open={toolsOpen}><summary>Storage tools</summary>{pages.slice(6, 9).map(renderNav)}</details>
            {renderNav(pages[9])}
          </nav>
          <main className="storage-content" id="storage-content">
            <div className="page-header">
              <Title key={location.pathname} order={1} ref={heading} tabIndex={-1} size="h2">{title}</Title>
              <Button variant="default" leftSection={<RefreshCw size={15} />} onClick={() => void query.invalidateQueries({ queryKey: ['storage'] })}>Refresh</Button>
            </div>
            <div className="page-content">{windowState !== 'closed' && <ContentBoundary key={location.pathname}><Suspense fallback={<QueryState pending error={null} />}>
              <Routes>{pages.map(page => <Route key={page.path} path={page.path} element={<page.component />} />)}
                <Route path="*" element={<Alert title="Page not found">This storage page does not exist. <Anchor component={Link} to="/">Return to the overview</Anchor>.</Alert>} />
              </Routes>
            </Suspense></ContentBoundary>}</div>
          </main>
        </AppShell>
        <footer className="window-status"><span>Hivedenz Storage Manager</span><span>API session</span></footer>
      </section>
    </div>
    <nav className="dock" aria-label="Desktop dock">
      <ActionIcon size="lg" variant="subtle" color="gray.2" aria-label={visible ? 'Show desktop' : 'Show Storage Manager'} onClick={() => setWindowState(visible ? 'minimized' : 'open')}><Grid2X2 size={20} /></ActionIcon>
      <ActionIcon size="lg" variant="light" color="teal.3" aria-label="Open Storage Manager" onClick={open}><HardDrive size={20} /></ActionIcon>
      <ActionIcon size="lg" variant="subtle" color="gray.2" aria-label="Open quick guide" component={Link} to="/guide" onClick={open}><CircleHelp size={20} /></ActionIcon>
    </nav>
  </>;
}

class ContentBoundary extends Component<{ children: ReactNode }, { failed: boolean }> {
  state = { failed: false };
  static getDerivedStateFromError() { return { failed: true }; }
  render() {
    return this.state.failed ? <Alert color="red" role="alert" title="This storage page could not open">
      <Text size="sm">Reload to load a fresh copy. You’ll need to reconnect with your API token.</Text>
      <Button mt="sm" variant="default" onClick={() => window.location.reload()}>Reload page</Button>
    </Alert> : this.props.children;
  }
}

function App() {
  const [storage, setStorage] = useState<StorageSession | null>(null);
  const [query] = useState(() => new QueryClient({ defaultOptions: {
    queries: { retry: false, staleTime: 15_000, refetchOnWindowFocus: false }, mutations: { retry: false },
  } }));
  function disconnect() {
    query.clear();
    setStorage(null);
  }
  return <MantineProvider theme={theme} forceColorScheme="light"><HashRouter>
    <div className={`desktop${storage ? '' : ' disconnected'}`}>
      <header className="desktop-bar"><Group gap="md"><Group gap="xs" className="wordmark"><Boxes size={21} />hivedenz</Group><Text className="desktop-caption" size="xs">Desktop</Text></Group>
        {storage ? <Group gap="sm"><Badge variant="light" color="teal">Connected</Badge><Button color="gray.2" variant="subtle" size="compact-sm" leftSection={<LogOut size={14} />} onClick={disconnect}>Disconnect</Button></Group> : <Text size="xs">Storage administration</Text>}
      </header>
      {storage ? <StorageContext.Provider value={storage}><QueryClientProvider client={query}><StorageDesktop /></QueryClientProvider></StorageContext.Provider> : <Connect onConnect={setStorage} />}
    </div>
  </HashRouter></MantineProvider>;
}

const root = document.getElementById('root');
if (!root) throw new Error('Missing application root');
createRoot(root).render(<App />);
