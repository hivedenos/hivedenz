import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { useStorage } from './api';
import type { operations } from './schema';

export type MountQuery = NonNullable<operations['listMountedFilesystems']['parameters']['query']>;
export type ObservedMount = operations['listMountedFilesystems']['responses'][200]['content']['application/json']['items'][number];

export function isEmptyLoopDevice(device: { name: string; size_bytes: number }) {
  // Linux reports zero capacity for a loop block node without an attached image.
  return device.size_bytes === 0 && /^loop\d+$/.test(device.name);
}

export function mountedDevicePaths(items: readonly ObservedMount[] | undefined) {
  const paths = new Set<string>();
  for (const mount of items ?? []) {
    const path = mount.block_device_path === undefined ? mount.device : mount.block_device_path;
    if (path?.startsWith('/dev/')) paths.add(path);
  }
  return paths;
}

export function useDrives(snapraid = false, enabled = true) {
  const { client, request } = useStorage();
  return useQuery({
    queryKey: ['storage', 'drives', snapraid],
    enabled,
    queryFn: ({ signal }) => request(client.GET('/storage/drives', {
      signal,
      params: { query: snapraid ? { include_snapraid_info: true } : {} },
    })),
  });
}

export function usePartitions(snapraid = false, enabled = true) {
  const { client, request } = useStorage();
  return useQuery({
    queryKey: ['storage', 'partitions', snapraid],
    enabled,
    queryFn: ({ signal }) => request(client.GET('/storage/partitions', {
      signal,
      params: { query: snapraid ? { include_snapraid_info: true } : {} },
    })),
  });
}

export function useMounted(query: MountQuery = {}, enabled = true) {
  const { client, request } = useStorage();
  return useQuery({
    queryKey: ['storage', 'mounts', query],
    enabled,
    queryFn: ({ signal }) => request(client.GET('/storage/mounts', { signal, params: { query } })),
  });
}

export function useFilesystemTypes() {
  const { client, request } = useStorage();
  return useQuery({
    queryKey: ['storage', 'filesystem-types'],
    queryFn: ({ signal }) => request(client.GET('/storage/filesystem-types', { signal })),
  });
}

export function useSnapraidArrays(enabled = true) {
  const { client, request } = useStorage();
  return useQuery({
    queryKey: ['storage', 'snapraid', 'arrays'],
    enabled,
    queryFn: ({ signal }) => request(client.GET('/storage/snapraid/arrays', { signal })),
  });
}

export function useStorageWrite<T, V>(mutationFn: (value: V) => Promise<T>) {
  const cache = useQueryClient();
  return useMutation({
    mutationFn,
    retry: false,
    networkMode: 'always',
    gcTime: 0,
    onSettled: () => { void cache.invalidateQueries({ queryKey: ['storage'] }); },
  });
}
