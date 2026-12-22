import '@mantine/core/styles.css';
import './desktop.css';
import { ActionIcon, Alert, Anchor, AppShell, Badge, Box, Button, createTheme, Group, MantineProvider, NavLink, Paper, PasswordInput, Stack, Text, Title } from '@mantine/core';
import { QueryClient, QueryClientProvider, useQueryClient } from '@tanstack/react-query';
import { Bell, Boxes, CircleHelp, Container, Database, Disc3, FolderOpen, Grid2X2, HardDrive, Info, Layers, LogOut, Maximize, Minus, RefreshCw, ShieldCheck, X } from 'lucide-react';
import { Component, lazy, Suspense, useEffect, useRef, useState } from 'react';
import type { FormEvent, PointerEvent, ReactNode, RefObject } from 'react';
import { createRoot } from 'react-dom/client';
import { HashRouter, Link, Route, Routes, useLocation, useNavigate } from 'react-router-dom';
import { createStorage, StorageContext } from './api';
import type { StorageSession } from './api';
import { ErrorNotice, QueryState } from './ui';
import { PinnedApps, usePinnedApps } from './docker-apps';
import { AlertsPage, DesktopAlertsBanner, HostAlertsPanel, useHostAlerts } from './alerts-ui';

const Drives = lazy(() => import('./devices').then(m => ({ default: m.Drives })));
const Partitions = lazy(() => import('./devices').then(m => ({ default: m.Partitions })));
const Mounts = lazy(() => import('./devices').then(m => ({ default: m.Mounts })));
const Pools = lazy(() => import('./devices').then(m => ({ default: m.Pools })));
const Protection = lazy(() => import('./protection').then(m => ({ default: m.Protection })));
const DiskImages = lazy(() => import('./tools').then(m => ({ default: m.DiskImages })));
const FormatStorage = lazy(() => import('./tools').then(m => ({ default: m.FormatStorage })));
const Capabilities = lazy(() => import('./tools').then(m => ({ default: m.Capabilities })));
const DockerManager = lazy(() => import('./docker'));

