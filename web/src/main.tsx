import '@mantine/core/styles.css';
import './desktop.css';
import { ActionIcon, Alert, Anchor, AppShell, Badge, Box, Button, createTheme, Group, MantineProvider, NavLink, Paper, PasswordInput, Stack, Text, Title, Tooltip, useMantineColorScheme } from '@mantine/core';
import { QueryClient, QueryClientProvider, useQueryClient } from '@tanstack/react-query';
import { AlertTriangle, ArrowUpRight, Bell, Boxes, CircleCheck, CircleHelp, Container, Database, Disc3, FolderOpen, Grid2X2, HardDrive, Info, Layers, LogOut, Maximize, Minus, Moon, Network, Plus, RefreshCw, Settings, ShieldCheck, Sun, SunMoon, X } from 'lucide-react';
import { Component, lazy, Suspense, useEffect, useRef, useState } from 'react';
import type { FormEvent, PointerEvent, ReactNode, RefObject } from 'react';
import { createRoot } from 'react-dom/client';
import { HashRouter, Link, Route, Routes, useLocation, useNavigate } from 'react-router-dom';
import type { Location } from 'react-router-dom';
import { createStorage, StorageContext } from './api';
import type { StorageSession } from './api';
import { ErrorNotice, QueryState } from './ui';
import { appIcons, usePinnedApps, webUrl } from './docker-apps';
import { AlertsPage, DesktopAlertsBanner, useHostAlerts } from './alerts-ui';
import type { HostAlertsSnapshot } from './alerts-ui';
import { Overview } from './overview';

const Drives = lazy(() => import('./devices').then(m => ({ default: m.Drives })));
const Partitions = lazy(() => import('./devices').then(m => ({ default: m.Partitions })));
const Mounts = lazy(() => import('./devices').then(m => ({ default: m.Mounts })));
const Pools = lazy(() => import('./devices').then(m => ({ default: m.Pools })));
const Protection = lazy(() => import('./protection').then(m => ({ default: m.Protection })));
const DiskImages = lazy(() => import('./tools').then(m => ({ default: m.DiskImages })));
const FormatStorage = lazy(() => import('./tools').then(m => ({ default: m.FormatStorage })));
const Capabilities = lazy(() => import('./tools').then(m => ({ default: m.Capabilities })));
const DockerManager = lazy(() => import('./docker'));
const SharesManager = lazy(() => import('./shares'));

const theme = createTheme({
  primaryColor: 'blue', primaryShade: 8, defaultRadius: 'md',
  fontFamily: 'system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif',
  headings: { fontWeight: '650' },
});
const primaryPages = [
  { path: '/', name: 'Overview', icon: Grid2X2, component: Overview },
  { path: '/drives', name: 'Drives', icon: HardDrive, component: Drives },
  { path: '/pools', name: 'Pools & Mounts', icon: Boxes, component: Pools },
  { path: '/protection', name: 'Protection', icon: ShieldCheck, component: Protection },
  { path: '/alerts', name: 'Alerts', icon: Bell, component: AlertsPage },
];
const toolPages = [
  { path: '/partitions', name: 'Partitions', icon: Database, component: Partitions },
  { path: '/mounts', name: 'Mounts', icon: FolderOpen, component: Mounts },
  { path: '/format', name: 'Format storage', icon: Database, component: FormatStorage },
  { path: '/images', name: 'Disk images', icon: Disc3, component: DiskImages },
  { path: '/capabilities', name: 'Capabilities', icon: Info, component: Capabilities },
];
const guidePage = { path: '/guide', name: 'Quick guide', icon: CircleHelp, component: Guide };
const pages = [...primaryPages, ...toolPages, guidePage];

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

interface WindowBounds { x: number; y: number; width: number; height: number }
type ResizeEdge = 'e' | 's' | 'w' | 'se' | 'sw';
interface DragState { id: number; mode: 'move' | ResizeEdge; startX: number; startY: number; initial: WindowBounds }

const minWindowWidth = 480;
const minWindowHeight = 320;
const topBarHeight = 48;
const dockClearance = 78;

function defaultWindowBounds(stagger: number): WindowBounds {
  const width = Math.min(1060, Math.max(minWindowWidth, window.innerWidth - 190));
  const height = Math.min(740, Math.max(minWindowHeight, window.innerHeight - topBarHeight - dockClearance - 36));
  const maxX = Math.max(12, window.innerWidth - width - 16);
  const maxY = Math.max(topBarHeight + 8, window.innerHeight - dockClearance - height);
  const x = Math.min(maxX, Math.max(128, Math.round((window.innerWidth - width) / 2) + stagger));
  const y = Math.min(maxY, Math.max(topBarHeight + 14, Math.round((window.innerHeight - topBarHeight - dockClearance - height) / 2) + topBarHeight + stagger));
  return { x, y, width, height };
}

