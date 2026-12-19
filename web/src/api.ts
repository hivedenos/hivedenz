import { createContext, useContext } from 'react';
import createClient from 'openapi-fetch';
import type { Client } from 'openapi-fetch';
import type { paths } from './schema';

export class ApiError extends Error {
  constructor(message: string, readonly status: number, readonly code?: string, readonly requestId?: number) {
    super(message);
    this.name = 'ApiError';
  }
}

export interface StorageSession {
  client: Client<paths>;
  request: <T>(result: PromiseLike<StorageResponse<T>>) => Promise<T>;
}

interface StorageResponse<T> {
  data?: T;
  error?: unknown;
  response: Response;
}

export function createStorage(token: string): StorageSession {
  const client = createClient<paths>({
    baseUrl: '/api/v1',
    headers: { Authorization: `Bearer ${token}` },
    credentials: 'omit',
    cache: 'no-store',
    redirect: 'error',
  });
  return { client, request };
}

async function request<T>(result: PromiseLike<StorageResponse<T>>): Promise<T> {
  let response: StorageResponse<T>;
  try {
    response = await result;
  } catch (error) {
    if (error instanceof DOMException && error.name === 'AbortError') throw error;
    throw new Error('Could not read the server response. If this request may have made a change, inspect the current state before trying again.', { cause: error });
  }
  if (!response.response.ok) {
    const body = response.error as { error?: { code?: string; message?: string; request_id?: number } } | undefined;
    const status = response.response.status;
    throw new ApiError(
      body?.error?.message || `The server returned HTTP ${status}.`,
      status, body?.error?.code, body?.error?.request_id,
    );
  }
  // openapi-fetch returns undefined for operations whose success response is 204.
  return response.data as T;
}

export const StorageContext = createContext<StorageSession | null>(null);

export function useStorage() {
  const storage = useContext(StorageContext);
  if (!storage) throw new Error('Storage session is missing');
  return storage;
}
