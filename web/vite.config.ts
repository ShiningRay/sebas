import tailwindcss from '@tailwindcss/vite'
import react from '@vitejs/plugin-react'
import { defineConfig } from 'vite'

// https://vite.dev/config/
// dev 代理：/api → 本机 sebas gateway（默认 127.0.0.1:18790，可用
// SEBAS_GATEWAY_TARGET 覆盖）。生产构建产物由 Crystal 侧编译期嵌入，同源无 CORS。
const gatewayTarget = process.env.SEBAS_GATEWAY_TARGET ?? 'http://127.0.0.1:18790'

export default defineConfig({
  plugins: [react(), tailwindcss()],
  server: {
    proxy: {
      '/api': {
        target: gatewayTarget,
        changeOrigin: false,
        ws: false,
      },
    },
  },
})