function clampBounds(bounds: WindowBounds): WindowBounds {
  const width = Math.min(Math.max(minWindowWidth, bounds.width), Math.max(minWindowWidth, window.innerWidth - 24));
  const height = Math.min(Math.max(minWindowHeight, bounds.height), Math.max(minWindowHeight, window.innerHeight - topBarHeight - dockClearance));
  const x = Math.min(Math.max(12 - width + 140, bounds.x), window.innerWidth - 140);
  const y = Math.min(Math.max(topBarHeight, bounds.y), Math.max(topBarHeight, window.innerHeight - dockClearance - 42));
  return { x, y, width, height };
}

function ManagerWindow({ name, icon: Icon, section, title, pathname, visible, focused, zIndex, stagger, onFocus, onMinimize, onClose, nav, children }: {
  name: string;
  icon: typeof HardDrive;
  section: WindowId;
  title: string;
  pathname: string;
  visible: boolean;
  focused: boolean;
  zIndex: number;
  stagger: number;
  onFocus: () => void;
  onMinimize: () => void;
  onClose: () => void;
  nav: ReactNode;
  children: ReactNode;
}) {
  const query = useQueryClient();
  const [maximized, setMaximized] = useState(false);
  const [bounds, setBounds] = useState<WindowBounds>(() => defaultWindowBounds(stagger));
  const heading = useRef<HTMLHeadingElement>(null);
  const drag = useRef<DragState | null>(null);
  useEffect(() => {
    if (visible && focused) {
      heading.current?.focus({ preventScroll: true });
      if (matchMedia('(max-width: 700px)').matches) window.scrollTo(0, 0);
      else heading.current?.closest('main')?.scrollTo(0, 0);
    }
  }, [pathname, visible, focused]);
  useEffect(() => {
    const handleResize = () => {
      drag.current = null;
      setBounds(current => clampBounds(current));
    };
    window.addEventListener('resize', handleResize);
    return () => window.removeEventListener('resize', handleResize);
  }, []);
  function toggleMaximize() {
    setMaximized(value => !value);
  }
  function startMove(event: PointerEvent<HTMLDivElement>) {
    if (!event.isPrimary || event.button !== 0 || maximized || matchMedia('(max-width: 700px)').matches || !(event.target instanceof Element) || event.target.closest('button')) return;
    drag.current = { id: event.pointerId, mode: 'move', startX: event.clientX, startY: event.clientY, initial: bounds };
    event.currentTarget.setPointerCapture(event.pointerId);
  }
  function startResize(edge: ResizeEdge, event: PointerEvent<HTMLDivElement>) {
    if (!event.isPrimary || event.button !== 0 || maximized || matchMedia('(max-width: 700px)').matches) return;
    event.stopPropagation();
    onFocus();
    drag.current = { id: event.pointerId, mode: edge, startX: event.clientX, startY: event.clientY, initial: bounds };
    event.currentTarget.setPointerCapture(event.pointerId);
  }
  function handlePointerMove(event: PointerEvent<HTMLDivElement>) {
    const state = drag.current;
    if (!state || state.id !== event.pointerId) return;
    const dx = event.clientX - state.startX;
    const dy = event.clientY - state.startY;
    const { initial, mode } = state;
    if (mode === 'move') {
      setBounds(clampBounds({ ...initial, x: initial.x + dx, y: initial.y + dy }));
      return;
    }
    let { x, y, width, height } = initial;
    if (mode.includes('e')) {
      width = Math.min(Math.max(minWindowWidth, initial.width + dx), window.innerWidth - initial.x - 12);
    }
    if (mode.includes('s')) {
      height = Math.min(Math.max(minWindowHeight, initial.height + dy), window.innerHeight - dockClearance - initial.y);
    }
    if (mode.includes('w')) {
      const maxLeft = initial.x + initial.width - minWindowWidth;
      const nextX = Math.max(12, Math.min(maxLeft, initial.x + dx));
      width = initial.width + (initial.x - nextX);
      x = nextX;
    }
    setBounds({ x, y, width, height });
  }
  const windowStyle = maximized ? { zIndex } : {
    zIndex,
    left: `${bounds.x}px`,
    top: `${bounds.y}px`,
    width: `${bounds.width}px`,
    height: `${bounds.height}px`,
  };
  return <section
    className={`storage-window${maximized ? ' maximized' : ''}${focused ? ' focused' : ''}`}
    aria-label={`${name} application`}
    hidden={!visible}
    style={windowStyle}
    onPointerDownCapture={event => {
      if (!focused && !(event.target instanceof Element && event.target.closest('.titlebar button'))) onFocus();
    }}
  >
    <div className="titlebar" onPointerDown={startMove} onPointerMove={handlePointerMove} onLostPointerCapture={() => { drag.current = null; }} onDoubleClick={event => { if (event.target instanceof Element && !event.target.closest('button') && !matchMedia('(max-width: 700px)').matches) toggleMaximize(); }}>
      <Group gap="xs"><Icon aria-hidden="true" size={17} /><Text size="sm" fw={650}>{name}</Text></Group>
      <Group gap={4}>
        <ActionIcon variant="subtle" color="gray" aria-label={`Minimize ${name}`} title="Minimize" onClick={onMinimize}><Minus size={16} /></ActionIcon>
        <ActionIcon className="maximize-button" variant="subtle" color="gray" aria-label={`${maximized ? 'Restore' : 'Maximize'} ${name}`} title={maximized ? 'Restore' : 'Maximize'} onClick={() => { if (!focused) onFocus(); toggleMaximize(); }}><Maximize size={15} /></ActionIcon>
        <ActionIcon variant="subtle" color="gray" aria-label={`Close ${name}`} title="Close" onClick={() => { setBounds(defaultWindowBounds(stagger)); setMaximized(false); onClose(); }}><X size={17} /></ActionIcon>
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
    <footer className="window-status"><span>Hivedenz {name}</span><span>{focused ? 'Active window' : 'Background window'}</span></footer>
    {!maximized && <>
      <div className="resize-handle resize-e" onPointerDown={e => startResize('e', e)} onPointerMove={handlePointerMove} onLostPointerCapture={() => { drag.current = null; }} />
      <div className="resize-handle resize-s" onPointerDown={e => startResize('s', e)} onPointerMove={handlePointerMove} onLostPointerCapture={() => { drag.current = null; }} />
      <div className="resize-handle resize-w" onPointerDown={e => startResize('w', e)} onPointerMove={handlePointerMove} onLostPointerCapture={() => { drag.current = null; }} />
      <div className="resize-handle resize-se" onPointerDown={e => startResize('se', e)} onPointerMove={handlePointerMove} onLostPointerCapture={() => { drag.current = null; }} />
      <div className="resize-handle resize-sw" onPointerDown={e => startResize('sw', e)} onPointerMove={handlePointerMove} onLostPointerCapture={() => { drag.current = null; }} />
    </>}
  </section>;
}

