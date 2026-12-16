import { defineConfig, loadEnv } from 'vite';
import react from '@vitejs/plugin-react';

export default defineConfig(({ mode }) => {
  const env = loadEnv(mode, process.cwd(), 'HIVEDENZ_');
  const proxy = { '/api': { target: env.HIVEDENZ_API_URL || 'http://127.0.0.1:5882' } };
  return {
    base: '/',
    plugins: [react()],
    server: { host: '127.0.0.1', proxy },
    preview: { host: '127.0.0.1', proxy },
  };
});