const theme = createTheme({
  primaryColor: 'blue', primaryShade: 8, defaultRadius: 'md',
  fontFamily: 'system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif',
  headings: { fontWeight: '650' },
});
const pages = [
  { path: '/', name: 'Overview', icon: Grid2X2, component: Overview },
  { path: '/alerts', name: 'Alerts', icon: Bell, component: AlertsPage },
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
    <HostAlertsPanel compact />
    <Paper className="protection-highlight" p="lg" withBorder>
      <Box className="shortcut-icon"><ShieldCheck size={26} /></Box>
      <Stack gap="xs" align="start">
        <Text fw={650} size="sm" c="var(--desktop-accent-text)">Storage protection</Text>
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
    <details><summary>More storage tools</summary><Group mt="sm" gap="xs">{pages.slice(7, 10).map(page => <Button key={page.path} component={Link} to={page.path} variant="default">{page.name}</Button>)}</Group></details>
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
      <div><Title order={1} size="h2">Connect to Hivedenz</Title><Text size="sm" c="dimmed" mt="xs">Use the API token configured on your Hivedenz server. It stays in this tab until you disconnect or reload.</Text></div>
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

function ManagerWindow({ name, icon: Icon, section, title, pathname, visible, onDesktop, nav, children }: {
  name: string;
  icon: typeof HardDrive;
  section: 'storage' | 'docker';
  title: string;
  pathname: string;
  visible: boolean;
  onDesktop: () => void;
  nav: ReactNode;
  children: ReactNode;
}) {
  const query = useQueryClient();
  const [maximized, setMaximized] = useState(false);
  const [offset, setOffset] = useState(origin);
  const windowRef = useRef<HTMLElement>(null);
  const heading = useRef<HTMLHeadingElement>(null);
  const drag = useRef<DragStart | null>(null);
  useEffect(() => {
    if (visible) {
      heading.current?.focus({ preventScroll: true });
      if (matchMedia('(max-width: 700px)').matches) window.scrollTo(0, 0);
      else heading.current?.closest('main')?.scrollTo(0, 0);
    }
  }, [pathname, visible]);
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
  return <section ref={windowRef} className={`storage-window${maximized ? ' maximized' : ''}`} aria-label={`${name} application`} hidden={!visible} style={{ translate: `${offset.x}px ${offset.y}px` }}>
    <div className="titlebar" onPointerDown={startDrag} onPointerMove={moveDrag} onLostPointerCapture={() => { drag.current = null; }} onDoubleClick={event => { if (event.target instanceof Element && !event.target.closest('button') && !matchMedia('(max-width: 700px)').matches) toggleMaximize(); }}>
      <Group gap="xs"><Icon aria-hidden="true" size={17} /><Text size="sm" fw={650}>{name}</Text></Group>
      <Group gap={4}>
        <ActionIcon variant="subtle" color="gray" aria-label={`Minimize ${name}`} title="Minimize" onClick={onDesktop}><Minus size={16} /></ActionIcon>
        <ActionIcon className="maximize-button" variant="subtle" color="gray" aria-label={`${maximized ? 'Restore' : 'Maximize'} ${name}`} title={maximized ? 'Restore' : 'Maximize'} onClick={toggleMaximize}><Maximize size={15} /></ActionIcon>
        <ActionIcon variant="subtle" color="gray" aria-label={`Close ${name}`} title="Close" onClick={() => { setOffset(origin); setMaximized(false); onDesktop(); }}><X size={17} /></ActionIcon>
      </Group>
    </div>
    <AppShell className={`storage-layout ${section === 'docker' ? 'docker-layout' : ''}`} padding={0}>
      <nav className="storage-nav" aria-label={`${name} sections`}>{nav}</nav>
      <main className="storage-content" id={`${section}-content`}>
        <div className="page-header">
          <Title key={pathname} order={1} ref={heading} tabIndex={-1} size="h2">{title}</Title>
          <Button variant="default" leftSection={<RefreshCw size={15} />} onClick={() => void query.invalidateQueries({ queryKey: [section] })}>Refresh</Button>
        </div>
        <div className="page-content">{children}</div>
      </main>
    </AppShell>
    <footer className="window-status"><span>Hivedenz {name}</span><span>API session</span></footer>
  </section>;
}

function DesktopWorkspace({ dirtyRef }: { dirtyRef: RefObject<boolean> }) {
  const location = useLocation();
  const navigate = useNavigate();
  const pins = usePinnedApps();
  const { pathname } = location;
  const onHome = pathname === '/desktop';
  const onDocker = pathname === '/docker' || pathname.startsWith('/docker/');
  const onStorage = !onHome && !onDocker;
  const storageLocation = useRef(onStorage ? location : null);
  const dockerLocation = useRef<string | null>(null);
  const homeHeading = useRef<HTMLHeadingElement>(null);
  useEffect(() => {
    if (onStorage) storageLocation.current = location;
    if (onDocker) dockerLocation.current = `${pathname}${location.search}`;
    if (onHome) {
      homeHeading.current?.focus({ preventScroll: true });
      if (matchMedia('(max-width: 700px)').matches) window.scrollTo(0, 0);
    }
  }, [location, onDocker, onHome, onStorage, pathname]);
  const storageRoute = onStorage ? location : storageLocation.current;
  const storageTitle = pages.find(page => page.path === storageRoute?.pathname)?.name ?? 'Page not found';
  const toolsOpen = pages.slice(7, 10).some(page => page.path === storageRoute?.pathname);
  const hostAlerts = useHostAlerts();
  const storageUrl = storageRoute ? `${storageRoute.pathname}${storageRoute.search}` : '/';
  const dockerUrl = onDocker ? `${pathname}${location.search}` : dockerLocation.current ?? '/docker/stacks';
  const containerDetailPage = pathname.startsWith('/docker/containers/');
  const containerPage = pathname === '/docker/containers' || containerDetailPage;
  const storageDockerPage = pathname === '/docker/storage';
  const dockerTitle = containerDetailPage ? 'Container details' : containerPage ? 'Containers' :
    storageDockerPage ? 'Disk usage' : pathname === '/docker/stacks/new' ? 'New stack' : 'Compose stacks';
  const toDesktop = () => navigate('/desktop');
  const renderNav = (page: typeof pages[number]) => <NavLink key={page.path} component={Link} to={page.path} label={page.name} leftSection={<page.icon size={17} />}
    rightSection={page.path === '/alerts' && hostAlerts.alerts.length > 0 ? <Badge size="xs" variant="light" color={hostAlerts.criticalCount > 0 ? 'red' : 'orange'}>{hostAlerts.alerts.length}</Badge> : undefined}
    active={storageTitle === page.name} aria-current={storageTitle === page.name ? 'page' : undefined} />;
  return <>
    <div className="workspace">
      <aside className="desktop-shortcuts" aria-label="Desktop applications">
        <Link className="desktop-shortcut" to={storageUrl}><span className="app-icon"><HardDrive aria-hidden="true" /></span>Storage Manager</Link>
        <Link className="desktop-shortcut" to={dockerUrl}><span className="app-icon docker-icon"><Container aria-hidden="true" /></span>Docker Manager</Link>
        <Link className="desktop-shortcut" to="/guide"><span className="app-icon help-icon"><CircleHelp aria-hidden="true" /></span>Quick guide</Link>
      </aside>
      {onHome && <main className="storage-window desktop-home" aria-label="Desktop">
        <div className="titlebar desktop-home-title"><Group gap="xs"><Grid2X2 aria-hidden="true" size={17} /><Text size="sm" fw={650}>Desktop</Text></Group></div>
        <div className="storage-content">
          <div className="page-header"><Title order={1} size="h2" ref={homeHeading} tabIndex={-1}>Home server</Title></div>
          <Stack className="page-content" gap="xl">
            <Text c="dimmed">Open your apps here, or use a manager shortcut to administer the server.</Text>
            <DesktopAlertsBanner snapshot={hostAlerts} />
            <PinnedApps apps={pins.apps} error={pins.error} edit={pins.edit} />
          </Stack>
        </div>
        <footer className="window-status"><span>Hivedenz Desktop</span><span>API session</span></footer>
      </main>}
      {storageRoute && <ManagerWindow name="Storage Manager" icon={HardDrive} section="storage" pathname={storageRoute.pathname} title={storageTitle} visible={onStorage} onDesktop={toDesktop} nav={<>
        {pages.slice(0, 7).map(renderNav)}
        <details key={toolsOpen ? 'tools open' : 'tools closed'} open={toolsOpen}><summary>Storage tools</summary>{pages.slice(7, 10).map(renderNav)}</details>
        {renderNav(pages[10])}
      </>}>
        <ContentBoundary key={storageRoute.pathname} section="storage"><Suspense fallback={<QueryState pending error={null} />}>
          <Routes location={storageRoute}>{pages.map(page => <Route key={page.path} path={page.path} element={<page.component />} />)}
            <Route path="*" element={<Alert title="Page not found">This storage page does not exist. <Anchor component={Link} to="/">Return to the overview</Anchor>.</Alert>} />
          </Routes>
        </Suspense></ContentBoundary>
      </ManagerWindow>}
      {(onDocker || dockerLocation.current) && <ManagerWindow name="Docker Manager" icon={Container} section="docker" pathname={pathname} title={dockerTitle} visible={onDocker} onDesktop={toDesktop} nav={<>
        <NavLink component={Link} to="/docker/stacks" label="Stacks" leftSection={<Layers size={17} />} active={!containerPage && !storageDockerPage} aria-current={!containerPage && !storageDockerPage ? 'page' : undefined} />
        <NavLink component={Link} to="/docker/containers" label="Containers" leftSection={<Container size={17} />} active={containerPage} aria-current={containerPage ? 'page' : undefined} />
        <NavLink component={Link} to="/docker/storage" label="Disk usage" leftSection={<HardDrive size={17} />} active={storageDockerPage} aria-current={storageDockerPage ? 'page' : undefined} />
      </>}>
        <ContentBoundary section="Docker"><Suspense fallback={<Text role="status">Loading Docker Manager…</Text>}>
          <DockerManager dirtyRef={dirtyRef} pinApp={pins.pinDockerApp} />
        </Suspense></ContentBoundary>
      </ManagerWindow>}
    </div>
    <nav className="dock" aria-label="Desktop dock">
      <ActionIcon size="lg" variant={onHome ? 'light' : 'subtle'} color="gray.2" aria-label="Show desktop" title="Show desktop" aria-current={onHome ? 'page' : undefined} component={Link} to="/desktop"><Grid2X2 size={20} /></ActionIcon>
      <ActionIcon size="lg" variant={onStorage ? 'light' : 'subtle'} color="teal.3" aria-label="Open Storage Manager" title="Storage Manager" aria-current={onStorage ? 'page' : undefined} component={Link} to={storageUrl}><HardDrive size={20} /></ActionIcon>
      <ActionIcon size="lg" variant={onDocker ? 'light' : 'subtle'} color="cyan.3" aria-label="Open Docker Manager" title="Docker Manager" aria-current={onDocker ? 'page' : undefined} component={Link} to={dockerUrl}><Container size={20} /></ActionIcon>
    </nav>
    {pins.dialog}
  </>;
}

class ContentBoundary extends Component<{ children: ReactNode; section: string }, { failed: boolean }> {
  state = { failed: false };
  static getDerivedStateFromError() { return { failed: true }; }
  render() {
    return this.state.failed ? <Alert color="red" role="alert" title={`This ${this.props.section} page could not open`}>
      <Text size="sm">Reload to load a fresh copy. You’ll need to reconnect with your API token.</Text>
      <Button mt="sm" variant="default" onClick={() => window.location.reload()}>Reload page</Button>
    </Alert> : this.props.children;
  }
}

function createSessionCache() {
  return new QueryClient({ defaultOptions: {
    queries: { retry: false, staleTime: 15_000, refetchOnWindowFocus: false }, mutations: { retry: false },
  } });
}

function App() {
  const [storage, setStorage] = useState<StorageSession | null>(null);
  const dirtyDocker = useRef(false);
  const [query, setQuery] = useState(createSessionCache);
  function disconnect() {
    if (dirtyDocker.current && !window.confirm('Disconnect and discard unsaved Compose edits?')) return;
    query.clear();
    setQuery(createSessionCache());
    setStorage(null);
  }
  return <MantineProvider theme={theme} defaultColorScheme="auto"><HashRouter>
    <div className={`desktop${storage ? '' : ' disconnected'}`}>
      <header className="desktop-bar"><Group gap="md"><Group gap="xs" className="wordmark"><Boxes size={21} />hivedenz</Group><Text className="desktop-caption" size="xs">Desktop</Text></Group>
        {storage ? <Group gap="sm"><Badge variant="light" color="teal">Connected</Badge><Button color="gray.2" variant="subtle" size="compact-sm" leftSection={<LogOut size={14} />} onClick={disconnect}>Disconnect</Button></Group> : <Text size="xs">Server administration</Text>}
      </header>
      {storage ? <StorageContext.Provider value={storage}><QueryClientProvider client={query}><DesktopWorkspace dirtyRef={dirtyDocker} /></QueryClientProvider></StorageContext.Provider> : <Connect onConnect={setStorage} />}
    </div>
  </HashRouter></MantineProvider>;
}

const root = document.getElementById('root');
if (!root) throw new Error('Missing application root');
createRoot(root).render(<App />);