const windowIds = ['storage', 'docker', 'shares'] as const;
type WindowId = typeof windowIds[number];
const sambaPath = '/shares/samba';

function managerForPath(pathname: string): WindowId | null {
  if (pathname === '/desktop') return null;
  if (pathname === '/docker' || pathname.startsWith('/docker/')) return 'docker';
  if (pathname === '/shares' || pathname.startsWith('/shares/')) return 'shares';
  return 'storage';
}

function DesktopWorkspace({ dirtyRef, hostAlerts }: { dirtyRef: RefObject<boolean>; hostAlerts: HostAlertsSnapshot }) {
  const location = useLocation();
  const navigate = useNavigate();
  const pins = usePinnedApps();
  const { pathname } = location;
  const activeRoute = managerForPath(pathname);
  const onHome = activeRoute === null;
  const [routes, setRoutes] = useState<Partial<Record<WindowId, Location>>>(() => activeRoute ? { [activeRoute]: location } : {});
  const [minimized, setMinimized] = useState<Partial<Record<WindowId, boolean>>>({});
  const [order, setOrder] = useState<WindowId[]>(() => activeRoute ? [...windowIds.filter(id => id !== activeRoute), activeRoute] : [...windowIds]);
  const homeHeading = useRef<HTMLHeadingElement>(null);

  useEffect(() => {
    if (activeRoute) {
      setRoutes(prev => prev[activeRoute] === location ? prev : { ...prev, [activeRoute]: location });
      setMinimized(prev => prev[activeRoute] ? { ...prev, [activeRoute]: false } : prev);
      setOrder(prev => prev.at(-1) === activeRoute ? prev : [...prev.filter(id => id !== activeRoute), activeRoute]);
    } else {
      homeHeading.current?.focus({ preventScroll: true });
      if (matchMedia('(max-width: 700px)').matches) window.scrollTo(0, 0);
    }
  }, [location, activeRoute]);

  const storageRoute = routes.storage;
  const dockerRoute = routes.docker;
  const sharesRoute = routes.shares;
  const visible = (id: WindowId) => !onHome && !!routes[id] && !minimized[id];
  const storageVisible = visible('storage');
  const dockerVisible = visible('docker');
  const sharesVisible = visible('shares');
  const focusedWindow = order.filter(visible).at(-1);

  const storageTitle = pages.find(page => page.path === storageRoute?.pathname)?.name ?? 'Page not found';
  const toolsOpen = toolPages.some(page => page.path === storageRoute?.pathname);
  const storageUrl = storageRoute ? `${storageRoute.pathname}${storageRoute.search}` : '/';
  const dockerUrl = dockerRoute ? `${dockerRoute.pathname}${dockerRoute.search}` : '/docker/stacks';
  const windowUrls: Record<WindowId, string> = { storage: storageUrl, docker: dockerUrl, shares: sambaPath };
  const dockerPath = dockerUrl.split('?')[0];
  const containerDetailPage = dockerPath.startsWith('/docker/containers/');
  const containerPage = dockerPath === '/docker/containers' || containerDetailPage;
  const storageDockerPage = dockerPath === '/docker/storage';
  const imagesDockerPage = dockerPath === '/docker/images';
  const stacksDockerPage = !containerPage && !storageDockerPage && !imagesDockerPage;
  const dockerTitle = containerDetailPage ? 'Container details' : containerPage ? 'Containers' :
    imagesDockerPage ? 'Images' : storageDockerPage ? 'Disk usage' : dockerPath === '/docker/stacks/new' ? 'New stack' : 'Compose stacks';

  function focusWindow(id: WindowId) {
    const target = windowUrls[id];
    if (`${pathname}${location.search}` !== target) navigate(target);
  }

  function focusRemaining(id: WindowId) {
    if (focusedWindow !== id) return;
    const next = order.filter(other => other !== id && visible(other)).at(-1);
    navigate(next ? windowUrls[next] : '/desktop');
  }

  function minimizeWindow(id: WindowId) {
    setMinimized(prev => ({ ...prev, [id]: true }));
    focusRemaining(id);
  }

  function closeWindow(id: WindowId) {
    if (id === 'docker' && dirtyRef.current && !window.confirm('Close Docker Manager and discard unsaved Compose edits?')) return;
    setRoutes(prev => ({ ...prev, [id]: undefined }));
    setMinimized(prev => ({ ...prev, [id]: false }));
    focusRemaining(id);
  }

  const renderNav = (page: typeof pages[number]) => <NavLink key={page.path} component={Link} to={page.path} label={page.name} leftSection={<page.icon size={17} />}
    rightSection={page.path === '/alerts' && hostAlerts.alerts.length > 0 ? <Badge size="xs" variant="light" color={hostAlerts.criticalCount > 0 ? 'red' : 'orange'}>{hostAlerts.alerts.length}</Badge> : undefined}
    active={storageTitle === page.name} aria-current={storageTitle === page.name ? 'page' : undefined} />;
  return <>
    <div className={`workspace${onHome ? ' workspace-desktop' : ''}`}>
      {!onHome && <aside className="desktop-shortcuts" aria-label="Desktop applications">
        <Link className="desktop-shortcut" to={storageUrl}><span className="app-icon"><HardDrive aria-hidden="true" /></span>Storage Manager</Link>
        <Link className="desktop-shortcut" to={dockerUrl}><span className="app-icon docker-icon"><Container aria-hidden="true" /></span>Docker Manager</Link>
        <Link className="desktop-shortcut" to={sambaPath}><span className="app-icon shares-icon"><Network aria-hidden="true" /></span>Network Shares</Link>
        <Link className="desktop-shortcut" to="/guide"><span className="app-icon help-icon"><CircleHelp aria-hidden="true" /></span>Quick guide</Link>
      </aside>}
      {onHome && <main className="desktop-canvas" aria-label="Desktop">
        <div className="desktop-hero">
          <Title order={1} size="h2" ref={homeHeading} tabIndex={-1} className="desktop-heading">Home server</Title>
          <Text size="sm" className="desktop-subtitle">Launch server managers or open your pinned web apps from the desktop or dock.</Text>
        </div>
        <div className="desktop-stage">
          <section className="desktop-apps-section" aria-label="Applications">
            <div className="desktop-grid">
              <Link className="desktop-tile" to={storageUrl}>
                <span className="app-icon">
                  <HardDrive aria-hidden="true" />
                  {hostAlerts.alerts.length > 0 && <span className={`tile-badge ${hostAlerts.criticalCount > 0 ? 'critical' : 'warning'}`} aria-label={`${hostAlerts.alerts.length} alert${hostAlerts.alerts.length === 1 ? '' : 's'}`}>{hostAlerts.alerts.length}</span>}
                </span>
                <span className="desktop-tile-name">Storage Manager</span>
                <span className="desktop-tile-meta">Drives, pools &amp; parity</span>
              </Link>
              <Link className="desktop-tile" to={dockerUrl}>
                <span className="app-icon docker-icon"><Container aria-hidden="true" /></span>
                <span className="desktop-tile-name">Docker Manager</span>
                <span className="desktop-tile-meta">Stacks &amp; containers</span>
              </Link>
              <Link className="desktop-tile" to={sambaPath}>
                <span className="app-icon shares-icon"><Network aria-hidden="true" /></span>
                <span className="desktop-tile-name">Network Shares</span>
                <span className="desktop-tile-meta">Samba shares &amp; users</span>
              </Link>
              <Link className="desktop-tile" to="/guide">
                <span className="app-icon help-icon"><CircleHelp aria-hidden="true" /></span>
                <span className="desktop-tile-name">Quick guide</span>
                <span className="desktop-tile-meta">Concepts &amp; safety</span>
              </Link>
              {pins.apps.map(app => {
                const Icon = appIcons[app.icon];
                return <div key={app.id} className="desktop-tile-wrap">
                  <a className="desktop-tile" href={app.url} target="_blank" rel="noopener noreferrer" aria-label={`${app.name} (opens in a new tab)`}>
                    <span className="app-icon pinned-icon"><Icon aria-hidden="true" /></span>
                    <span className="desktop-tile-name">{app.name} <ArrowUpRight size={12} className="tile-ext" aria-hidden="true" /></span>
                    <span className="desktop-tile-meta">{webUrl(app.url)?.host}</span>
                  </a>
                  <ActionIcon className="desktop-tile-config" size="sm" variant="subtle" color="gray.2" aria-label={`Configure ${app.name}`} onClick={() => pins.edit(app)}>
                    <Settings size={14} aria-hidden="true" />
                  </ActionIcon>
                </div>;
              })}
              <button type="button" className="desktop-tile desktop-tile-add" onClick={() => pins.edit()}>
                <span className="app-icon add-icon"><Plus aria-hidden="true" /></span>
                <span className="desktop-tile-name">Pin app</span>
                <span className="desktop-tile-meta">Add web shortcut</span>
              </button>
            </div>
            {pins.error && <Alert color="red" role="alert" mt="md">{pins.error}</Alert>}
          </section>
          <aside className="desktop-widgets" aria-label="Server status">
            <Paper className="desktop-widget" p="md" radius="lg">
              <Stack gap="sm">
                <Group justify="space-between" align="center">
                  <Text size="xs" fw={700} tt="uppercase" c="dimmed">Server overview</Text>
                  <Button variant="subtle" size="compact-xs" leftSection={<RefreshCw size={12} />} onClick={hostAlerts.refresh}>Refresh</Button>
                </Group>
                <div className="desktop-stats">
                  <Link className="desktop-stat" to="/mounts">
                    <Text size="lg" fw={700}>{hostAlerts.pending ? '—' : hostAlerts.mountCount}</Text>
                    <Text size="xs" c="dimmed">Mounts</Text>
                  </Link>
                  <Link className="desktop-stat" to="/protection">
                    <Text size="lg" fw={700}>{hostAlerts.pending ? '—' : hostAlerts.snapraidCount}</Text>
                    <Text size="xs" c="dimmed">SnapRAID</Text>
                  </Link>
                  <Link className="desktop-stat" to="/docker/containers">
                    <Text size="lg" fw={700}>{hostAlerts.pending ? '—' : hostAlerts.dockerEnabled ? 'On' : 'Off'}</Text>
                    <Text size="xs" c="dimmed">Docker</Text>
                  </Link>
                </div>
              </Stack>
            </Paper>
            <div className="desktop-widget-banner">
              <DesktopAlertsBanner snapshot={hostAlerts} />
            </div>
          </aside>
        </div>
      </main>}
      {storageRoute && <ManagerWindow name="Storage Manager" icon={HardDrive} section="storage" pathname={storageRoute.pathname} title={storageTitle} visible={storageVisible} focused={focusedWindow === 'storage'} zIndex={order.indexOf('storage') + 1} stagger={-24} onFocus={() => focusWindow('storage')} onMinimize={() => minimizeWindow('storage')} onClose={() => closeWindow('storage')} nav={<>
        {primaryPages.map(renderNav)}
        <details key={toolsOpen ? 'tools open' : 'tools closed'} open={toolsOpen}><summary>Storage tools</summary>{toolPages.map(renderNav)}</details>
        {renderNav(guidePage)}
      </>}>
        <ContentBoundary key={storageRoute.pathname} section="storage"><Suspense fallback={<QueryState pending error={null} />}>
          <Routes location={storageRoute}>{pages.map(page => <Route key={page.path} path={page.path} element={<page.component />} />)}
            <Route path="*" element={<Alert title="Page not found">This storage page does not exist. <Anchor component={Link} to="/">Return to the overview</Anchor>.</Alert>} />
          </Routes>
        </Suspense></ContentBoundary>
      </ManagerWindow>}
      {dockerRoute && <ManagerWindow name="Docker Manager" icon={Container} section="docker" pathname={dockerPath} title={dockerTitle} visible={dockerVisible} focused={focusedWindow === 'docker'} zIndex={order.indexOf('docker') + 1} stagger={24} onFocus={() => focusWindow('docker')} onMinimize={() => minimizeWindow('docker')} onClose={() => closeWindow('docker')} nav={<>
        <NavLink component={Link} to="/docker/stacks" label="Stacks" leftSection={<Layers size={17} />} active={stacksDockerPage} aria-current={stacksDockerPage ? 'page' : undefined} />
        <NavLink component={Link} to="/docker/containers" label="Containers" leftSection={<Container size={17} />} active={containerPage} aria-current={containerPage ? 'page' : undefined} />
        <NavLink component={Link} to="/docker/images" label="Images" leftSection={<Disc3 size={17} />} active={imagesDockerPage} aria-current={imagesDockerPage ? 'page' : undefined} />
        <NavLink component={Link} to="/docker/storage" label="Disk usage" leftSection={<HardDrive size={17} />} active={storageDockerPage} aria-current={storageDockerPage ? 'page' : undefined} />
      </>}>
        <ContentBoundary section="Docker"><Suspense fallback={<Text role="status">Loading Docker Manager…</Text>}>
          <DockerManager dirtyRef={dirtyRef} pinApp={pins.pinDockerApp} />
        </Suspense></ContentBoundary>
      </ManagerWindow>}
      {sharesRoute && <ManagerWindow name="Network Shares" icon={Network} section="shares" pathname={sharesRoute.pathname} title="Samba" visible={sharesVisible} focused={focusedWindow === 'shares'} zIndex={order.indexOf('shares') + 1} stagger={0} onFocus={() => focusWindow('shares')} onMinimize={() => minimizeWindow('shares')} onClose={() => closeWindow('shares')} nav={<>
        <NavLink component={Link} to={sambaPath} label="Samba" leftSection={<Network size={17} />} active aria-current="page" />
        <NavLink component="button" type="button" disabled aria-disabled="true" tabIndex={-1} label="NFS" description="Coming soon" />
        <NavLink component="button" type="button" disabled aria-disabled="true" tabIndex={-1} label="SFTP" description="Coming soon" />
      </>}>
        <ContentBoundary section="Network Shares"><Suspense fallback={<Text role="status">Loading Samba…</Text>}>
          <SharesManager />
        </Suspense></ContentBoundary>
      </ManagerWindow>}
    </div>
    <nav className="dock" aria-label="Desktop dock">
      <Tooltip label="Show desktop" openDelay={150} position="top" withArrow>
        <Link className={`dock-item${onHome ? ' active' : ''}`} to="/desktop" aria-label="Show desktop" aria-current={onHome ? 'page' : undefined}>
          <span className="dock-tile dock-tile-home"><Grid2X2 size={20} aria-hidden="true" /></span>
          <span className="dock-label">Desktop</span>
          <span className="dock-dot" aria-hidden="true" />
        </Link>
      </Tooltip>
      <span className="dock-divider" aria-hidden="true" />
      <Tooltip label={storageRoute ? (focusedWindow === 'storage' ? 'Storage Manager (minimize)' : 'Storage Manager (focus)') : 'Storage Manager'} openDelay={150} position="top" withArrow>
        <Link className={`dock-item${focusedWindow === 'storage' ? ' active' : ''}${storageRoute ? ' running' : ''}`} to={storageUrl}
          onClick={event => { if (storageVisible && focusedWindow === 'storage') { event.preventDefault(); minimizeWindow('storage'); } else if (storageRoute) { event.preventDefault(); focusWindow('storage'); } }}
          aria-label="Storage Manager" aria-current={focusedWindow === 'storage' ? 'page' : undefined}>
          <span className="dock-tile dock-tile-storage">
            <HardDrive size={20} aria-hidden="true" />
            {hostAlerts.alerts.length > 0 && <span className={`dock-badge ${hostAlerts.criticalCount > 0 ? 'critical' : 'warning'}`} aria-hidden="true">{hostAlerts.alerts.length}</span>}
          </span>
          <span className="dock-label">Storage</span>
          <span className="dock-dot" aria-hidden="true" />
        </Link>
      </Tooltip>
      <Tooltip label={dockerRoute ? (focusedWindow === 'docker' ? 'Docker Manager (minimize)' : 'Docker Manager (focus)') : 'Docker Manager'} openDelay={150} position="top" withArrow>
        <Link className={`dock-item${focusedWindow === 'docker' ? ' active' : ''}${dockerRoute ? ' running' : ''}`} to={dockerUrl}
          onClick={event => { if (dockerVisible && focusedWindow === 'docker') { event.preventDefault(); minimizeWindow('docker'); } else if (dockerRoute) { event.preventDefault(); focusWindow('docker'); } }}
          aria-label="Docker Manager" aria-current={focusedWindow === 'docker' ? 'page' : undefined}>
          <span className="dock-tile dock-tile-docker"><Container size={20} aria-hidden="true" /></span>
          <span className="dock-label">Docker</span>
          <span className="dock-dot" aria-hidden="true" />
        </Link>
      </Tooltip>
      <Tooltip label={sharesRoute ? (focusedWindow === 'shares' ? 'Network Shares (minimize)' : 'Network Shares (focus)') : 'Network Shares'} openDelay={150} position="top" withArrow>
        <Link className={`dock-item${focusedWindow === 'shares' ? ' active' : ''}${sharesRoute ? ' running' : ''}`} to={sambaPath}
          onClick={event => { if (sharesVisible && focusedWindow === 'shares') { event.preventDefault(); minimizeWindow('shares'); } else if (sharesRoute) { event.preventDefault(); focusWindow('shares'); } }}
          aria-label="Network Shares" aria-current={focusedWindow === 'shares' ? 'page' : undefined}>
          <span className="dock-tile dock-tile-shares"><Network size={20} aria-hidden="true" /></span>
          <span className="dock-label">Shares</span>
          <span className="dock-dot" aria-hidden="true" />
        </Link>
      </Tooltip>
      <Tooltip label="Quick guide" openDelay={150} position="top" withArrow>
        <Link className={`dock-item${activeRoute === 'storage' && storageRoute?.pathname === '/guide' ? ' active' : ''}`} to="/guide" aria-label="Open Quick guide">
          <span className="dock-tile dock-tile-help"><CircleHelp size={20} aria-hidden="true" /></span>
          <span className="dock-label">Guide</span>
          <span className="dock-dot" aria-hidden="true" />
        </Link>
      </Tooltip>
      <span className="dock-divider" aria-hidden="true" />
      {pins.apps.map(app => {
        const Icon = appIcons[app.icon];
        return <Tooltip key={app.id} label={`${app.name} (${webUrl(app.url)?.host ?? 'external'})`} openDelay={150} position="top" withArrow>
          <a className="dock-item" href={app.url} target="_blank" rel="noopener noreferrer" aria-label={`${app.name} (opens in a new tab)`}>
            <span className="dock-tile dock-tile-pinned"><Icon size={20} aria-hidden="true" /></span>
            <span className="dock-label">{app.name}</span>
            <span className="dock-dot" aria-hidden="true" />
          </a>
        </Tooltip>;
      })}
      <Tooltip label="Pin web app" openDelay={150} position="top" withArrow>
        <button type="button" className="dock-item" aria-label="Pin web app" onClick={() => pins.edit()}>
          <span className="dock-tile dock-tile-add"><Plus size={19} aria-hidden="true" /></span>
          <span className="dock-label">Pin</span>
          <span className="dock-dot" aria-hidden="true" />
        </button>
      </Tooltip>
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

function ThemeToggle() {
  const { colorScheme, setColorScheme } = useMantineColorScheme();
  const next = colorScheme === 'auto' ? 'light' : colorScheme === 'light' ? 'dark' : 'auto';
  const Icon = colorScheme === 'light' ? Sun : colorScheme === 'dark' ? Moon : SunMoon;
  const label = `Theme: ${colorScheme} (switch to ${next})`;
  return <Tooltip label={label} openDelay={150} position="bottom" withArrow>
    <ActionIcon color="gray.2" variant="subtle" size="sm" aria-label={label} onClick={() => setColorScheme(next)}>
      <Icon size={15} aria-hidden="true" />
    </ActionIcon>
  </Tooltip>;
}

function ConnectedShell({ dirtyRef, onDisconnect }: { dirtyRef: RefObject<boolean>; onDisconnect: () => void }) {
  const hostAlerts = useHostAlerts();
  const location = useLocation();
  const manager = managerForPath(location.pathname);
  const caption = manager === null ? 'Desktop' : ({
    storage: 'Storage Manager', docker: 'Docker Manager', shares: 'Network Shares',
  })[manager];
  return <>
    <header className="desktop-bar">
      <Group gap="md">
        <Link className="wordmark-link" to="/desktop"><Group gap="xs" className="wordmark"><Boxes size={21} />hivedenz</Group></Link>
        <Text className="desktop-caption" size="xs">{caption}</Text>
      </Group>
      <Group gap="xs">
        {!hostAlerts.pending && (
          <Button component={Link} to="/alerts" size="compact-xs" variant="subtle"
            color={hostAlerts.criticalCount > 0 ? 'red.3' : hostAlerts.warningCount > 0 ? 'orange.3' : 'teal.3'}
            leftSection={hostAlerts.alerts.length > 0 ? <AlertTriangle size={13} /> : <CircleCheck size={13} />}>
            {hostAlerts.alerts.length > 0 ? `${hostAlerts.alerts.length} alert${hostAlerts.alerts.length === 1 ? '' : 's'}` : 'Healthy'}
          </Button>
        )}
        <ThemeToggle />
        <Badge className="desktop-connected-badge" variant="light" color="teal">Connected</Badge>
        <Button color="gray.2" variant="subtle" size="compact-sm" leftSection={<LogOut size={14} />} onClick={onDisconnect}>Disconnect</Button>
      </Group>
    </header>
    <DesktopWorkspace dirtyRef={dirtyRef} hostAlerts={hostAlerts} />
  </>;
}

function DesktopShell() {
  const [storage, setStorage] = useState<StorageSession | null>(null);
  const dirtyDocker = useRef(false);
  const [query, setQuery] = useState(createSessionCache);
  const location = useLocation();
  const navigate = useNavigate();
  function handleConnect(session: StorageSession) {
    setStorage(session);
    if (location.pathname === '/' || location.pathname === '') navigate('/desktop', { replace: true });
  }
  function disconnect() {
    if (dirtyDocker.current && !window.confirm('Disconnect and discard unsaved Compose edits?')) return;
    query.clear();
    setQuery(createSessionCache());
    setStorage(null);
  }
  return <div className={`desktop${storage ? '' : ' disconnected'}`}>
    {storage ? (
      <StorageContext.Provider value={storage}>
        <QueryClientProvider client={query}>
          <ConnectedShell dirtyRef={dirtyDocker} onDisconnect={disconnect} />
        </QueryClientProvider>
      </StorageContext.Provider>
    ) : <>
      <header className="desktop-bar">
        <Group gap="md"><Group gap="xs" className="wordmark"><Boxes size={21} />hivedenz</Group><Text className="desktop-caption" size="xs">Desktop</Text></Group>
        <Group gap="xs"><ThemeToggle /><Text size="xs">Server administration</Text></Group>
      </header>
      <Connect onConnect={handleConnect} />
    </>}
  </div>;
}

function App() {
  return <MantineProvider theme={theme} defaultColorScheme="auto"><HashRouter>
    <DesktopShell />
  </HashRouter></MantineProvider>;
}

const root = document.getElementById('root');
if (!root) throw new Error('Missing application root');
createRoot(root).render(<App />);
